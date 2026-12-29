//
//  GitHubProxyManager.swift
//  SideStore
//  Ann's fork (2026-12-23, simplest version 2026-12-25):
//  "GitHub加速" — downloads of github.com /
//  raw.githubusercontent.com links go through a public
//  mirror prefix when the switch is on (default off).
//  Opening the switch / launching re-fetches the
//  git.hiwiki.org mirror list on any network (28 KB)
//  when the last fetch is over 4 hours old; cached
//  list, then five built-ins, when it cannot be fetched.
//  All mirrors are shown for manual picking; the pick
//  is remembered. Manual 测速 tests the current pick
//  (1/5/10 MB, timed from the first byte), or from the
//  pick downward through the list when 连续测速 is on;
//  the testing row shows live speed and percent, results
//  update in place, and the list re-sorts only after the
//  user leaves it (Ann 2026-12-29), dead ones are
//  marked 暂不可用. Downloads use the pick, rotate to
//  the next only on failure or a stall (never for being
//  slow), and go direct when all fail.
//  Needs device testing.
//
import Foundation
import SwiftUI

/// One mirror from the list file. Speed/latency are the
/// values published by git.hiwiki.org; measuredSpeedMBs
/// and reachable come from the manual speed test here.
struct GitHubProxyEntry: Codable, Identifiable, Equatable, Sendable
{
    /// Mirror prefix, e.g. "https://git.yylx.win/".
    var base: String
    /// What the mirror expects after the prefix, e.g.
    /// "https://github.com"; see proxiedURL.
    var pathPrefix: String
    /// Published speed in MB/s; nil when not published.
    var speedMBs: Double?
    /// Published latency in ms; nil when not published.
    var latencyMs: Int?
    /// Real speed measured here by the manual test.
    var measuredSpeedMBs: Double?
    /// false = manual test could not reach it.
    var reachable: Bool?
    var id: String { base }
    var name: String { URL(string: base)?.host ?? base }

    /// Splice by the list's pathPrefix shape: most mirrors
    /// want base + "https://github.com/...", a few want
    /// base + "github.com/..." (no scheme). Raw links keep
    /// their host under the same rule; rotation covers
    /// mirrors that reject them.
    func proxiedURL(for original: URL) -> URL?
    {
        let absolute = original.absoluteString
        if pathPrefix.hasPrefix("https://") || pathPrefix.hasPrefix("http://")
        {
            return URL(string: base + absolute)
        }
        let stripped = absolute.hasPrefix("https://")
            ? String(absolute.dropFirst("https://".count))
            : absolute
        return URL(string: base + stripped)
    }

    /// Mirrors measured here first, fastest first; the
    /// rest by published speed, published latency as
    /// tie-break; unreachable mirrors sink to the bottom.
    static func sorted(_ entries: [GitHubProxyEntry]) -> [GitHubProxyEntry]
    {
        entries.sorted { lhs, rhs in
            if (lhs.reachable == false) != (rhs.reachable == false)
            {
                return rhs.reachable == false
            }
            if (lhs.measuredSpeedMBs != nil) != (rhs.measuredSpeedMBs != nil)
            {
                return lhs.measuredSpeedMBs != nil
            }
            if let lhsMeasured = lhs.measuredSpeedMBs,
               let rhsMeasured = rhs.measuredSpeedMBs,
               lhsMeasured != rhsMeasured
            {
                return lhsMeasured > rhsMeasured
            }
            let lhsSpeed = lhs.speedMBs ?? -1
            let rhsSpeed = rhs.speedMBs ?? -1
            if lhsSpeed != rhsSpeed
            {
                return lhsSpeed > rhsSpeed
            }
            return (lhs.latencyMs ?? Int.max) < (rhs.latencyMs ?? Int.max)
        }
    }

}

/// One download candidate: a mirror, or direct (base nil).
struct GitHubProxyCandidate
{
    var base: String?
    var url: URL
}

