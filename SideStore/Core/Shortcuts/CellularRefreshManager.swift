//
//  CellularRefreshManager.swift
//  SideStore
//
//  Created by Magesh K on 4/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit
import Minimuxer

/// Ann (2026-12-26): whoever opens the loopback after
/// the self-reinstall metadata was staged (fallback at
/// the install step, cellular 关蜂窝 branch) records it
/// there immediately — the install kills this process,
/// so a flag written only before the transfer would
/// miss a loopback opened during the install itself
/// and the next launch would never close it.
func markStagedSelfReinstallLoopbackStarted() {
    guard let appGroup = Bundle.main.altstoreAppGroup,
          let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    else { return }
    let jsonURL = containerURL.appendingPathComponent("StagedSelfReinstall.json")
    guard let data = try? Data(contentsOf: jsonURL),
          var dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
          dict["loopbackStartedByPipeline"] as? Bool != true
    else { return }
    dict["loopbackStartedByPipeline"] = true
    dict["loopbackStagedAt"] = Date().timeIntervalSince1970
    if let finalData = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
        try? finalData.write(to: jsonURL)
        debugLog("[CellularRefreshManager] Staged self-reinstall loopback flag updated.")
    }
}

/// Outcome of waiting for a shortcuts:// jump.
enum ShortcutReturn {
    /// App resigned and came back: branch finished.
    case returned
    /// App never resigned: branch ran without a
    /// foreground trip, or never started. Caller
    /// settles and lets its own verify decide.
    case noTrip
    /// App resigned and has not come back within the
    /// timeout: branch may still be running. Caller
    /// must not send handshakes or jump the next
    /// branch on top of it.
    case timedOutInBackground
}

/// Wait for a shortcuts:// jump to finish and come
/// back: opening the URL only foregrounds Shortcuts,
/// it does not wait for the branch to run — Ann's
/// branches end by opening LiveContainer again, so
/// the branch is done when this app becomes active
/// again after having resigned. A nil timeout waits
/// until the return (or cancellation) however long
/// the branch takes; the app is in the background
/// meanwhile, so proceeding early would only race
/// a half-finished branch. Needs proper testing
/// on device.
func waitForShortcutReturn(timeout: TimeInterval?) async -> ShortcutReturn {
    let deadline = timeout.map { Date().addingTimeInterval($0) }
    // Phase 1: wait for the app to resign active.
    let resignDeadline = min(deadline ?? .distantFuture, Date().addingTimeInterval(2))
    var resigned = await MainActor.run { UIApplication.shared.applicationState != .active }
    while !resigned, Date() < resignDeadline, !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 100_000_000)
        resigned = await MainActor.run { UIApplication.shared.applicationState != .active }
    }
    guard resigned else {
        debugLog("[CellularRefreshManager] 快捷指令跳转未见切后台，按已返回处理")
        return .noTrip
    }
    // Phase 2: wait for the branch to bring us back.
    while !Task.isCancelled {
        if await MainActor.run(body: { UIApplication.shared.applicationState == .active }) {
            debugLog("[CellularRefreshManager] 快捷指令支路已返回前台")
            return .returned
        }
        if let deadline, Date() >= deadline { break }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    debugLog("[CellularRefreshManager] 等快捷指令返回前台超时")
    return .timedOutInBackground
}

public final class CellularRefreshManager: @unchecked Sendable {
    public static let shared = CellularRefreshManager()

    private let lock = NSLock()
    private var cachedDidTurnOffData = false
    private var didTurnOffData: Bool {
        get { lock.withLock { cachedDidTurnOffData } }
        set { lock.withLock { cachedDidTurnOffData = newValue } }
    }

    /// Persisted mirror of didTurnOffData (UserDefaults, survives restarts).
    /// Set whenever data is turned off for a cellular refresh, cleared only
    /// when it is restored. If a run dies with data off, the in-memory flag
    /// is lost but this one remains, so the next launch / next Begin can
    /// recover instead of leaving data off forever.
    private var persistedDataTurnedOff: Bool {
        get { UserDefaults.standard.cellularRefreshDataTurnedOff }
        set { UserDefaults.standard.cellularRefreshDataTurnedOff = newValue }
    }

    /// Set when a turn-on failed because the app was backgrounded (open
    /// returned false). The next activation retries the restore once, so
    /// data is not left off forever after a refresh that completed while
    /// the Shortcuts app was in the foreground.
    private var cachedForegroundRestorePending = false
    private var foregroundRestorePending: Bool {
        get { lock.withLock { cachedForegroundRestorePending } }
        set { lock.withLock { cachedForegroundRestorePending = newValue } }
    }

