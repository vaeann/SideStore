//
//  DownloadAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/10/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import UniformTypeIdentifiers
import SideSign

final class DownloadAppOperation: BasePipelineOperation<InstallAppOperationContext, ALTApplication>, @unchecked Sendable {
    private(set) var app: AppProtocol

    private let appName: String
    private let bundleIdentifier: String
    private var sourceURL: URL?
    private let destinationURL: URL

    private let session = URLSession(configuration: .default)
    private let temporaryDirectory = FileManager.default.uniqueTemporaryURL()
    private var activeDownload: ResumableDownload?

    // Ann (2026-12-16): resume data kept across
    // pipeline runs (keyed by bundle ID + URL) so
    // tapping retry on the failure card continues
    // the download instead of starting over.
    // In-memory only; killing the app loses it.
    private static let resumeDataCache = ResumeDataCache()

    /// Link downloads share this cache/machinery.
    static func takeResumeData(forKey key: String) -> Data? {
        self.resumeDataCache.take(key)
    }

    @discardableResult
    static func storeResumeData(_ data: Data, forKey key: String) -> UUID {
        return self.resumeDataCache.store(data, for: key)
    }

    /// Prompt "no": drop only that failure's own
    /// generation of leftovers. A newer job may
    /// have taken the key over meanwhile; its
    /// residual is not this prompt's to delete.
    static func discardResumeData(entries: [String: UUID]) {
        for (key, generation) in entries {
            self.resumeDataCache.discard(key, generation: generation)
        }
    }

    override func cancel() {
        super.cancel()
        self.activeDownload?.cancel()
    }

    init(app: AppProtocol, destinationURL: URL, context: InstallAppOperationContext) throws {
        self.app = app

        self.appName = app.name
        self.bundleIdentifier = context.bundleIdentifier
        self.sourceURL = app.url
        self.destinationURL = destinationURL

        try super.init(context: context)
    }

