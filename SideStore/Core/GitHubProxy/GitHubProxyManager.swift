//
//  GitHubProxyManager.swift
//  SideStore
//
//  Ann's fork (2026-12-23): "GitHub加速" — downloads of
//  github.com / raw.githubusercontent.com links go through
//  a public mirror prefix (mirror + original URL) when the
//  switch is on. The mirror list comes from
//  git.hiwiki.org (status/speed/latency per mirror); the
//  list is cached, and five built-in mirrors cover the
//  case where the list was never fetched. Speed tests run
//  on this device (first 128 KB through each mirror), on
//  switch-on, on app launch (shared 4-hour cooldown), and
//  manually. Needs proper testing on device.
//

import Foundation
import SwiftUI

/// One mirror from the list file, plus this device's own
/// speed-test result once measured.
struct GitHubProxyEntry: Codable, Identifiable, Equatable, Sendable
{
    /// Mirror prefix, e.g. "https://git.yylx.win/".
    var base: String
    /// What the mirror expects after the prefix, e.g.
    /// "https://github.com". The proxied URL is
    /// base + original URL when the original starts with
    /// pathPrefix's scheme+host shape; see proxiedURL.
    var pathPrefix: String
    /// Measured on this device; nil until tested.
    var speedKBs: Double?
    var pingMs: Int?
    /// false = timed out in the last test.
    var reachable: Bool?

    var id: String { base }
    var name: String { URL(string: base)?.host ?? base }

    /// Ann's fork (2026-12-23 audit): splice by the list's
    /// pathPrefix shape. 28 of 34 ok mirrors want
    /// base + "https://github.com/..." and 6 want
    /// base + "github.com/..." (no scheme; href in the
    /// list file confirms). Raw links keep their host
    /// with the same scheme shape: spot-checked live,
    /// mirrors accept raw.githubusercontent.com in both
    /// shapes, and rotation covers ones that do not.
    func proxiedURL(for original: URL) -> URL?
    {
        let absolute = original.absoluteString
        if pathPrefix.hasPrefix("https://") || pathPrefix.hasPrefix("http://")
        {
            return URL(string: base + absolute)
        }
        // Bare-host prefix: strip the scheme.
        let stripped = absolute.hasPrefix("https://")
            ? String(absolute.dropFirst("https://".count))
            : absolute
        return URL(string: base + stripped)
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

    // UserDefaults keys (GitHubProxy prefix). Defaults are
    // only for fresh installs; stored values always win.
    private enum Keys
    {
        static let enabled = "GitHubProxyEnabled"
        static let autoRotate = "GitHubProxyAutoRotate"
        static let currentBase = "GitHubProxyCurrentBase"
        static let entries = "GitHubProxyEntries"
        static let cachedList = "GitHubProxyCachedList"
        static let lastTestTime = "GitHubProxyLastTestTime"
    }

    private static let listURL = URL(string: "https://git.hiwiki.org/data/mirror-speeds.json")!
    private static let cooldown: TimeInterval = 4 * 60 * 60
    /// Probe target: our own nightly IPA, range-read.
    private static let probeURL = URL(string: "https://github.com/vaeann/SideStore/releases/download/nightly/SideStore.ipa")!
    private static let probeBytes = 128 * 1024

    /// Last-resort mirrors when the list was never fetched
    /// (Ann 2026-12-23). They age; the fetched list wins.
    nonisolated static let builtInEntries: [GitHubProxyEntry] = [
        "git.yylx.win", "gh.monlor.com", "fastgit.cc",
        "getgit.love8yun.eu.org", "777.z321.cc.cd",
    ].map { GitHubProxyEntry(base: "https://\($0)/", pathPrefix: "https://github.com") }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var autoRotate: Bool
    @Published private(set) var currentBase: String?
    @Published private(set) var entries: [GitHubProxyEntry]
    @Published private(set) var isTesting = false

    private init()
    {
        let defaults = UserDefaults.standard
        self.isEnabled = defaults.bool(forKey: Keys.enabled)
        // Auto-rotate defaults on; only a stored value turns it off.
        self.autoRotate = defaults.object(forKey: Keys.autoRotate) as? Bool ?? true
        self.currentBase = defaults.string(forKey: Keys.currentBase)
        self.entries = Self.loadEntries(key: Keys.entries)
            ?? Self.loadEntries(key: Keys.cachedList)
            ?? Self.builtInEntries
    }

    var currentEntry: GitHubProxyEntry?
    {
        guard let currentBase else { return nil }
        // Ann's fork (2026-12-23 audit): a manual pick the
        // refreshed list dropped still shows (and downloads)
        // instead of reading as unselected.
        return entries.first { $0.base == currentBase }
            ?? GitHubProxyEntry(base: currentBase, pathPrefix: "https://github.com")
    }

    // MARK: - Settings actions

    @MainActor func setEnabled(_ enabled: Bool)
    {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Keys.enabled)
        if enabled
        {
            testIfCooldownExpired()
        }
    }