    /// One-shot foreground retry: a turn-on that fails while backgrounded
    /// cannot be retried immediately (open keeps failing), so remember to
    /// retry once when the app becomes active again. The observer is
    /// installed once for the singleton's lifetime and no-ops unless a
    /// restore is pending, so there is nothing to tear down.
    private func scheduleForegroundRestore() {
        foregroundRestorePending = true
        debugLog("[CellularRefreshManager] Turn-on failed while backgrounded; will retry once when the app becomes active.")
    }

    private func handleDidBecomeActive() {
        guard foregroundRestorePending else { return }
        foregroundRestorePending = false
        debugLog("[CellularRefreshManager] App became active; retrying the pending cellular-data restore.")
        Task { _ = await self.turnOnDataIfNeeded(includePersisted: true) }
    }

    /// Best-effort recovery: if a previous run died with cellular data off,
    /// turn it back on once. Safe to call at launch or before Begin; no-ops
    /// when nothing was left off.
    @discardableResult
    public func restoreDataIfLeftOff() async -> Bool {
        guard persistedDataTurnedOff else { return false }
        debugLog("[CellularRefreshManager] Previous run left cellular data off; restoring once.")
        return await turnOnDataIfNeeded(includePersisted: true)
    }

    /// Loopback-only readiness probe (no network check): is the minimuxer
    /// endpoint reachable over the loopback right now? Used to fail fast
    /// before installing profiles when the loopback has dropped.
    ///
    /// TCP-level probe, NOT the full `isReady`: `isReady` also runs a live
    /// UDID handshake (lockdownd connect + start session + GetValue), and
    /// on cellular that handshake flakes for seconds at a time even while
    /// the bare TCP probe to the same peer succeeds (the health page
    /// banner shows the same FetchUDID failure while Ping says reachable).
    /// Gating the install on `isReady` therefore failed refreshes that
    /// would have succeeded — the install itself only needs a TCP socket
    /// (its own retry covers a flaky first connect). So the gate
    /// accepts either a full `isReady` success or a TCP-reachable peer;
    /// a genuinely unreachable peer still fails fast after `timeout`.
    public func isLoopbackReady(timeout: TimeInterval = 2.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        debugLog("[CellularRefreshManager] Probing loopback reachability (TCP) before install (timeout: \(timeout)s)...")
        while Date() < deadline {
            await minimuxer.network.refreshEndpoint()
            // The tunnel-peer binding lands on the MainActor (Task hop
            // in bindConnectionConfig), so on a cold start the first
            // iteration can read a still-nil tunnelPeerIp and skip the
            // TCP fallback even though the peer was just discovered.
            // Yield to the MainActor once so the binding is applied
            // before the peer is read; without this the first round
            // lags one iteration (200 ms) behind.
            await MainActor.run { }
            // Fast path: fully ready (TCP probe + UDID handshake).
            if case .success(true) = await minimuxer.core.isReady(withNetworkCheck: false) {
                debugLog("[CellularRefreshManager] Loopback ready (isReady).")
                return true
            }
            // Fallback: the UDID handshake flaked, but the peer answers
            // a TCP probe, so the install can proceed.
            if let targetIp = effectiveLoopbackPeerIp(),
               minimuxer.core.testDeviceConnection(ifaddr: targetIp) {
                debugLog("[CellularRefreshManager] Loopback reachable via TCP probe to \(targetIp) (isReady UDID handshake failed); proceeding.")
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        debugLog("[CellularRefreshManager] Timed out waiting for loopback to become reachable.")
        return false
    }

    /// The loopback peer the install will actually use: the user-pinned
    /// override when one is set (override-exclusive, same as minimuxer's
    /// cache-first fast path — an unreachable override is never silently
    /// replaced by the discovered peer), otherwise the auto-discovered
    /// tunnel peer. Nil when no peer is known yet; the TCP fallback is
    /// then skipped and the gate behaves as before (isReady only).
    private func effectiveLoopbackPeerIp() -> String? {
        let override = ConnectionConfig.shared.overrideTunnelPeerIp.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty {
            return override
        }
        if let peer = ConnectionConfig.shared.tunnelPeerIp, !peer.isEmpty {
            return peer
        }
        return nil
    }

    private init() {
        // Retry a failed turn-on once when the app returns to the
        // foreground. (open fails while backgrounded, so a post-install
        // turn-on that runs while Shortcuts is in front would otherwise
        // leave data off with no retry.) The handler no-ops unless a
        // restore was scheduled, so the observer can stay installed.
        // (The token is intentionally discarded: the singleton lives for
        // the app's lifetime and the handler no-ops unless a restore is
        // pending, so there is nothing to tear down.)
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleDidBecomeActive()
        }
    }

    public var isSupported: Bool {
        #if os(tvOS)
        return false
        #else
        return true
        #endif
    }

    public var isEnabled: Bool {
        return UserDefaults.standard.isCellularRefreshEnabled
    }

    public var isCellularMode: Bool {
        guard isSupported && isEnabled else { return false }
        return !minimuxer.network.isWifiSatisfied
    }

    /// Direct in-app cellular refresh: true when the user pinned a
    /// loopback peer in Connection Config (overrideTunnelPeerIp,
    /// non-empty after trim) and that peer is currently reachable.
    /// With a pinned reachable peer the loopback works with cellular
    /// data left on, so the data toggle (the Shortcuts jump) can be
    /// skipped and the refresh runs directly in-app. The signal is the
    /// same published reachable state Connection Config renders, so
    /// the UI and this decision can never disagree.
    public var directRefreshOverrideActive: Bool {
        let override = ConnectionConfig.shared.overrideTunnelPeerIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !override.isEmpty else { return false }
        return ConnectionConfig.shared.overrideTunnelPeerReachable
    }

    /// 「检查续签网络」专用：在判定「没有 Wi-Fi」之前，先给网络监听器
    /// 留一小段送达时间。minimuxer 的 isWifiSatisfied 是同步读路径快照，
    /// 冷进程里监听器刚启动、首份路径还没送到时快照为空，会把明明
    /// 连着的 Wi-Fi 误判成没有（真机反馈：Wi-Fi 下偶尔误走蜂窝工作流）。
    /// 这里每 0.2 秒复查一次、最多等 2 秒：等到 Wi-Fi 出现立刻定案
    /// 「不需要」；等满仍没有，才按蜂窝模式回答。已在 Wi-Fi 或功能
    /// 未启用时不等待、立即回答。同步版 isCellularMode 语义不变，管线
    /// 等其他读取方不受影响。
    public func requiresCellularRenewal() async -> Bool {
        guard isSupported && isEnabled else { return false }
        if minimuxer.network.isWifiSatisfied { return false }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if minimuxer.network.isWifiSatisfied { return false }
        }
        return isCellularMode
    }