    override func execute(parentProgress: Progress?) async throws -> ALTApplication {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[DownloadAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[DownloadAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        defer {
            if FileManager.default.fileExists(atPath: self.temporaryDirectory.path) {
                do {
                    try FileManager.default.removeItem(at: self.temporaryDirectory)
                } catch {
                    debugLog("[DownloadAppOperation] Failed to remove DownloadAppOperation temporary directory: \(self.temporaryDirectory). \(error)")
                }
            }
        }
        
        if self.isCancelled { throw OperationError.cancelled }
        // Stopped while preparing (Ann 2026-12-19
        // audit): never start the download at all.
        if self.context.sharedContext.downloadCancelledByUser { throw OperationError.cancelled }
        if let error = self.context.error { throw error }
        
        debugLog("[DownloadAppOperation] Downloading App: \(self.bundleIdentifier)")

        // Ann's fork (2026-12-06): record whether
        // this "download" is really a local file, so
        // progress UI labels the step truthfully
        // (see SharedPipelineContext).
        self.context.sharedContext.downloadSourceIsLocalFile = self.sourceURL?.isFileURL ?? false
        // Fresh download state for this job's card
        // subtitle/ring (Ann 2026-12-13).
        self.context.sharedContext.networkDownloadStarted = false
        self.context.sharedContext.downloadBytesWritten = 0
        self.context.sharedContext.downloadBytesExpected = 0
        self.context.sharedContext.downloadFinishedAt = nil
        self.context.sharedContext.downloadFailed = false
        self.context.sharedContext.downloadOrUnpackFailed = false
        self.context.sharedContext.downloadRetryVersionID = nil
        self.context.sharedContext.downloadResumeEntries = [:]
        self.context.sharedContext.downloadFailurePromptID = nil
        self.context.sharedContext.downloadTemporaryDirectory = nil
        self.context.sharedContext.downloadPaused = false
        self.context.sharedContext.downloadPauseHandler = nil
        self.context.sharedContext.downloadCancelHandler = nil

        do {
            var appVersion: AppVersion?

            if let version = app as? AppVersion {
                appVersion = version
            } else if let storeApp = app as? StoreApp {
                guard let latestVersion = storeApp.latestAvailableVersion else {
                    throw OperationError.missingUpdate(appName: self.appName)
                }

                // Attempt to download latest _available_ version, and fall back to older versions if necessary.
                appVersion = latestVersion
            }

            if let appVersion {
                self.context.sharedContext.downloadRetryVersionID = appVersion.objectID.uriRepresentation()
                try self.verify(appVersion)
                
                // set release Track for install/update
                if let track = appVersion.releaseTrack {
                    self.context.releaseTrack = track
                }
            }

            return try await self.downloadMarkingFailure(appVersion ?? app)
            
        } catch let error as VerificationError where error.code == .iOSVersionNotSupported {
            let handler = self.context.handler.unsupportedVersionHandler
            guard let storeApp = app.storeApp,
                  let latestSupportedVersion = storeApp.latestSupportedVersion,
                  case let version = latestSupportedVersion.version,
                  version != storeApp.installedApp?.version
            else {
                throw error
            }

            if let installedApp = storeApp.installedApp {
                // guard !installedApp.matches(latestSupportedVersion) else { return self.finish(.failure(error)) }
                guard installedApp.hasUpdate else {
                    throw error
                }
            }

            let localizedVersion = latestSupportedVersion.localizedVersion
            let shouldDownload = try await handler.resolveUnsupportediOSVersion(
                errorDescription: error.localizedDescription,
                appName: self.appName,
                compatibleVersion: localizedVersion
            )

            if shouldDownload {
                self.context.sharedContext.downloadRetryVersionID = latestSupportedVersion.objectID.uriRepresentation()
                return try await self.downloadMarkingFailure(latestSupportedVersion)
            } else {
                throw OperationError.cancelled
            }
        }
    }

    /// Marks a failure of the download/unpack work
    /// itself (Ann 2026-12-20), so entry points can
    /// tell it apart from preflight failures before
    /// this operation and signing/install failures
    /// after it. Cancellation never marks.
    private func downloadMarkingFailure(_ app: AppProtocol) async throws -> ALTApplication
    {
        do
        {
            return try await self.download(app)
        }
        catch
        {
            // Cancellation is silent, however it
            // surfaces: Swift task cancellation, the
            // URL session's cancelled error, this
            // operation being cancelled (an old job
            // superseded by reinstall / resign-host),
            // or the user's own stop. Normalize it so
            // no entry point mistakes it for a
            // download failure (Ann 2026-12-20 audit).
            let nsError = error as NSError
            let isCancellation = error is CancellationError
                || (error as? URLError)?.code == .cancelled
                || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
                || self.isCancelled
                || self.context.sharedContext.downloadCancelledByUser
            if isCancellation
            {
                self.context.sharedContext.downloadOrUnpackFailed = false
                self.context.sharedContext.downloadFailed = false
                throw OperationError.cancelled
            }
            self.context.sharedContext.downloadOrUnpackFailed = true
            self.context.sharedContext.downloadFailurePromptID = UUID()
            throw error
        }
    }

    private func verify(_ version: AppVersion) throws {
        if let minOSVersion = version.minOSVersion, !ProcessInfo.processInfo.isOperatingSystemAtLeast(minOSVersion) {
            throw VerificationError.iOSVersionNotSupported(app: version, requiredOSVersion: minOSVersion)
        } else if let maxOSVersion = version.maxOSVersion, ProcessInfo.processInfo.operatingSystemVersion > maxOSVersion {
            throw VerificationError.iOSVersionNotSupported(app: version, requiredOSVersion: maxOSVersion)
        }
    }
    
    private func download(@Managed _ app: AppProtocol) async throws -> ALTApplication {
        // The version actually chosen wins: after
        // the unsupported-version confirmation this
        // is the compatible older version, not the
        // latest the operation was created with.
        // History / self-update / ordinary source
        // versions carry their own URL; local files
        // fall back to the operation's source.
        guard let sourceURL = app.url ?? self.sourceURL else {
            throw OperationError.invalidParameters("Missing download URL for '\(self.appName)'.")
        }
        if let appVersion = app as? AppVersion {
            // All downloads go through this path, and `app` is
            // always an AppVersion if downloading from a source,
            // so context.appVersion != nil means downloading from source.
            self.context.appVersion = appVersion
        }
        
        let appBundle = try await downloadIPA(from: sourceURL)
        
        if self.context.bundleIdentifier == StoreApp.dolphinAppID, self.context.bundleIdentifier != appBundle.bundleIdentifier {
            // Manually update the app's bundle identifier to match the one specified in the source.
            // This allows people who previously installed the app to still update and refresh normally.
            try? appBundle.updateInfoPlist(with: [kCFBundleIdentifierKey as String: StoreApp.dolphinAppID])
        }
        
        let dependencies = try await self.downloadDependencies(for: appBundle)
        if !dependencies.isEmpty {
            self.debugLog("[DownloadAppOperation] Downloaded \(dependencies.count) dependencies for \(appBundle.name): \(dependencies.map(\.lastPathComponent))")
        }
        
        debugLog("[DownloadAppOperation] Moving extracted bundle from \(appBundle.fileURL.path) to destination \(self.destinationURL.path)")
        try FileManager.default.moveItem(at: appBundle.fileURL, to: self.destinationURL, shouldReplace: true)
        debugLog("[DownloadAppOperation] Moving bundle to destination succeeded")
        
        guard let movedAppBundle = ALTApplication(fileURL: self.destinationURL) else {
            throw OperationError.missingAppBundle(reason: "Could not load moved app bundle at '\(self.destinationURL.lastPathComponent)'")
        }
        self.setProgress(100)
        return movedAppBundle
    }
    
    func downloadIPA(from sourceURL: URL) async throws -> ALTApplication {
        let fileURL: URL
        
        if sourceURL.isFileURL {
            fileURL = sourceURL
            self.setProgress(75)
        } else {
            // Regular app
            fileURL = try await downloadFile(from: sourceURL)
        }
        
        defer {
            if !sourceURL.isFileURL && FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
        
        guard let resourceValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey]) else {
            throw OperationError.missingAppBundle(reason: "File does not exist at '\(fileURL.lastPathComponent)'")
        }
        
        // The context temp directory may end up
        // holding the downloaded IPA; publish it so
        // the retry prompt can clean it up.
        self.context.sharedContext.downloadTemporaryDirectory = self.context.temporaryDirectory
        try FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true, attributes: nil)
        
        let appBundleURL: URL
        
        if resourceValues.isDirectory == true {
            // Directory, so assuming this is .app bundle.
            guard ALTApplication(fileURL: fileURL) != nil else {
                throw OperationError.missingAppBundle(reason: "Directory at '\(fileURL.lastPathComponent)' is not a valid bundle directory")
            }
            
            appBundleURL = self.temporaryDirectory.appendingPathComponent(fileURL.lastPathComponent)
            try FileManager.default.copyItem(at: fileURL, to: appBundleURL)
        } else {
            // File, so assuming this is a .ipa file.
            appBundleURL = try FileManager.default.unzipAppBundle(at: fileURL, toDirectory: self.temporaryDirectory)
            
            // Use context's temporaryDirectory to ensure .ipa isn't deleted before we're done installing.
            let ipaURL = self.context.temporaryDirectory.appendingPathComponent("App.ipa")
            try FileManager.default.copyItem(at: fileURL, to: ipaURL)
            
            self.context.ipaURL = ipaURL
        }
        
        guard let appBundle = ALTApplication(fileURL: appBundleURL) else {
            throw OperationError.missingAppBundle(reason: "Could not load unzipped app bundle at '\(appBundleURL.lastPathComponent)'")
        }

        // perform cleanup of the temp files
        if !sourceURL.isFileURL && FileManager.default.fileExists(atPath: fileURL.path) {
            verboseLog("[DownloadAppOperation] Removing downloaded temp file at: \(fileURL.path)")
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch {
                verboseLog("[DownloadAppOperation] Removing downloaded temp error: \(error)")
            }
        }

        return appBundle
    }
    
