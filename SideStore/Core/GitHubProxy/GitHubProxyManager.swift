//
//  GitHubProxyManager.swift
//  SideStore
//
//  Ann's fork (2026-12-23, simplified 2026-12-24):
//  "GitHub加速" — downloads of github.com /
//  raw.githubusercontent.com links go through a public
//  mirror prefix (mirror + original URL) when the switch
//  is on. The mirror list comes from git.hiwiki.org and
//  is sorted by the speed/latency published there; the
//  list is cached, and five built-in mirrors cover the
//  case where the list was never fetched. Opening the
//  switch / launching the app refreshes the list (shared
//  4-hour cooldown, never on cellular); the manual 测速
//  button refreshes the list and measures each mirror's
//  latency on this device. No history ledger, no speed
//  accounting: a download only rotates on failure or a
//  stall, never for being slow: sync the published
//  list, manual latency test, candidate list with
//  direct fallback. Needs device testing.
//

import Foundation
import Network
import SwiftUI

/// One mirror from the list file. Speed/latency are the
/// values published by git.hiwiki.org; pingMs/reachable
/// come from the manual latency test on this device.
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
    /// Latency measured here by the manual test.
    var pingMs: Int?
    /// false = manual test could not reach it.
    var reachable: Bool?
    /// User-added mirror (Ann 2026-12-24): kept across
    /// list refreshes, editable/deletable, unlike the
    /// fetched entries. Optional for old-cache decoding.
    var customName: String?
    var isCustom: Bool { customName != nil }

    var id: String { base }
    var name: String { customName ?? URL(string: base)?.host ?? base }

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

    /// Published speed first, published latency as the
    /// tie-break; unreachable mirrors sink to the bottom.
    static func sorted(_ entries: [GitHubProxyEntry]) -> [GitHubProxyEntry]
    {
        entries.sorted { lhs, rhs in
            if (lhs.reachable == false) != (rhs.reachable == false)
            {
                return rhs.reachable == false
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
        static let autoRotate = "GitHubProxyAutoRotate"
        static let currentBase = "GitHubProxyCurrentBase"
        static let currentIsDirect = "GitHubProxyCurrentIsDirect"
        static let entries = "GitHubProxyEntries"
        static let cachedList = "GitHubProxyCachedList"
        static let lastTestTime = "GitHubProxyLastTestTime"
        static let customEntries = "GitHubProxyCustomEntries"
    }

    private static let listURL = URL(string: "https://git.hiwiki.org/data/mirror-speeds.json")!
    private static let cooldown: TimeInterval = 4 * 60 * 60
    /// Latency probe target: our own nightly IPA.
    private static let probeURL = URL(string: "https://github.com/vaeann/SideStore/releases/download/nightly/SideStore.ipa")!

    /// Last-resort mirrors when the list was never fetched
    /// (Ann 2026-12-23). They age; the fetched list wins.
    nonisolated static let builtInEntries: [GitHubProxyEntry] = [
        "git.yylx.win", "gh.monlor.com", "fastgit.cc",
        "getgit.love8yun.eu.org", "777.z321.cc.cd",
    ].map { GitHubProxyEntry(base: "https://\($0)/", pathPrefix: "https://github.com") }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var autoRotate: Bool
    @Published private(set) var currentBase: String?
    @Published private(set) var currentIsDirect: Bool
    @Published private(set) var entries: [GitHubProxyEntry]
    @Published private(set) var customEntries: [GitHubProxyEntry]
    @Published private(set) var isTesting = false

    /// In-flight list refresh / manual test, so turning
    /// the switch off can cancel it instead of letting
    /// probes run on (2026-12-24 audit). Generation
    /// guards the cancelled run from clearing the state
    /// of a newer one.
    private var refreshTask: Task<Void, Never>?
    private var refreshGeneration = 0

    /// Serializes mirror-state reads/writes between the
    /// UI (manual pick, custom edit/delete, refresh
    /// merge) and downloads (candidate snapshot, rotation
    /// landing), so nobody reads a half-updated snapshot
    /// or overwrites a manual pick made in between
    /// (2026-12-24 audit). Recursive: multi-step writes
    /// hold it while inner helpers take it again.
    private static let defaultsLock = NSRecursiveLock()

    /// nil until the system reports the network kind.
    /// Auto refresh only runs on a known non-expensive
    /// path: cellular and personal hotspot never trigger
    /// it (Ann 2026-12-24).
    private let pathMonitor = NWPathMonitor()
    private let pathLock = NSLock()
    private var pathIsExpensive: Bool?

    private init()
    {
        let defaults = UserDefaults.standard
        self.isEnabled = defaults.bool(forKey: Keys.enabled)
        // Auto-rotate defaults on; only a stored value turns it off.
        self.autoRotate = defaults.object(forKey: Keys.autoRotate) as? Bool ?? true
        self.currentBase = defaults.string(forKey: Keys.currentBase)
        self.currentIsDirect = defaults.bool(forKey: Keys.currentIsDirect)
        let loadedCustom = Self.loadEntries(key: Keys.customEntries) ?? []
        self.customEntries = loadedCustom
        // A fetched entry duplicating a custom mirror is
        // dropped; the custom one wins (2026-12-24 audit).
        let customBases = Set(loadedCustom.map(\.base))
        self.entries = GitHubProxyEntry.sorted(
            (Self.loadEntries(key: Keys.entries)
                ?? Self.loadEntries(key: Keys.cachedList)
                ?? Self.builtInEntries)
                .filter { !customBases.contains($0.base) })
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            pathLock.withLock { pathIsExpensive = path.isExpensive }
            Task { @MainActor in self.refreshAutomaticallyIfNeeded() }
        }
        pathMonitor.start(queue: DispatchQueue(label: "GitHubProxyPathMonitor"))
    }

    var currentEntry: GitHubProxyEntry?
    {
        Self.defaultsLock.withLock { () -> GitHubProxyEntry? in
            guard !currentIsDirect, let currentBase else { return nil }
            // A manual pick the refreshed list dropped still
            // shows (and downloads) instead of "未选择".
            return (entries + customEntries).first { $0.base == currentBase }
                ?? GitHubProxyEntry(base: currentBase, pathPrefix: "https://github.com")
        }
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
            isTesting = false
        }
    }

    @MainActor func setAutoRotate(_ enabled: Bool)
    {
        Self.defaultsLock.withLock {
            autoRotate = enabled
            UserDefaults.standard.set(enabled, forKey: Keys.autoRotate)
            if enabled
            {
                selectFirstAvailable()
            }
        }
    }

    /// Manual pick: auto-rotate turns off (Ann 2026-12-23).
    /// Current + auto-rotate are written under the same
    /// lock a download's rotation write takes, so the
    /// rotation cannot slip in between and overwrite
    /// the pick (2026-12-24 audit).
    @MainActor func selectManually(_ entry: GitHubProxyEntry)
    {
        applyManualSelection(base: entry.base, isDirect: false)
    }

    @MainActor func selectDirectManually()
    {
        applyManualSelection(base: nil, isDirect: true)
    }

    @MainActor private func applyManualSelection(base: String?, isDirect: Bool)
    {
        Self.defaultsLock.withLock {
            currentBase = base
            currentIsDirect = isDirect
            autoRotate = false
            let defaults = UserDefaults.standard
            if let base
            {
                defaults.set(base, forKey: Keys.currentBase)
            }
            else
            {
                defaults.removeObject(forKey: Keys.currentBase)
            }
            defaults.set(isDirect, forKey: Keys.currentIsDirect)
            defaults.set(false, forKey: Keys.autoRotate)
        }
    }

    // MARK: - Custom mirrors

    /// Add or edit a custom mirror. Returns an error
    /// message for the editor alert, nil on success.
    /// Address gets https:// and a trailing slash added;
    /// an empty name falls back to the host. An address
    /// the fetched list already carries cannot be added
    /// (Ann 2026-12-24); the one exception is renaming a
    /// pre-existing custom copy of a listed mirror, which
    /// stays deduped in its favour until edited away or
    /// deleted, when the listed entry comes back.
    @MainActor func saveCustomMirror(name: String, address: String,
                                     replacing oldBase: String?) -> String?
    {
        Self.defaultsLock.withLock { () -> String? in
            var base = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { return "地址不能为空" }
            if !base.contains("://")
            {
                base = "https://" + base
            }
            if !base.hasSuffix("/")
            {
                base += "/"
            }
            guard let url = URL(string: base),
                  url.scheme == "https" || url.scheme == "http",
                  let host = url.host, !host.isEmpty
            else { return "地址不正确" }
            // The raw cached list still holds entries hidden
            // behind a duplicate custom copy, so check both.
            let fetchedBases = Set(entries.map(\.base))
                .union(Self.loadEntries(key: Keys.cachedList)?.map(\.base) ?? [])
            if base != oldBase, fetchedBases.contains(base)
            {
                return "列表里已经有了"
            }
            let duplicateCustom = customEntries.contains {
                $0.base == base && $0.base != oldBase
            }
            guard !duplicateCustom else { return "这个镜像已存在" }
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = GitHubProxyEntry(base: base,
                                         pathPrefix: "https://github.com",
                                         customName: trimmedName.isEmpty ? host : trimmedName)
            if let oldBase, let index = customEntries.firstIndex(where: { $0.base == oldBase })
            {
                let oldEntry = customEntries[index]
                var updated = entry
                if oldBase == base
                {
                    updated.pingMs = oldEntry.pingMs
                    updated.reachable = oldEntry.reachable
                }
                customEntries[index] = updated
                if currentBase == oldBase, !currentIsDirect
                {
                    setCurrent(base: base, isDirect: false)
                }
                persistCustomEntries()
                if oldBase != base
                {
                    // Editing away from an address the list
                    // also carries: the hidden listed entry
                    // returns at once instead of vanishing
                    // until the next refresh (2026-12-24 audit).
                    restoreFetchedEntry(base: oldBase,
                                        pingMs: oldEntry.pingMs,
                                        reachable: oldEntry.reachable)
                }
            }
            else
            {
                customEntries.append(entry)
                persistCustomEntries()
            }
            return nil
        }
    }

    @MainActor func deleteCustomMirror(_ entry: GitHubProxyEntry)
    {
        Self.defaultsLock.withLock {
            customEntries.removeAll { $0.base == entry.base }
            persistCustomEntries()
            // If the fetched list also carries this address
            // (deduped out in favour of the custom entry),
            // bring the fetched entry back: deleting the
            // custom copy must not lose a manual pick of
            // the same mirror (2026-12-24 audit).
            let restoredFetched = restoreFetchedEntry(base: entry.base,
                                                      pingMs: entry.pingMs,
                                                      reachable: entry.reachable)
            // Deleting the current mirror falls back to
            // auto-rotate's first available (Ann 2026-12-24),
            // unless the same mirror survives as a fetched
            // entry and the pick was manual.
            if currentBase == entry.base, !currentIsDirect,
               autoRotate || !restoredFetched
            {
                if !autoRotate
                {
                    autoRotate = true
                    UserDefaults.standard.set(true, forKey: Keys.autoRotate)
                }
                selectFirstAvailable()
                if currentBase == entry.base, !restoredFetched
                {
                    setCurrent(base: nil, isDirect: true)
                }
            }
        }
    }

    /// Bring back a fetched entry that was deduped out
    /// behind a custom copy of the same address, keeping
    /// the last measured verdict. Returns whether one
    /// was restored.
    @MainActor @discardableResult
    private func restoreFetchedEntry(base: String, pingMs: Int?,
                                     reachable: Bool?) -> Bool
    {
        Self.defaultsLock.withLock { () -> Bool in
            guard !entries.contains(where: { $0.base == base }),
                  let fetched = Self.loadEntries(key: Keys.cachedList)?
                      .first(where: { $0.base == base })
            else { return false }
            var restored = fetched
            restored.pingMs = pingMs
            restored.reachable = reachable
            entries = GitHubProxyEntry.sorted(entries + [restored])
            persistEntries()
            return true
        }
    }

    @MainActor private func persistCustomEntries()
    {
        Self.defaultsLock.withLock {
            if let data = try? JSONEncoder().encode(customEntries)
            {
                UserDefaults.standard.set(data, forKey: Keys.customEntries)
            }
        }
    }

    @MainActor private func persistEntries()
    {
        Self.defaultsLock.withLock {
            if let data = try? JSONEncoder().encode(entries)
            {
                UserDefaults.standard.set(data, forKey: Keys.entries)
            }
        }
    }

    @MainActor private func selectFirstAvailable()
    {
        if let first = (entries + customEntries).first(where: { $0.reachable != false })
        {
            setCurrent(base: first.base, isDirect: false)
        }
    }

    @MainActor private func setCurrent(base: String?, isDirect: Bool)
    {
        Self.defaultsLock.withLock {
            currentBase = base
            currentIsDirect = isDirect
            let defaults = UserDefaults.standard
            if let base
            {
                defaults.set(base, forKey: Keys.currentBase)
            }
            else
            {
                defaults.removeObject(forKey: Keys.currentBase)
            }
            defaults.set(isDirect, forKey: Keys.currentIsDirect)
        }
    }

    /// Rotation landed on a new mirror mid-download. Only
    /// auto-rotate mode adopts it as current; a manual pick
    /// is never overwritten by a download (Ann 2026-12-24).
    /// The download runs off the main actor, so it writes
    /// UserDefaults directly and the UI re-reads.
    static let currentBaseDidChange = Notification.Name("GitHubProxyCurrentBaseDidChange")

    nonisolated static func recordRotatedBase(_ base: String)
    {
        // Check + write under the same lock manual picks
        // take, so a pick made in between is not
        // overwritten (2026-12-24 audit).
        let wrote = defaultsLock.withLock { () -> Bool in
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: Keys.autoRotate) as? Bool ?? true else { return false }
            defaults.set(base, forKey: Keys.currentBase)
            defaults.set(false, forKey: Keys.currentIsDirect)
            return true
        }
        if wrote
        {
            NotificationCenter.default.post(name: currentBaseDidChange, object: nil)
        }
    }

    @MainActor func refreshFromDefaults()
    {
        // Same lock rotation writes take, so the pair is
        // never read half-updated (2026-12-24 audit).
        Self.defaultsLock.withLock {
            currentBase = UserDefaults.standard.string(forKey: Keys.currentBase)
            currentIsDirect = UserDefaults.standard.bool(forKey: Keys.currentIsDirect)
        }
    }

    // MARK: - List refresh / manual latency test

    /// App launch hook.
    @MainActor func testOnLaunchIfNeeded()
    {
        refreshAutomaticallyIfNeeded()
    }

    /// Auto refresh: fetch the list only, on Wi-Fi only,
    /// at most once per cooldown. On cellular nothing
    /// happens until the user taps 测速.
    @MainActor private func refreshAutomaticallyIfNeeded()
    {
        guard isEnabled, !isTesting else { return }
        let expensive = pathLock.withLock { pathIsExpensive }
        guard expensive == false else { return }
        let last = UserDefaults.standard.double(forKey: Keys.lastTestTime)
        guard Date().timeIntervalSince1970 - last >= Self.cooldown else { return }
        startRefresh(measureLatency: false)
    }

    /// Manual 测速: refresh the list and measure every
    /// mirror's latency here, on any network.
    @MainActor func testManually()
    {
        startRefresh(measureLatency: true)
    }

    @MainActor private func startRefresh(measureLatency: Bool)
    {
        guard isEnabled, !isTesting else { return }
        isTesting = true
        refreshGeneration += 1
        let generation = refreshGeneration
        refreshTask = Task { await refresh(measureLatency: measureLatency,
                                           generation: generation) }
    }

    @MainActor private func refresh(measureLatency: Bool, generation: Int) async
    {
        defer {
            if generation == refreshGeneration
            {
                isTesting = false
                refreshTask = nil
            }
        }

        // Auto refresh never uses cellular, even if Wi-Fi
        // drops between the path check and the fetch
        // (2026-12-24 audit); a manual test may. The raw
        // list is kept whole until the merge below: custom
        // mirrors may be added/edited/deleted while the
        // fetch and probes run, and the dedupe has to use
        // the custom set as it stands at apply time, not
        // a snapshot from before (2026-12-24 audit). The
        // raw list also stays cached so deleting a custom
        // copy can restore the fetched entry.
        let rawList = await Self.fetchList(allowsCellularAccess: measureLatency)
            ?? Self.loadEntries(key: Keys.cachedList)
            ?? Self.builtInEntries
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        Self.defaultsLock.withLock {
            if let data = try? JSONEncoder().encode(rawList)
            {
                UserDefaults.standard.set(data, forKey: Keys.cachedList)
            }
        }

        var measuredList: [GitHubProxyEntry]?
        var measuredCustom: [GitHubProxyEntry]?
        if measureLatency
        {
            // Probe the whole raw list, including entries
            // currently hidden behind a duplicate custom
            // copy, so one restored mid-test still lands
            // with a verdict.
            measuredList = await Self.measureLatencies(rawList)
            measuredCustom = await Self.measureLatencies(customEntries)
        }

        // Switched off / cancelled mid-refresh: results
        // do not apply.
        guard isEnabled, !Task.isCancelled,
              generation == refreshGeneration else { return }

        Self.defaultsLock.withLock {
            // Fetched entries duplicating a custom mirror
            // are dropped; the custom one wins. Recomputed
            // here, so a custom added during the test does
            // not leave a duplicate row, and one deleted or
            // edited away during the test lets the fetched
            // entry back in instead of vanishing.
            let customBasesNow = Set(customEntries.map(\.base))
            var list = rawList.filter { !customBasesNow.contains($0.base) }
            if let measuredList
            {
                let verdicts = Dictionary(measuredList.map { ($0.base, $0) },
                                          uniquingKeysWith: { first, _ in first })
                for index in list.indices
                {
                    list[index].pingMs = verdicts[list[index].base]?.pingMs
                    list[index].reachable = verdicts[list[index].base]?.reachable
                }
            }
            else
            {
                // Keep the last manual verdicts across an auto
                // list refresh; fresh mirrors start unknown.
                // Read at apply time so an entry restored
                // mid-refresh keeps its verdict too.
                let known = Dictionary(entries.map { ($0.base, $0) },
                                       uniquingKeysWith: { first, _ in first })
                for index in list.indices
                {
                    list[index].pingMs = known[list[index].base]?.pingMs
                    list[index].reachable = known[list[index].base]?.reachable
                }
            }
            entries = GitHubProxyEntry.sorted(list)
            if let measuredCustom
            {
                // Merge by base into the custom set as it
                // stands now, so edits/deletes made during
                // the test are not overwritten or resurrected
                // and a manual pick is never touched here.
                let verdicts = Dictionary(measuredCustom.map { ($0.base, $0) },
                                          uniquingKeysWith: { first, _ in first })
                for index in customEntries.indices
                {
                    if let verdict = verdicts[customEntries[index].base]
                    {
                        customEntries[index].pingMs = verdict.pingMs
                        customEntries[index].reachable = verdict.reachable
                    }
                }
                persistCustomEntries()
            }
            persistEntries()
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Keys.lastTestTime)

            // Auto-rotate: first available mirror is current.
            // A manual pick (mirror or direct) is left alone,
            // even when it is currently unreachable; downloads
            // fall back through the candidate list instead.
            if autoRotate
            {
                selectFirstAvailable()
            }
        }
        debugLog("[GitHubProxy] list refreshed: \(entries.count) mirrors, current \(currentIsDirect ? "direct" : currentBase ?? "none")")
    }

    private nonisolated static func fetchList(allowsCellularAccess: Bool) async -> [GitHubProxyEntry]?
    {
        var request = URLRequest(url: listURL)
        request.timeoutInterval = 10
        request.allowsCellularAccess = allowsCellularAccess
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

    /// Manual latency test: one tiny range request per
    /// mirror, six at a time, 3.5s timeout. Reachable =
    /// answered 200/206 in time.
    private nonisolated static func measureLatencies(_ list: [GitHubProxyEntry]) async -> [GitHubProxyEntry]
    {
        var measured: [GitHubProxyEntry] = []
        var index = 0
        while index < list.count
        {
            let batch = Array(list[index..<min(index + 6, list.count)])
            index += batch.count
            let results = await withTaskGroup(of: GitHubProxyEntry.self) { group in
                for entry in batch
                {
                    group.addTask { await Self.measureLatency(entry) }
                }
                var collected: [GitHubProxyEntry] = []
                for await result in group
                {
                    collected.append(result)
                }
                return collected
            }
            measured.append(contentsOf: results)
            if Task.isCancelled { break }
        }
        return measured
    }

    private nonisolated static func measureLatency(_ entry: GitHubProxyEntry) async -> GitHubProxyEntry
    {
        var result = entry
        result.pingMs = nil
        result.reachable = false
        guard let url = entry.proxiedURL(for: probeURL) else { return result }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 3.5
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3.5
        configuration.timeoutIntervalForResource = 3.5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let start = CFAbsoluteTimeGetCurrent()
        // bytes(for:) returns once the response head is
        // in; the deferred invalidateAndCancel then cuts
        // the transfer before the body. A mirror ignoring
        // Range must not make the probe download the
        // whole IPA (2026-12-24 audit).
        guard let (_, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206
        else { return result }
        result.reachable = true
        result.pingMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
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
    /// exactly as before). Order: current first, then the
    /// rest of the list, direct last — a manual direct
    /// pick puts direct first with mirrors as fallback.
    /// Snapshot at download start; mid-download setting
    /// changes do not apply.
    nonisolated static func candidatePlan(for url: URL) -> [GitHubProxyCandidate]?
    {
        // One locked snapshot of every stored value the
        // plan depends on, under the same lock the UI
        // writes take: a download starting mid-edit or
        // mid-rotation never mixes half-old, half-new
        // state (2026-12-24 audit).
        let snapshot = defaultsLock.withLock {
            () -> (enabled: Bool, custom: [GitHubProxyEntry],
                   stored: [GitHubProxyEntry]?, currentBase: String?,
                   currentIsDirect: Bool, autoRotate: Bool) in
            let defaults = UserDefaults.standard
            return (enabled: defaults.bool(forKey: Keys.enabled),
                    custom: loadEntries(key: Keys.customEntries) ?? [],
                    stored: loadEntries(key: Keys.entries)
                        ?? loadEntries(key: Keys.cachedList),
                    currentBase: defaults.string(forKey: Keys.currentBase),
                    currentIsDirect: defaults.bool(forKey: Keys.currentIsDirect),
                    autoRotate: defaults.object(forKey: Keys.autoRotate) as? Bool ?? true)
        }
        guard snapshot.enabled,
              let host = url.host?.lowercased(),
              host == "github.com" || host == "raw.githubusercontent.com"
        else { return nil }

        let custom = snapshot.custom
        let customBases = Set(custom.map(\.base))
        let entries = GitHubProxyEntry.sorted(
            (snapshot.stored ?? builtInEntries)
                .filter { !customBases.contains($0.base) })
        let currentBase = snapshot.currentBase
        let currentIsDirect = snapshot.currentIsDirect
        let autoRotate = snapshot.autoRotate
        let available = entries.filter { $0.reachable != false }
        let availableCustom = custom.filter { $0.reachable != false }

        // Order: current first, then the fetched list,
        // then custom mirrors, direct last (manual direct
        // puts direct first). Custom mirrors survive list
        // refreshes and join as fallback (Ann 2026-12-24).
        var ordered: [GitHubProxyEntry] = []
        if !(currentIsDirect && !autoRotate), let currentBase
        {
            let current = (entries + custom).first(where: { $0.base == currentBase })
                ?? GitHubProxyEntry(base: currentBase, pathPrefix: "https://github.com")
            // Auto mode skips a current mirror already
            // known unreachable; a manual pick is tried
            // first and falls back through the list.
            if !autoRotate || current.reachable != false
            {
                ordered.append(current)
            }
        }
        for entry in available + availableCustom
        where !ordered.contains(where: { $0.base == entry.base })
        {
            ordered.append(entry)
        }

        var plan = ordered.compactMap { entry -> GitHubProxyCandidate? in
            guard let proxied = entry.proxiedURL(for: url) else { return nil }
            return GitHubProxyCandidate(base: entry.base, url: proxied)
        }
        let direct = GitHubProxyCandidate(base: nil, url: url)
        if currentIsDirect && !autoRotate
        {
            plan.insert(direct, at: 0)
        }
        else
        {
            plan.append(direct)
        }
        return plan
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
        if manager.currentIsDirect
        {
            return "直连"
        }
        guard let entry = manager.currentEntry else
        {
            return "未选择，下载时自动选"
        }
        return ([entry.name] + detailParts(for: entry)).joined(separator: " · ")
    }
}

/// Name/speed/latency parts shared by the row and list.
private func detailParts(for entry: GitHubProxyEntry) -> [String]
{
    var parts: [String] = []
    if let speed = entry.speedMBs
    {
        parts.append(String(format: "%.1f MB/s", speed))
    }
    if let ping = entry.pingMs ?? entry.latencyMs
    {
        parts.append("\(ping) ms")
    }
    return parts
}

/// All mirrors, auto-rotate switch on the first row.
struct GitHubProxyListView: View
{
    @ObservedObject var manager = GitHubProxyManager.shared
    @State private var editingEntry: GitHubProxyEntry?
    @State private var showingEditor = false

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
                Text("手动选择镜像后，自动轮换会关闭。下载连不上或卡住时，按列表顺序自动换下一个，最后直连。")
            }

            Section
            {
                SwiftUI.Button
                {
                    manager.selectDirectManually()
                } label: {
                    HStack
                    {
                        checkmark(visible: manager.currentIsDirect)
                        Text("直连")
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                }

                ForEach(manager.entries)
                { entry in
                    SwiftUI.Button
                    {
                        manager.selectManually(entry)
                    } label: {
                        HStack
                        {
                            checkmark(visible: !manager.currentIsDirect
                                      && entry.base == manager.currentBase)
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

            Section("自定义镜像")
            {
                ForEach(manager.customEntries)
                { entry in
                    SwiftUI.Button
                    {
                        manager.selectManually(entry)
                    } label: {
                        HStack
                        {
                            checkmark(visible: !manager.currentIsDirect
                                      && entry.base == manager.currentBase)
                            VStack(alignment: .leading, spacing: 2)
                            {
                                HStack(spacing: 6)
                                {
                                    Text(entry.name)
                                        .foregroundStyle(entry.reachable == false ? .secondary : .primary)
                                    Text("自定义")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                }
                                Text(entry.base)
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text(detail(for: entry))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    .swipeActions(edge: .trailing)
                    {
                        SwiftUI.Button(role: .destructive)
                        {
                            manager.deleteCustomMirror(entry)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        SwiftUI.Button
                        {
                            editingEntry = entry
                            showingEditor = true
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        .tint(.orange)
                    }
                    .contextMenu
                    {
                        SwiftUI.Button
                        {
                            editingEntry = entry
                            showingEditor = true
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        SwiftUI.Button(role: .destructive)
                        {
                            manager.deleteCustomMirror(entry)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }

                SwiftUI.Button
                {
                    editingEntry = nil
                    showingEditor = true
                } label: {
                    Label("添加自定义镜像", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showingEditor)
        {
            GitHubProxyCustomEditor(entry: editingEntry)
        }
        .navigationTitle("GitHub镜像")
        .onAppear { manager.refreshFromDefaults() }

        .onReceive(NotificationCenter.default.publisher(for: GitHubProxyManager.currentBaseDidChange))
        { _ in
            manager.refreshFromDefaults()
        }
    }

    private func checkmark(visible: Bool) -> some View
    {
        Image(systemName: "checkmark")
            .foregroundColor(.accentColor)
            .opacity(visible ? 1 : 0)

    }

    private func detail(for entry: GitHubProxyEntry) -> String
    {
        if entry.reachable == false
        {
            return "暂不可用"
        }
        return detailParts(for: entry).joined(separator: " · ")
    }
}


/// Add/edit sheet for a custom mirror.
struct GitHubProxyCustomEditor: View
{
    @ObservedObject var manager = GitHubProxyManager.shared
    @Environment(\.dismiss) private var dismiss

    var entry: GitHubProxyEntry?

    @State private var name = ""
    @State private var address = ""
    @State private var errorMessage: String?

    var body: some View
    {
        NavigationView
        {
            Form
            {
                Section
                {
                    TextField("名称", text: $name)
                    TextField("地址，如 git.example.com", text: $address)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text("地址会自动补 https:// 和末尾的 /。名称留空会用域名。")
                }
            }
            .navigationTitle(entry == nil ? "添加自定义镜像" : "编辑自定义镜像")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar
            {
                ToolbarItem(placement: .cancellationAction)
                {
                    SwiftUI.Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction)
                {
                    SwiftUI.Button("保存")
                    {
                        if let error = manager.saveCustomMirror(
                            name: name, address: address,
                            replacing: entry?.base)
                        {
                            errorMessage = error
                        }
                        else
                        {
                            dismiss()
                        }
                    }
                }
            }
            .alert("无法保存", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            ))
            {
                SwiftUI.Button("好", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear
            {
                if let entry
                {
                    name = entry.customName ?? ""
                    address = entry.base
                }
            }
        }
    }
}