    public func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.isCellularRefreshEnabled = enabled
    }

    public static func sanitizeShortcutName(_ name: String, fallback: String = "") -> String {
        var sanitized = name.components(separatedBy: .controlCharacters).joined()
        sanitized = sanitized.replacingOccurrences(of: "\n", with: "")
        sanitized = sanitized.replacingOccurrences(of: "\r", with: "")
        sanitized = sanitized.replacingOccurrences(of: "/", with: "")
        sanitized = sanitized.replacingOccurrences(of: ":", with: "")
        sanitized = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.count > 100 {
            sanitized = String(sanitized.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return sanitized.isEmpty ? fallback : sanitized
    }

    /// Ann (2026-12-11): one shortcut （蜂窝回环控制） handles
    /// loopback on/off and cellular on/off; the action is
    /// passed as text input （开回环/关回环/关蜂窝/开蜂窝）.
    public var cellularLoopbackShortcutName: String {
        let raw = UserDefaults.standard.cellularLoopbackShortcutName
        return Self.sanitizeShortcutName(raw, fallback: AppConstants.Shortcuts.defaultCellularLoopbackShortcutName)
    }

    public func setCellularLoopbackShortcutName(_ name: String) {
        let sanitized = Self.sanitizeShortcutName(name, fallback: AppConstants.Shortcuts.defaultCellularLoopbackShortcutName)
        UserDefaults.standard.cellularLoopbackShortcutName = sanitized
    }

    public func shortcutURL(input: String) -> URL {
        let name = cellularLoopbackShortcutName
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: input),
        ]
        let fallback = AppConstants.Shortcuts.defaultCellularLoopbackShortcutName
        return components.url ?? URL(string: "shortcuts://run-shortcut?name=\(fallback.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? fallback)&input=text&text=\(input.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? input)")!
    }

    @MainActor
    private func openShortcut(url: URL) async -> Bool {
        debugLog("[CellularRefreshManager] Opening shortcut URL: \(url.absoluteString)")
        let success = await UIApplication.shared.open(url)
        debugLog("[CellularRefreshManager] Shortcut URL open completed with success: \(success)")
        return success
    }

    @discardableResult
    private func turnOffData() async -> Bool {
        let url = shortcutURL(input: "关蜂窝")
        debugLog("[CellularRefreshManager] Executing cellular/loopback shortcut with input 关蜂窝 (URL: \(url.absoluteString))...")
        let success = await openShortcut(url: url)
        debugLog("[CellularRefreshManager] 关蜂窝 shortcut finished execution.")
        return success
    }

    @discardableResult
    private func turnOnData() async -> Bool {
        let url = shortcutURL(input: "开蜂窝")
        debugLog("[CellularRefreshManager] Executing cellular/loopback shortcut with input 开蜂窝 (URL: \(url.absoluteString))...")
        let success = await openShortcut(url: url)
        debugLog("[CellularRefreshManager] 开蜂窝 shortcut finished execution.")
        return success
    }

    public var turnOffDataBaseDelayOverride: TimeInterval? {
        guard let value = UserDefaults.standard.object(forKey: "turnOffDataBaseDelayOverride") as? Double else {
            return nil
        }
        return max(0, value)
    }

    public var turnOnDataBaseDelayOverride: TimeInterval? {
        guard let value = UserDefaults.standard.object(forKey: "turnOnDataBaseDelayOverride") as? Double else {
            return nil
        }
        return max(0, value)
    }

    public func setTurnOffDataBaseDelayOverride(_ delay: TimeInterval?) {
        if let delay = delay {
            UserDefaults.standard.set(max(0, delay), forKey: "turnOffDataBaseDelayOverride")
        } else {
            UserDefaults.standard.removeObject(forKey: "turnOffDataBaseDelayOverride")
        }
    }

    public func setTurnOnDataBaseDelayOverride(_ delay: TimeInterval?) {
        if let delay = delay {
            UserDefaults.standard.set(max(0, delay), forKey: "turnOnDataBaseDelayOverride")
        } else {
            UserDefaults.standard.removeObject(forKey: "turnOnDataBaseDelayOverride")
        }
    }

    public func resetToDefaults() {
        setCellularLoopbackShortcutName(AppConstants.Shortcuts.defaultCellularLoopbackShortcutName)
        setTurnOffDataBaseDelayOverride(nil)
        setTurnOnDataBaseDelayOverride(nil)
    }

    private func sleep(baseDelay: TimeInterval, addOnDelay: TimeInterval = 0) async {
        let totalDelay = baseDelay + addOnDelay
        guard totalDelay > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(totalDelay * 1_000_000_000))
    }

    // Internal rather than private: RefreshAppOperation's profile-install
    // retry (Ann's fork, 2026-12-06) waits on this same probe loop.
    func waitForMinimuxerReady(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        debugLog("[CellularRefreshManager] Waiting for minimuxer endpoint to become ready (timeout: \(timeout)s)...")
        while Date() < deadline {
            await minimuxer.network.refreshEndpoint()
            if case .success(true) = await minimuxer.core.isReady(withNetworkCheck: false) {
                debugLog("[CellularRefreshManager] Minimuxer is ready.")
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        debugLog("[CellularRefreshManager] Timed out waiting for minimuxer to become ready.")
        return false
    }

    // public apis
    @discardableResult
    public func turnOffDataIfNeeded(addOnDelay: TimeInterval = 0) async -> Bool {
        guard isSupported && isEnabled else { return false }
        guard !didTurnOffData else { return false }
        // Ann (2026-12-25): direct mode live (Wi-Fi or
        // hotspot bridge) needs no data toggle; turning
        // cellular data off would kill the hotspot
        // bridge the direct connection rides on.
        guard !DirectLockdown.isActive else {
            debugLog("[CellularRefreshManager] Direct mode live, skipping turnOff shortcut.")
            return false
        }

        // If Wi-Fi is active, skip running cellular toggle shortcuts
        guard !minimuxer.network.isWifiSatisfied else {
            debugLog("[CellularRefreshManager] Wi-Fi is active, skipping turnOff shortcut.")
            return false
        }

        // Ann (2026-12-26): direct is decided at the
        // device step, not here. It may still work (the
        // flowchart head passes): skip the data toggle —
        // turning data off would kill the hotspot bridge
        // direct rides on — and let directOrLoopback
        // fall back here (force path below, since direct
        // is then marked unavailable this operation).
        if DirectLockdown.mayUseDirect {
            debugLog("[CellularRefreshManager] Direct may work at the device step, skipping turnOff shortcut.")
            return false
        }

        // 工作流模式（阶段 2）：有进行中的工作流会话时，不打开链接喊
        // 快捷指令，改为向协调员登记期望（关）并挂起，等工头用「下一步」
        // 确认。等不到确认就回退到下面原有的打开链接办法，绝不无限等；
        // 没有会话时行为与旧版完全一致。
        if #available(iOS 17.0, tvOS 17.0, *), CellularWorkflowCoordinator.shared.hasActiveSession
        {
            let outcome = await CellularWorkflowCoordinator.shared.requestToggleAndWait(desired: false)
            switch outcome
            {
            case .confirmed:
                didTurnOffData = true
                persistedDataTurnedOff = true
                markStagedSelfReinstallLoopbackStarted()
                let effectiveBaseDelay = turnOffDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOffDataBaseDelay
                await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
                return true

            case .cancelled:
                // 任务被取消：不假装关成功，直接返回。管线自身的取消
                // 检查会把流程带回 PipelineRunner 的收尾路径，
                // 那里还会再调一次 turnOnDataIfNeeded 恢复数据。
                debugLog("[CellularRefreshManager] Workflow turn-off wait cancelled, returning without toggling.")
                return false

            case .timedOut:
                debugLog("[CellularRefreshManager] Workflow turn-off confirmation timed out, falling back to shortcut URL.")

            case .noSession:
                break
            }
        }

        // Direct in-app cellular refresh: when the user pinned a
        // loopback peer (override set and currently reachable), the
        // loopback works with data left on, so there is no need to
        // jump to Shortcuts to turn data off — refresh directly
        // in-app. Only the in-app path: an active four-step workflow
        // session keeps its toggle steps unchanged (the shortcut owns
        // the toggle there), so this never fires while a session runs.
        if #available(iOS 17.0, tvOS 17.0, *), !CellularWorkflowCoordinator.shared.hasActiveSession, self.directRefreshOverrideActive {
            debugLog("[CellularRefreshManager] Override peer set and reachable, skipping turnOff shortcut (direct in-app cellular refresh).")
            return false
        }

        let success = await turnOffData()
        if success {
            didTurnOffData = true
            persistedDataTurnedOff = true
            markStagedSelfReinstallLoopbackStarted()
            // 关蜂窝 is one jump doing both actions
            // (Enable LocalDevVPN, then cellular data
            // off) and ends by opening this app again:
            // wait for that return so the branch is
            // actually finished, then settle. No
            // readiness polling here — polling isReady
            // every 200 ms stacked a fetchUDID per round
            // (device log 2026-12-26 16:20, ten
            // BrokenPipe handshakes) and left stale
            // requests for the real verify to trip on.
            // The device step verifies with one fresh
            // handshake instead (ensureLoopbackHandshake).
            _ = await waitForShortcutReturn(timeout: nil)
            let effectiveBaseDelay = turnOffDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOffDataBaseDelay
            await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
        }
        return success
    }

    @discardableResult
    public func turnOnDataIfNeeded(addOnDelay: TimeInterval = 0, includePersisted: Bool = false) async -> Bool {
        // Per-operation cleanup (default): only restore when THIS run
        // turned data off. A previous run's leftover (persisted flag) must
        // not make a new refresh turn data ON before its own batch install
        // — that races with the batch's turn-off and can leave data on (or
        // toggling) during the profile install, breaking the loopback
        // (InvalidVPN early eof). Leftover recovery is
        // restoreDataIfLeftOff()'s job (boot + the foreground retry),
        // which passes includePersisted: true.
        let needsRestore = didTurnOffData || (includePersisted && persistedDataTurnedOff)
        guard needsRestore else { return false }
        // Cleanup order: close the loopback we started
        // before restoring data — Ann's 关回环 branch
        // stops Surge and her 开蜂窝 branch restarts it,
        // so the reverse order left Surge off.
        await LocalDevVPNLoopbackManager.shared.endIfNeeded()

        // 工作流模式（阶段 2）：同 turnOffDataIfNeeded，登记期望（开）
        // 并挂起等工头确认。但正在取消收尾时不挂起——直接落到下面
        // 打开链接的老办法，尽快把数据恢复，兜底优先。
        if #available(iOS 17.0, tvOS 17.0, *), CellularWorkflowCoordinator.shared.hasActiveSession, !Task.isCancelled
        {
            let outcome = await CellularWorkflowCoordinator.shared.requestToggleAndWait(desired: true)
            switch outcome
            {
            case .confirmed:
                didTurnOffData = false
                persistedDataTurnedOff = false
                let effectiveBaseDelay = turnOnDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOnDataBaseDelay
                await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
                return true

            case .timedOut:
                debugLog("[CellularRefreshManager] Workflow turn-on confirmation timed out, falling back to shortcut URL.")

            case .cancelled, .noSession:
                break
            }
        }

        let success = await turnOnData()
        if success {
            didTurnOffData = false
            persistedDataTurnedOff = false
        } else {
            // The open failed, almost always because the app is
            // backgrounded (Shortcuts is in front after the 关蜂窝 jump). Do
            // not leave data off silently: retry once when the app becomes
            // active again. The persisted flag stays set until the retry
            // succeeds, so a later boot can also recover it.
            scheduleForegroundRestore()
        }
        let effectiveBaseDelay = turnOnDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOnDataBaseDelay
        await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
        return success
    }
}

