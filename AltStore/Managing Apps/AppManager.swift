//
//  AppManager.swift
//  AltStore
//
//  Created by Riley Testut on 5/29/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import CoreData
@preconcurrency import UIKit
import SideSign
import UserNotifications
import MobileCoreServices
import Intents
import Combine
import UniformTypeIdentifiers

extension AppManager
{
    static let didFetchSourceNotification = Notification.Name("io.sidestore.AppManager.didFetchSource")
    static let didAddSourceNotification = Notification.Name("io.sidestore.AppManager.didAddSource")
    static let didRemoveSourceNotification = Notification.Name("io.sidestore.AppManager.didRemoveSource")
    static let willInstallAppFromNewSourceNotification = Notification.Name("io.sidestore.AppManager.willInstallAppFromNewSource")
    
    static let expirationWarningNotificationID = "sidestore-expiration-warning"
    static let enableJITResultNotificationID = "sidestore-enable-jit"
}

final class AppManager: ObservableObject, @unchecked Sendable
{
    static let shared = AppManager()

    lazy var pipelineRunner: PipelineRunner = {
        PipelineRunner(
            progress: self, 
            context: self, 
            logger: self, 
            defaultEntitlements: OperationEntitlements.defaultAdditionalEntitlements
        )
    }()

    @Published
    private(set) var updateSourcesResult: Result<Void, Error>? // nil == loading
    
    // Ann's fork (2026-12-05): private(set) so the floating
    // install-progress card can subscribe to the publishers;
    // writes stay inside this class.
    @Published private(set) var installationProgress = [String: Progress]()
    @Published private(set) var refreshProgress = [String: Progress]()


    /// The RefreshGroup behind each active install/update/
    /// refresh job, keyed by bundle identifier — the Apps
    /// page's rows read the group's current pipeline step
    /// and final result to draw their progress. Registered
    /// by install/update/refresh; entries are removed in
    /// set(_:for:) when a job's progress is cleared at the
    /// end of its run.
    @Published private(set) var activeGroups = [String: RefreshGroup]()

    private func registerActiveGroup(_ group: RefreshGroup, bundleIdentifier: String)
    {
        DispatchQueue.main.async {
            self.activeGroups[bundleIdentifier] = group
        }
    }
    private var cancellables: Set<AnyCancellable> = []
    
    private let progressLock = NSLock()

    // The real operation kind behind each active job
    // (Ann's fork, 2026-12-14): the progress
    // dictionaries alone cannot tell a refresh from
    // an activate/deactivate/backup/restore/resign
    // (all ride refreshProgress), nor a source
    // install/update from a reinstall (all ride
    // installationProgress) — and the Apps page's
    // failure retry must re-run the job that
    // actually failed, not a guess from the channel.
    // Written in set(_:for:) under progressLock,
    // alongside the progress entry itself.
    private var activeOperationKinds = [String: String]()

    func activeOperationKind(forBundleID bundleID: String) -> String?
    {
        return self.progressLock.withLock {
            self.activeOperationKinds[bundleID]
        }
    }
    
    private init() {
        /// Every time refreshProgress is changed, update all InstalledApps in memory
        /// so that app.isRefreshing == refreshProgress.keys.contains(app.bundleID)
        ///
        self.$refreshProgress
            .receive(on: RunLoop.main)
            .map(\.keys)
            .flatMap { (bundleIDs) in
                DatabaseManager.shared.viewContext.registeredObjects.publisher
                    .compactMap { $0 as? InstalledApp }
                    .map { ($0, bundleIDs.contains($0.bundleIdentifier)) }
            }
            .sink { (installedApp, isRefreshing) in
                if installedApp.isRefreshing != isRefreshing {
                    installedApp.isRefreshing = isRefreshing
                }
            }
            .store(in: &self.cancellables)
    }