final class GitHubProxyManager: ObservableObject, @unchecked Sendable
{
    static let shared = GitHubProxyManager()

    private enum Keys
    {
        static let enabled = "GitHubProxyEnabled"
        static let entries = "GitHubProxyEntries"
        static let lastFetchTime = "GitHubProxyLastFetchTime"
        static let selectedBase = "GitHubProxyCurrentBase"
        static let probeSizeMB = "GitHubProxyProbeSizeMB"
        static let continuousTest = "GitHubProxyContinuousTest"
    }

    private static let listURL = URL(string: "https://git.hiwiki.org/data/mirror-speeds.json")!
    private static let cooldown: TimeInterval = 4 * 60 * 60
    /// Speed probe target: our own nightly IPA.
    private static let probeURL = URL(string: "https://github.com/vaeann/SideStore/releases/download/nightly/SideStore.ipa")!

    /// Last-resort mirrors when the list was never fetched
    /// (Ann 2026-12-23). They age; the fetched list wins.
    nonisolated static let builtInEntries: [GitHubProxyEntry] = [
        "git.yylx.win", "gh.monlor.com", "fastgit.cc",
        "getgit.love8yun.eu.org", "777.z321.cc.cd",
    ].map { GitHubProxyEntry(base: "https://\($0)/", pathPrefix: "https://github.com") }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var entries: [GitHubProxyEntry]
    @Published private(set) var selectedBase: String?
    @Published private(set) var isRefreshingList = false
    @Published private(set) var isMeasuringSpeed = false
    @Published private(set) var probeSizeMB: Int
    @Published private(set) var continuousTest: Bool
    @Published private(set) var testingBase: String?
    /// Live progress of the mirror being tested, shown
    /// in its row instead of 测速中… (Ann 2026-12-29).
    @Published private(set) var testingSpeedMBs = 0.0
    @Published private(set) var testingPercent = 0
    var isTesting: Bool { isRefreshingList || isMeasuringSpeed }
    var testingDetail: String
    {
        String(format: "%.1f MB/s · %d%%", testingSpeedMBs, testingPercent)
    }
    /// Whether the mirror list is on screen. Results do
    /// not re-sort it while it is open, so rows do not
    /// jump under the user's finger (Ann 2026-12-29).
    private var isListVisible = false

    /// In-flight list refresh / manual test, so turning
    /// the switch off can cancel it instead of letting
    /// probes run on (2026-12-24 audit). Generation
    /// guards the cancelled run from clearing the state
    /// of a newer one.
    private var refreshTask: Task<Void, Never>?
    private var refreshGeneration = 0
    /// Serializes mirror-state reads/writes between the
    /// UI and the download-plan snapshot.
    private static let defaultsLock = NSRecursiveLock()

    private init()
    {
        let defaults = UserDefaults.standard
        self.isEnabled = defaults.bool(forKey: Keys.enabled)
        self.entries = GitHubProxyEntry.sorted(
            Self.loadEntries(key: Keys.entries)
                ?? Self.builtInEntries)
        self.selectedBase = defaults.string(forKey: Keys.selectedBase)
        let size = defaults.integer(forKey: Keys.probeSizeMB)
        self.probeSizeMB = [1, 5, 10].contains(size) ? size : 5
        self.continuousTest = defaults.bool(forKey: Keys.continuousTest)
    }

    /// The manual pick; the first reachable mirror
    /// when there is no pick or it left the list.
    var currentEntry: GitHubProxyEntry?
    {
        if let selectedBase,
           let picked = entries.first(where: { $0.base == selectedBase })
        {
            return picked
        }
        return entries.first { $0.reachable != false }
    }

    // MARK: - Settings actions