    func downloadFile(from downloadURL: URL) async throws -> URL {
        // Ann (2026-12-16) audit: cancel can land
        // before activeDownload exists (execute()
        // only checks once at the top); re-check
        // here so an early cancel is not swallowed.
        if self.isCancelled { throw OperationError.cancelled }
        if self.context.sharedContext.downloadCancelledByUser { throw OperationError.cancelled }
        debugLog("[DownloadAppOperation] download started: \(downloadURL)")
        let sharedContext = self.context.sharedContext
        let cacheKey = self.bundleIdentifier + "|" + downloadURL.absoluteString
        let download = ResumableDownload(
            url: downloadURL,
            progress: self.progress,
            initialResumeData: Self.resumeDataCache.take(cacheKey),
            onBytes: { written, expected in
                sharedContext.downloadBytesWritten = written
                sharedContext.downloadBytesExpected = expected
            }
        )
        self.activeDownload = download
        if self.isCancelled {
            // Cancelled while the download object was
            // being built; cancel() had nothing to
            // forward to yet.
            download.cancel()
        }
        // Ann (2026-12-16): true pause — the task is
        // cancelled producing resume data and a fresh
        // task continues on resume. The old
        // suspend()/resume() froze the live connection,
        // which died silently when Ann switched proxy
        // nodes mid-update and the card fell back to
        // its pre-update state.
        sharedContext.downloadPaused = false
        sharedContext.downloadPauseHandler = { paused in
            download.setPaused(paused)
        }
        // Ann (2026-12-19 audit): a user stop reaches
        // the real download through here — group/task
        // cancellation alone never does.
        // ResumableDownload.cancel() also settles
        // the paused and pause-in-flight states.
        sharedContext.downloadCancelHandler = {
            download.cancel()
        }
        if sharedContext.downloadCancelledByUser {
            // Stop landed before the handler above
            // was registered; cancelDownloadByUser
            // found nothing to fire, so fire it here.
            download.cancel()
        }
        do {
            // Real download starts here (Ann
            // 2026-12-20 audit) — see
            // networkDownloadStarted.
            if !self.isCancelled, !sharedContext.downloadCancelledByUser {
                sharedContext.networkDownloadStarted = true
            }
            let fileURL = try await download.run()
            sharedContext.downloadPauseHandler = nil
            sharedContext.downloadCancelHandler = nil
            sharedContext.downloadPaused = false
            self.activeDownload = nil
            // Stamp the finish the moment the network
            // download ends — before unpacking — so the
            // card flips its ring to the checkmark then,
            // not after the unpack (Ann 2026-12-13).
            sharedContext.downloadFinishedAt = Date()
            self.setProgress(75)
            return fileURL
        } catch {
            sharedContext.downloadPauseHandler = nil
            sharedContext.downloadCancelHandler = nil
            sharedContext.downloadPaused = false
            self.activeDownload = nil
            if let resumeData = download.leftoverResumeData {
                let generation = Self.resumeDataCache.store(resumeData, for: cacheKey)
                sharedContext.recordDownloadResumeEntry(key: cacheKey, generation: generation)
            }
            // A user stop is not a failure: no
            // downloadFailed mark, so no failure
            // card or "下载失败" subtitle follows
            // (Ann 2026-12-19).
            if !self.isCancelled, !sharedContext.downloadCancelledByUser {
                sharedContext.downloadFailed = true
            }
            throw error
        }
    }
    
    
    private func downloadDependencies(for appBundle: ALTApplication) async throws -> Set<URL> {
        guard FileManager.default.fileExists(atPath: appBundle.bundle.altstorePlistURL.path) else {
            return []
        }
        
        let data = try Data(contentsOf: appBundle.bundle.altstorePlistURL)
        let altstorePlist = try PropertyListDecoder().decode(AltStorePlist.self, from: data)
                    
        var dependencyURLs = Set<URL>()
        
        for dependency in altstorePlist.dependencies {
            let fileURL = try await self.download(dependency, for: appBundle)
            dependencyURLs.insert(fileURL)
        }
        
        return dependencyURLs
    }
    
