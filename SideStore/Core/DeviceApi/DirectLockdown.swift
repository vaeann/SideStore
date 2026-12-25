//
//  DirectLockdown.swift
//  SideStore
//
//  Ann's fork (2026-12-25): loopback-free direct connection.
//  No switch, no system-version check: when a Lockdown record
//  exists and a Wi-Fi / hotspot-bridge address is available,
//  probe lockdownd directly (the socket shape siboot V proved
//  on device 2026-12-24: IPv4-mapped IPv6, bound to lo0,
//  sourced from the Wi-Fi/bridge address, aimed at
//  ::ffff:0.0.0.0:62078). If the probe answers, direct
//  mode is live: minimuxer's endpoint is pointed at this
//  device (::ffff:<ip>) with the Lockdown record for the
//  calls that still go through it (fetchUDID), and the
//  actual refresh/install work runs in
//  DirectLockdownClient — pointing minimuxer at the device
//  for the work itself proved broken on device
//  (2026-12-25, its misagent connection is closed).
//  Any failure restores the loopback path. minimuxer
//  itself is not modified.
//

import Foundation
import UIKit
import MinimuxerCommon

enum DirectLockdownStatus: Equatable {
    case supported(source: String)
    case missingLockdownRecord
    case noAddress
    case systemUnsupported
    case unreachable

    var healthText: String {
        switch self {
        case .supported: return "支持"
        case .missingLockdownRecord: return "缺 Lockdown 记录"
        case .noAddress: return "没拿到地址"
        case .systemUnsupported: return "系统不支持"
        case .unreachable: return "连不上"
        }
    }

    var isSupported: Bool {
        if case .supported = self { return true }
        return false
    }
}

enum DirectLockdown {
    // MARK: - Active endpoint state

    private static let lock = NSLock()
    private static var _activeEndpoint: String?
    private static var _previousProtocol: PairingProtocol?
    private static var _cachedStatus: (status: DirectLockdownStatus, at: Date, sources: [String])?
    /// Last FAILED hotspot attempt. Ann (2026-12-25):
    /// cooldown counts failure only — a successful
    /// hotspot direct run must not block the next
    /// operation 10 minutes later from opening the
    /// hotspot again. Failure still cools down so a
    /// broken shortcut does not jump every operation.
    private static var _lastHotspotFailure: Date = .distantPast
    /// We ran 开热点 this session. The full flow turns
    /// it off once at the end; a missed turn-off is
    /// fine (no device connected, iOS closes it), so
    /// no persisted mark / 补关 / verify. In-memory
    /// only, cleared before the one 关热点 jump.
    private static var _hotspotStartedByUs = false
    /// Operations (Pipeline runs / safe* wrappers)
    /// currently in flight. Counted at the operation
    /// entry, NOT in ensureMinimuxerReady: ensure may
    /// run several times inside one operation (e.g.
    /// after download) and must not owe extra leases,
    /// and an operation that never entered direct mode
    /// must not steal another operation's lease.
    private static var _operationCount = 0
    /// Manual-hotspot prompt is on screen (outside the
    /// activation lock): other activations must not
    /// turn the hotspot off under it.
    private static var _promptInProgress = false
    /// Serializes activate/deactivate so concurrent
    /// operations cannot interleave probe/switch/restore.
    private static var _activationBusy = false
    private static var _activationWaiters: [CheckedContinuation<Void, Never>] = []