    @MainActor func setAutoRotate(_ enabled: Bool)
    {
        autoRotate = enabled
        UserDefaults.standard.set(enabled, forKey: Keys.autoRotate)
        if enabled, let fastest = entries.first(where: { $0.reachable == true })
        {
            setCurrentBase(fastest.base)
        }
    }

    /// Manual pick: auto-rotate turns off (Ann 2026-12-23).
    @MainActor func selectManually(_ entry: GitHubProxyEntry)
    {
        setCurrentBase(entry.base)
        if autoRotate
        {
            autoRotate = false
            UserDefaults.standard.set(false, forKey: Keys.autoRotate)
        }
    }

    @MainActor private func setCurrentBase(_ base: String?)
    {
        currentBase = base
        if let base
        {
            UserDefaults.standard.set(base, forKey: Keys.currentBase)
        }
        else
        {
            UserDefaults.standard.removeObject(forKey: Keys.currentBase)
        }
    }

    /// Rotation landed on a new mirror mid-download; the
    /// download runs off the main actor, so it writes
    /// UserDefaults directly and the UI re-reads on appear.
    /// Posted after a mid-download rotation so an open
    /// settings page updates the current-proxy row live.
    static let currentBaseDidChange = Notification.Name("GitHubProxyCurrentBaseDidChange")

    nonisolated static func recordRotatedBase(_ base: String)
    {
        UserDefaults.standard.set(base, forKey: Keys.currentBase)
        NotificationCenter.default.post(name: currentBaseDidChange, object: nil)
    }

    @MainActor func refreshFromDefaults()
    {
        currentBase = UserDefaults.standard.string(forKey: Keys.currentBase)
    }

    // MARK: - Speed test

    /// App launch hook: test only when enabled and the
    /// shared 4-hour cooldown has expired.
    @MainActor func testOnLaunchIfNeeded()
    {
        guard isEnabled else { return }
        testIfCooldownExpired()
    }

    @MainActor private func testIfCooldownExpired()
    {
        let last = UserDefaults.standard.double(forKey: Keys.lastTestTime)
        guard Date().timeIntervalSince1970 - last >= Self.cooldown else { return }
        Task { await runSpeedTest() }
    }

    @MainActor func testManually()
    {
        Task { await runSpeedTest() }
    }