/// Ann's fork: the renewal-completion notifications'
/// user preference （设置 → 高级设置 → 续签通知， Ann
/// 2026-12-05). One value governs both senders — the
/// workflow coordinator's completion notice and the
/// legacy background-refresh operation's finished
/// notice — and each consults it right before posting.
enum RenewalNotificationMode: String
{
    case off
    case on
    case failuresOnly

    static let userDefaultsKey = "vaeann.renewalNotificationMode"

    static var current: RenewalNotificationMode
    {
        guard let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
              let mode = RenewalNotificationMode(rawValue: raw)
        else { return .on }
        return mode
    }

    /// Whether a notice with this outcome may post:
    /// success and empty-list notices are not failures;
    /// partial and total failures are.
    func allows(isFailure: Bool) -> Bool
    {
        switch self
        {
        case .off: return false
        case .on: return true
        case .failuresOnly: return isFailure
        }
    }
}

/// Ann's fork (2026-12-11): auto-toggle the LocalDevVPN
/// loopback around pipeline work (refresh / install).
/// When the setting is on, PipelineRunner calls
/// beginIfNeeded() before its readiness gate: if no
/// 10.7.0.x tunnel is up, the turn-on shortcut is run
/// (shortcuts:// jump, same mechanism as the cellular
/// data toggle) and the interface list is polled for
/// up to 15 s; a timeout fails the operation instead
/// of marching on without a loopback. Both jumps run
/// the single 蜂窝回环控制 shortcut with text input
/// （开回环 / 关回环）. endIfNeeded() runs it, but only when this
/// manager started the tunnel — a loopback the user
/// opened by hand is left alone. Setting off: both
/// calls no-op and behaviour is exactly as before.
/// The cellular data toggle above is untouched.
public final class LocalDevVPNLoopbackManager: @unchecked Sendable {
    public static let shared = LocalDevVPNLoopbackManager()