    private static func acquireActivation() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if !_activationBusy { _activationBusy = true; lock.unlock(); cont.resume() }
            else { _activationWaiters.append(cont); lock.unlock() }
        }
    }
    private static func releaseActivation() {
        lock.lock()
        if _activationWaiters.isEmpty { _activationBusy = false; lock.unlock() }
        else { let next = _activationWaiters.removeFirst(); lock.unlock(); next.resume() }
    }
    static func invalidateStatusCache() {
        lock.lock(); _cachedStatus = nil; lock.unlock()
    }
    /// Last probed status without probing again (Ann
    /// 2026-12-26): the My Apps indicator already
    /// evaluated direct support, so the health page
    /// opens in that mode instead of drawing loopback
    /// rows that vanish when its own probe lands.
    /// Nil when never probed or the source addresses
    /// changed since (stale mode). Age is not checked:
    /// the page refreshes in the background and only a
    /// real mode change adds/removes rows.
    static var lastKnownStatus: DirectLockdownStatus? {
        lock.lock()
        let cached = _cachedStatus
        lock.unlock()
        guard let cached, cached.sources == sourceAddresses() else { return nil }
        return cached.status
    }
    /// Operation entry (Pipeline run / safe* wrapper).
    static func beginUse() {
        lock.lock(); _operationCount += 1; lock.unlock()
    }
    /// Operation finished: last one out exits direct
    /// mode. No-op when no operation is counted, so a
    /// stray endUse never steals another lease.
    static func endUse() async {
        await acquireActivation()
        lock.lock()
        guard _operationCount > 0 else { lock.unlock(); releaseActivation(); return }
        _operationCount -= 1; let last = _operationCount == 0; lock.unlock()
        if last {
            await deactivateLocked(reason: "操作结束")
            lock.lock()
            _directFailedThisRun = false
            let closeLoopback = _fallbackLoopbackStarted
            _fallbackLoopbackStarted = false
            lock.unlock()
            if closeLoopback {
                debugLog("[DirectLockdown] 本批结束，关退回环时开的回环")
                await LocalDevVPNLoopbackManager.shared.endIfNeeded()
            }
        }
        releaseActivation()
    }
    /// "::ffff:<ip>" while direct mode is live, else nil.
    /// Read by the connection-config binding.
    static var activeEndpoint: String? {
        lock.lock(); defer { lock.unlock() }
        return _activeEndpoint
    }

    static var isActive: Bool { activeEndpoint != nil }

    /// Source address (Wi-Fi/bridge IPv4) while direct mode
    /// is live: DirectLockdownClient binds every socket to
    /// it. Nil when not in direct mode.
    static var activeSource: String? {
        guard let endpoint = activeEndpoint, endpoint.hasPrefix("::ffff:") else { return nil }
        return String(endpoint.dropFirst("::ffff:".count))
    }

    /// Set while a direct failure (or delete/deactivate,
    /// which has no direct client) falls back to the
    /// loopback: beginIfNeeded/ensureMinimuxerReady must
    /// not re-enter direct mode under the fallback.
    private static var _suppressDirectCount = 0
    /// Ann (2026-12-25): after a direct failure (or a
    /// no-direct-client op) falls back to the loopback,
    /// do not re-enter direct for the rest of this run:
    /// a batch would otherwise jump 开回环/关回环 once
    /// per app. Cleared when the last operation ends.
    private static var _directFailedThisRun = false
    /// The fallback started the loopback and left it up
    /// for the rest of the run; endUse (last one out)
    /// closes it, so a batch jumps 开回环 only once.
    private static var _fallbackLoopbackStarted = false
    static func markDirectFailedThisRun() {
        lock.lock(); _directFailedThisRun = true; lock.unlock()
        debugLog("[DirectLockdown] 本批不再进直连，退回环跑完")
    }
    static func markFallbackLoopbackStarted() {
        lock.lock(); _fallbackLoopbackStarted = true; lock.unlock()
    }
    private static func noteHotspotFailure(reason: String) {
        lock.lock(); _lastHotspotFailure = Date(); lock.unlock()
        debugLog("[DirectLockdown] 热点尝试失败（\(reason)），10 分钟内不再跳开热点")
    }
    private static func clearHotspotFailure() {
        lock.lock(); _lastHotspotFailure = .distantPast; lock.unlock()
    }
    /// Direct work failed after we opened the hotspot:
    /// that attempt counts as failed, so the next
    /// operation does not jump 开热点 again right away
    /// (e.g. the JIT retry loop). Wi-Fi direct failure
    /// (hotspot not ours) does not cool the hotspot down.
    static func noteDirectWorkFailure() {
        lock.lock(); let ours = _hotspotStartedByUs; lock.unlock()
        if ours { noteHotspotFailure(reason: "直连干活失败") }
    }
    static var operationInFlight: Bool {
        lock.lock(); defer { lock.unlock() }
        return _operationCount > 0
    }
    static func beginSuppressDirect() {
        lock.lock(); _suppressDirectCount += 1; lock.unlock()
    }
    static func endSuppressDirect() {
        lock.lock(); _suppressDirectCount = max(0, _suppressDirectCount - 1); lock.unlock()
    }
    private static var isDirectSuppressed: Bool {
        lock.lock(); defer { lock.unlock() }
        return _suppressDirectCount > 0
    }

    private static func setActive(endpoint: String?, previousProtocol: PairingProtocol?) {
        lock.lock(); defer { lock.unlock() }
        // Only first entry records the protocol to
        // restore: re-entering with a changed source
        // address (Wi-Fi -> bridge) already runs on
        // Lockdown and must not overwrite the saved
        // RemotePairing protocol.
        if endpoint != nil, _activeEndpoint == nil { _previousProtocol = previousProtocol }
        _activeEndpoint = endpoint
    }

    private static var previousProtocol: PairingProtocol? {
        lock.lock(); defer { lock.unlock() }
        return _previousProtocol
    }

    // MARK: - Lockdown record

    /// True when a Lockdown record with the classic keys is on
    /// disk (PairingFile_Lockdown.plist, or the legacy combined
    /// file). Same keys the pairing page calls Lockdown 记录.
    static func hasLockdownRecord() -> Bool {
        let docs = FileManager.default.documentsDirectory
        let names = [AppConstants.Pairing.lockdownPairingFileName,
                     AppConstants.Pairing.legacyPairingFileName]
        for name in names {
            let url = docs.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            let keys = ["HostCertificate", "HostPrivateKey", "HostID", "SystemBUID"]
            if keys.allSatisfy({ plist[$0] != nil }) {
                debugLog("[DirectLockdown] Lockdown 记录在 \(name) 里")
                return true
            }
        }
        debugLog("[DirectLockdown] 缺 Lockdown 记录")
        return false
    }

    // MARK: - Source addresses

    /// This device's Wi-Fi (en0) / hotspot bridge (bridge*)
    /// IPv4 addresses, bridge last (Wi-Fi first).
    static func sourceAddresses() -> [String] { sourceAddressEntries().map(\.ip) }

    private static func sourceAddressEntries() -> [(name: String, ip: String)] {
        var wifi: [(name: String, ip: String)] = []
        var bridge: [(name: String, ip: String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            debugLog("[DirectLockdown] getifaddrs 失败 errno=\(errno)")
            return []
        }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name == "en0" || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(addr, socklen_t(MemoryLayout<sockaddr_in>.size),
                                 &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard rc == 0 else { continue }
            let ip = String(cString: host)
            if name == "en0" { wifi.append((name, ip)) } else { bridge.append((name, ip)) }
        }
        let all = wifi + bridge
        debugLog("[DirectLockdown] 源地址 \(all.map(\.ip))")
        return all
    }

    // MARK: - Probe

    enum ProbeResult { case ok, systemUnsupported, unreachable }

    /// One direct QueryType round-trip to lockdownd, using the
    /// exact socket shape proven in siboot V. Logs every step.
    /// bind/connect refused on the spot (EPERM/EACCES) means
    /// the sandbox blocks local 62078: system unsupported.
    /// Handshake failure / timeout is merely unreachable.
    static func probe(source: String, timeout: TimeInterval = 3) -> ProbeResult {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            debugLog("[DirectLockdown] probe socket 失败 errno=\(errno)")
            return .unreachable
        }
        defer { close(fd) }

        var v6only: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
        // IPV6_BOUND_IF (125 on Darwin): out through lo0 so a
        // VPN in the way never sees this connection.
        var loIndex = if_nametoindex("lo0")
        if setsockopt(fd, IPPROTO_IPV6, 125, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) != 0 {
            debugLog("[DirectLockdown] probe BOUND_IF lo0 失败 errno=\(errno)")
        }

        var bindAddr = sockaddr_in6()
        bindAddr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        bindAddr.sin6_family = sa_family_t(AF_INET6)
        guard inet_pton(AF_INET6, "::ffff:\(source)", &bindAddr.sin6_addr) == 1 else {
            debugLog("[DirectLockdown] probe 源地址无效 \(source)")
            return .unreachable
        }
        let bindRc = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRc == 0 else {
            let e = errno
            debugLog("[DirectLockdown] probe bind ::ffff:\(source) 失败 errno=\(e)")
            return (e == EPERM || e == EACCES) ? .systemUnsupported : .unreachable
        }
        debugLog("[DirectLockdown] probe 已绑源地址 \(source)")

        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = UInt16(62078).bigEndian
        inet_pton(AF_INET6, "::ffff:0.0.0.0", &dest.sin6_addr)

        // Non-blocking connect with a hard timeout.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let connectRc = withUnsafePointer(to: &dest) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if connectRc != 0 {
            guard errno == EINPROGRESS else {
                let e = errno
                debugLog("[DirectLockdown] probe connect 失败 errno=\(e)")
                return (e == EPERM || e == EACCES) ? .systemUnsupported : .unreachable
            }
            var writeSet = fd_set()
            fdZero(&writeSet)
            fdSet(fd, &writeSet)
            var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
            let sel = select(fd + 1, nil, &writeSet, nil, &tv)
            guard sel > 0 else {
                debugLog("[DirectLockdown] probe connect 超时/失败 sel=\(sel) errno=\(errno)")
                return .unreachable
            }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
            guard soError == 0 else {
                debugLog("[DirectLockdown] probe connect SO_ERROR=\(soError)")
                return (soError == EPERM || soError == EACCES) ? .systemUnsupported : .unreachable
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        debugLog("[DirectLockdown] probe 已连上 62078（源 \(source)）")

        // QueryType frame: u32 BE length + XML plist.
        let request: [String: Any] = ["Label": "SideStore", "Request": "QueryType"]
        guard let body = try? PropertyListSerialization.data(fromPropertyList: request, format: .xml, options: 0) else {
            debugLog("[DirectLockdown] probe 请求打包失败")
            return .unreachable
        }
        var frame = Data()
        var lengthBE = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(body)
        let sent = frame.withUnsafeBytes { send(fd, $0.baseAddress, frame.count, 0) }
        guard sent == frame.count else {
            debugLog("[DirectLockdown] probe 发送失败 sent=\(sent) errno=\(errno)")
            return .unreachable
        }

        var header = [UInt8](repeating: 0, count: 4)
        guard recvAll(fd, &header, 4) else {
            debugLog("[DirectLockdown] probe 读响应头失败 errno=\(errno)")
            return .unreachable
        }
        let responseLength = Int(UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8 | UInt32(header[3]))
        guard responseLength > 0, responseLength < 1_000_000 else {
            debugLog("[DirectLockdown] probe 响应长度异常 \(responseLength)")
            return .unreachable
        }
        var payload = [UInt8](repeating: 0, count: responseLength)
        guard recvAll(fd, &payload, responseLength) else {
            debugLog("[DirectLockdown] probe 读响应失败 errno=\(errno)")
            return .unreachable
        }
        let text = String(bytes: payload, encoding: .utf8) ?? ""
        // Tight: must parse as plist with Type == lockdown-ish value.
        var ok = false
        if let plist = try? PropertyListSerialization.propertyList(from: Data(payload), format: nil) as? [String: Any],
           let type = plist["Type"] as? String,
           type == "com.apple.mobile.lockdown", plist["Error"] == nil {
            ok = true
        }
        debugLog("[DirectLockdown] probe QueryType 响应 \(ok ? "正常" : "异常")：\(text.prefix(120))")
        return ok ? .ok : .unreachable
    }

    private static func recvAll(_ fd: Int32, _ buffer: inout [UInt8], _ count: Int) -> Bool {
        var received = 0
        while received < count {
            let n = buffer.withUnsafeMutableBytes {
                recv(fd, $0.baseAddress!.advanced(by: received), count - received, 0)
            }
            if n <= 0 { return false }
            received += n
        }
        return true
    }

    private static func fdZero(_ set: inout fd_set) {
        set = fd_set()
    }

    private static func fdSet(_ fd: Int32, _ set: inout fd_set) {
        let index = Int(fd) / 32
        let bit = Int32(1) << (fd % 32)
        withUnsafeMutablePointer(to: &set.fds_bits) { ptr in
            ptr.withMemoryRebound(to: Int32.self, capacity: 32) { $0[index] |= bit }
        }
    }

    // MARK: - Status

    /// Pairing-file contents snapshot so an evaluate
    /// that started before an import/delete cannot write
    /// its stale verdict back over the invalidation.
    private static func pairingFileStamp() -> [Data?] {
        let docs = FileManager.default.documentsDirectory
        return [AppConstants.Pairing.lockdownPairingFileName,
                AppConstants.Pairing.legacyPairingFileName].map {
            try? Data(contentsOf: docs.appendingPathComponent($0))
        }
    }

    static func evaluate(useCache: Bool = true) -> DirectLockdownStatus {
        // Cache is keyed by the current source addresses:
        // an IP change inside the 30s window invalidates
        // it instead of probing a stale address.
        let stamp = pairingFileStamp()
        let sources = sourceAddresses()
        if useCache {
            lock.lock()
            let cached = _cachedStatus
            lock.unlock()
            if let cached, cached.sources == sources,
               Date().timeIntervalSince(cached.at) < 30 {
                return cached.status
            }
        }
        let status: DirectLockdownStatus
        if !hasLockdownRecord() {
            status = .missingLockdownRecord
        } else {
            if sources.isEmpty {
                status = .noAddress
            } else {
                var sawSystemUnsupported = false
                var supportedSource: String?
                for source in sources {
                    switch probe(source: source) {
                    case .ok: supportedSource = source
                    case .systemUnsupported: sawSystemUnsupported = true
                    case .unreachable: break
                    }
                    if supportedSource != nil { break }
                }
                if let supportedSource {
                    status = .supported(source: supportedSource)
                } else if sawSystemUnsupported {
                    status = .systemUnsupported
                } else {
                    status = .unreachable
                }
            }
        }
        if pairingFileStamp() == stamp {
            lock.lock(); _cachedStatus = (status, Date(), sources); lock.unlock()
        } else {
            debugLog("[DirectLockdown] 配对文件检测期间变了，旧状态不写缓存")
        }
        debugLog("[DirectLockdown] 状态 \(status.healthText)")
        return status
    }

    static func evaluateAsync() async -> DirectLockdownStatus {
        await Task.detached(priority: .userInitiated) { evaluate() }.value
    }

    // MARK: - Activation

    /// Try to enter direct mode. Returns true when direct is
    /// live; false means the caller proceeds on the loopback
    /// path exactly as before. On pure cellular with no
    /// address, run the 蜂窝回环控制 shortcut with 开热点
    /// (foreground only, same shortcuts:// jump as the
    /// cellular-data toggle), wait for the bridge address,
    /// then re-probe. Failure falls back to loopback;
    /// cancelling the manual prompt does not jump to
    /// 关热点 (nothing of ours to turn off).
    private enum ActivateOutcome { case done(Bool), needsManualPrompt }

    static func activateIfPossible(allowHotspotShortcut: Bool) async -> Bool {
        if isDirectSuppressed {
            debugLog("[DirectLockdown] 直连被抑制（退回环中），不进入直连")
            return false
        }
        lock.lock(); let failedThisRun = _directFailedThisRun; lock.unlock()
        if failedThisRun {
            debugLog("[DirectLockdown] 本批直连已失败过，不再进直连")
            return false
        }
        await acquireActivation()
        var outcome = await activateLocked(allowHotspotShortcut: allowHotspotShortcut, manualPromptOwner: false)
        releaseActivation()
        if case .needsManualPrompt = outcome {
            // Prompt outside the activation lock so other
            // operations are not queued behind the alert.
            // _promptInProgress stays set through the wait
            // and the re-activation: clearing it right
            // after the prompt let another operation's
            // failure path turn the hotspot off while we
            // were still waiting for its address.
            let manual = await promptManualHotspot()
            if manual, await waitForSourceAddress(timeout: 10) {
                invalidateStatusCache()
                await acquireActivation()
                outcome = await activateLocked(allowHotspotShortcut: false, manualPromptOwner: true)
                releaseActivation()
                lock.lock(); _promptInProgress = false; lock.unlock()
            } else {
                // Cancelled / no address: do not jump to
                // 关热点. The shortcut was missing or the
                // user toggled by hand, so there is nothing
                // of ours to turn off; a hotspot left on
                // closes itself when idle (Ann 2026-12-25).
                // This attempt failed, so it cools down:
                // no repeat prompt for 10 minutes.
                noteHotspotFailure(reason: "手动开关热点取消/没地址")
                lock.lock(); _hotspotStartedByUs = false; _promptInProgress = false; lock.unlock()
                return false
            }
        }
        if case .done(let result) = outcome { return result }
        return false
    }

    private static func activateLocked(allowHotspotShortcut: Bool, manualPromptOwner: Bool) async -> ActivateOutcome {
        var status = await evaluateAsync()

        // Cooldown counts failure only (Ann 2026-12-25):
        // after a failed hotspot attempt, repeated
        // operations on cellular don't keep jumping to
        // Shortcuts for 10 minutes. A successful run
        // leaves no cooldown, so the next operation
        // opens the hotspot again as usual.
        lock.lock()
        let attemptDue = Date().timeIntervalSince(_lastHotspotFailure) > 600
        lock.unlock()
        var attemptedHotspot = manualPromptOwner
        if status == .noAddress, allowHotspotShortcut, !attemptDue {
            debugLog("[DirectLockdown] 热点尝试失败冷却中，本次不跳开热点，走回环")
        }
        if status == .noAddress, allowHotspotShortcut, attemptDue {
            attemptedHotspot = true
            if await runHotspotShortcut(input: "开热点") {
                lock.lock(); _hotspotStartedByUs = true; lock.unlock()
                let appeared = await waitForSourceAddress(timeout: 6)
                if !appeared, !manualPromptOwner {
                    // Shortcut missing / failed: prompt manual
                    // toggle, but outside the activation lock.
                    debugLog("[DirectLockdown] 开热点后地址没出现，弹框提示手动开关热点")
                    lock.lock(); _promptInProgress = true; lock.unlock()
                    return .needsManualPrompt
                }
                debugLog("[DirectLockdown] 开热点后地址出现=\(appeared)")
                if appeared {
                    lock.lock(); _cachedStatus = nil; lock.unlock()
                    status = await evaluateAsync()
                }
            } else if !manualPromptOwner {
                debugLog("[DirectLockdown] 开热点快捷指令没打开，弹框提示手动开关热点")
                lock.lock(); _promptInProgress = true; lock.unlock()
                return .needsManualPrompt
            }
        }

        guard case .supported(let source) = status else {
            lock.lock(); let prompting = _promptInProgress; lock.unlock()
            if prompting, !manualPromptOwner {
                // Another operation is mid manual prompt;
                // don't touch its hotspot, just loopback.
                // The prompt owner itself must still clean
                // up on failure.
                if attemptedHotspot { noteHotspotFailure(reason: "直连没成：\(status.healthText)") }
                return .done(false)
            }
            if attemptedHotspot { noteHotspotFailure(reason: "直连没成：\(status.healthText)") }
            if isActive {
                await deactivateLocked(reason: "条件不再满足：\(status.healthText)")
            } else {
                await turnOffHotspotIfStartedByUs(reason: "直连没成：\(status.healthText)")
            }
            return .done(false)
        }

        let endpoint = "::ffff:\(source)"
        if activeEndpoint == endpoint, minimuxerPairingProtocol() == .lockdown {
            debugLog("[DirectLockdown] 已在直连 \(endpoint)")
            clearHotspotFailure()
            return .done(true)
        }

        let previous = minimuxerPairingProtocol()
        debugLog("[DirectLockdown] 尝试进入直连 endpoint=\(endpoint) 当前协议=\(previous)")
        if previous != .lockdown {
            do {
                try await switchProtocol(to: .lockdown)
                debugLog("[DirectLockdown] 已切到 Lockdown 记录")
            } catch {
                debugLog("[DirectLockdown] 切 Lockdown 记录失败：\(error)，退回回环")
                if attemptedHotspot { noteHotspotFailure(reason: "切 Lockdown 记录失败") }
                await turnOffHotspotIfStartedByUs(reason: "切 Lockdown 记录失败")
                return .done(false)
            }
        }

        setActive(endpoint: endpoint, previousProtocol: previous)
        await bindConnectionConfig()

        // Verify through minimuxer's own readiness (endpoint
        // probe to ::ffff:<ip>:62078) before trusting it with
        // real work; failure restores the loopback path.
        if case .success = await isMinimuxerReady() {
            debugLog("[DirectLockdown] 直连就绪 \(endpoint)")
            // Success leaves no cooldown (Ann 2026-12-25).
            clearHotspotFailure()
            return .done(true)
        }
        debugLog("[DirectLockdown] 直连就绪检查失败，退回回环")
        if attemptedHotspot { noteHotspotFailure(reason: "就绪检查失败") }
        await deactivateLocked(reason: "就绪检查失败")
        return .done(false)
    }

    /// Leave direct mode and restore the previous pairing
    /// protocol so the loopback path works as before.
    static func deactivate(reason: String) async {
        await acquireActivation()
        await deactivateLocked(reason: reason)
        releaseActivation()
    }

    private static func deactivateLocked(reason: String) async {
        guard isActive else { return }
        debugLog("[DirectLockdown] 退出直连：\(reason)")
        let previousSaved = previousProtocol
        setActive(endpoint: nil, previousProtocol: nil)
        lock.lock(); _previousProtocol = nil; lock.unlock()
        await bindConnectionConfig()
        if let previous = previousSaved, previous != .lockdown,
           PairingFileManager.shared.hasPairingFile(for: previous) {
            do {
                try await switchProtocol(to: previous)
                debugLog("[DirectLockdown] 已切回 \(previous) 记录")
            } catch {
                debugLog("[DirectLockdown] 切回 \(previous) 失败：\(error)")
            }
        }
        await turnOffHotspotIfStartedByUs(reason: reason)
    }

    /// Switch pairing protocol without disturbing the
    /// user's preferred-protocol setting: startMinimuxer
    /// reads it, so pin it to the target during the switch
    /// and restore it after.
    private static func switchProtocol(to proto: PairingProtocol) async throws {
        let saved = PairingFileManager.shared.preferredProtocol
        PairingFileManager.shared.preferredProtocol = proto
        defer { PairingFileManager.shared.preferredProtocol = saved }
        try await minimuxerSwitchPairingProtocol(to: proto)
    }

    // MARK: - Hotspot shortcut

    /// Run the 蜂窝回环控制 shortcut with 开热点 / 关热点
    /// text input, exactly like the cellular-data toggle
    /// (CellularRefreshManager.shortcutURL + open). The
    /// shortcut's last step opens LiveContainer, bringing
    /// the combined build back to the foreground.
    @MainActor
    private static func runHotspotShortcut(input: String) async -> Bool {
        guard UIApplication.shared.applicationState == .active else {
            debugLog("[DirectLockdown] \(input) 跳过：不在前台")
            return false
        }
        let url = CellularRefreshManager.shared.shortcutURL(input: input)
        debugLog("[DirectLockdown] 执行快捷指令 \(input)（URL: \(url.absoluteString)）")
        let opened = await UIApplication.shared.open(url)
        debugLog("[DirectLockdown] \(input) 快捷指令打开结果=\(opened)")
        return opened
    }

    /// Poll for a Wi-Fi / bridge address after 开热点:
    /// the bridge takes a few seconds to appear.
    private static func waitForSourceAddress(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !sourceAddresses().isEmpty { return true }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        debugLog("[DirectLockdown] 等地址超时 \(timeout) 秒")
        return !sourceAddresses().isEmpty
    }

    /// Topmost presenter, only when an alert can
    /// actually land on it right now: app active, in a
    /// window, not mid-dismissal, nothing presented on
    /// top. Checked before presenting; the alert then
    /// stays until the user chooses (no timeout, the
    /// pipeline pauses on it).
    @MainActor
    private static func alertPresenter() -> UIViewController? {
        guard UIApplication.shared.applicationState == .active,
              let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
        else { return nil }
        var presenter = root
        while let presented = presenter.presentedViewController { presenter = presented }
        guard !(presenter is UIAlertController),
              presenter.view.window != nil,
              !presenter.isBeingDismissed, !presenter.isBeingPresented,
              presenter.presentedViewController == nil
        else { return nil }
        return presenter
    }

    @MainActor
    private static func promptManualHotspot() async -> Bool {
        guard let presenter = alertPresenter() else {
            debugLog("[DirectLockdown] 手动开关热点框弹不出来，走回环")
            return false
        }
        return await withCheckedContinuation { cont in
            let alert = UIAlertController(title: "请手动开关个人热点",
                message: "快捷指令没装或没打开。开关一次个人热点后点继续，免回环直连接着跑；点取消走回环。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                cont.resume(returning: false)
            })
            alert.addAction(UIAlertAction(title: "已开关，继续", style: .default) { _ in
                cont.resume(returning: true)
            })
            presenter.present(alert, animated: true)
        }
    }

    /// Turn Personal Hotspot back off once, only when
    /// we turned it on. No verify, no retry, no 补关:
    /// if the jump misses, iOS closes an idle hotspot
    /// on its own. Flag clears before the jump so it
    /// can never fire twice.
    private static func turnOffHotspotIfStartedByUs(reason: String) async {
        lock.lock()
        let started = _hotspotStartedByUs
        _hotspotStartedByUs = false
        lock.unlock()
        guard started else { return }
        debugLog("[DirectLockdown] 关热点一次（\(reason)），漏关不管")
        _ = await runHotspotShortcut(input: "关热点")
    }
}
