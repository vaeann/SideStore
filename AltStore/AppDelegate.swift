//
//  AppDelegate.swift
//  AltStore
//
//  Created by Riley Testut on 5/9/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import UserNotifications
import AVFoundation
import Intents
import SideSign
import CoreData
import Nuke

extension AppDelegate
{
    nonisolated static let importAppDeepLinkNotification = Notification.Name(Bundle.Info.appbundleIdentifier + ".ImportAppDeepLinkNotification")
    nonisolated static let addSourceDeepLinkNotification = Notification.Name(Bundle.Info.appbundleIdentifier + ".AddSourceDeepLinkNotification")
    
    nonisolated static let appBackupDidFinish = Notification.Name(Bundle.Info.appbundleIdentifier + ".AppBackupDidFinish")
    
    nonisolated static let importAppDeepLinkURLKey = "fileURL"
    // Ann's fork (2026-12-14): identity handed over with
    // an install deep link (LiveContainer's source-card
    // "SideStore 签名安装") so the Apps page can paint
    // progress on the already-installed app's row.
    // Display/matching only — never an identity the
    // pipeline registers; that still comes from the
    // package itself.
    nonisolated static let importAppDeepLinkBundleIDKey = "expectedBundleID"
    nonisolated static let importAppDeepLinkNameKey = "expectedName"
    nonisolated static let importAppDeepLinkVersionKey = "expectedVersion"
    nonisolated static let appBackupResultKey = "result"
    nonisolated static let addSourceDeepLinkURLKey = "sourceURL"
    
    static func dumpSideBackupLogsIfNeeded() async {
        await Task.detached {
            for appGroup in Bundle.main.appGroups {
                guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else { continue }
                let logFileURL = containerURL.appendingPathComponent("Logs", isDirectory: true).appendingPathComponent("SideBackup.log")
                debugLog("[AppDelegate] Checking for SideBackup log in group '\(appGroup)' at: \(logFileURL.path)")
                if FileManager.default.fileExists(atPath: logFileURL.path) {
                    debugLog("[AppDelegate] Found SideBackup log file in group '\(appGroup)'.")
                    do {
                        let logContents = try String(contentsOf: logFileURL, encoding: .utf8)
                        if logContents.isEmpty {
                            debugLog("[AppDelegate] SideBackup log file in group '\(appGroup)' is empty.")
                        } else {
                            debugLog("""
                            [SideBackup Logs (\(appGroup))]
                            
                            \(logContents.trimmingCharacters(in: .whitespacesAndNewlines))
                            
                            [SideBackup Logs End]
                            """)
                        }
                        try FileManager.default.removeItem(at: logFileURL)
                    } catch {
                        debugLog("[AppDelegate] Failed to read or delete SideBackup log file in group '\(appGroup)': \(error)")
                    }
                }
            }

        }.value
    }
}

