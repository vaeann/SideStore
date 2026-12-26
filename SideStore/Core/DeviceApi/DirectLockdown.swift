//
//  DirectLockdown.swift
//  SideStore
//
//  Ann's fork (2026-12-26): loopback-free direct connection,
//  one line, in this order: iOS >= 26.4 -> Lockdown record
//  -> Wi-Fi / hotspot-bridge address (pure cellular: the
//  自动开启热点 switch runs the shortcut to open the
//  hotspot, then wait for its address; switch off shows
//  the 开启个人热点 prompt at the device step, before any
//  loopback / cellular-data jump — manual hotspot
//  auto-continues, 回环继续 falls back, 取消操作 ends the
//  task, and the prompt's switch only saves the setting
//  for next time, it never jumps this time) -> probe
//  62078 -> direct work, and any direct
//  failure retries once on the loopback with a light pill
//  toast saying why (missing record / hotspot failed /
//  62078 unreachable / direct failed).
//  No turn-off jump (an idle hotspot closes itself), no
//  failure memory beyond the operation in flight. Socket
//  shape proved in siboot V
//  on device 2026-12-24: IPv4-mapped IPv6, bound to lo0,
//  sourced from the Wi-Fi/bridge address, aimed at
//  ::ffff:0.0.0.0:62078. misagent/afc/installation_proxy
//  run classic 62078 + heartbeat; delete/JIT/DDI run in
//  the gateway's RSD tunnel (154, device-proved).
//