    @MainActor private func runSpeedTest() async
    {
        guard isEnabled, !isTesting else { return }
        isTesting = true
        defer { isTesting = false }

        let list = await Self.fetchList() ?? Self.loadEntries(key: Keys.cachedList) ?? Self.builtInEntries
        if let data = try? JSONEncoder().encode(list)
        {
            UserDefaults.standard.set(data, forKey: Keys.cachedList)
        }

        // Probe all mirrors, six at a time.
        var tested: [GitHubProxyEntry] = []
        var index = 0
        while index < list.count
        {
            let batch = Array(list[index..<min(index + 6, list.count)])
            index += batch.count
            let results = await withTaskGroup(of: GitHubProxyEntry.self) { group in
                for entry in batch
                {
                    group.addTask { await Self.probe(entry) }
                }
                var collected: [GitHubProxyEntry] = []
                for await result in group
                {
                    collected.append(result)
                }
                return collected
            }
            tested.append(contentsOf: results)
        }

        // Switched off mid-test: results do not apply.
        guard isEnabled else { return }

        tested.sort { lhs, rhs in
            switch (lhs.reachable == true, rhs.reachable == true)
            {
            case (true, false): return true
            case (false, true): return false
            default: return (lhs.speedKBs ?? 0) > (rhs.speedKBs ?? 0)
            }
        }
        entries = tested
        if let data = try? JSONEncoder().encode(tested)
        {
            UserDefaults.standard.set(data, forKey: Keys.entries)
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Keys.lastTestTime)

        // Fastest becomes current, unless the user picked
        // manually (auto-rotate off) and that pick still works.
        let manualPickWorks = !autoRotate
            && tested.contains { $0.base == currentBase && $0.reachable == true }
        if !manualPickWorks, let fastest = tested.first(where: { $0.reachable == true })
        {
            setCurrentBase(fastest.base)
        }
        debugLog("[GitHubProxy] speed test done: \(tested.filter { $0.reachable == true }.count)/\(tested.count) reachable, current \(currentBase ?? "none")")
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
            .map { GitHubProxyEntry(base: $0.base, pathPrefix: $0.pathPrefix ?? "https://github.com") }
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
        }
        var mirrors: [Mirror]
    }

    /// Range-read the first 128 KB of the probe IPA through
    /// the mirror; ping = time to first byte. Ann's fork
    /// (2026-12-23 audit): data-task delegate receiving
    /// Data blocks — the old session.bytes byte-by-byte
    /// iteration capped measured speed at its own overhead
    /// and made fast mirrors indistinguishable.
    private nonisolated static func probe(_ entry: GitHubProxyEntry) async -> GitHubProxyEntry
    {
        var result = entry
        result.speedKBs = nil
        result.pingMs = nil
        result.reachable = false
        guard let url = entry.proxiedURL(for: probeURL) else { return result }

        var request = URLRequest(url: url)
        request.setValue("bytes=0-\(probeBytes - 1)", forHTTPHeaderField: "Range")
        // Range offsets are meaningless in a gzip stream.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 5
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        let collector = GitHubProxyProbeCollector(byteLimit: probeBytes)
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let outcome = await collector.run(session: session, request: request)
        // A mirror answering with an HTML error page is
        // not reachable for our purposes; IPAs are zips.
        guard outcome.ok, outcome.head.count >= 2,
              outcome.head[0] == 0x50, outcome.head[1] == 0x4B, outcome.received > 0
        else { return result }
        result.reachable = true
        result.speedKBs = Double(outcome.received) / 1024.0 / max(outcome.elapsed, 0.001)
        result.pingMs = outcome.pingMs
        return result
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

    /// Ordered candidates for a download, or nil when the
    /// feature is off / the link is not GitHub (direct,
    /// exactly as before). Snapshot of settings at download
    /// start: mid-download setting changes do not apply.
    nonisolated static func candidatePlan(for url: URL) -> [GitHubProxyCandidate]?
    {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Keys.enabled),
              let host = url.host?.lowercased(),
              host == "github.com" || host == "raw.githubusercontent.com"
        else { return nil }

        let entries = loadEntries(key: Keys.entries)
            ?? loadEntries(key: Keys.cachedList)
            ?? builtInEntries
        let currentBase = defaults.string(forKey: Keys.currentBase)
        let autoRotate = defaults.object(forKey: Keys.autoRotate) as? Bool ?? true

        var ordered: [GitHubProxyEntry] = []
        if let currentBase
        {
            // Ann's fork (2026-12-23 audit): a manual pick
            // dropped from the refreshed list still runs
            // (synthesized entry); in auto mode a current
            // mirror already tested unreachable is skipped
            // instead of wasting the first 5 seconds of
            // every download. Manual mode keeps it first:
            // its failure goes straight to direct.
            let current = entries.first(where: { $0.base == currentBase })
                ?? GitHubProxyEntry(base: currentBase, pathPrefix: "https://github.com")
            if !autoRotate || current.reachable != false
            {
                ordered.append(current)
            }
        }
        if autoRotate
        {
            // Tested order first (reachable only); before any
            // test, list order as published.
            let rest = entries.filter { $0.base != currentBase && $0.reachable != false }
            ordered.append(contentsOf: rest)
        }
        var plan = ordered.compactMap { entry -> GitHubProxyCandidate? in
            guard let proxied = entry.proxiedURL(for: url) else { return nil }
            return GitHubProxyCandidate(base: entry.base, url: proxied)
        }
        plan.append(GitHubProxyCandidate(base: nil, url: url))
        return plan
    }
}

// MARK: - Settings UI (Ann's fork, Chinese literals on purpose)

/// Current-proxy row shown under the GitHub加速 toggle.
struct GitHubProxyCurrentRow: View
{
    @ObservedObject var manager = GitHubProxyManager.shared