@UIApplicationMain
final class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?
    
    #if !os(tvOS)
    private let intentHandler = IntentHandler()
    private let viewAppIntentHandler = ViewAppIntentHandler()
    #endif
    
    public let consoleLog = ConsoleLog()

    // Holds an imported .ipa URL when the app isn't active yet (cold launch),
    // so the import notification can be posted once the app becomes active.
    private var pendingImportIPAURL: URL?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool
    {
        // navigation bar buttons spacing is too much (so hack it to use minimal spacing)
        // this is swift-5 specific behavior and might change
        // https://stackoverflow.com/a/64988363/11971304
        //
        // Warning: this affects all screens through out the app, and basically overrides storyboard
        let stackViewAppearance = UIStackView.appearance(whenContainedInInstancesOf: [UINavigationBar.self])
        stackViewAppearance.spacing = -8        // adjust as needed
        
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .medium
        let dateString = dateFormatter.string(from: Date())
        let versionString = Bundle.Info.activeBundleVersion

        func centerInBanner(_ text: String, width: Int = 49) -> String {
            let padding = max(0, width - text.count)
            let left = String(repeating: " ", count: padding / 2)
            let right = String(repeating: " ", count: padding - left.count)
            return "|\(left)\(text)\(right)|"
        }

        // register console logging and start capturing
        let suffixFormat: SuffixFormat = UserDefaults.standard.isRotateLogsOnStartupEnabled ? .timestamp : .none
        consoleLog.updateConfiguration(baseName: "console", suffixFormat: suffixFormat, policy: .subsequent)
        consoleLog.startCapturing()
        consoleLog.pruneOldLogs()

        // register crash handler
        setupCrashHandler()
        
        UNUserNotificationCenter.current().delegate = self
        
        debugLog("===================================================")
        debugLog("|               App is Starting up                |")
        debugLog("===================================================")
        debugLog("| Console Logger started capturing output streams |")
        debugLog("===================================================")
        debugLog(centerInBanner(versionString))
        debugLog("===================================================")
        debugLog(centerInBanner(dateString))
        debugLog("===================================================")
        debugLog("\n")

        
        #if DEBUG
        UserDefaults.enableGlobalLogging()
//        UserDefaults.dumpAllSettingsOnBoot()
        #endif
        
        // Register default settings before doing anything else.
        UserDefaults.registerDefaults()
        BackgroundServiceManager.ensureBackgroundServicesStarted()
        syncMinimuxerBackendFromUserDefaults()

        SideStoreLogging.setLogging(UserDefaults.standard.isSideStoreVerboseLoggingEnabled)
        AltSign.setLogging(UserDefaults.standard.isAltSignVerboseLoggingEnabled)
        minimuxerSetLogging(UserDefaults.standard.isMinimuxerVerboseLoggingEnabled)
        SideSignConfigManager.shared.applyConfigToDeveloperPortal()

        // Override point for customization after application launch.
//        UserDefaults.standard.setValue(true, forKey: "com.apple.CoreData.MigrationDebug")
//        UserDefaults.standard.setValue(true, forKey: "com.apple.CoreData.SQLDebug")
        

        // Trigger daily boot sync for Anisette servers if needed
        if !UserDefaults.standard.useOnDeviceAnisette{
            Task.detached {
                await AnisetteServersManager.shared.performDailySyncIfNeeded()
            }
        }

        // Recreate Database if requested
        // NOTE: Userdefaults are local to the SideStore.app sandbox and are not shared
        if UserDefaults.standard.recreateDatabaseOnNextStart{
            // reset the state
            UserDefaults.standard.recreateDatabaseOnNextStart = false
            
            // re-create database
            DatabaseManager.recreateDatabase()
        }
        
        
        Task.detached {
            debugLog("[AppDelegate] Boot sequence starting...")
            await AppBootManager.shared.performBootSequence()
            debugLog("[AppDelegate] Boot sequence completed.")
        }
        
        
        let isFirstLaunch = (UserDefaults.standard.firstLaunch == nil)
        if isFirstLaunch
        {
            UserDefaults.standard.firstLaunch = Date()
        }
        
        Task.detached(priority: .userInitiated) {
            do
            {
                await MaintenanceManager.shared.performDatabaseMigrationIfNeeded()
                
                debugLog("Starting DatabaseManager...")
                try await DatabaseManager.shared.start()
                debugLog("Started DatabaseManager.")
                
                debugLog("Reconciling any staged drafts started...")
                await Self.reconcileSelfReinstallationIfNeeded()
                debugLog("Reconcile any staged drafts completed.")
                
                await WidgetDataManager.publishCurrentInstalledAppsIfNeeded(in: DatabaseManager.shared.viewContext)
                
                if isFirstLaunch
                {
                    await AuthManager.shared.signOut()
                }

                // Perform one-time maintenance tasks after database is started
                await MaintenanceManager.shared.performMaintenanceIfNeeded()
            }
            catch
            {
                debugLog("Failed to start DatabaseManager. Error: \(error)")
            }
        }
        
        self.setTintColor()
        self.prepareImageCache()

        SecureValueTransformer.register()        
        
        #if DEBUG && targetEnvironment(simulator)
        UserDefaults.standard.isDebugModeEnabled = true
        #endif
        
        self.prepareForBackgroundFetch()

        // Ann's fork: GitHub加速 list refresh on
        // launch, only when enabled and past 4 hours.
        Task { @MainActor in GitHubProxyManager.shared.refreshOnLaunchIfNeeded() }

        return true
    }
    
    func applicationDidEnterBackground(_ application: UIApplication)
    {
        BackgroundServiceManager.ensureBackgroundServicesStarted()
        // Make sure to update SceneDelegate.sceneDidEnterBackground() as well.
        guard let oneMonthAgo = Calendar.current.date(byAdding: .month, value: -1, to: Date()) else { return }
        
        let midnightOneMonthAgo = Calendar.current.startOfDay(for: oneMonthAgo)
        Task.detached(priority: .background) {
            do
            {
                try await DatabaseManager.shared.purgeLoggedErrors(before: midnightOneMonthAgo)
            }
            catch
            {
                debugLog("[SideStore] Failed to purge logged errors before \(midnightOneMonthAgo). \(error)")
            }
        }
             
    }

    func applicationWillEnterForeground(_ application: UIApplication)
    {
        BackgroundServiceManager.ensureBackgroundServicesStarted()
        Task.detached {
            await AppManager.shared.reconcileInstalledApps()
        }
    }

    func applicationDidBecomeActive(_ application: UIApplication)
    {
        // Flush any .ipa import that arrived before the app was active (cold launch).
        guard let url = self.pendingImportIPAURL else { return }
        self.pendingImportIPAURL = nil
        NotificationCenter.default.post(name: AppDelegate.importAppDeepLinkNotification, object: nil, userInfo: [AppDelegate.importAppDeepLinkURLKey: url])
    }

    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey : Any]) -> Bool
    {
        return self.open(url)
    }
    
    #if !os(tvOS)
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any?
    {
        switch intent
        {
        case is RefreshAllIntent: return self.intentHandler
        case is ViewAppIntent: return self.viewAppIntentHandler
        default: return nil
        }
    }
    #endif
    
    func applicationWillTerminate(_ application: UIApplication) {
        // Stop console logging and clean up resources
        debugLog("\n ")
        debugLog("===================================================")
        debugLog("| Console Logger stopped capturing output streams |")
        debugLog("===================================================")
        debugLog("|           App is being terminated               |")
        debugLog("===================================================")
        consoleLog.stopCapturing()
    }
}