import Foundation
import UIKit
import SwiftUI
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
    private static let activationGate = AsyncGate()
    /// Serializes whole device steps (activate + work +
    /// fallback): the direct endpoint/protocol is global,
    /// so concurrent operations cannot each probe, jump
    /// 开热点, toast, or flip the endpoint under the
    /// other. The second waits, then reuses direct or
    /// sees its own failure mark.
    private static let deviceGate = AsyncGate()
    /// True while this task already holds the device
    /// step. A nested device call (e.g. UDID validation
    /// inside a protocol switch) must not queue behind
    /// itself: directOrLoopback runs it on the route the
    /// outer step already decided instead.
    @TaskLocal static var isInDeviceStep = false

    /// Run body holding the device step. Waiting is
    /// cancellable: a cancelled waiter leaves the queue
    /// and throws, never holding the step. The holder
    /// always releases, cancelled or not, so the next
    /// waiter (or a fresh step) proceeds.
    static func withDeviceStep<T>(_ body: () async throws -> T) async throws -> T {
        guard await deviceGate.acquire(cancellable: true) else {
            throw CancellationError()
        }
        return try await $isInDeviceStep.withValue(true) {
            do {
                let result = try await body()
                deviceGate.release()
                return result
            } catch {
                deviceGate.release()
                throw error
            }
        }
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
    /// The lease (one Pipeline run / safe* wrapper /
    /// JIT retry set) this task belongs to. The
    /// per-operation marks below (loopback checked,
    /// prompt cancelled) are stored per lease, so a
    /// concurrent operation neither inherits another
    /// operation's 取消操作 nor skips its own loopback
    /// check because the other one already ran it.
    /// Nested withUse reuses the outer lease: a safe*
    /// call inside a Pipeline run is the same operation.
    @TaskLocal static var currentLeaseID: UUID?

    /// Operation entry: run body under one lease.
    /// Last lease out exits direct mode and does the
    /// cleanup in endUse.
    static func withUse<T>(_ body: () async throws -> T) async rethrows -> T {
        if currentLeaseID != nil { return try await body() }
        let leaseID = UUID()
        lock.lock(); _operationCount += 1; lock.unlock()
        return try await $currentLeaseID.withValue(leaseID) {
            do {
                let result = try await body()
                await endUse(leaseID: leaseID)
                return result
            } catch {
                await endUse(leaseID: leaseID)
                throw error
            }
        }
    }

    private static func endUse(leaseID: UUID) async {
        // Cleanup is never cancellable: the lease count
        // and the direct-mode exit must land even when
        // the operation itself was cancelled.
        _ = await activationGate.acquire(cancellable: false)
        lock.lock()
        guard _operationCount > 0 else { lock.unlock(); activationGate.release(); return }
        _operationCount -= 1; let last = _operationCount == 0
        _loopbackCheckedLeases.remove(leaseID)
        _loopbackCheckFailedLeases.remove(leaseID)
        _hotspotPromptCancelledLeases.remove(leaseID)
        _unavailableLeases.remove(leaseID)
        lock.unlock()
        if last {
            await deactivateLocked(reason: "操作结束")
            lock.lock()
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
        activationGate.release()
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

    /// Leases in which direct already failed (or could
    /// not start): later steps of the same lease go
    /// straight to the loopback instead of probing /
    /// jumping 开热点 once per step. Per lease, like the
    /// other marks: a concurrent operation neither
    /// inherits this lease's failure nor keeps it alive
    /// past this lease's end. Removed in endUse.
    private static var _unavailableLeases: Set<UUID> = []
    /// The loopback retry started the tunnel and leaves
    /// it up for the rest of the operation; endUse (last
    /// one out) closes it, so a batch jumps 开回环 once.
    private static var _fallbackLoopbackStarted = false
    static func markUnavailableThisOperation() {
        // No lease, no mark: a caller outside any
        // operation must not poison a running one.
        guard let leaseID = currentLeaseID else { return }
        lock.lock(); _unavailableLeases.insert(leaseID); lock.unlock()
        debugLog("[DirectLockdown] 本次操作不再进直连，走回环跑完")
    }
    /// Only the current lease's own mark counts; no
    /// lease means not marked.
    private static var unavailableThisOperation: Bool {
        guard let leaseID = currentLeaseID else { return false }
        lock.lock(); defer { lock.unlock() }
        return _unavailableLeases.contains(leaseID)
    }
    static func markFallbackLoopbackStarted() {
        lock.lock(); _fallbackLoopbackStarted = true; lock.unlock()
    }
    /// Leases whose loopback handshake was already
    /// verified (or already repaired once): later device
    /// steps of the same batch do not verify / jump
    /// 开回环 again. Removed when the lease ends.
    private static var _loopbackCheckedLeases: Set<UUID> = []
    /// Claim this lease's one loopback check. False
    /// when already claimed, or when this task holds
    /// no lease (some other operation's lease being in
    /// flight must not lend its marks to this caller).
    static func claimLoopbackCheck() -> Bool {
        guard let leaseID = currentLeaseID else { return false }
        lock.lock(); defer { lock.unlock() }
        if _loopbackCheckedLeases.contains(leaseID) { return false }
        _loopbackCheckedLeases.insert(leaseID)
        return true
    }
    /// Leases whose loopback verify already answered
    /// failure after the repair jump: later device
    /// steps fail fast with the same clear error
    /// instead of each sending work in to hit the
    /// same BrokenPipe. Removed when the lease ends.
    private static var _loopbackCheckFailedLeases: Set<UUID> = []
    static func markLoopbackCheckFailed() {
        guard let leaseID = currentLeaseID else { return }
        lock.lock(); _loopbackCheckFailedLeases.insert(leaseID); lock.unlock()
    }
    static var loopbackCheckFailedThisOperation: Bool {
        guard let leaseID = currentLeaseID else { return false }
        lock.lock(); defer { lock.unlock() }
        return _loopbackCheckFailedLeases.contains(leaseID)
    }
    /// Ann (2026-12-26): 取消操作 on the 开启个人热点
    /// prompt ends the whole task, not just this device
    /// step. Later steps / apps in the same lease throw
    /// cancelled at once — no second prompt, no loopback
    /// work. Other leases are untouched. Removed when
    /// the lease ends.
    private static var _hotspotPromptCancelledLeases: Set<UUID> = []
    static var hotspotPromptCancelledThisOperation: Bool {
        guard let leaseID = currentLeaseID else { return false }
        lock.lock(); defer { lock.unlock() }
        return _hotspotPromptCancelledLeases.contains(leaseID)
    }
    static func markHotspotPromptCancelledThisOperation() {
        guard let leaseID = currentLeaseID else { return }
        lock.lock(); _hotspotPromptCancelledLeases.insert(leaseID); lock.unlock()
        debugLog("[DirectLockdown] 热点弹窗选了取消操作，本次任务终止")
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
        guard !unavailableThisOperation else { return false }
        // Ann (2026-12-26): pure cellular with the
        // 自动开启热点 switch off also defers. The
        // 开启个人热点 prompt is decided at the device
        // step, before the loopback opens or cellular
        // data toggles — deferring here is what keeps
        // the prompt (and the signing progress) from
        // arriving after those jumps already ran.
        // Unsupported system / missing record never
        // reach the prompt and keep the old loopback
        // timing; a prompt choice of 回环继续 marks the
        // operation unavailable, and loopbackAfterDirect
        // then does the deferred setup there.
        return true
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
    /// on jumps 开热点 and waits for the bridge address;
    /// switch off shows the 开启个人热点 prompt in the
    /// foreground, background goes loopback) -> probe
    /// 62078 -> direct live. False: caller runs the
    /// loopback path. Failure marks only this operation.
    /// Throws CancellationError when the prompt's
    /// 取消操作 ends the task, or when this lease is
    /// cancelled while queueing for activation.
    static func activateIfPossible() async throws -> Bool {
        if hotspotPromptCancelledThisOperation { throw CancellationError() }
        if isActive { return true }
        if unavailableThisOperation { return false }
        // Waiting for activation is cancellable; the
        // cancelled waiter leaves the queue without
        // activating and without marking its lease.
        guard await activationGate.acquire(cancellable: true) else {
            throw CancellationError()
        }
        do {
            let result = try await activateLocked()
            // Mark before releasing, on this lease only:
            // its later steps skip direct, a queued other
            // lease still probes on its own.
            if !result, !Task.isCancelled { markUnavailableThisOperation() }
            activationGate.release()
            return result
        } catch {
            activationGate.release()
            throw error
        }
    }

    /// Ann (2026-12-26): falling back to the loopback
    /// gets a light pill toast saying why, instead of a
    /// blocking prompt. Foreground only (a background
    /// shortcut refresh has nobody to read it), and
    /// activateIfPossible marks the operation
    /// unavailable on failure, so a batch toasts once.
    /// Pending toast with its queue time: presented on
    /// return to the foreground only while fresh; one
    /// queued over two minutes ago is dropped instead
    /// of explaining a fallback nobody remembers.
    private static var _pendingToast: (text: String, at: Date)?
    private static var _toastObserverInstalled = false
    static func showLoopbackToast(_ text: String) {
        guard !Task.isCancelled else { return }
        lock.lock(); _pendingToast = (text, Date())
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
        lock.lock(); let pending = _pendingToast; _pendingToast = nil; lock.unlock()
        guard let pending, Date().timeIntervalSince(pending.at) <= 120 else { return }
        let text = pending.text
        Task { @MainActor in
            guard UIApplication.shared.applicationState == .active,
                  let window = UIApplication.shared.connectedScenes
                    .compactMap({ ($0 as? UIWindowScene)?.windows.first(where: { $0.isKeyWindow }) }).first
            else {
                lock.lock(); if _pendingToast == nil { _pendingToast = pending }; lock.unlock()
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

    private static func activateLocked() async throws -> Bool {
        if hotspotPromptCancelledThisOperation { throw CancellationError() }
        if isActive { return true }
        if Task.isCancelled { return false }
        // This lease may have been marked while it
        // waited for the gate (its own earlier step).
        if unavailableThisOperation { return false }
        var status = await evaluateAsync()
        if status == .noAddress, !UserDefaults.standard.isAutoHotspotEnabled {
            // Pure cellular, switch off (Ann 2026-12-26):
            // prompt here, at the device step, before the
            // loopback opens or cellular data toggles.
            // Only reached with a supported system and a
            // Lockdown record (evaluate's noAddress), so
            // unsupported devices never see it. Turning
            // the prompt's switch on only saves it for
            // next time (the shortcut is probably not set
            // up yet, Ann 2026-12-26): this operation
            // still waits for a manual hotspot, 回环继续,
            // or 取消操作, and never jumps 开热点 — hence
            // the shortcut branch below is the else-if,
            // keyed on the switch as it was at entry.
            var promptsShown = 0
            while status == .noAddress {
                promptsShown += 1
                switch await HotspotPromptPresenter.present() {
                case .loopback:
                    debugLog("[DirectLockdown] 热点弹窗选了回环继续，走回环")
                    return false
                case .cancelled:
                    markHotspotPromptCancelledThisOperation()
                    throw CancellationError()
                case .unavailable:
                    // Background, or a foreground alert
                    // that never cleared: loopback, but
                    // say so with the usual toast instead
                    // of falling back silently.
                    debugLog("[DirectLockdown] 热点弹窗没法显示，走回环")
                    showLoopbackToast("没拿到Wi-Fi/热点地址，走回环")
                    return false
                case .addressAppeared:
                    debugLog("[DirectLockdown] 热点弹窗等待中地址出现，自动继续直连")
                    invalidateStatusCache()
                    status = await evaluateAsync()
                    if status == .noAddress {
                        // Manual address appeared, then
                        // vanished before the probe (the
                        // hotspot was toggled off again):
                        // ask once more instead of a late
                        // toast. Capped at two prompts so
                        // a flapping address cannot loop.
                        guard promptsShown < 2 else {
                            debugLog("[DirectLockdown] 手动热点地址又消失，弹窗已达上限，走回环")
                            showLoopbackToast("没拿到Wi-Fi/热点地址，走回环")
                            return false
                        }
                        debugLog("[DirectLockdown] 手动热点地址又消失，再弹一次弹窗")
                    }
                }
                if Task.isCancelled { return false }
            }
        } else if status == .noAddress {
            // Switch was already on at entry: jump
            // 开热点 and wait for the bridge address.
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
        // Leaving direct mode is cleanup: never
        // cancellable, or a cancelled fallback could
        // strand the endpoint/protocol in direct mode.
        _ = await activationGate.acquire(cancellable: false)
        await deactivateLocked(reason: reason)
        activationGate.release()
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

// MARK: - 开启个人热点 prompt (Ann 2026-12-26)
//
// Pure cellular, supported system, Lockdown record in
// hand, no Wi-Fi / hotspot-bridge address, and the
// 自动开启热点 switch off: instead of silently falling
// back (the old toast arrived after the loopback had
// already opened and cellular data had toggled), ask at
// the device step. Manual hotspot: the bridge address
// appearing dismisses the prompt and direct continues
// on its own. The switch only saves the setting for
// next time — on or off, the prompt stays and nothing
// jumps (the shortcut is probably not set up yet).
// 回环继续 falls back; 取消操作 ends the task. Copy,
// buttons and layout are Ann's; card shape follows the
// 自定义应用 ID dialog, icon / buttons / switch follow
// the theme color.

/// One-at-a-time gate with a FIFO queue. A cancellable
/// waiter that is cancelled while queued is removed
/// and resumed exactly once with false; removal under
/// the lock is what arbitrates against release()
/// granting it at the same moment — whichever removes
/// the waiter resumes it, the other finds nothing.
/// A waiter granted before its cancellation lands
/// returns true and its caller re-checks cancellation
/// and releases, so ownership is never leaked or
/// double-granted. Non-cancellable waiters (cleanup)
/// ignore cancellation and always run.
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    /// True when granted (release() is then owed),
    /// false only when cancelled while waiting.
    func acquire(cancellable: Bool) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if cancellable, Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: false)
                } else if !busy {
                    busy = true
                    lock.unlock()
                    continuation.resume(returning: true)
                } else {
                    waiters.append((id, continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            guard cancellable else { return }
            lock.lock()
            guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                lock.unlock()
                return
            }
            let waiter = waiters.remove(at: index)
            lock.unlock()
            waiter.continuation.resume(returning: false)
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            // Ownership passes straight to the next
            // waiter; busy stays true.
            let next = waiters.removeFirst()
            lock.unlock()
            next.continuation.resume(returning: true)
        }
    }
}

enum HotspotPromptChoice {
    case loopback
    case cancelled
    case addressAppeared
    case unavailable
}

@MainActor
private final class HotspotPromptPresenter {
    private var continuation: CheckedContinuation<HotspotPromptChoice, Never>?
    private var hosting: UIHostingController<HotspotPromptView>?
    private var pollTask: Task<Void, Never>?

    static func present() async -> HotspotPromptChoice {
        let presenter = HotspotPromptPresenter()
        return await withTaskCancellationHandler {
            await presenter.present()
        } onCancel: {
            Task { @MainActor in presenter.finish(.cancelled) }
        }
    }

    private func present() async -> HotspotPromptChoice {
        // Wait for a presentable moment instead of
        // silently falling back: a foreground alert
        // (or a view still being presented/dismissed)
        // gets up to 30s to clear, then the prompt
        // shows. Background never waits — a workflow
        // refresh has nobody to ask and goes loopback
        // at once. The manual-hotspot address landing
        // during the wait still auto-continues.
        let deadline = Date().addingTimeInterval(30)
        while true {
            if Task.isCancelled { return .cancelled }
            // Address landed between evaluate and here
            // (hotspot just opened by hand): no prompt.
            guard DirectLockdown.sourceAddresses(log: false).isEmpty else {
                return .addressAppeared
            }
            if UIApplication.shared.applicationState == .background {
                return .unavailable
            }
            if UIApplication.shared.applicationState == .active,
               let presenter = presentableViewController() {
                return await show(on: presenter)
            }
            guard Date() < deadline else { return .unavailable }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    private func presentableViewController() -> UIViewController? {
        guard let presenter = UIApplication.shared.topViewController(),
              !(presenter is UIAlertController),
              presenter.presentedViewController == nil,
              !presenter.isBeingPresented,
              !presenter.isBeingDismissed,
              presenter.view.window != nil
        else { return nil }
        return presenter
    }

    private func show(on presenter: UIViewController) async -> HotspotPromptChoice {
        debugLog("[DirectLockdown] 显示开启个人热点弹窗")
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let view = HotspotPromptView(
                onLoopback: { [weak self] in self?.finish(.loopback) },
                onCancel: { [weak self] in self?.finish(.cancelled) }
            )
            let hosting = UIHostingController(rootView: view)
            self.hosting = hosting
            // Centered card, tapping outside does not
            // dismiss; only the buttons or the hotspot
            // address appearing exit. The switch only
            // saves the setting and leaves the prompt up.
            hosting.modalPresentationStyle = .overFullScreen
            hosting.modalTransitionStyle = .crossDissolve
            hosting.view.backgroundColor = .clear
            presenter.present(hosting, animated: true)
            // Manual hotspot (step 3: 回到本页面，它会
            // 自己继续进行）: poll for the bridge
            // address while the prompt is up. Going to
            // Settings backgrounds us and the poll
            // pauses; returning resumes it and the
            // address is seen at once.
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    if !DirectLockdown.sourceAddresses(log: false).isEmpty {
                        self?.finish(.addressAppeared)
                        return
                    }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        }
    }

    private func finish(_ choice: HotspotPromptChoice) {
        guard let continuation else { return }
        self.continuation = nil
        pollTask?.cancel()
        pollTask = nil
        debugLog("[DirectLockdown] 热点弹窗结束：\(choice)")
        let hosting = self.hosting
        self.hosting = nil
        guard let hosting, hosting.presentingViewController != nil else {
            // Never actually presented (the presenter
            // vanished between the check and present):
            // dismiss would have nothing to animate.
            continuation.resume(returning: choice)
            return
        }
        // Resume only once the dismiss animation has
        // finished: the caller may jump to Shortcuts
        // （回环继续） or start direct work right away,
        // and neither may run under a half-dismissed
        // prompt.
        hosting.dismiss(animated: true) {
            continuation.resume(returning: choice)
        }
    }
}

private struct HotspotPromptContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct HotspotPromptView: View {
    var onLoopback: () -> Void
    var onCancel: () -> Void

    // Saves on toggle, on or off; the prompt stays up
    // and nothing jumps this time (Ann 2026-12-26).
    @AppStorage("isAutoHotspotEnabled") private var isAutoHotspotEnabled: Bool = true
    @State private var contentHeight: CGFloat = 500

    // Icon, buttons and switch follow the theme color
    // (Ann 2026-12-26), same source as the 自定义应用
    // ID dialog.
    private var theme: Color { Color(uiColor: ThemeManager.shared.primaryColor) }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                // Content scrolls inside the card and the
                // buttons stay fixed at its bottom, so a
                // small screen, landscape, or large text
                // can never push them out of reach. The
                // cap leaves room for the button row and
                // the vertical padding around the card.
                card(maxContentHeight: max(160, geometry.size.height - 105))
                    .frame(maxWidth: 420)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func card(maxContentHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                content
                    .background(GeometryReader { proxy in
                        Color.clear.preference(
                            key: HotspotPromptContentHeightKey.self,
                            value: proxy.size.height)
                    })
            }
            // Hug the content when it fits, cap and
            // scroll when it does not.
            .frame(height: min(contentHeight, maxContentHeight))
            .onPreferenceChange(HotspotPromptContentHeightKey.self) { height in
                if height > 0 { contentHeight = height }
            }

            SwiftUI.Divider().padding(.horizontal, 18)
            HStack(spacing: 0) {
                SwiftUI.Button("取消操作") { onCancel() }
                    .font(.system(size: 18))
                    .foregroundColor(theme)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                SwiftUI.Divider().frame(height: 24)
                SwiftUI.Button("回环继续") { onLoopback() }
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(theme)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(Color(uiColor: .systemBackground))
        // Match the native sheet corner radius, same
        // as the 自定义应用 ID dialog.
        .clipShape(RoundedRectangle(cornerRadius: 38, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(theme.opacity(0.15))
                        .frame(width: 56, height: 56)
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundColor(theme)
                }
                Text("开启个人热点")
                    .font(.system(size: 20, weight: .semibold))
            }
            .frame(maxWidth: .infinity)

            paragraph("你的设备支持免回环，蜂窝下需要开启热点才能进行，不用担心热点会在闲置90秒自动关闭")
            paragraph("不想开启热点可以点击「回环继续」，它会用回环继续进行。")
            paragraph("点击「取消操作」，本次任务终止。")

            VStack(alignment: .leading, spacing: 8) {
                step(1, "打开「设置 › 个人热点」。")
                step(2, "把「允许其他人加入」关掉，再打开。")
                step(3, "回到本页面，它会自己继续进行！")
            }

            Toggle(isOn: $isAutoHotspotEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动开启热点")
                        .font(.system(size: 16))
                        .foregroundColor(.primary)
                    Text("需配置好快捷指令使用")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
            }
            .tint(theme)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color(uiColor: .secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(.horizontal, 22)
        .padding(.top, 22)
        .padding(.bottom, 18)
    }

    private func paragraph(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("\(number).")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(theme)
                .frame(width: 22, alignment: .leading)
            Text(text)
                .font(.system(size: 15))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