    private func download(_ dependency: Dependency, for appBundle: ALTApplication) async throws -> URL {
        do {
            let (fileURL, _) = try await self.session.download(from: dependency.downloadURL)
            defer { try? FileManager.default.removeItem(at: fileURL) }
            
            let path = dependency.path ?? dependency.preferredFilename
            let destinationURL = appBundle.fileURL.appendingPathComponent(path)
            
            let directoryURL = destinationURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: directoryURL.path) {
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            }
            
            try FileManager.default.copyItem(at: fileURL, to: destinationURL, shouldReplace: true)
            return destinationURL
        } catch let error as NSError {
            let localizedFailure = String(format: NSLocalizedString("The dependency '%@' could not be downloaded.", comment: ""), dependency.preferredFilename)
            throw error.withLocalizedFailure(localizedFailure)
        }
    }
}


extension DownloadAppOperation {
    struct AltStorePlist: Decodable {
        private enum CodingKeys: String, CodingKey {
            case dependencies = "ALTDependencies"
        }

        var dependencies: [Dependency]
    }
    
    struct Dependency: Decodable {
        var downloadURL: URL
        var path: String?
        
        var preferredFilename: String {
            let preferredFilename = self.path.map { ($0 as NSString).lastPathComponent } ?? self.downloadURL.lastPathComponent
            return preferredFilename
        }
        