    @MainActor func setEnabled(_ enabled: Bool)
    {
        Self.defaultsLock.withLock {
            isEnabled = enabled
            UserDefaults.standard.set(enabled, forKey: Keys.enabled)
        }
        if enabled
        {
            refreshAutomaticallyIfNeeded()
        }
        else
        {
            // Stop an in-flight refresh/test right away;
            // its results must not apply either.
            refreshGeneration += 1
            refreshTask?.cancel()
            refreshTask = nil
            isRefreshingList = false
            isMeasuringSpeed = false
            clearTestingProgress()
            sortEntriesIfListHidden()
        }
    }

    @MainActor func setProbeSizeMB(_ size: Int)
    {
        probeSizeMB = size
        UserDefaults.standard.set(size, forKey: Keys.probeSizeMB)
    }

    @MainActor func setContinuousTest(_ on: Bool)
    {
        continuousTest = on
        UserDefaults.standard.set(on, forKey: Keys.continuousTest)
    }

    /// Manual pick; remembered until the user picks
    /// another or it leaves the list.
    @MainActor func select(_ entry: GitHubProxyEntry)
    {
        Self.defaultsLock.withLock {
            selectedBase = entry.base
            UserDefaults.standard.set(entry.base, forKey: Keys.selectedBase)
        }
    }

    @MainActor private func persistState()
    {
        Self.defaultsLock.withLock {
            if let data = try? JSONEncoder().encode(entries)
            {
                UserDefaults.standard.set(data, forKey: Keys.entries)
            }
            if let selectedBase
            {
                UserDefaults.standard.set(selectedBase, forKey: Keys.selectedBase)
            }
            else
            {
                UserDefaults.standard.removeObject(forKey: Keys.selectedBase)
            }
        }
    }

    /// Mirror list appeared: hold the row order until
    /// the user leaves, even if a test finishes inside.
    @MainActor func listDidAppear()
    {
        isListVisible = true
    }

    /// Mirror list left: now re-sort by the measured
    /// speeds. A test still running re-sorts when it
    /// finishes, unless the user comes back first.
    @MainActor func listDidDisappear()
    {
        isListVisible = false
        if !isMeasuringSpeed
        {
            sortEntries()
        }
    }

    @MainActor private func sortEntries()
    {
        Self.defaultsLock.withLock {
            entries = GitHubProxyEntry.sorted(entries)
            persistState()
        }
    }

    @MainActor private func sortEntriesIfListHidden()
    {
        if !isListVisible
        {
            sortEntries()
        }
    }

    @MainActor private func clearTestingProgress()
    {
        testingBase = nil
        testingSpeedMBs = 0
        testingPercent = 0
    }

    // MARK: - List refresh / manual speed test

    /// App launch hook.
    @MainActor func refreshOnLaunchIfNeeded()
    {
        refreshAutomaticallyIfNeeded()
    }


    /// On switch-on / launch: re-fetch the list on any
    /// network (it is 28 KB) when the last fetch is
    /// over 4 hours old (Ann 2026-12-25).
    @MainActor private func refreshAutomaticallyIfNeeded()
    {
        guard isEnabled, !isTesting else { return }
        let last = UserDefaults.standard.double(forKey: Keys.lastFetchTime)
        if Date().timeIntervalSince1970 - last >= Self.cooldown
        {
            startRefresh()
        }
    }

    /// Manual 测速: test the current pick; with
    /// 连续测速 on, continue downward through the
    /// list. Results update in place and the list
    /// re-sorts after the user leaves it, the pick
    /// stays (Ann 2026-12-26, re-sort 2026-12-29).
    @MainActor func testManually()
    {
        guard isEnabled, !isTesting, let current = currentEntry else { return }
        let ordered = entries
        let start = ordered.firstIndex { $0.base == current.base } ?? 0
        let queue = continuousTest ? Array(ordered[start...]) : [current]
        isMeasuringSpeed = true
        refreshGeneration += 1
        let generation = refreshGeneration
        let sizeMB = probeSizeMB
        refreshTask = Task { await measure(queue, sizeMB: sizeMB,
                                           generation: generation) }
    }