    private let lock = NSLock()
    private var cachedDidStartLoopback = false
    /// Readable so a self-reinstall can record in its
    /// staged metadata whether the pipeline (not the
    /// user by hand) started the tunnel — see
    /// endAfterSelfReinstallIfNeeded().
    public private(set) var didStartLoopback: Bool {
        get { lock.withLock { cachedDidStartLoopback } }
        set { lock.withLock { cachedDidStartLoopback = newValue } }
    }

    private init() {}

    @MainActor
    private func openShortcut(url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }

    public var isEnabled: Bool {
        #if os(tvOS)
        return false
        #else
        return UserDefaults.standard.isLocalDevVPNLoopbackEnabled
        #endif
    }

    /// A real loopback tunnel carries a 10.7.0.x
    /// interface address (LocalDevVPN / StosVPN);
    /// proxy tunnels sit on 198.18.0.1 instead.
    public var isLoopbackTunnelUp: Bool {
        minimuxer.network.activeInterfaces.contains { $0.ip.hasPrefix("10.7.") }
    }

    /// Returns true when this call started the tunnel
    /// (so the caller must end it). Throws when the
    /// tunnel does not appear within the timeout.
    @discardableResult
    public func beginIfNeeded(timeout: TimeInterval = 15) async throws -> Bool {
        guard isEnabled else { return false }
        guard !didStartLoopback else { return false }
        // Ann (2026-12-26): direct is decided at the
        // device step, not here. It may still work:
        // do not open the loopback yet. If direct fails
        // there, loopbackAfterDirect calls back in with
        // direct marked unavailable, and this opens it.
        if DirectLockdown.mayUseDirect {
            debugLog("[LocalDevVPNLoopback] Direct may work at the device step; not opening loopback yet.")
            return false
        }
        if isLoopbackTunnelUp {
            debugLog("[LocalDevVPNLoopback] Tunnel already up; leaving it as-is.")
            return false
        }
        // Ann (2026-12-11): a proxy loopback (e.g.
        // Surge reflect) has no 10.7. interface but
        // already carries the connection — verify by
        // really connecting before jumping.
        if minimuxer.network.isUTunAvailable, await verifyLoopback(fresh: true) {
            debugLog("[LocalDevVPNLoopback] Proxy loopback verified; leaving it as-is.")
            return false
        }
        return try await runTurnOnShortcut(timeout: timeout)
    }