        init(from decoder: Decoder) throws {
            enum CodingKeys: String, CodingKey {
                case downloadURL
                case path
            }
            
            let container = try decoder.container(keyedBy: CodingKeys.self)
            
            let urlString = try container.decode(String.self, forKey: .downloadURL)
            let path = try container.decodeIfPresent(String.self, forKey: .path)
            
            guard let downloadURL = URL(string: urlString) else {
                throw DecodingError.dataCorruptedError(forKey: .downloadURL, in: container, debugDescription: "downloadURL is not a valid URL.")
            }
            
            self.downloadURL = downloadURL
            self.path = path
        }
    }
}

/// Thread-safe holder for resume data kept between
/// pipeline runs (Ann 2026-12-16, see above). Each
/// store is a new generation: a queued failure
/// prompt may only discard the generation its own
/// failure left, not a newer job's residual under
/// the same key (Ann 2026-12-20 audit).
final class ResumeDataCache: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = [String: (data: Data, generation: UUID)]()

    func take(_ key: String) -> Data? {
        lock.withLock { storage.removeValue(forKey: key)?.data }
    }

    @discardableResult
    func store(_ data: Data, for key: String) -> UUID {
        let generation = UUID()
        lock.withLock { storage[key] = (data, generation) }
        return generation
    }

    func discard(_ key: String, generation: UUID) {
        lock.withLock {
            if storage[key]?.generation == generation {
                _ = storage.removeValue(forKey: key)
            }
        }
    }
}