extension AppDelegate
{
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration
    {
        // Called when a new scene session is being created.
        // Use this method to select a configuration to create the new scene with.
        return UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }
    
    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>)
    {
        // Called when the user discards a scene session.
        // If any sessions were discarded while the application was not running, this will be called shortly after application:didFinishLaunchingWithOptions.
        // Use this method to release any resources that were specific to the discarded scenes, as they will not return.
    }
}

private extension AppDelegate
{
    func setTintColor()
    {
        self.window?.tintColor = .altPrimary
    }
    
    func prepareImageCache()
    {
        // Avoid caching responses twice.
        DataLoader.sharedUrlCache.diskCapacity = 0
        
        let pipeline = ImagePipeline { configuration in
            do
            {
                let dataCache = try DataCache(name: "io.sidestore.Nuke")
                dataCache.sizeLimit = 512 * 1024 * 1024 // 512MB
                
                configuration.dataCache = dataCache
            }
            catch
            {
                debugLog("[AppDelegate] Failed to create image disk cache. Falling back to URL cache. \(error.localizedDescription)")
            }
        }
        
        ImagePipeline.shared = pipeline
        
        if let dataCache = ImagePipeline.shared.configuration.dataCache as? DataCache
        {
            debugLog("[AppDelegate] Current image cache size: \(dataCache.totalSize.formatted(.byteCount(style: .file)))")
        }
    }
    
    func open(_ url: URL) -> Bool
    {
        if url.isFileURL
        {
            guard url.pathExtension.lowercased() == "ipa" else { return false }

            // Copy the shared .ipa out of its security-scoped location into a
            // temporary directory we own, so it stays readable while signing.
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccessing { url.stopAccessingSecurityScopedResource() }
            }

            let temporaryDirectory = FileManager.default.uniqueTemporaryURL()
            do {
                try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true, attributes: nil)
            } catch {
                debugLog("[AppDelegate] Failed to create temp directory for imported IPA: \(error)")
                return false
            }

            let ipaURL = temporaryDirectory.appendingPathComponent(url.lastPathComponent)

            do {
                try FileManager.default.copyItem(at: url, to: ipaURL)
            } catch {
                debugLog("[AppDelegate] Failed to copy imported IPA: \(error)")
                return false
            }

            if UIApplication.shared.applicationState == .active {
                NotificationCenter.default.post(name: AppDelegate.importAppDeepLinkNotification, object: nil, userInfo: [AppDelegate.importAppDeepLinkURLKey: ipaURL])
            } else {
                // Defer until the app is active (cold launch) — see applicationDidBecomeActive.
                self.pendingImportIPAURL = ipaURL
            }

