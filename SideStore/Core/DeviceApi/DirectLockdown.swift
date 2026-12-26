//
//  DirectLockdown.swift
//  SideStore
//
//  Ann's fork (2026-12-26): loopback-free direct connection,
//  one line, in this order: iOS >= 26.4 -> Lockdown record
//  -> Wi-Fi / hotspot-bridge address (pure cellular: the
//  自动开启热点 switch runs the shortcut to open the
//  hotspot, then wait for its address) -> probe 62078 ->
//  direct work, and any direct failure retries once on
//  the loopback with a light pill toast saying why
//  (missing record / no address / hotspot failed /
//  62078 unreachable / direct failed).
//  No prompt, no turn-off jump (an idle
//  hotspot closes itself), no failure memory beyond the
//  operation in flight. Socket shape proved in siboot V
//  on device 2026-12-24: IPv4-mapped IPv6, bound to lo0,
//  sourced from the Wi-Fi/bridge address, aimed at
//  ::ffff:0.0.0.0:62078. misagent/afc/installation_proxy
//  run classic 62078 + heartbeat; delete/JIT/DDI run in
//  the gateway's RSD tunnel (154, device-proved).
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
        case .noAddress: return "没拿到Wi-Fi/热点地址"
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
    /// Operations (Pipeline runs / safe* wrappers)
    /// currently in flight. Counted at the operation
    /// entry, NOT in ensureMinimuxerReady: ensure may
    /// run several times inside one operation (e.g.
    /// after download) and must not owe extra leases,
    /// and an operation that never entered direct mode
    /// must not steal another operation's lease.
    private static var _operationCount = 0
    /// Serializes activate/deactivate so concurrent
    /// operations cannot interleave probe/switch/restore.
    private static var _activationBusy = false
    private static var _activationWaiters: [CheckedContinuation<Void, Never>] = []
    /// Serializes whole device steps (activate + work +
    /// fallback): the direct endpoint/protocol is global,
    /// so concurrent operations cannot each probe, jump
    /// 开热点, toast, or flip the endpoint under the
    /// other. The second waits, then reuses direct or
    /// sees this operation's failure mark.
    private static var _deviceBusy = false
    private static var _deviceWaiters: [CheckedContinuation<Void, Never>] = []

    static func acquireDeviceStep() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if !_deviceBusy { _deviceBusy = true; lock.unlock(); cont.resume() }
            else { _deviceWaiters.append(cont); lock.unlock() }
        }
    }
    static func releaseDeviceStep() {
        lock.lock()
        if _deviceWaiters.isEmpty { _deviceBusy = false; lock.unlock() }
        else { let next = _deviceWaiters.removeFirst(); lock.unlock(); next.resume() }
    }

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
        if !isSystemSupported { return .systemUnsupported }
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
            _unavailableThisOperation = false
            let closeLoopback = _fallbackLoopbackStarted
            _fallbackLoopbackStarted = false
            lock.unlock()
            // One cleanup order for every lease holder
            // (pipeline group and independent safe*
            // entries alike): close the loopback we
            // started first （关回环 also stops Surge in
            // Ann's shortcut), then restore cellular
            // data （开蜂窝 restarts Surge). Independent
            // entries have no pipeline cleanup, so data
            // turned off by the fallback is restored
            // here instead of staying off.
            if closeLoopback || LocalDevVPNLoopbackManager.shared.didStartLoopback {
                debugLog("[DirectLockdown] 本批结束，关管线开的回环")
                await LocalDevVPNLoopbackManager.shared.endIfNeeded()
            }
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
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
    /// is live. Nil when not in direct mode.
    static var activeSource: String? {
        guard let endpoint = activeEndpoint, endpoint.hasPrefix("::ffff:") else { return nil }
        return String(endpoint.dropFirst("::ffff:".count))
    }

    /// Direct already failed (or could not start) in the
    /// operation in flight: later steps of the same batch
    /// go straight to the loopback instead of probing /
    /// jumping 开热点 once per step. Cleared by endUse
    /// when the last operation ends; the next operation
    /// probes again from the top of the flowchart.
    private static var _unavailableThisOperation = false
    /// The loopback retry started the tunnel and leaves
    /// it up for the rest of the operation; endUse (last
    /// one out) closes it, so a batch jumps 开回环 once.
    private static var _fallbackLoopbackStarted = false
    static func markUnavailableThisOperation() {
        lock.lock(); _unavailableThisOperation = true; lock.unlock()
        debugLog("[DirectLockdown] 本次操作不再进直连，走回环跑完")
    }
    static func markFallbackLoopbackStarted() {
        lock.lock(); _fallbackLoopbackStarted = true; lock.unlock()
    }
    static var operationInFlight: Bool {
        lock.lock(); defer { lock.unlock() }
        return _operationCount > 0
    }

    // MARK: - Flowchart head

    /// iOS 26.4+: below it the sandbox refuses the direct
    /// 62078 connection, so nothing probes or jumps.
    static var isSystemSupported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0))
    }

    /// Cheap head of the flowchart for the early gates
    /// (loopback start / data toggle / readiness): direct
    /// may still work at the device step, so they defer
    /// instead of opening the loopback / toggling data
    /// first. No probe, no jump here; the one activation
    /// entry is directOrLoopback at the device step.
    static var mayUseDirect: Bool {
        guard isSystemSupported, hasLockdownRecord(log: false) else { return false }
        lock.lock(); let unavailable = _unavailableThisOperation; lock.unlock()
        guard !unavailable else { return false }
        // Address already there (Wi-Fi / hotspot left on):
        // direct can start. Pure cellular needs the switch.
        return !sourceAddresses(log: false).isEmpty
            || UserDefaults.standard.isAutoHotspotEnabled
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
    static func hasLockdownRecord(log: Bool = true) -> Bool {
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
                if log { debugLog("[DirectLockdown] Lockdown 记录在 \(name) 里") }
                return true
            }
        }
        if log { debugLog("[DirectLockdown] 缺 Lockdown 记录") }
        return false
    }

    // MARK: - Source addresses

    /// This device's Wi-Fi (en0) / hotspot bridge (bridge*)
    /// IPv4 addresses, bridge last (Wi-Fi first).
    static func sourceAddresses(log: Bool = true) -> [String] { sourceAddressEntries(log: log).map(\.ip) }

    private static func sourceAddressEntries(log: Bool) -> [(name: String, ip: String)] {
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
        if log { debugLog("[DirectLockdown] 源地址 \(all.map(\.ip))") }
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
        if !isSystemSupported {
            status = .systemUnsupported
        } else if !hasLockdownRecord() {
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
        // Only a supported verdict is cached: a failure
        // (62078 unreachable, no address) must not stick
        // for 30s after the network is fixed.
        if pairingFileStamp() == stamp, status.isSupported {
            lock.lock(); _cachedStatus = (status, Date(), sources); lock.unlock()
        } else if pairingFileStamp() != stamp {
            debugLog("[DirectLockdown] 配对文件检测期间变了，旧状态不写缓存")
        }
        debugLog("[DirectLockdown] 状态 \(status.healthText)")
        return status
    }

    static func evaluateAsync() async -> DirectLockdownStatus {
        await Task.detached(priority: .userInitiated) { evaluate() }.value
    }

    // MARK: - Activation

    /// The flowchart, run once at the device step (the
    /// only caller is directOrLoopback): version ->
    /// Lockdown record -> address (pure cellular: switch
    /// on jumps 开热点 and waits for the bridge address,
    /// switch off / background goes loopback) -> probe
    /// 62078 -> direct live. False: caller runs the
    /// loopback path. Failure marks only this operation.
    static func activateIfPossible() async -> Bool {
        if isActive { return true }
        lock.lock(); let unavailable = _unavailableThisOperation; lock.unlock()
        if unavailable { return false }
        await acquireActivation()
        let result = await activateLocked()
        // Mark before releasing: a queued operation
        // must see the failure, not probe/jump/toast again.
        if !result, !Task.isCancelled { markUnavailableThisOperation() }
        releaseActivation()
        return result
    }

    /// Ann (2026-12-26): falling back to the loopback
    /// gets a light pill toast saying why, instead of a
    /// blocking prompt. Foreground only (a background
    /// shortcut refresh has nobody to read it), and
    /// activateIfPossible marks the operation
    /// unavailable on failure, so a batch toasts once.
    private static var _pendingToast: String?
    private static var _toastObserverInstalled = false
    static func showLoopbackToast(_ text: String) {
        guard !Task.isCancelled else { return }
        lock.lock(); _pendingToast = text
        let install = !_toastObserverInstalled; _toastObserverInstalled = true; lock.unlock()
        if install {
            _ = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in presentPendingToast() }
        }
        // The fallback usually jumps to Shortcuts right
        // after this: showing now would expire unseen.
        // Wait briefly; if we left the foreground, the
        // didBecomeActive observer presents it on return.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            if UIApplication.shared.applicationState == .active { presentPendingToast() }
        }
    }
    private static func presentPendingToast() {
        lock.lock(); let text = _pendingToast; _pendingToast = nil; lock.unlock()
        guard let text else { return }
        Task { @MainActor in
            guard UIApplication.shared.applicationState == .active,
                  let window = UIApplication.shared.connectedScenes
                    .compactMap({ ($0 as? UIWindowScene)?.windows.first(where: { $0.isKeyWindow }) }).first
            else {
                lock.lock(); if _pendingToast == nil { _pendingToast = text }; lock.unlock()
                return
            }
            let toastView = ToastView(text: text, detailText: nil)
            toastView.pillStyle = true
            toastView.presentationEdge = .top
            toastView.edgeOffset = UIOffset(horizontal: 15, vertical: 56)
            toastView.backgroundColor = .systemYellow
            toastView.show(in: window, duration: 3)
        }
    }

    private static func activateLocked() async -> Bool {
        if isActive { return true }
        if Task.isCancelled { return false }
        // A concurrent operation may have failed (and
        // toasted) while this one waited for the lock.
        lock.lock(); let unavailable = _unavailableThisOperation; lock.unlock()
        if unavailable { return false }
        var status = await evaluateAsync()
        if status == .noAddress {
            // Pure cellular. Switch off: no jump, loopback.
            guard UserDefaults.standard.isAutoHotspotEnabled else {
                debugLog("[DirectLockdown] 纯蜂窝没地址，自动开启热点关着，走回环")
                showLoopbackToast("没拿到Wi-Fi/热点地址，走回环")
                return false
            }
            guard await runOpenHotspotShortcut() else {
                showLoopbackToast("开热点失败，走回环")
                return false
            }
            if Task.isCancelled { return false }
            guard await waitForSourceAddress(timeout: 6) else {
                debugLog("[DirectLockdown] 开热点后地址没出现，走回环")
                showLoopbackToast("开热点失败，走回环")
                return false
            }
            invalidateStatusCache()
            status = await evaluateAsync()
        }
        guard case .supported(let source) = status else {
            debugLog("[DirectLockdown] 直连没成（\(status.healthText)），走回环")
            switch status {
            case .missingLockdownRecord:
                showLoopbackToast("缺 Lockdown 记录，走回环")
            case .noAddress:
                showLoopbackToast("没拿到Wi-Fi/热点地址，走回环")
            case .unreachable:
                showLoopbackToast("62078 连不上，走回环")
            case .supported, .systemUnsupported:
                break
            }
            if isActive { await deactivateLocked(reason: "条件不再满足：\(status.healthText)") }
            return false
        }
        if Task.isCancelled { return false }

        let endpoint = "::ffff:\(source)"
        let previous = minimuxerPairingProtocol()
        debugLog("[DirectLockdown] 尝试进入直连 endpoint=\(endpoint) 当前协议=\(previous)")
        if previous != .lockdown {
            do {
                try await switchProtocol(to: .lockdown)
                debugLog("[DirectLockdown] 已切到 Lockdown 记录")
            } catch {
                debugLog("[DirectLockdown] 切 Lockdown 记录失败：\(error)，走回环")
                showLoopbackToast("直连失败，走回环")
                return false
            }
        }
        setActive(endpoint: endpoint, previousProtocol: previous)
        await bindConnectionConfig()
        // Verify through minimuxer's own readiness before
        // trusting it with real work.
        if case .success = await isMinimuxerReady() {
            debugLog("[DirectLockdown] 直连就绪 \(endpoint)")
            return true
        }
        debugLog("[DirectLockdown] 直连就绪检查失败，走回环")
        showLoopbackToast("62078 连不上，走回环")
        await deactivateLocked(reason: "就绪检查失败")
        return false
    }

    /// Leave direct mode and restore the previous pairing
    /// protocol so the loopback path works as before.
    /// The hotspot is left alone: idle, iOS closes it.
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

    /// Run the 蜂窝回环控制 shortcut with 开热点, same
    /// shortcuts:// jump as the cellular-data toggle.
    /// Foreground only; background goes loopback. There
    /// is no 关热点 jump: an idle hotspot closes itself,
    /// and a following operation reuses the bridge
    /// address without jumping again.
    @MainActor
    private static func runOpenHotspotShortcut() async -> Bool {
        guard UIApplication.shared.applicationState == .active else {
            debugLog("[DirectLockdown] 开热点跳过：不在前台，走回环")
            return false
        }
        let url = CellularRefreshManager.shared.shortcutURL(input: "开热点")
        debugLog("[DirectLockdown] 执行快捷指令 开热点（URL: \(url.absoluteString)）")
        let opened = await UIApplication.shared.open(url)
        debugLog("[DirectLockdown] 开热点快捷指令打开结果=\(opened)")
        return opened
    }

    /// Poll for the bridge address after 开热点; the
    /// bridge takes a few seconds to appear. Quiet: one
    /// log line at the end, not one per poll.
    private static func waitForSourceAddress(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if !sourceAddresses(log: false).isEmpty {
                debugLog("[DirectLockdown] 开热点后地址出现 \(sourceAddresses(log: false))")
                return true
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        debugLog("[DirectLockdown] 等地址超时 \(timeout) 秒")
        return !sourceAddresses(log: false).isEmpty
    }
}