    func reconcileInstalledApps() async {
        guard !self.isActivelyManagingAnyApp else {
            debugLog("[AppManager] Skipping reconcileInstalledApps: operations in progress")
            return
        }

        let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()

        do {
            let (activeBundleIDs, activeSignatures, altStoreApp) = try await dbBackgroundContext.perform {
                let installedApps = InstalledApp.all(in: dbBackgroundContext)
                var altStore: InstalledApp?

                #if !targetEnvironment(simulator)
                let legacyApps = Set(UserDefaults.standard.legacySideloadedApps ?? [])

                for app in installedApps {
                    if app.bundleIdentifier == StoreApp.altstoreAppID {
                        altStore = app
                        continue
                    }

                    guard app.isActive, !self.isActivelyManagingApp(withBundleID: app.bundleIdentifier) else { continue }

                    let isDeclared = UTType(app.installedAppUTI)?.isDeclared ?? false
                    guard !isDeclared, !legacyApps.contains(app.bundleIdentifier) else { continue }

                    CacheResignedMetadataOperation.clearCustomizations(for: app)
                    dbBackgroundContext.delete(app)
                    if var patched = UserDefaults.standard.patchedApps {
                        patched.removeAll { $0 == app.bundleIdentifier }
                        UserDefaults.standard.patchedApps = patched
                    }
                }

                if dbBackgroundContext.hasChanges {
                    try dbBackgroundContext.save()
                }
                #else
                altStore = installedApps.first { $0.bundleIdentifier == StoreApp.altstoreAppID }
                #endif

                let active = installedApps.filter { !$0.isDeleted }
                let ids = Set(active.map(\.resignedBundleIdentifier))
                let sigs = Set(active.compactMap(\.appBundleFingerprint))

                return (ids, sigs, altStore)
            }

            await scheduleExpirationWarning(for: altStoreApp, in: dbBackgroundContext)

            CacheAppOperation.pruneUnusedCaches(activeSignatures: activeSignatures, activeBundleIDs: activeBundleIDs) { [weak self] in
                self?.isActivelyManagingApp(withBundleID: $0) ?? false
            }
        } catch {
            debugLog("[AppManager] Error reconciling installed apps: \(error)")
        }
    }

    private func scheduleExpirationWarning(for altStoreApp: InstalledApp?, in context: NSManagedObjectContext) async {
        #if !targetEnvironment(simulator)
        guard let altStoreApp else { return }
        do {
            let opContext = StandaloneOperationContext(steps: .scheduleExpirationWarningNotification, dbBackgroundContext: context)
            let op = try ScheduleExpirationWarningNotificationOperation(installedApp: altStoreApp, context: opContext)
            try await op.execute()
        } catch {
            debugLog("[AppManager] Failed to schedule expiration notification: \(error)")
        }
        #endif
    }
    


    func appsToDeactivate(for installedApp: InstalledApp) -> [InstalledApp]? {
        guard !UserDefaults.standard.isAppLimitDisabled,
              let activeAppsLimit = UserDefaults.standard.activeAppsLimit
        else { return nil }

        let activeApps = InstalledApp.fetchActiveApps(in: DatabaseManager.shared.viewContext)
            .filter { $0.resignedBundleIdentifier != installedApp.resignedBundleIdentifier }
            .filter { ($0.team?.type ?? .unknown) == .free }
            .sorted { ($0.name, $0.refreshedDate) < ($1.name, $1.refreshedDate) }

        let activeAppsCount = activeApps.map(\.requiredActiveSlots).reduce(0, +)
        let availableActiveApps = max(activeAppsLimit - activeAppsCount, 0)

        guard installedApp.requiredActiveSlots > availableActiveApps else { return nil }
        return activeApps.filter { $0.bundleIdentifier != StoreApp.altstoreAppID }
    }
    