            return true
        }
        else
        {
            return URLHandler.shared.handle(url)
        }
    }
}

extension AppDelegate
{
    private func prepareForBackgroundFetch()
    {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { (success, error) in
            // no-op
        }
        
        #if DEBUG && targetEnvironment(simulator)
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }
    
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data)
    {
        let tokenParts = deviceToken.map { data -> String in
            return String(format: "%02.2hhx", data)
        }
        
        let token = tokenParts.joined()
        #if DEBUG
        debugLog("[AppDelegate] Apple Push Notification(APN) Token: \(token)")
        #endif
    }
    
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable : Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void)
    {
        self.application(application, performFetchWithCompletionHandler: completionHandler)
    }
    
    func application(_ application: UIApplication, performFetchWithCompletionHandler backgroundFetchCompletionHandler: @escaping (UIBackgroundFetchResult) -> Void)
    {
        BackgroundServiceManager.ensureBackgroundServicesStarted()
        #if !os(tvOS)
        if UserDefaults.standard.isBackgroundRefreshEnabled && !UserDefaults.standard.presentedLaunchReminderNotification
        {
            let threeHours: TimeInterval = 3 * 60 * 60
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: threeHours, repeats: false)
            
            let content = UNMutableNotificationContent()
            content.title = NSLocalizedString("App Refresh Tip", comment: "")
            content.body = NSLocalizedString("The more you open SideStore, the more chances it's given to refresh apps in the background.", comment: "")
            
            let request = UNNotificationRequest(identifier: "background-refresh-reminder5", content: content, trigger: trigger)
            UNUserNotificationCenter.current().add(request)
            
            UserDefaults.standard.presentedLaunchReminderNotification = true
        }
        #endif
        
        BackgroundTaskManager.shared.performExtendedBackgroundTask { (taskResult, taskCompletionHandler) in
            if let error = taskResult.error
            {
                debugLog("Error starting extended background task. Aborting. \(error)")
                backgroundFetchCompletionHandler(.failed)
                taskCompletionHandler()
                return
            }
            
            Task.detached(priority: .userInitiated) {
                do
                {
                    try await DatabaseManager.shared.start()
                    self.performBackgroundFetch { (backgroundFetchResult) in
                        backgroundFetchCompletionHandler(backgroundFetchResult)
                    } refreshAppsCompletionHandler: { (refreshAppsResult) in
                        taskCompletionHandler()
                    }
                }
                catch
                {
                    backgroundFetchCompletionHandler(.failed)
                    taskCompletionHandler()
                }
            }
        }
    }
    
    func performBackgroundFetch(backgroundFetchCompletionHandler: @escaping (UIBackgroundFetchResult) -> Void,
                                refreshAppsCompletionHandler: @escaping (Result<[String: Result<InstalledApp, Error>], Error>) -> Void)
    {
        self.fetchSources { (result) in
            switch result
            {
            case .failure: backgroundFetchCompletionHandler(.failed)
            case .success: backgroundFetchCompletionHandler(.newData)
            }
            
            if !UserDefaults.standard.isBackgroundRefreshEnabled
            {
                refreshAppsCompletionHandler(.success([:]))
            }
        }
        
        guard UserDefaults.standard.isBackgroundRefreshEnabled else { return }
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let installedApps = InstalledApp.fetchAppsForBackgroundRefresh(in: context)
        _ = try? AppManager.shared.backgroundRefresh(installedApps, completionHandler: refreshAppsCompletionHandler)
    }
}