    var body: some View
    {
        // Ann's fork (2026-12-23 audit): the 测速 button
        // sits outside the NavigationLink label so tapping
        // it cannot also push the list; rotation updates
        // the row live via notification, not only onAppear.
        HStack
        {
            NavigationLink
            {
                GitHubProxyListView()
            } label: {
                VStack(alignment: .leading, spacing: 2)
                {
                    Text("当前代理")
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
        .onAppear { manager.refreshFromDefaults() }
        .onReceive(NotificationCenter.default.publisher(for: GitHubProxyManager.currentBaseDidChange))
        { _ in
            manager.refreshFromDefaults()
        }
    }

    private var subtitle: String
    {
        if manager.isTesting
        {
            return "测速中…"
        }
        guard let entry = manager.currentEntry else
        {
            return "未选择，下载时自动选"
        }
        var parts = [entry.name]
        if let speed = entry.speedKBs
        {
            parts.append(speed >= 1024
                ? String(format: "%.1f MB/s", speed / 1024)
                : String(format: "%.0f KB/s", speed))
        }
        if let ping = entry.pingMs
        {
            parts.append("\(ping) ms")
        }
        return parts.joined(separator: " · ")
    }
}

/// All mirrors, auto-rotate switch on the first row.
struct GitHubProxyListView: View
{
    @ObservedObject var manager = GitHubProxyManager.shared

    var body: some View
    {
        List
        {
            Section
            {
                Toggle("自动轮换", isOn: Binding(
                    get: { manager.autoRotate },
                    set: { manager.setAutoRotate($0) }
                ))
            } footer: {
                Text("手动选择代理后，自动轮换会关闭。下载失败或速度低于 200 KB/s 时，按测速顺序自动换下一个。")
            }

            Section
            {
                ForEach(manager.entries)
                { entry in
                    SwiftUI.Button
                    {
                        manager.selectManually(entry)
                    } label: {
                        HStack
                        {
                            Image(systemName: "checkmark")
                                .foregroundColor(.accentColor)
                                .opacity(entry.base == manager.currentBase ? 1 : 0)
                            Text(entry.name)
                                .foregroundStyle(entry.reachable == false ? .secondary : .primary)
                            Spacer()
                            Text(detail(for: entry))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("GitHub代理")
        .onAppear { manager.refreshFromDefaults() }
        .onReceive(NotificationCenter.default.publisher(for: GitHubProxyManager.currentBaseDidChange))
        { _ in
            manager.refreshFromDefaults()
        }
    }

    private func detail(for entry: GitHubProxyEntry) -> String
    {
        if entry.reachable == false
        {
            return "超时"
        }
        var parts: [String] = []
        if let speed = entry.speedKBs
        {
            parts.append(speed >= 1024
                ? String(format: "%.1f MB/s", speed / 1024)
                : String(format: "%.0f KB/s", speed))
        }
        if let ping = entry.pingMs
        {
            parts.append("\(ping) ms")
        }
        return parts.joined(separator: " · ")
    }
}

/// Block collector for one mirror probe (see probe()).
private final class GitHubProxyProbeCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable
{
    struct Outcome
    {
        var ok = false
        var received = 0
        var head: [UInt8] = []
        var elapsed: TimeInterval = 0
        var pingMs: Int?
    }

    private let byteLimit: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var outcome = Outcome()
    private var start: CFAbsoluteTime = 0
    private var finished = false

    init(byteLimit: Int)
    {
        self.byteLimit = byteLimit
        super.init()
    }

    func run(session: URLSession, request: URLRequest) async -> Outcome
    {
        await withCheckedContinuation { continuation in
            lock.withLock {
                self.continuation = continuation
                self.start = CFAbsoluteTimeGetCurrent()
            }
            session.dataTask(with: request).resume()
        }
    }

    private func finish()
    {
        let (continuation, outcome) = lock.withLock { () -> (CheckedContinuation<Outcome, Never>?, Outcome) in
            guard !finished else { return (nil, self.outcome) }
            finished = true
            var outcome = self.outcome
            outcome.elapsed = CFAbsoluteTimeGetCurrent() - start
            let continuation = self.continuation
            self.continuation = nil
            return (continuation, outcome)
        }
        continuation?.resume(returning: outcome)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    {
        let ok = (response as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
        lock.withLock { outcome.ok = ok }
        completionHandler(ok ? .allow : .cancel)
        if !ok { finish() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data)
    {
        let reachedLimit = lock.withLock { () -> Bool in
            if outcome.pingMs == nil
            {
                outcome.pingMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
            if outcome.head.count < 4
            {
                outcome.head.append(contentsOf: data.prefix(4 - outcome.head.count))
            }
            outcome.received += data.count
            return outcome.received >= byteLimit
        }
        if reachedLimit
        {
            dataTask.cancel()
            finish()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?)
    {
        if error != nil
        {
            // Cancelling at the byte limit lands here too;
            // finish() is once-only and outcome.ok stands.
            lock.withLock {
                if outcome.received < byteLimit
                {
                    outcome.ok = false
                }
            }
        }
        finish()
    }
}