/// One resumable download (Ann 2026-12-16, approved
/// after switching proxy nodes mid-update killed the
/// frozen-connection pause and the whole download):
/// - 300s no-data timeout instead of the 60s default,
///   so a slow GitHub route is not declared dead.
/// - A dropped connection retries up to 3 times,
///   continuing from resume data when the system
///   provides it, restarting from scratch otherwise.
/// - Pause cancels the task producing resume data;
///   resume starts a fresh task from it, so pausing
///   across a node switch works.
/// User cancellation and clear HTTP errors (403/404)
/// never retry. Needs proper testing on device.
final class ResumableDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let url: URL
    private let progress: Progress
    private let onBytes: (Int64, Int64) -> Void

    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<URL, Error>?
    /// Result settled before run() attached its
    /// continuation (cancel raced ahead of start);
    /// delivered the moment run() attaches instead
    /// of being dropped (Ann 2026-12-16 audit).
    private var pendingResult: Result<URL, Error>?
    private var finished = false
    private var cancelled = false
    private var paused = false
    /// Task cancelled for pause; its completion error
    /// is expected and must not fail or retry.
    private var pausingTask: URLSessionDownloadTask?
    /// Resume tapped before the pause callback
    /// delivered its resume data.
    private var resumeWhenReady = false
    private var resumeData: Data?
    /// Whether the current task was started from
    /// resumeData, and the byte high-water mark
    /// when it started: if it fails without
    /// passing that mark, the resume data is
    /// proven bad and must be discarded instead
    /// of retried forever (Ann 2026-12-16 audit).
    private var taskUsedResumeData = false
    private var taskStartBytes: Int64 = 0
    private var retriesUsed = 0
    /// High-water mark at the last failure; writing
    /// past it proves progress, so the retry
    /// budget refills (Ann 2026-12-16 audit).
    private var bytesAtLastFailure: Int64 = 0
    private var maxBytesWritten: Int64 = 0
    private var maxBytesExpected: Int64 = 0
    private var lastLoggedPercent: Int = -1
    private var lastLogTime: CFAbsoluteTime = 0

    /// Resume data left over after final failure, for
    /// the failure card's retry (Ann 2026-12-16).
    var leftoverResumeData: Data? {
        lock.withLock { resumeData }
    }

    private var rawResponse: URLResponse?

    /// Final response (link filename source).
    var response: URLResponse? {
        lock.withLock { rawResponse }
    }

    init(url: URL, progress: Progress, initialResumeData: Data?, onBytes: @escaping (Int64, Int64) -> Void) {
        self.url = url
        self.progress = progress
        self.resumeData = initialResumeData
        self.onBytes = onBytes
        super.init()
    }

    func run() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let pending = lock.withLock { () -> Result<URL, Error>? in
                if let pendingResult {
                    self.pendingResult = nil
                    return pendingResult
                }
                self.continuation = continuation
                return nil
            }
            if let pending {
                continuation.resume(with: pending)
            } else if lock.withLock({ cancelled }) {
                finish(with: .failure(URLError(.cancelled)))
            } else {
                startTask()
            }
        }
    }

    func cancel() {
        let (taskToCancel, pauseInFlight) = lock.withLock { () -> (URLSessionDownloadTask?, Bool) in
            cancelled = true
            paused = false
            resumeWhenReady = false
            return (task, pausingTask != nil)
        }
        if let taskToCancel {
            // didCompleteWithError finishes the
            // continuation; cancelled flag stops retry.
            taskToCancel.cancel()
        } else if pauseInFlight {
            // Ann (2026-12-16) audit: the pause
            // callback is still carrying the resume
            // data. Finishing now would let the
            // caller read leftoverResumeData before
            // it lands and lose it; the callback
            // finishes instead (see setPaused).
        } else {
            // Paused or backing off: nothing running,
            // finish right away.
            finish(with: .failure(URLError(.cancelled)))
        }
    }

    func setPaused(_ paused: Bool) {
        if paused {
            let taskToPause = lock.withLock { () -> URLSessionDownloadTask? in
                guard !self.cancelled, !self.finished else { return nil }
                self.paused = true
                self.resumeWhenReady = false
                if let task {
                    pausingTask = task
                    self.task = nil
                    return task
                }
                return nil
            }
            taskToPause?.cancel { [weak self] data in
                guard let self else { return }
                let (shouldResume, finishCancelled) = self.lock.withLock { () -> (Bool, Bool) in
                    if let data {
                        self.resumeData = data
                    }
                    self.pausingTask = nil
                    if self.cancelled, !self.finished {
                        // Cancel waited for this callback
                        // so the resume data above is in
                        // leftoverResumeData before the
                        // caller reads it.
                        return (false, true)
                    }
                    if self.resumeWhenReady, !self.finished {
                        self.resumeWhenReady = false
                        self.paused = false
                        return (true, false)
                    }
                    return (false, false)
                }
                if finishCancelled {
                    self.finish(with: .failure(URLError(.cancelled)))
                } else if shouldResume {
                    self.startTask()
                }
            }
        } else {
            let action = lock.withLock { () -> Int in
                guard !self.cancelled, !self.finished else { return 0 }
                if pausingTask != nil {
                    // Pause callback still in flight;
                    // it starts the task when it lands.
                    resumeWhenReady = true
                    return 0
                }
                guard self.paused else { return 0 }
                self.paused = false
                return task == nil ? 1 : 0
            }
            if action == 1 {
                startTask()
            }
        }
    }

    private func startTask() {
        let configuration = URLSessionConfiguration.default
        // Ann (2026-12-16): 60s default no-data
        // timeout killed slow GitHub downloads.
        configuration.timeoutIntervalForRequest = 300
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task: URLSessionDownloadTask
        // Keep our copy of the resume data while the
        // task runs: an HTTP-error finish produces
        // no new resume data, and the retry should
        // still continue from where we were. It is
        // replaced on network failure, discarded
        // when proven bad, cleared on success.
        let data = lock.withLock { resumeData }
        if let data {
            task = session.downloadTask(withResumeData: data)
        } else {
            task = session.downloadTask(with: url)
        }
        let shouldRun = lock.withLock { () -> Bool in
            guard !cancelled, !finished, !paused else { return false }
            self.session = session
            self.task = task
            self.taskUsedResumeData = data != nil
            self.taskStartBytes = maxBytesWritten
            return true
        }
        if shouldRun {
            task.resume()
        } else {
            // Paused/cancelled in the race window;
            // resumeData is still stored, so resume
            // continues instead of restarting.
            session.invalidateAndCancel()
        }
    }

    private func finish(with result: Result<URL, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<URL, Error>? in
            guard !finished else { return nil }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            if continuation == nil {
                // run() has not attached yet (cancel
                // raced ahead of start). Stash the
                // result for it instead of dropping
                // it and hanging forever.
                pendingResult = result
            }
            return continuation
        }
        // Break the session<->delegate retain cycle
        // on paths that never reach a delegate
        // callback (cancel while paused/backing off).
        lock.withLock { session }?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    /// Shared retry scheduling for network drops
    /// and retryable HTTP statuses. Returns false
    /// when the retry budget is exhausted.
    private func scheduleRetry(reason: String) -> Bool {
        let attempt = lock.withLock { () -> Int? in
            guard !cancelled, !finished, retriesUsed < 3 else { return nil }
            retriesUsed += 1
            bytesAtLastFailure = maxBytesWritten
            return retriesUsed
        }
        guard let attempt else { return false }
        // Short backoff (2/5/10s), then continue
        // from resume data if we have it. Pausing
        // during backoff holds the retry until
        // resume (startTask checks paused).
        let delay = [2.0, 5.0, 10.0][attempt - 1]
        debugLog("[DownloadAppOperation] Download dropped (\(reason)); retry \(attempt)/3 in \(Int(delay))s")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            let shouldStart = self.lock.withLock {
                !self.cancelled && !self.finished && !self.paused && self.task == nil && self.pausingTask == nil
            }
            if shouldStart {
                self.startTask()
            }
        }
        return true
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        // Progress never regresses across retries or
        // resume (Ann 2026-12-16): a restarted attempt
        // reports from zero until it passes the old
        // high-water mark.
        // Stale task (paused then resumed): its
        // late callbacks must not touch progress
        // or state (Ann 2026-12-16 audit).
        guard lock.withLock({ downloadTask === self.task }) else { return }
        let (written, expected) = lock.withLock { () -> (Int64, Int64) in
            maxBytesWritten = max(maxBytesWritten, totalBytesWritten)
            if maxBytesWritten > bytesAtLastFailure {
                // Progress past the last failure
                // point refills the retry budget.
                retriesUsed = 0
            }
            if totalBytesExpectedToWrite > 0 {
                maxBytesExpected = max(maxBytesExpected, totalBytesExpectedToWrite)
            }
            return (maxBytesWritten, maxBytesExpected)
        }
        self.onBytes(written, expected)
        let fraction: Double
        if expected > 0 {
            fraction = min(1.0, Double(written) / Double(expected))
        } else {
            fraction = min(0.95, Double(written) / (1024.0 * 1024.0) / 100.0)
        }
        let units = Int64(fraction * 75.0)
        if units > self.progress.completedUnitCount {
            self.progress.completedUnitCount = units
        }
        let percent = Int(fraction * 100.0)
        let now = CFAbsoluteTimeGetCurrent()
        let shouldLog = lock.withLock { () -> Bool in
            guard percent != lastLoggedPercent, now - lastLogTime >= 0.3 || percent == 100 else { return false }
            lastLoggedPercent = percent
            lastLogTime = now
            return true
        }
        if shouldLog {
            debugLog("[DownloadAppOperation] Download transfer: \(percent)% (\(ByteCountFormatter.string(fromByteCount: written, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)))")
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        defer { session.finishTasksAndInvalidate() }
        guard lock.withLock({ downloadTask === self.task }) else { return }
        lock.withLock { rawResponse = downloadTask.response }
        if let resp = downloadTask.response as? HTTPURLResponse {
            debugLog("[DownloadAppOperation] downloadFile: completed with status \(resp.statusCode) at \(location.path)")
            if resp.statusCode == 403 {
                finish(with: .failure(URLError(.noPermissionsToReadFile)))
                return
            }
            if resp.statusCode == 404 {
                let error = CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: downloadTask.originalRequest?.url ?? location])
                finish(with: .failure(error))
                return
            }
            if resp.statusCode == 416 {
                // Resume offset no longer valid (file
                // changed/shrank): discard the resume
                // data and retry from scratch.
                lock.withLock {
                    resumeData = nil
                    task = nil
                }
                if !scheduleRetry(reason: "HTTP 416") {
                    finish(with: .failure(URLError(.badServerResponse)))
                }
                return
            }
            if resp.statusCode == 429 || (500...599).contains(resp.statusCode) {
                // Transient server error: the body is
                // an error page, not the IPA. Retry,
                // keeping resume data.
                lock.withLock { task = nil }
                if !scheduleRetry(reason: "HTTP \(resp.statusCode)") {
                    finish(with: .failure(URLError(.badServerResponse)))
                }
                return
            }
            guard (200...299).contains(resp.statusCode) else {
                // Any other non-2xx body is an error
                // page; never hand it to the unpacker
                // as if it were the IPA.
                finish(with: .failure(URLError(.badServerResponse)))
                return
            }
        }
        lock.withLock { resumeData = nil }
        let tempDestination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tmp")
        do {
            try FileManager.default.moveItem(at: location, to: tempDestination)
            finish(with: .success(tempDestination))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }

        enum Next { case ignore, fail, retry }
        let next = lock.withLock { () -> Next in
            if task === pausingTask {
                // Expected: pause cancelled this task;
                // resume data arrives via its callback.
                return .ignore
            }
            guard task === self.task else {
                // Stale task (Ann 2026-12-16 audit):
                // pause's resume-data callback landed
                // first and cleared pausingTask, then
                // this old task's cancelled error
                // arrived late. It is not the current
                // download; never fail or retry on it.
                return .ignore
            }
            self.task = nil
            if cancelled || finished {
                // Keep any resume data the system
                // produced so failure-card retry can
                // continue; proven-bad data (below)
                // is the exception.
                if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                   !(taskUsedResumeData && maxBytesWritten <= taskStartBytes) {
                    resumeData = data
                }
                return .fail
            }
            if taskUsedResumeData && maxBytesWritten <= taskStartBytes {
                // Started from resume data and made
                // no progress: that data is proven
                // bad (file changed, link expired).
                // Discard it and retry from scratch
                // instead of failing on it forever,
                // including via the cross-run cache.
                resumeData = nil
            } else if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                resumeData = data
            }
            let code = (error as? URLError)?.code
            if code == .cancelled {
                return .fail
            }
            return .retry
        }

        switch next {
        case .ignore:
            break
        case .fail:
            session.invalidateAndCancel()
            finish(with: .failure(error))
        case .retry:
            session.invalidateAndCancel()
            if !scheduleRetry(reason: error.localizedDescription) {
                finish(with: .failure(error))
            }
        }
    }
}