    func clearAppCache(includeUninstalledBackups: Bool = true, completion: @escaping (Result<Void, Error>) -> Void)
    {
        Task.detached {
            do {
                let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
                let context = StandaloneOperationContext(steps: .clearAppCache, dbBackgroundContext: dbBackgroundContext)
                let operation = try ClearAppCacheOperation(context: context)
                operation.includeUninstalledBackups = includeUninstalledBackups
                try await operation.execute()
                // Ann (2026-12-27): clearing the cache
                // also clears history console logs.
                await MainActor.run {
                    (UIApplication.shared.delegate as? AppDelegate)?.consoleLog.clearHistoryLogs()
                }
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func fetchSource(sourceURL: URL, managedObjectContext: NSManagedObjectContext) async throws -> Source
    {
        try await withCheckedThrowingContinuation { continuation in
            do {
                try fetchSource(sourceURL: sourceURL, managedObjectContext: managedObjectContext) { result in
                    continuation.resume(with: result)
                }
            }catch {
                continuation.resume(throwing: error)
            }
        }
    }
    
    func fetchSources() async throws -> (Set<Source>, NSManagedObjectContext)
    {
        try await withCheckedThrowingContinuation { continuation in
            fetchSources { result in
                continuation.resume(with: result)
            }
        }
    }
    
    func add(@AsyncManaged _ source: Source,
             message: String? = NSLocalizedString("Make sure to only add sources that you trust.", comment: ""),
             presentingViewController: UIViewController) async throws
    {
        let (sourceName, sourceURL) = await $source.perform { ($0.name, $0.sourceURL) }
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        async let fetchedSource = try await self.fetchSource(sourceURL: sourceURL, managedObjectContext: context) // Fetch source async while showing alert.

        let title = String(format: NSLocalizedString("Would you like to add the source “%@”?", comment: ""), sourceName)
        let action = await UIAlertAction(title: NSLocalizedString("Add Source", comment: ""), style: .default)
        try await presentingViewController.presentConfirmationAlert(title: title, message: message ?? "", primaryAction: action)

        // Wait for fetch to finish before saving context to make
        // sure there isn't already a source with this identifier.
        let sourceExists = try await fetchedSource.isAdded()
        
        // This is just a sanity check, so pass nil for existingSource to keep code simple.
        guard !sourceExists else { throw SourceError.duplicate(source, existingSource: nil) }
        
        try await context.performAsync {
            try context.save()
        }
        
        NotificationCenter.default.post(name: AppManager.didAddSourceNotification, object: source)
    }
    
    func remove(@AsyncManaged _ source: Source, presentingViewController: UIViewController) async throws
    {
        let (sourceName, sourceID) = await $source.perform { ($0.name, $0.identifier) }
        guard sourceID != Source.altStoreIdentifier else {
            throw OperationError.forbidden(failureReason: NSLocalizedString("The default SideStore source cannot be removed.", comment: ""))
        }
        
        let title = String(format: NSLocalizedString("Are you sure you want to remove the source “%@”?", comment: ""), sourceName)
        let message = NSLocalizedString("Any apps you've installed from this source will remain, but they'll no longer receive any app updates.", comment: "")
        let action = await UIAlertAction(title: NSLocalizedString("Remove Source", comment: ""), style: .destructive)
        try await presentingViewController.presentConfirmationAlert(title: title, message: message, primaryAction: action)
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        try await context.performAsync {
            let predicate = NSPredicate(format: "%K == %@", #keyPath(Source.identifier), sourceID)
            guard let source = Source.first(satisfying: predicate, in: context) else { return } // Doesn't exist == success.
            
            context.delete(source)
            try context.save()
        }
        
        NotificationCenter.default.post(name: AppManager.didRemoveSourceNotification, object: source)
    }
    
    @discardableResult
    func fetchSource(sourceURL: URL,
                     managedObjectContext: NSManagedObjectContext,
                     completionHandler: @escaping (Result<Source, Error>) -> Void) throws -> FetchSourceOperation
    {
        let context = StandaloneOperationContext(steps: [], dbBackgroundContext: managedObjectContext)
        let fetchSourceOperation = try FetchSourceOperation(sourceURL: sourceURL, context: context)
        Task.detached {
            do {
                let source = try await fetchSourceOperation.execute()
                completionHandler(.success(source))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return fetchSourceOperation
    }
    
    func fetchSources(completionHandler: @escaping (Result<(Set<Source>, NSManagedObjectContext), FetchSourcesError>) -> Void)
    {
        Task.detached(priority: .utility) {
            let managedObjectContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            
            var sourceData = [(objectID: NSManagedObjectID, sourceURL: URL)]()
            
            managedObjectContext.performAndWait {
                let sources = Source.all(in: managedObjectContext)
                sourceData = sources.map { ($0.objectID, $0.sourceURL) }
            }
            
            guard !sourceData.isEmpty else {
                completionHandler(.failure(.init(OperationError.noSources)))
                return
            }
            
            var taskResults = [(NSManagedObjectID, Result<NSManagedObjectID, Error>)]()
            
            await withTaskGroup(of: (NSManagedObjectID, Result<NSManagedObjectID, Error>).self) { taskGroup in
                for data in sourceData {
                    taskGroup.addTask {
                        do {
                            let context = StandaloneOperationContext(steps: [], dbBackgroundContext: managedObjectContext)
                            let fetchSourceOperation = try FetchSourceOperation(sourceURL: data.sourceURL, context: context)
                            let fetchedSource = try await fetchSourceOperation.execute()
                            return (data.objectID, .success(fetchedSource.objectID)) // objectID is thread-safe
                        } catch {
                            return (data.objectID, .failure(error))
                        }
                    }
                }
                for await result in taskGroup {
                    taskResults.append(result)
                }
            }
            
            
            await managedObjectContext.perform {
                var fetchedSources = Set<Source>()
                var errors = [Source: Error]()
                
                for (objectID, result) in taskResults {
                    let source = managedObjectContext.object(with: objectID) as! Source
                    switch result {
                    case .success(let fetchedObjectID):
                        fetchedSources.insert(managedObjectContext.object(with: fetchedObjectID) as! Source)
                    case .failure(let nsError as NSError):
                        let title = String(format: NSLocalizedString("Unable to Refresh “%@” Source", comment: ""), source.name)
                        let error = nsError.withLocalizedTitle(title)
                        errors[source] = error
                        source.error = error.sanitizedForSerialization()
                    }
                }
                
                do {
                    if managedObjectContext.hasChanges {
                        try managedObjectContext.save()
                    }
                } catch {
                    debugLog("Failed to save managedObjectContext in fetchSources: \(error.localizedDescription)")
                }
                
                if !errors.isEmpty {
                    let sourcesSet = Set(sourceData.compactMap { managedObjectContext.object(with: $0.objectID) as? Source })
                    completionHandler(.failure(.init(sources: sourcesSet, errors: errors, context: managedObjectContext)))
                } else {
                    completionHandler(.success((fetchedSources, managedObjectContext)))
                }
                NotificationCenter.default.post(name: AppManager.didFetchSourceNotification, object: self)
            }
        }
    }
    
    func syncAppIDs(completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        guard AuthManager.shared.isAuthenticated else {
            debugLog("[AppManager] syncAppIDs: User is unauthenticated. Skipping syncAppIDs.")
            completionHandler(.failure(OperationError.notAuthenticated))
            return
        }
        
        Task.detached(priority: .utility) {
            do {
                let managedObjectContext = self.getValidDbContext()
                let context = StandaloneOperationContext(steps: .syncAppIDs, dbBackgroundContext: managedObjectContext)
                try await AuthManager.shared.getAuthenticatedSession()
                
                let syncAppIDsOperation = try SyncAppIDsOperation(context: context)
                try await syncAppIDsOperation.execute()
                completionHandler(.success(()))
            } catch {
                completionHandler(.failure(error))
            }
        }
    }
    
    @discardableResult
    func updateKnownSources(completionHandler: @escaping (Result<([KnownSource], [KnownSource]), Error>) -> Void) -> UpdateKnownSourcesOperation
    {
        let updateKnownSourcesOperation = UpdateKnownSourcesOperation()
        Task.detached(priority: .utility) {
            do {
                let result = try await updateKnownSourcesOperation.execute()
                completionHandler(.success(result))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return updateKnownSourcesOperation
    }
    
    func updateAllSources(completion: @escaping (Result<Void, Error>) -> Void)
    {
        self.updateSourcesResult = nil
        
        self.fetchSources() { (result) in
            do
            {
                // Check if the result is failure and rethrow
                if case .failure(let error) = result {
                    throw error  // Rethrow the error
                }
                
                do
                {
                    let (_, context) = try result.get()
                    try context.save()
                    
                    DispatchQueue.main.async {
                        self.updateSourcesResult = .success(())
                        completion(.success(()))
                    }
                }
                catch let error as AppManager.FetchSourcesError
                {
                    try error.managedObjectContext?.save()
                    throw error
                }
                catch let mergeError as MergeError
                {
                    guard let sourceID = mergeError.sourceID else { throw mergeError }
                    
                    let sanitizedError = (mergeError as NSError).sanitizedForSerialization()
                    DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
                        do
                        {
                            guard let source = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), sourceID), in: context) else { return }
                            
                            source.error = sanitizedError
                            try context.save()
                        }
                        catch
                        {
                            debugLog("Failed to assign error \(sanitizedError.localizedErrorCode) to source \(sourceID). \(error.localizedDescription)")
                        }
                    }
                    
                    throw mergeError
                }
            }
            catch var error as NSError
            {
                if error.localizedTitle == nil
                {
                    error = error.withLocalizedTitle(NSLocalizedString("Unable to Refresh Store", comment: ""))
                }
                
                DispatchQueue.main.async {
                    self.updateSourcesResult = .failure(error)
                    completion(.failure(error))
                }
            }
        }
    }

    @discardableResult
    func install(_ target: InstallTarget,
                 reusePackageURL: URL? = nil,
                 presentingViewController: UIViewController? = nil,
                 dbBackgroundContext: NSManagedObjectContext? = nil,
                 context: StandaloneOperationContext? = nil,
                 completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] install() called for target: \(target)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext(dbBackgroundContext ?? context?.dbBackgroundContext)

        let app = self.resolveApp(for: target)
        let group = self.pipelineRunner.performSingleOperation(
            .install(app, reusePackageURL: reusePackageURL),
            handler: pipelineHandler,
            dbContext: dbContext,
            completionHandler: { [weak presentingViewController] result in
                if case .success(let installedApp) = result {
                    // Ann (2026-12-26): install success gets
                    // the same green pill as refresh, first
                    // install and overwrite alike; failure
                    // keeps its error toast/card only.
                    if let presentingViewController {
                        Task { @MainActor in
                            let toastView = ToastView(text: "安装完成", detailText: nil)
                            toastView.pillStyle = true
                            toastView.presentationEdge = .top
                            toastView.edgeOffset = UIOffset(horizontal: 15, vertical: 56)
                            toastView.backgroundColor = .systemGreen
                            toastView.show(in: presentingViewController.view, duration: 3)
                        }
                    }
                    if UserDefaults.standard.isAutoLaunchAppAfterInstallEnabled,
                       installedApp.bundleIdentifier != StoreApp.altstoreAppID {
                        Task { @MainActor in
                            UIApplication.shared.open(installedApp.openAppURL)
                        }
                    }
                }
                completionHandler(result)
            }
        )
        self.registerActiveGroup(group, bundleIdentifier: app.bundleIdentifier)
        group.sharedContext.operationKind = "install"

        // Ann's fork (2026-12-06): seed the temporary
        // install card's identity (see
        // SharedPipelineContext). The real name and
        // icon replace these when the bundle lands.
        group.sharedContext.pendingAppName = app.name
        // Ann's fork (2026-12-14): a link download hands
        // the pipeline a local file, and the card
        // repaints the moment the handoff registers —
        // before DownloadAppOperation runs and publishes
        // this itself. Seeding it here keeps that first
        // repaint from reading the defaults (not local,
        // zero bytes) and printing "正在下载 · 0B" over
        // the finished download's checkmark. A source
        // install's URL is remote, so it seeds false,
        // exactly as before.
        group.sharedContext.downloadSourceIsLocalFile = app.url?.isFileURL ?? false
        if let storeApp = app.storeApp
        {
            group.sharedContext.pendingAppDeveloperName = storeApp.developerName
            group.sharedContext.pendingAppTintColor = storeApp.tintColor
            group.sharedContext.pendingAppIconURL = storeApp.iconURL
            group.sharedContext.pendingAppVersion = storeApp.latestSupportedVersion?.localizedVersion
        }
        return group
    }

    private func resolveApp(for target: InstallTarget) -> AppProtocol {
        switch target {
        case .app(let app):
            return app
        case .url(let url):
            if url.isFileURL,
               let packageType = PackageType(url: url),
               let (bundleID, appName) = try? Self.readAppMetadata(from: url, packageType: packageType) {
                return AnyApp(name: appName, bundleIdentifier: bundleID, url: url, storeApp: nil)
            }
            let name = url.deletingPathExtension().lastPathComponent
            return AnyApp(name: name, bundleIdentifier: name, url: url, storeApp: nil)
        }
    }

    private static func readAppMetadata(from url: URL, packageType: PackageType) throws -> (bundleIdentifier: String, name: String) {
        switch packageType {
        case .ipa:
            let reader = try Archive.Reader.open(at: url)
            try reader.goToFirstFile()
            var plistData: Data?
            repeat {
                let filename = try reader.currentFilename()
                let components = filename.components(separatedBy: "/")
                if components.count == 3 && components[0] == "Payload" && components[1].hasSuffix(".app") && components[2] == "Info.plist" {
                    plistData = try reader.readCurrentFile()
                    break
                }
            } while reader.goToNextFile()

            guard let data = plistData else {
                throw OperationError.invalidApp(reason: "Archive missing valid Payload/*.app/Info.plist")
            }
            let parser = try InfoPlistParser(data: data)
            guard let bundleIdentifier = parser.bundleIdentifier, !bundleIdentifier.isEmpty else {
                throw OperationError.invalidApp(reason: "Archive missing valid bundle identifier in Info.plist")
            }
            let appName = parser.displayName ?? parser.bundleName ?? url.deletingPathExtension().lastPathComponent
            return (bundleIdentifier, appName)

        case .app:
            let parser = try InfoPlistParser(bundleURL: url)
            guard let bundleIdentifier = parser.bundleIdentifier, !bundleIdentifier.isEmpty else {
                throw OperationError.invalidApp(reason: "Invalid Info.plist in app directory")
            }
            let appName = parser.displayName ?? parser.bundleName ?? url.lastPathComponent
            return (bundleIdentifier, appName)
        }
    }
    
    @discardableResult
    func update(_ installedApp: InstalledApp,
                to version: AppVersion? = nil,
                reusePackageURL: URL? = nil,
                presentingViewController: UIViewController?,
                completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup?
    {
        debugLog("[AppManager] update() called for app: \(installedApp.bundleIdentifier)")
        // Returns the group (nil when no pipeline
        // started) so callers can read
        // isDownloadOrUnpackFailure in their callback
        // and skip their detailed error toast for a
        // download failure (Ann 2026-12-20). Progress
        // is group.progress, as install() callers
        // already use.
        guard let appVersion = version ?? installedApp.storeApp?.latestSupportedVersion else {
            completionHandler(.failure(OperationError.missingUpdate(appName: installedApp.name)))
            return nil
        }
        guard appVersion as AnyObject !== installedApp else {
            completionHandler(.failure(OperationError.invalidParameters("Make sure we never accidentally 'update' to already installed app.")))
            return nil
        }
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        let group = self.pipelineRunner.performSingleOperation(
            .update(appVersion, customBundleIdentifier: installedApp.customBundleIdentifier, reusePackageURL: reusePackageURL), 
            handler: pipelineHandler, 
            dbContext: dbContext, 
            completionHandler: completionHandler
        )
        self.registerActiveGroup(group, bundleIdentifier: installedApp.bundleIdentifier)
        group.sharedContext.operationKind = "update"

        // Ann's fork (2026-12-13): seed the pending-app
        // identity like install() does. The Apps page
        // books a job's kind from this name when the
        // group arrives before the progress dictionary
        // entry; without it an update was booked as a
        // refresh for its whole run — no download bar,
        // no "正在下载", subtitle stuck on the old
        // version. No temporary card appears: those are
        // only booked for bundle IDs not yet installed.
        group.sharedContext.pendingAppName = installedApp.name
        group.sharedContext.pendingAppVersion = appVersion.localizedVersion
        return group
    }
    
    @discardableResult
    func refresh(_ installedApps: [InstalledApp],
                 presentingViewController: UIViewController?,
                 dbContext: NSManagedObjectContext? = nil,
                 group: RefreshGroup? = nil) -> RefreshGroup
    {
        debugLog("[AppManager] refresh() called for apps: \(installedApps.map { $0.bundleIdentifier })")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        
        let actualGroup: RefreshGroup
        if let group = group {
            actualGroup = group
        } else {
            let context = self.getValidDbContext(dbContext)
            actualGroup = RefreshGroup(dbContext: context)
        }

        actualGroup.sharedContext.operationKind = "refresh"
        for installedApp in installedApps {
            self.registerActiveGroup(actualGroup, bundleIdentifier: installedApp.bundleIdentifier)
        }
        
        actualGroup.activeTask = Task.detached {
            do {
                try await self.pipelineRunner.perform(installedApps.map { .refresh($0) }, handler: pipelineHandler, group: actualGroup)
            } catch {
                actualGroup.error = error
                let results = Dictionary(uniqueKeysWithValues: installedApps.map { ($0.bundleIdentifier, Result<InstalledApp, Error>.failure(error)) })
                actualGroup.completionHandler?(results)
            }
        }
        
        return actualGroup
    }
    
    func activate(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] activate() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.activate(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func deactivate(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] deactivate() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.deactivate(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func deleteApp(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] deleteApp() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.deleteApp(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    @discardableResult
    func reinstall(_ installedApp: InstalledApp,
                  presentingViewController: UIViewController?,
                  completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] reinstall() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        let group = self.pipelineRunner.performSingleOperation(.reinstall(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
        self.registerActiveGroup(group, bundleIdentifier: installedApp.bundleIdentifier)
        group.sharedContext.operationKind = "reinstall"

        // Ann's fork (2026-12-13): same seeding as
        // update() — a reinstall is an install-kind job
        // on the Apps page, not a refresh.
        group.sharedContext.pendingAppName = installedApp.name
        // Ann's fork (2026-12-19 audit): seed the
        // local-file mark with PipelineRunner's own
        // criterion — a reinstall downloads from the
        // source only when the cached bundle is gone
        // and a store app exists. Without this the
        // download bar showed a cache reinstall as
        // "准备中" until DownloadAppOperation ran.
        group.sharedContext.downloadSourceIsLocalFile = !(installedApp.storeApp != nil
            && !FileManager.default.fileExists(atPath: installedApp.fileURL.path))
        return group
    }
    
    @discardableResult
    func resign(_ installedApp: InstalledApp,
                alternateIconMode: AlternateIconMode = .preserve,
                presentingViewController: UIViewController?,
                completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] resign() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        return self.pipelineRunner.performSingleOperation(.resign(installedApp, alternateIconMode: alternateIconMode), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func backup(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] backup() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.backup(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func restore(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] restore() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.restore(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func removeApp(_ installedApp: InstalledApp, presentingViewController: UIViewController? = nil, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        debugLog("[AppManager] removeApp() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performVoidOperation(.removeApp(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func removeDeactivatedApp(_ installedApp: InstalledApp, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        self.removeApp(installedApp, completionHandler: completionHandler)
    }
    
    func enableJIT(for installedApp: InstalledApp, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        Task.detached {
            debugLog("[AppManager] enableJIT() called for app: \(installedApp.bundleIdentifier)")
            let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            let context = StandaloneOperationContext(steps: .enableJIT, dbBackgroundContext: dbBackgroundContext)
            do {
                let enableJITOperation = try EnableJITOperation(installedApp: installedApp, context: context)
                do {
                    _ = try await enableJITOperation.execute()
                    completionHandler(.success(()))
                } catch {
                    var appName: String = ""
                    installedApp.managedObjectContext?.performAndWait {
                        appName = installedApp.name
                    }
                    if appName.isEmpty { appName = installedApp.name }
                    let localizedTitle = String(format: NSLocalizedString("Failed to Enable JIT for %@", comment: ""), appName)
                    let mappedError = (error as NSError).withLocalizedTitle(localizedTitle)
                    self.log(error, operation: .enableJIT, app: installedApp)
                    completionHandler(.failure(mappedError))
                }
            } catch {
                completionHandler(.failure(error))
            }
        }
    }

    @discardableResult
    func backgroundRefresh(_ installedApps: [InstalledApp],
                           presentsNotifications: Bool = false,
                           refreshAttemptSource: RefreshAttempt.Source = .backgroundFetch,
                           completionHandler: @escaping (Result<[String: Result<InstalledApp, Error>], Error>) -> Void) throws -> BackgroundRefreshAppsOperation
    {
        let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let context = StandaloneOperationContext(steps: .backgroundRefreshApps, dbBackgroundContext: dbBackgroundContext)
        let backgroundRefreshAppsOperation = try BackgroundRefreshAppsOperation(installedApps: installedApps, context: context)
        Task.detached {
            do {
                backgroundRefreshAppsOperation.presentsFinishedNotification = presentsNotifications
                backgroundRefreshAppsOperation.refreshAttemptSource = refreshAttemptSource
                
                let result = try await backgroundRefreshAppsOperation.execute()
                completionHandler(.success(result))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return backgroundRefreshAppsOperation
    }
}

enum PackageType: String, CaseIterable, Sendable {
    case ipa
    case app

    init?(url: URL) {
        self.init(rawValue: url.pathExtension.lowercased())
    }
}

extension AppManager {
    enum InstallTarget: @unchecked Sendable, CustomStringConvertible {
        case url(URL)
        case app(AppProtocol)

        var description: String {
            switch self {
            case .url(let url): return "url(\(url.lastPathComponent))"
            case .app(let app): return "app(\(app.bundleIdentifier))"
            }
        }
    }
}
typealias InstallTarget = AppManager.InstallTarget

// MARK: - PipelineRunner Protocol Conformances
extension AppManager: PipelineProgress, PipelineExecutionContext, PipelineErrorLogger {
    
    private func makePipelineHandler(presentingViewController: UIViewController?) -> PipelineExecutionHandler {
        return PipelineHandler(
            isResignActive: presentingViewController is ResignAltStoreViewController,
            presenterProvider: { [weak presentingViewController] in
                presentingViewController?.presentedViewController ?? presentingViewController
            }
        )
    }

    private func getValidDbContext(_ context: NSManagedObjectContext? = nil) -> NSManagedObjectContext {
        context ?? DatabaseManager.shared.persistentContainer.newBackgroundContext()
    }


    

    func installationProgress(for app: AppProtocol) -> Progress?
    {
        return self.progressLock.withLock {
            self.installationProgress[app.bundleIdentifier]
        }
    }
    
    func refreshProgress(for app: AppProtocol) -> Progress?
    {
        return self.progressLock.withLock {
            let bundleID = app.bundleIdentifier
            
            guard let progress = self.refreshProgress[bundleID] ?? self.installationProgress[bundleID] else {
                return nil
            }
            
            guard !progress.isCancelled else {
                self.refreshProgress[bundleID] = nil
                self.installationProgress[bundleID] = nil
                return nil
            }
            
            return progress
        }
    }
    
    func isActivelyManagingApp(withBundleID bundleID: String) -> Bool
    {
        let isActivelyManaging = self.installationProgress.keys.contains(bundleID) || self.refreshProgress.keys.contains(bundleID)
        return isActivelyManaging
    }
    
    var isActivelyManagingAnyApp: Bool
    {
        return self.progressLock.withLock {
            !self.installationProgress.isEmpty || !self.refreshProgress.isEmpty
        }
    }
    
    func progress(for operation: AppOperation) -> Progress?
    {
        // Access outside critical section to avoid deadlock due to `bundleIdentifier` potentially calling performAndWait() on main thread.
        let bundleID = operation.bundleIdentifier
        
        return self.progressLock.withLock {
            switch operation
            {
            case .install, .update, .reinstall: 
                return self.installationProgress[bundleID]
            case .refresh, .activate, .deactivate, .deleteApp, .backup, .restore, .resign, .removeApp, .removeDeactivatedApp: 
                return self.refreshProgress[bundleID]
            }
        }
    }
    
    func set(_ progress: Progress?, for operation: AppOperation)
    {
        // Access outside critical section to avoid deadlock due to `bundleIdentifier` potentially calling performAndWait() on main thread.
        let bundleID = operation.bundleIdentifier
        let operationName = String(describing: operation.loggedErrorOperation)

        self.progressLock.withLock {
            switch operation
            {
            case .install, .update, .reinstall: 
                self.installationProgress[bundleID] = progress
            case .refresh, .activate, .deactivate, .deleteApp, .backup, .restore, .resign, .removeApp, .removeDeactivatedApp: 
                self.refreshProgress[bundleID] = progress
            }
            if progress != nil
            {
                self.activeOperationKinds[bundleID] = operation.rawValue
            }
            else if self.activeOperationKinds[bundleID] == operation.rawValue
            {
                // Only the job that recorded the kind
                // clears it; a newer job for the same
                // app may already have overwritten it.
                self.activeOperationKinds[bundleID] = nil
            }
            debugLog("[AppManager] setProgress: \(progress.map { "\($0)" } ?? "nil") for operation: .\(operationName), totalUnitCount: \(progress?.totalUnitCount ?? 0)")
        }


        if progress == nil
        {
            // The job ended; its group is no longer active.
            // (The progress card keeps its own reference for as
            // long as it needs to show the outcome.)
            DispatchQueue.main.async {
                self.activeGroups[bundleID] = nil
            }

        }
    }

    
    func getMappedError(for operation: AppOperation, error: Error) -> Error {
        var appName: String!
        if let app = operation.app as? (NSManagedObject & AppProtocol) {
            if let context = app.managedObjectContext {
                context.performAndWait {
                    appName = app.name
                }
            } else {
                appName = NSLocalizedString("Unknown App", comment: "")
            }
        } else {
            appName = operation.app.name
        }

        let localizedTitle: String
        switch operation
        {
            case .install:    localizedTitle = String(format: NSLocalizedString("Failed to Install %@",        comment: ""), appName)
            case .reinstall:  localizedTitle = String(format: NSLocalizedString("Failed to Reinstall %@",      comment: ""), appName)
            case .refresh:    localizedTitle = String(format: NSLocalizedString("Failed to Refresh %@",        comment: ""), appName)
            case .update:     localizedTitle = String(format: NSLocalizedString("Failed to Update %@",         comment: ""), appName)
            case .activate:   localizedTitle = String(format: NSLocalizedString("Failed to Activate %@",       comment: ""), appName)
            case .deactivate: localizedTitle = String(format: NSLocalizedString("Failed to Deactivate %@",     comment: ""), appName)
            case .deleteApp:  localizedTitle = String(format: NSLocalizedString("Failed to Deactivate %@",     comment: ""), appName)
            case .backup:     localizedTitle = String(format: NSLocalizedString("Failed to Backup %@",         comment: ""), appName)
            case .restore:    localizedTitle = String(format: NSLocalizedString("Failed to Restore %@ Backup", comment: ""), appName)
            case .resign:     localizedTitle = String(format: NSLocalizedString("Failed to Resign %@",         comment: ""), appName)
            case .removeApp, .removeDeactivatedApp: localizedTitle = String(format: NSLocalizedString("Failed to Remove %@", comment: ""), appName)
        }
        
        let nsError = error as NSError
        let mappedError = nsError.withLocalizedTitle(localizedTitle)
        return mappedError
    }
    
    func log(_ error: Error, operation: LoggedError.Operation, app: AppProtocol)
    {
        switch error
        {
            case is CancellationError: return // Don't log CancellationErrors
            case let nsError as NSError where nsError.domain == CancellationError()._domain: return
            default: break
        }

        // Sanitize NSError on same thread before performing background task.
        let sanitizedError = (error as NSError).sanitizedForSerialization()

        DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            var app = app
            if let managedApp = app as? NSManagedObject, let tempApp = context.object(with: managedApp.objectID) as? AppProtocol
            {
                app = tempApp
            }

            do
            {
                let loggedError = LoggedError(error: sanitizedError, app: app, operation: operation, context: context)
                debugLog("""
                [AppManager] log() error: \(sanitizedError)
                  • app            : \(app.bundleIdentifier)
                  • operation      : \(operation)
                  • loggedErrorID  : \(loggedError.objectID)
                """)
                if context.hasChanges {
                    try context.save()
                }
            }
            catch let saveError
            {
                debugLog("[SideStore] Failed to log error \(sanitizedError.domain) code \(sanitizedError.code) for \(app.bundleIdentifier): \(saveError)")
            }
        }
    }

}