    /// 停止 button (Ann 2026-12-28): cancel the
    /// in-flight test/refresh right away. Cancelling
    /// the task fires measureSpeed's cancellation
    /// handler, which cancels the probe download;
    /// the generation bump keeps the cancelled run
    /// from recording the mirror it was on or
    /// clearing a newer run's state. Results already
    /// measured stay. Picking another mirror does
    /// not stop the test; only this does.
    @MainActor func stopTesting()
    {
        guard isTesting else { return }
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshingList = false
        isMeasuringSpeed = false
        clearTestingProgress()
        sortEntriesIfListHidden()
    }

    @MainActor private func measure(_ queue: [GitHubProxyEntry],
                                    sizeMB: Int, generation: Int) async
    {
        defer {
            if generation == refreshGeneration
            {
                isMeasuringSpeed = false
                clearTestingProgress()
                refreshTask = nil
                sortEntriesIfListHidden()
            }
        }
        for entry in queue
        {
            guard isEnabled, !Task.isCancelled,
                  generation == refreshGeneration else { return }
            testingBase = entry.base
            testingSpeedMBs = 0
            testingPercent = 0
            let base = entry.base
            let measured = await Self.measureSpeed(entry, sizeMB: sizeMB)
            { [weak self] speed, percent in
                DispatchQueue.main.async
                {
                    guard let self,
                          generation == self.refreshGeneration,
                          self.testingBase == base else { return }
                    self.testingSpeedMBs = speed
                    self.testingPercent = percent
                }
            }
            guard isEnabled, !Task.isCancelled,
                  generation == refreshGeneration else { return }
            Self.defaultsLock.withLock {
                if let index = entries.firstIndex(where: { $0.base == measured.base })
                {
                    entries[index] = measured
                }
                // No re-sort here: the row stays where it
                // is until the user leaves the list.
                // Downloads still sort by speed at once
                // (candidatePlan), only the display waits.
                persistState()
            }
        }
    }

    @MainActor private func startRefresh()
    {
        guard isEnabled, !isTesting else { return }
        isRefreshingList = true
        refreshGeneration += 1
        let generation = refreshGeneration
        refreshTask = Task { await refresh(generation: generation) }
    }

    @MainActor private func refresh(generation: Int) async
    {
        defer {
            if generation == refreshGeneration
            {
                isRefreshingList = false
                refreshTask = nil
            }
        }

        let fetched = await Self.fetchList()
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        if fetched == nil
        {
            // List fetch failed: keep the current list
            // as-is. The 4 hours still apply, so a dead
            // network is not retried on every launch.
            UserDefaults.standard.set(Date().timeIntervalSince1970,
                                      forKey: Keys.lastFetchTime)
            return
        }
        guard let list = fetched else { return }

        // Switched off / cancelled mid-refresh: results
        // do not apply.
        guard isEnabled, !Task.isCancelled,
              generation == refreshGeneration else { return }

        Self.defaultsLock.withLock {
            entries = GitHubProxyEntry.sorted(list)
            if !entries.contains(where: { $0.base == selectedBase })
            {
                selectedBase = entries.first { $0.reachable != false }?.base
            }
            persistState()
            UserDefaults.standard.set(Date().timeIntervalSince1970,
                                      forKey: Keys.lastFetchTime)
        }
        debugLog("[GitHubProxy] list refreshed: \(entries.count) mirrors, current \(currentEntry?.base ?? "none")")
    }

    private nonisolated static func fetchList() async -> [GitHubProxyEntry]?
    {
        var request = URLRequest(url: listURL)
        request.timeoutInterval = 30
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let payload = try? JSONDecoder().decode(ListPayload.self, from: data)
        else { return nil }
        var seen = Set<String>()
        let ok = payload.mirrors
            .filter { $0.status == "ok" && $0.base.hasPrefix("https://") }
            .map {
                GitHubProxyEntry(base: $0.base,
                                 pathPrefix: $0.pathPrefix ?? "https://github.com",
                                 speedMBs: $0.speed,
                                 latencyMs: $0.latency)
            }
            // Duplicate bases would break Identifiable.
            .filter { seen.insert($0.base).inserted }
        return ok.isEmpty ? nil : ok
    }