private extension AppDelegate
{
    func fetchSources(completionHandler: @escaping (Result<Set<Source>, Error>) -> Void)
    {
        AppManager.shared.fetchSources() { (result) in
            do
            {
                let (sources, context) = try result.get()
                
                let previousUpdatesFetchRequest = InstalledApp.supportedUpdatesFetchRequest() as! NSFetchRequest<NSFetchRequestResult>
                previousUpdatesFetchRequest.includesPendingChanges = false
                previousUpdatesFetchRequest.resultType = .dictionaryResultType
                previousUpdatesFetchRequest.propertiesToFetch = [#keyPath(InstalledApp.bundleIdentifier),
                                                                 #keyPath(InstalledApp.storeApp.latestSupportedVersion.version),
                                                                 #keyPath(InstalledApp.storeApp.latestSupportedVersion._buildVersion)]
                
                let previousUpdates = try context.fetch(previousUpdatesFetchRequest) as! [[String: String]]
                
                try context.save()
                
                
                
                let updatesFetchRequest = InstalledApp.supportedUpdatesFetchRequest()
                
                let updates = try context.fetch(updatesFetchRequest)
                
                #if !os(tvOS)
                for update in updates
                {
                    guard let storeApp = update.storeApp, let latestSupportedVersion = storeApp.latestSupportedVersion, latestSupportedVersion.isSupported else { continue }
                    
                    if let previousUpdate = previousUpdates.first(where: { $0[#keyPath(InstalledApp.bundleIdentifier)] == update.bundleIdentifier })
                    {
                        // An update for this app was already available, so check whether the version or build version is different.
                        guard let previousVersion = previousUpdate[#keyPath(InstalledApp.storeApp.latestSupportedVersion.version)] else { continue }
                        
                        // previousUpdate might not contain buildVersion, but if it does then map empty string to nil to match AppVersion.
                        let previousBuildVersion = previousUpdate[#keyPath(InstalledApp.storeApp.latestSupportedVersion._buildVersion)].map { $0.isEmpty ? nil : "" }
                        
                        // Only show notification if previous latestSupportedVersion does not _exactly_ match current latestSupportedVersion.
                        guard previousVersion != latestSupportedVersion.version || previousBuildVersion != latestSupportedVersion.buildVersion  else { continue }
                    }
                    
                    let content = UNMutableNotificationContent()
                    content.title = NSLocalizedString("New Update Available", comment: "")
                    content.body = String(format: NSLocalizedString("%@ %@ is now available for download.", comment: ""), update.name, latestSupportedVersion.localizedVersion)
                    content.sound = .default
                    
                    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                    UNUserNotificationCenter.current().add(request)
                }
                
                #else
                DispatchQueue.main.async {
                    if UIApplication.shared.applicationState == .active {
                        if !updates.isEmpty, let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.windows.first(where: { $0.isKeyWindow }) }).first {
                            let toastView = ToastView(text: "New Update Available", detailText: "\(updates.count) update(s) available")
                            toastView.show(in: window)
                        }
                    } else {
                        NotificationCenter.default.post(name: NSNotification.Name("TVTopShelfItemsDidChangeNotification"), object: nil)
                    }
                }
                #endif

                DispatchQueue.main.async {
                    UIApplication.shared.applicationIconBadgeNumber = updates.count
                }
                
                completionHandler(.success(sources))
            }
            catch
            {
                debugLog("Error fetching apps: \(error)")
                completionHandler(.failure(error))
            }
        }
    }
}

private extension AppDelegate {
    func setupCrashHandler() {
        NSSetUncaughtExceptionHandler { exception in
            // Clear handler immediately so execution can never recurse under any circumstance
            NSSetUncaughtExceptionHandler(nil)
            
            let stackTrace = exception.callStackSymbols.joined(separator: "\n")
            let message = """
            \n===================================================
            |           UNCAUGHT NSEXCEPTION CRASH            |
            ===================================================
              • Name: \(exception.name.rawValue)
              • Reason: \(exception.reason ?? "Unknown")
            
            Call Stack:
            \(stackTrace)
            ===================================================\n
            """
            
            debugLog(message)
            
            // Write directly to stderr to bypass Swift formatting/logger abstractions
            fputs(message, stderr)
            fflush(stderr)
            
            // Also write to NSLog (Apple System Log)
            NSLog("%@", message)
        }
        
        let fatalSignals = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP]
        for sig in fatalSignals {
            signal(sig) { signalNumber in
                signal(signalNumber, SIG_DFL)
                
                let signalName: String
                switch signalNumber {
                case SIGABRT: signalName = "SIGABRT (Abort/Assertion Failure)"
                case SIGSEGV: signalName = "SIGSEGV (Segmentation Fault)"
                case SIGBUS: signalName = "SIGBUS (Bus Error)"
                case SIGILL: signalName = "SIGILL (Illegal Instruction)"
                case SIGFPE: signalName = "SIGFPE (Floating Point Exception)"
                case SIGTRAP: signalName = "SIGTRAP (Trace Trap)"
                default: signalName = "Signal \(signalNumber)"
                }
                
                let stackTrace = Thread.callStackSymbols.joined(separator: "\n")
                let message = """
                \n===================================================
                |             UNCAUGHT FATAL SIGNAL               |
                ===================================================
                  • Signal: \(signalName)
                
                Call Stack:
                \(stackTrace)
                ===================================================\n
                """
                
                debugLog(message)
                fputs(message, stderr)
                fflush(stderr)
                NSLog("%@", message)
                
                raise(signalNumber)
            }
        }
    }
    
    static func reconcileSelfReinstallationIfNeeded() async {
        guard let appGroup = Bundle.main.altstoreAppGroup,
              let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            debugLog("[AppDelegate] reconcileSelfReinstallation: Failed to get App Group container.")
            return
        }
        
        let jsonURL = containerURL.appendingPathComponent("StagedSelfReinstall.json")
        guard FileManager.default.fileExists(atPath: jsonURL.path) else {
            debugLog("[AppDelegate] reconcileSelfReinstallation: No staged self-reinstall metadata file found at \(jsonURL.path).")
            return
        }
        
        guard let jsonData = try? Data(contentsOf: jsonURL),
              let stagedData = (try? JSONSerialization.jsonObject(with: jsonData, options: [])) as? [String: Any] else {
            debugLog("[AppDelegate] reconcileSelfReinstallation: Failed to read StagedSelfReinstall.json.")
            try? FileManager.default.removeItem(at: jsonURL)
            return
        }
        
        let lastBundlePath = stagedData["lastBundlePath"] as? String
        let currBundlePath = Bundle.main.bundlePath
        debugLog("[AppDelegate] reconcileSelfReinstallation: Current BundlePath: '\(currBundlePath)', Last BundlePath: '\(lastBundlePath ?? "nil")'")
        
        if let lastBundlePath, currBundlePath != lastBundlePath {
            debugLog("[AppDelegate] reconcileSelfReinstallation: App reinstallation confirmed (BundlePath changed)! Applying staged updates to SideStore app in database.")
            let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
            
            var didSave = false
            context.performAndWait {
                do {
                    if let _ = InstalledApp.deserialize(from: jsonData, format: .json, context: context) {
                        if context.hasChanges {
                            try context.save()
                            didSave = true
                            debugLog("[AppDelegate] reconcileSelfReinstallation: Database successfully updated and saved.")
                        }
                    } else {
                        debugLog("[AppDelegate] reconcileSelfReinstallation: Failed to restore InstalledApp from staged JSON data.")
                    }
                } catch {
                    debugLog("[AppDelegate] reconcileSelfReinstallation: CoreData error during save: \(error)")
                }
            }
            
            if didSave {
                Task {
                    await WidgetDataManager.publishCurrentInstalledApps(in: context)
                }
            }

            // Ann's fork (2026-12-12): the reinstall
            // killed the old process before its pipeline
            // could run the 关回环 shortcut, leaving the
            // loopback it started on (and Surge, which
            // her 关回环 branch restarts, never came
            // back). Run that turn-off now — only when
            // the staged metadata says the pipeline, not
            // the user by hand, started the tunnel.
            if stagedData["loopbackStartedByPipeline"] as? Bool == true {
                // The flag expires after an hour: a staged
                // file found days later (or one written by
                // an older build, without a timestamp) must
                // not yank the user into Shortcuts or close
                // a tunnel they opened by hand since.
                let stagedAt = stagedData["loopbackStagedAt"] as? TimeInterval
                let age = stagedAt.map { Date().timeIntervalSince1970 - $0 }
                if let age, age >= 0, age < 3600 {
                    let handled = await LocalDevVPNLoopbackManager.shared.endAfterSelfReinstallIfNeeded()
                    if !handled {
                        // Deferred (operation running / app
                        // never became active) or the shortcut
                        // failed to open: keep the staged file
                        // so the next launch retries, until the
                        // expiry above drops it. Re-applying
                        // the staged database update on that
                        // launch is idempotent.
                        debugLog("[AppDelegate] reconcileSelfReinstallation: Loopback turn-off deferred; keeping staged metadata for retry.")
                        return
                    }
                } else {
                    debugLog("[AppDelegate] reconcileSelfReinstallation: Loopback turn-off flag expired or undated; skipping.")
                }
            }
            try? FileManager.default.removeItem(at: jsonURL)
        } else {
            debugLog("[AppDelegate] reconcileSelfReinstallation: BundlePath matched pre-installation path. Reinstallation was not completed or failed.")
            try? FileManager.default.removeItem(at: jsonURL)
        }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
