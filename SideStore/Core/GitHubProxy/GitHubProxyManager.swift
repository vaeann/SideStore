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
//  Only the five fastest mirrors are shown, for manual
//  picking; the pick is remembered while it stays in
//  the five (back to the first when it falls out).
//  Manual 测速 tests every mirror in the list (256 KB each)
//  and re-picks the five fastest measured; dead ones
//  are marked 暂不可用 and stay out of the five, and a
//  pick outside the new five falls back to the fastest.
//  Downloads use the pick, rotate to the next of the
//  five only on failure or a stall (never for being
//  slow), and go direct when all five fail.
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

    /// The five shown for manual picking: fastest
    /// measured after a test, fastest published before
    /// one; dead mirrors never enter (Ann 2026-12-25).
    static func fastestFive(_ entries: [GitHubProxyEntry]) -> [GitHubProxyEntry]
    {
        Array(sorted(entries).filter { $0.reachable != false }.prefix(5))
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
    var isTesting: Bool { isRefreshingList || isMeasuringSpeed }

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
    }

    /// The five fastest shown for manual picking.
    var fastestFive: [GitHubProxyEntry]
    {
        GitHubProxyEntry.fastestFive(entries)
    }

    /// The manual pick while it stays in the five;
    /// the first of the five when there is no pick or
    /// it fell out of the five (Ann 2026-12-25).
    var currentEntry: GitHubProxyEntry?
    {
        if let selectedBase,
           let picked = fastestFive.first(where: { $0.base == selectedBase })
        {
            return picked
        }
        return fastestFive.first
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
        }
    }

    /// Manual pick from the five; remembered until the
    /// user picks another or a speed test re-picks the
    /// five without it (Ann 2026-12-25).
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
            startRefresh(measureSpeed: false)
        }
    }

    /// Manual 测速: re-fetch the list, test every
    /// mirror in it, re-pick the five fastest measured.
    @MainActor func testManually()
    {
        startRefresh(measureSpeed: true)
    }

    @MainActor private func startRefresh(measureSpeed: Bool)
    {
        guard isEnabled, !isTesting else { return }
        isRefreshingList = true
        isMeasuringSpeed = measureSpeed
        refreshGeneration += 1
        let generation = refreshGeneration
        refreshTask = Task { await refresh(measureSpeed: measureSpeed,
                                           generation: generation) }
    }

    @MainActor private func refresh(measureSpeed: Bool, generation: Int) async
    {
        defer {
            if generation == refreshGeneration
            {
                isRefreshingList = false
                isMeasuringSpeed = false
                refreshTask = nil
            }
        }

        let fetched = await Self.fetchList()
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        if fetched == nil, !measureSpeed
        {
            // List fetch failed: keep the current list
            // as-is. The 4 hours still apply, so a dead
            // network is not retried on every launch.
            UserDefaults.standard.set(Date().timeIntervalSince1970,
                                      forKey: Keys.lastFetchTime)
            return
        }
        // A speed test with no fresh list tests the
        // current entries.
        var list = fetched ?? entries

        if measureSpeed
        {
            // Test every mirror with stale verdicts
            // stripped (Ann 2026-12-25).
            let stripped = list.map { entry -> GitHubProxyEntry in
                var entry = entry
                entry.measuredSpeedMBs = nil
                entry.reachable = nil
                return entry
            }
            list = await Self.measureAllSpeeds(stripped)
        }

        // Switched off / cancelled mid-refresh: results
        // do not apply.
        guard isEnabled, !Task.isCancelled,
              generation == refreshGeneration else { return }

        Self.defaultsLock.withLock {
            entries = GitHubProxyEntry.sorted(list)
            let five = fastestFive
            // A pick outside the five falls back to the
            // first, after a list update and after a
            // speed test alike (Ann 2026-12-25).
            if !five.contains(where: { $0.base == selectedBase })
            {
                selectedBase = five.first?.base
            }
            persistState()
            if fetched != nil
            {
                // A speed test that could not fetch the
                // list does not start the 4-hour cooldown.
                UserDefaults.standard.set(Date().timeIntervalSince1970,
                                          forKey: Keys.lastFetchTime)
            }
        }
        debugLog("[GitHubProxy] list refreshed: \(entries.count) mirrors, current \(currentEntry?.base ?? "none")")
    }

    private nonisolated static func fetchList() async -> [GitHubProxyEntry]?
    {
        var request = URLRequest(url: listURL)
        request.timeoutInterval = 10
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

    /// Manual speed test: download 256 KB through every
    /// mirror in the list (Ann 2026-12-25), one at a
    /// time so probes do not share bandwidth and skew
    /// the ranking. The Range request plus cutting the
    /// stream at 256 KB keeps a mirror that ignores
    /// Range from sending the whole IPA.
    private nonisolated static func measureAllSpeeds(_ list: [GitHubProxyEntry]) async -> [GitHubProxyEntry]
    {
        var measured: [GitHubProxyEntry] = []
        for entry in list
        {
            if Task.isCancelled { break }
            measured.append(await Self.measureSpeed(entry))
        }
        return measured
    }

    private nonisolated static func measureSpeed(_ entry: GitHubProxyEntry) async -> GitHubProxyEntry
    {
        var result = entry
        result.measuredSpeedMBs = nil
        result.reachable = false
        guard let url = entry.proxiedURL(for: probeURL) else { return result }
        let targetBytes = 256 * 1024
        var request = URLRequest(url: url)
        request.setValue("bytes=0-\(targetBytes - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 10
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        let start = CFAbsoluteTimeGetCurrent()
        // Count received data chunks, not bytes: byte-by-
        // byte counting throttles the probe itself.
        let probe = SpeedProbeDelegate(targetBytes: targetBytes)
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
        // Only a full 256 KB counts as a measurement;
        // a mirror that cuts off early is unreachable.
        guard let received, received >= targetBytes else { return result }
        let elapsed = max(CFAbsoluteTimeGetCurrent() - start, 0.001)
        result.reachable = true
        result.measuredSpeedMBs = Double(received) / elapsed / 1_000_000
        return result
    }

    /// Counts data chunks for one speed probe and stops
    /// it at the target size; resumes once with the
    /// received count, or nil on a bad status, a non-zip
    /// header, or an error.
    private final class SpeedProbeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable
    {
        private let targetBytes: Int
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
        private var continuation: CheckedContinuation<Int?, Never>?

        init(targetBytes: Int)
        {
            self.targetBytes = targetBytes
        }

        func run(session: URLSession, request: URLRequest) async -> Int?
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
                    session.dataTask(with: request).resume()
                }
            }
        }

        func cancel(session: URLSession)
        {
            lock.withLock { cancelled = true }
            session.invalidateAndCancel()
            finish(nil)
        }

        private func finish(_ value: Int?)
        {
            let continuation = lock.withLock { () -> CheckedContinuation<Int?, Never>? in
                defer { self.continuation = nil }
                return self.continuation
            }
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
            let verdict = lock.withLock { () -> (total: Int, badHeader: Bool) in
                received += data.count
                if header.count < 4
                {
                    header.append(data.prefix(4 - header.count))
                }
                return (received, hasBadHeader)
            }
            if verdict.badHeader
            {
                // Not an IPA: mark unreachable, keep it
                // out of the five.
                dataTask.cancel()
                finish(nil)
                return
            }
            if verdict.total >= targetBytes
            {
                dataTask.cancel()
                finish(verdict.total)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?)
        {
            if error == nil
            {
                let verdict = lock.withLock {
                    (total: received, badHeader: hasBadHeader)
                }
                finish(verdict.badHeader ? nil : verdict.total)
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
    /// of the five, then direct (Ann 2026-12-25).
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
        let five = GitHubProxyEntry.fastestFive(entries)
        var ordered = five
        if let selected = snapshot.selected,
           let picked = five.first(where: { $0.base == selected })
        {
            ordered = [picked] + five.filter { $0.base != selected }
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

/// Current-mirror row shown under the GitHub加速 toggle.
struct GitHubProxyCurrentRow: View
{
    @ObservedObject var manager = GitHubProxyManager.shared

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
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            SwiftUI.Button("测速")
            {
                manager.testManually()
            }
            .buttonStyle(.borderless)
            .disabled(manager.isTesting)
        }
    }

    private var subtitle: String
    {
        if manager.isMeasuringSpeed
        {
            return "测速中…"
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

/// The five fastest mirrors; tap one to pick it.
struct GitHubProxyListView: View
{
    @ObservedObject var manager = GitHubProxyManager.shared
    var body: some View
    {
        List
        {
            Section
            {
                ForEach(manager.fastestFive)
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
                            Text(detailParts(for: entry).joined(separator: " · "))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            } footer: {
                Text("只显示最快的 5 个镜像，点一个选用。启动和打开开关时检查更新，列表超过 4 小时就更新，点测速测全部镜像后重新选最快的 5 个。下载连不上或卡住时换下一个，5 个全挂就直连。")
            }
        }
        .navigationTitle("GitHub镜像")
    }

    private func checkmark(visible: Bool) -> some View
    {
        Image(systemName: "checkmark")
            .foregroundColor(.accentColor)
            .opacity(visible ? 1 : 0)
    }
}