    private struct ListPayload: Decodable
    {
        struct Mirror: Decodable
        {
            var base: String
            var pathPrefix: String?
            var status: String
            var speed: Double?
            var latency: Int?
        }
        var mirrors: [Mirror]
    }

    /// Manual speed test: download the chosen size
    /// (1/5/10 MB) through one mirror, timed from the
    /// first byte so connection time stays out
    /// (Ann 2026-12-26). The Range request plus cutting
    /// the stream at the target keeps a mirror that
    /// ignores Range from sending the whole IPA.
    private nonisolated static func measureSpeed(_ entry: GitHubProxyEntry,
                                                 sizeMB: Int,
                                                 onProgress: @escaping @Sendable (Double, Int) -> Void) async -> GitHubProxyEntry
    {
        var result = entry
        result.measuredSpeedMBs = nil
        result.reachable = false
        guard let url = entry.proxiedURL(for: probeURL) else { return result }
        let targetBytes = sizeMB * 1024 * 1024
        var request = URLRequest(url: url)
        request.setValue("bytes=0-\(targetBytes - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 30
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        // Count received data chunks, not bytes: byte-by-
        // byte counting throttles the probe itself.
        let probe = SpeedProbeDelegate(targetBytes: targetBytes,
                                       onProgress: onProgress)
        let probeSession = URLSession(configuration: configuration,
                                      delegate: probe,
                                      delegateQueue: nil)
        // Turning the switch off cancels the test;
        // stop the probe download too.
        let received = await withTaskCancellationHandler {
            await probe.run(session: probeSession, request: request)
        } onCancel: {
            probe.cancel(session: probeSession)
        }
        probeSession.invalidateAndCancel()
        // A full download counts as a measurement, and
        // so does the slow cutoff below; a mirror that
        // cuts off early any other way is unreachable.
        guard let received, received.total >= targetBytes || received.slow else { return result }
        result.reachable = true
        result.measuredSpeedMBs = Double(received.bytes) / received.elapsed / 1_000_000
        return result
    }

    /// Counts data chunks for one speed probe and stops
    /// it at the target size; resumes once with the
    /// received count, or nil on a bad status, a non-zip
    /// header, or an error.
    private final class SpeedProbeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable
    {
        private let targetBytes: Int
        private let onProgress: @Sendable (Double, Int) -> Void
        private let lock = NSLock()
        private var received = 0
        /// First bytes seen, checked against the zip
        /// local-file header: a mirror answering with
        /// an ad/error page must not count as reachable
        /// (Ann 2026-12-25).
        private var header = Data()
        private var hasBadHeader: Bool
        {
            header.count == 4
                && header != Data([0x50, 0x4B, 0x03, 0x04])
        }
        private var cancelled = false
        private var continuation: CheckedContinuation<(bytes: Int, total: Int, elapsed: TimeInterval, slow: Bool)?, Never>?
        private var firstByteTime: TimeInterval?
        private var firstChunkBytes = 0
        private var firstByteTask: Task<Void, Never>?
        private var slowTask: Task<Void, Never>?
        private var finished = false
        private var lastProgressPercent = -1
        private var lastProgressTime: TimeInterval = 0

        init(targetBytes: Int,
             onProgress: @escaping @Sendable (Double, Int) -> Void)
        {
            self.targetBytes = targetBytes
            self.onProgress = onProgress
        }

        func run(session: URLSession, request: URLRequest) async -> (bytes: Int, total: Int, elapsed: TimeInterval, slow: Bool)?
        {
            await withCheckedContinuation { continuation in
                let alreadyCancelled = lock.withLock { () -> Bool in
                    self.continuation = continuation
                    return cancelled
                }
                if alreadyCancelled
                {
                    finish(nil)
                }
                else
                {
                    let task = session.dataTask(with: request)
                    task.resume()
                    // No first byte within 5 seconds counts
                    // as unreachable, same cutoff as a
                    // download that never starts
                    // (Ann 2026-12-26).
                    let deadline = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        guard let self, !Task.isCancelled else { return }
                        let noByte = self.lock.withLock { self.firstByteTime == nil && !self.cancelled }
                        if noByte
                        {
                            task.cancel()
                            self.finish(nil)
                        }
                    }
                    lock.withLock { firstByteTask = deadline }
                }
            }
        }

        func cancel(session: URLSession)
        {
            lock.withLock { cancelled = true }
            session.invalidateAndCancel()
            finish(nil)
        }

        private func finish(_ value: (bytes: Int, total: Int, elapsed: TimeInterval, slow: Bool)?)
        {
            let (continuation, deadlines) = lock.withLock { () -> (CheckedContinuation<(bytes: Int, total: Int, elapsed: TimeInterval, slow: Bool)?, Never>?, [Task<Void, Never>?]) in
                defer
                {
                    self.continuation = nil
                    self.finished = true
                }
                return (self.continuation, [self.firstByteTask, self.slowTask])
            }
            deadlines.forEach { $0?.cancel() }
            continuation?.resume(returning: value)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
        {
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 200 || status == 206
            {
                completionHandler(.allow)
            }
            else
            {
                completionHandler(.cancel)
                finish(nil)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data)
        {
            let verdict = lock.withLock { () -> (total: Int, badHeader: Bool, isFirst: Bool, progress: (speed: Double, percent: Int)?) in
                let now = CFAbsoluteTimeGetCurrent()
                let isFirst = firstByteTime == nil
                if isFirst
                {
                    firstByteTime = now
                    firstChunkBytes = data.count
                }
                received += data.count
                if header.count < 4
                {
                    header.append(data.prefix(4 - header.count))
                }
                // Live speed the same way the final result
                // is timed: bytes after the first chunk
                // over time since the first byte. Report
                // on each percent step, and at least every
                // 0.25 s so a slow mirror still moves.
                let elapsed = max(now - (firstByteTime ?? now), 0.001)
                let speed = Double(max(received - firstChunkBytes, 0))
                    / elapsed / 1_000_000
                let percent = min(100, received * 100 / targetBytes)
                let shouldReport = !hasBadHeader
                    && (percent != lastProgressPercent
                        || now - lastProgressTime >= 0.25)
                if shouldReport
                {
                    lastProgressPercent = percent
                    lastProgressTime = now
                }
                return (received, hasBadHeader, isFirst,
                        shouldReport ? (speed: speed, percent: percent) : nil)
            }
            if verdict.badHeader
            {
                // Not an IPA: mark unreachable.
                dataTask.cancel()
                finish(nil)
                return
            }
            if let progress = verdict.progress
            {
                onProgress(progress.speed, progress.percent)
            }
            if verdict.isFirst
            {
                // Under 256 KB in the 8 seconds after
                // the first byte is too slow to use:
                // stop there and report the measured
                // speed instead of waiting out the
                // full size (Ann 2026-12-26). Anything
                // faster downloads the full chosen
                // size, so the speed stays accurate.
                let deadline = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                    guard let self, !Task.isCancelled else { return }
                    let slow = self.lock.withLock {
                        !self.cancelled && !self.finished
                            && self.received < 256 * 1024
                            && self.header.count == 4
                            && !self.hasBadHeader
                    }
                    if slow
                    {
                        dataTask.cancel()
                        self.finish(self.measured(slow: true))
                    }
                }
                lock.withLock { slowTask = deadline }
            }
            if verdict.total >= targetBytes
            {
                dataTask.cancel()
                finish(measured())
            }
        }

        /// Bytes after the first chunk over the time
        /// since the first byte arrived. The slow
        /// cutoff counts every byte received, so a
        /// mirror that stalls after one chunk still
        /// reports its real average speed.
        private func measured(slow: Bool = false) -> (bytes: Int, total: Int, elapsed: TimeInterval, slow: Bool)?
        {
            lock.withLock {
                guard let firstByteTime else { return nil }
                let elapsed = max(CFAbsoluteTimeGetCurrent() - firstByteTime, 0.001)
                let bytes = slow ? received : max(received - firstChunkBytes, 0)
                return (bytes: bytes, total: received, elapsed: elapsed, slow: slow)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?)
        {
            if error == nil
            {
                let bad = lock.withLock { hasBadHeader }
                finish(bad ? nil : measured())
            }
            else
            {
                // Cancelled at the target already finished
                // above; any other error is a failed probe.
                finish(nil)
            }
        }
    }

    private nonisolated static func loadEntries(key: String) -> [GitHubProxyEntry]?
    {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode([GitHubProxyEntry].self, from: data),
              !entries.isEmpty
        else { return nil }
        return entries
    }

    // MARK: - Download plan (called off the main actor)

    /// The download plan, or nil when the feature is
    /// off / the link is not GitHub (direct, exactly as
    /// before). The manual pick first, then the rest
    /// in order, then direct.
    /// Snapshot at download start; mid-download changes
    /// do not apply.
    nonisolated static func candidatePlan(for url: URL) -> [GitHubProxyCandidate]?
    {
        let snapshot = defaultsLock.withLock {
            () -> (enabled: Bool, stored: [GitHubProxyEntry]?, selected: String?) in
            (enabled: UserDefaults.standard.bool(forKey: Keys.enabled),
             stored: loadEntries(key: Keys.entries),
             selected: UserDefaults.standard.string(forKey: Keys.selectedBase))
        }
        guard snapshot.enabled,
              let host = url.host?.lowercased(),
              host == "github.com" || host == "raw.githubusercontent.com"
        else { return nil }

        let entries = snapshot.stored ?? builtInEntries
        var ordered = GitHubProxyEntry.sorted(entries)
            .filter { $0.reachable != false }
        if let selected = snapshot.selected,
           let picked = GitHubProxyEntry.sorted(entries)
               .first(where: { $0.base == selected })
        {
            ordered = [picked] + ordered.filter { $0.base != selected }
        }
        let candidates = ordered.compactMap { entry in
            entry.proxiedURL(for: url).map {
                GitHubProxyCandidate(base: entry.base, url: $0)
            }
        }
        return candidates + [GitHubProxyCandidate(base: nil, url: url)]
    }
}

// MARK: - Settings UI (Ann's fork, Chinese literals on purpose)

/// 测速 / 停止 button shared by the current-mirror
/// row and the list (Ann 2026-12-28): inside the
/// list it carries an icon (play triangle when
/// idle, red square while testing); the outside
/// row button is text only. Tapping 停止 cancels.
private struct GitHubProxyTestButton: View
{
    var showsIcon: Bool
    @ObservedObject var manager = GitHubProxyManager.shared

    var body: some View
    {
        SwiftUI.Button
        {
            if manager.isTesting
            {
                manager.stopTesting()
            }
            else
            {
                manager.testManually()
            }
        } label: {
            HStack(spacing: 4)
            {
                if showsIcon
                {
                    Image(systemName: manager.isTesting ? "stop.fill" : "play.fill")
                }
                Text(manager.isTesting ? "停止" : "测速")
            }
            .foregroundColor(manager.isTesting ? .red : .accentColor)
        }
    }
}

/// Testing-row green: the C preview's dark green on
/// light backgrounds, system green on dark ones so it
/// stays readable (Ann 2026-12-29: A layout, C color,
/// no capsule).
private func testingGreenColor(for scheme: ColorScheme) -> Color
{
    scheme == .dark
        ? .green
        : Color(red: 24 / 255, green: 128 / 255, blue: 56 / 255)
}

/// Current-mirror row shown under the GitHub加速 toggle.
struct GitHubProxyCurrentRow: View
{
    @ObservedObject var manager = GitHubProxyManager.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View
    {
        // The 测速 button sits outside the NavigationLink
        // label so tapping it cannot also push the list.
        HStack
        {
            NavigationLink
            {
                GitHubProxyListView()
            } label: {
                VStack(alignment: .leading, spacing: 2)
                {
                    Text("当前镜像")
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.footnote.weight(
                            manager.isMeasuringSpeed ? .semibold : .regular))
                        .foregroundColor(manager.isMeasuringSpeed
                            ? testingGreenColor(for: colorScheme)
                            : .secondary)
                        .monospacedDigit()
                }
            }
            Spacer()
            GitHubProxyTestButton(showsIcon: false)
                .buttonStyle(.borderless)
        }
    }

    private var subtitle: String
    {
        if manager.isMeasuringSpeed
        {
            if let base = manager.testingBase,
               let entry = manager.entries.first(where: { $0.base == base })
            {
                return "\(entry.name) · \(manager.testingDetail)"
            }
            return manager.testingDetail
        }
        if manager.isRefreshingList
        {
            return "更新列表中…"
        }
        guard let entry = manager.currentEntry else
        {
            return "暂不可用，下载时直连"
        }
        return ([entry.name] + detailParts(for: entry)).joined(separator: " · ")
    }
}

/// Name/speed/latency parts shared by the row and list.
private func detailParts(for entry: GitHubProxyEntry) -> [String]
{
    var parts: [String] = []
    if let speed = entry.measuredSpeedMBs ?? entry.speedMBs
    {
        parts.append(String(format: "%.1f MB/s", speed))
    }
    if let latency = entry.latencyMs
    {
        parts.append("\(latency) ms")
    }
    return parts
}

/// All mirrors; tap one to pick it. Top section:
/// probe size, continuous test, test button.
struct GitHubProxyListView: View
{
    @ObservedObject var manager = GitHubProxyManager.shared
    @Environment(\.colorScheme) private var colorScheme
    var body: some View
    {
        List
        {
            Section
            {
                Picker("测速大小", selection: Binding(
                    get: { manager.probeSizeMB },
                    set: { manager.setProbeSizeMB($0) }))
                {
                    Text("1MB").tag(1)
                    Text("5MB").tag(5)
                    Text("10MB").tag(10)
                }
                .pickerStyle(.segmented)
                Toggle("连续测速", isOn: Binding(
                    get: { manager.continuousTest },
                    set: { manager.setContinuousTest($0) }))
                GitHubProxyTestButton(showsIcon: true)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            Section
            {
                ForEach(manager.entries)
                { entry in
                    SwiftUI.Button
                    {
                        manager.select(entry)
                    } label: {
                        HStack
                        {
                            checkmark(visible: entry.base == manager.currentEntry?.base)
                            Text(entry.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(detail(for: entry))
                                .font(.subheadline.weight(
                                    manager.testingBase == entry.base
                                        ? .bold : .regular))
                                .foregroundColor(
                                    manager.testingBase == entry.base
                                        ? testingGreenColor(for: colorScheme)
                                        : .secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }
        }
        .navigationTitle("GitHub镜像")
        .onAppear { manager.listDidAppear() }
        .onDisappear { manager.listDidDisappear() }
    }

    private func detail(for entry: GitHubProxyEntry) -> String
    {
        if manager.testingBase == entry.base
        {
            return manager.testingDetail
        }
        if entry.reachable == false
        {
            return "暂不可用"
        }
        return detailParts(for: entry).joined(separator: " · ")
    }

    private func checkmark(visible: Bool) -> some View
    {
        Image(systemName: "checkmark")
            .foregroundColor(.accentColor)
            .opacity(visible ? 1 : 0)
    }
}