    /// Ann (2026-12-26): the tunnel interface being up
    /// does not prove the loopback carries lockdownd —
    /// device log 11:39: pure cellular, hotspot switch
    /// off, 关蜂窝 ran, 10.7 interface up and TCP to
    /// 10.7.0.1 reachable, yet every lockdownd session
    /// died early-eof / BrokenPipe (a proxy tunnel
    /// still capturing 10.7.0.1 answers TCP and drops
    /// the handshake). beginIfNeeded saw the interface
    /// and never jumped 开回环, the branch that sets
    /// the loopback up properly. When the handshake
    /// verify fails, run that branch once anyway, even
    /// with the interface already up. Returns true
    /// only when this call started a tunnel that was
    /// not already up; a tunnel the user opened by
    /// hand is jumped for repair but never claimed,
    /// so the end of the operation does not close it.
    @discardableResult
    public func beginForced(timeout: TimeInterval = 15) async throws -> Bool {
        guard isEnabled else { return false }
        debugLog("[LocalDevVPNLoopback] Loopback handshake failed with tunnel up; running 开回环 anyway.")
        return try await runTurnOnShortcut(timeout: timeout)
    }

    private func runTurnOnShortcut(timeout: TimeInterval) async throws -> Bool {
        // Record ownership before the jump: a tunnel
        // already up was opened by hand (or by an
        // earlier step that already claimed it), and
        // this jump — the beginForced repair — must
        // not claim it. Claiming it would set
        // didStartLoopback and the staged self-reinstall
        // flag, and the end of the operation would
        // close the user's loopback.
        let wasAlreadyUp = isLoopbackTunnelUp
        let wasUTunUp = minimuxer.network.isUTunAvailable
        // The timeout covers the jump itself, not just
        // the poll after it, so callers sharing one
        // total budget are not charged twice.
        let deadline = Date().addingTimeInterval(timeout)
        let url = CellularRefreshManager.shared.shortcutURL(input: "开回环")
        debugLog("[LocalDevVPNLoopback] Executing cellular/loopback shortcut with input 开回环...")
        let opened = await openShortcut(url: url)
        guard opened else {
            throw OperationError.invalidVPN(reason: NSLocalizedString("Could not open the LocalDevVPN turn-on shortcut. Check the shortcut name in Settings.", comment: ""))
        }
        // Opening the URL does not wait for the branch:
        // when the tunnel was already up this used to
        // return in the same second, before Enable
        // LocalDevVPN had even run (device log
        // 2026-12-26 16:20:22), and the caller then
        // verified against a half-finished repair.
        // Wait for the branch to come back to the
        // foreground first, whatever the tunnel state.
        let shortcutReturn = await waitForShortcutReturn(timeout: max(0, deadline.timeIntervalSinceNow))
        if shortcutReturn == .timedOutInBackground {
            // Branch may still be running in Shortcuts:
            // do not judge the tunnel or jump anything
            // else on top of it.
            throw OperationError.invalidVPN(reason: NSLocalizedString("The LocalDevVPN turn-on shortcut did not return. Check the shortcut name in Settings.", comment: ""))
        }
        // The return wait must not eat the whole
        // budget: the tunnel gets its own poll window
        // after the branch is back.
        let tunnelDeadline = max(deadline, Date().addingTimeInterval(5))
        var lastProxyVerify = Date.distantPast
        while true {
            // 10.7 tunnel, or a proxy loopback (utun
            // with a fresh handshake answering) — the
            // same acceptance beginIfNeeded uses, so a
            // repair that brought a proxy loopback up
            // is not reported as never started. Proxy
            // verifies are spaced, never per poll round.
            let tunnelUp = isLoopbackTunnelUp
            var loopbackUp = tunnelUp
            if !loopbackUp, minimuxer.network.isUTunAvailable,
               Date().timeIntervalSince(lastProxyVerify) > 2 {
                lastProxyVerify = Date()
                loopbackUp = await verifyLoopback(timeout: 2, fresh: true)
            }
            if loopbackUp {
                // Let the tunnel settle before the
                // caller sends its fresh handshake.
                try? await Task.sleep(nanoseconds: 800_000_000)
                // Ownership only for what this jump
                // actually started: a 10.7 tunnel that
                // replaced a proxy utun is ours to close.
                if tunnelUp ? wasAlreadyUp : wasUTunUp {
                    debugLog("[LocalDevVPNLoopback] Tunnel was already up; leaving ownership as-is.")
                    return false
                }
                didStartLoopback = true
                markStagedSelfReinstallLoopbackStarted()
                debugLog("[LocalDevVPNLoopback] Tunnel is up.")
                return true
            }
            if Task.isCancelled { throw CancellationError() }
            guard Date() < tunnelDeadline else { break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        throw OperationError.invalidVPN(reason: NSLocalizedString("LocalDevVPN loopback did not start in time. Check the turn-on shortcut.", comment: ""))
    }

    public func endIfNeeded() async {
        guard didStartLoopback else { return }
        didStartLoopback = false
        await runTurnOffShortcut()
    }

    /// Ann's fork (2026-12-12): a self-reinstall kills
    /// this process mid-install, so the pipeline's
    /// endIfNeeded() never runs and the loopback the
    /// pipeline started stays on (her 关回环 branch
    /// also restarts Surge, so Surge never came back).
    /// The staged self-reinstall metadata records
    /// whether the pipeline started the tunnel; on the
    /// next launch, once the reinstall is confirmed,
    /// AppDelegate calls this to run the turn-off
    /// shortcut the dead process could not. Only the
    /// self-reinstall line: every other operation
    /// still ends through endIfNeeded() as before, and
    /// a tunnel opened by hand is still left alone
    /// (its staged flag is false). Needs proper
    /// testing on device.
    /// Returns true when the turn-off ran (or there is
    /// nothing left to do); false when it was deferred
    /// or failed, so the caller keeps the staged
    /// metadata and the next launch retries — bounded
    /// by the staged timestamp's expiry there.
    @discardableResult
    public func endAfterSelfReinstallIfNeeded() async -> Bool {
        guard isEnabled else { return false }
        // Opening a shortcuts:// URL needs the app in
        // the foreground. Reconcile runs early in boot,
        // possibly before the scene is active, so wait
        // briefly for it; a purely background launch
        // must not yank the user into Shortcuts.
        let deadline = Date().addingTimeInterval(15)
        while await applicationState() != .active {
            guard Date() < deadline else {
                debugLog("[LocalDevVPNLoopback] Self-reinstall turn-off deferred: app never became active; will retry next launch.")
                return false
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        // A fresh operation may already be running in
        // this process (user tapped refresh right after
        // launch): it is using the tunnel — or started
        // it itself (didStartLoopback) and will end it
        // through endIfNeeded(). Turning off now would
        // cut it mid-flight, so wait briefly for idle,
        // then defer to the next launch if still busy.
        let idleDeadline = Date().addingTimeInterval(60)
        while didStartLoopback || AppManager.shared.isActivelyManagingAnyApp {
            guard Date() < idleDeadline else {
                debugLog("[LocalDevVPNLoopback] Self-reinstall turn-off deferred: an operation is running; will retry next launch.")
                return false
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        debugLog("[LocalDevVPNLoopback] Self-reinstall confirmed; running the turn-off the killed process could not.")
        return await runTurnOffShortcut()
    }

    @MainActor
    private func applicationState() -> UIApplication.State {
        UIApplication.shared.applicationState
    }

    @discardableResult
    private func runTurnOffShortcut() async -> Bool {
        let url = CellularRefreshManager.shared.shortcutURL(input: "关回环")
        debugLog("[LocalDevVPNLoopback] Executing cellular/loopback shortcut with input 关回环...")
        let opened = await openShortcut(url: url)
        if !opened {
            debugLog("[LocalDevVPNLoopback] Turn-off shortcut failed to open (app backgrounded?); loopback left on.")
        }
        return opened
    }
}
