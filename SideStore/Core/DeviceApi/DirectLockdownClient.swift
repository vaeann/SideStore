//
//  DirectLockdownClient.swift
//  SideStore
//
//  Ann's fork (2026-12-25): the working half of loopback-free
//  direct mode. Pointing minimuxer at this device proved
//  broken on device (SS149/LC443): its second connection
//  (misagent) is closed by the system, Surge or not. So when
//  DirectLockdown is live, refresh/install do the work here
//  instead: own lockdown session, StartService, then talk to
//  misagent / afc / installation_proxy directly. Any failure
//  falls back to the loopback path (see MinimuxerWrapper).
//
//  Adapted from Gnoix (oilycn/Gnoix, AGPL-3.0, same license
//  as SideStore): Gnoix/AutoSign/Services/
//  LockdownInstallationClient.swift and
//  GnoixOpenSSLConnection.m — session/TLS/service flow, AFC
//  framing and the OpenSSL settings are theirs. Differences:
//  no address discovery or pairing judgement (DirectLockdown
//  already probed and picked the source address; the record
//  is read from the Lockdown pairing file), the connection
//  layer is Swift over the OpenSSL already linked through
//  minimuxer, and every socket uses the shape siboot V
//  proved on device: IPv4-mapped IPv6, bound to lo0, sourced
//  from the Wi-Fi/bridge address, aimed at ::ffff:0.0.0.0.
//  Needs proper testing on device.
//

import Foundation
import Darwin
import OpenSSL
import CryptoKit
import MinimuxerCommon
import Minimuxer

struct DirectLockdownError: Error, CustomStringConvertible {
    let stage: String
    let message: String
    var description: String { "[DirectClient] \(stage) 失败：\(message)" }
}

private func directError(_ stage: String, _ message: String) -> DirectLockdownError {
    debugLog("[DirectClient] \(stage) 失败：\(message)")
    return DirectLockdownError(stage: stage, message: message)
}

private func lastOpenSSLError() -> String {
    let code = ERR_get_error()
    guard code != 0 else { return "unknown OpenSSL error" }
    var buf = [CChar](repeating: 0, count: 256)
    ERR_error_string_n(code, &buf, buf.count)
    return String(cString: buf)
}

/// Cancellation flag handed to the blocking client
/// work on its serial queue: the async side sets it
/// from withTaskCancellationHandler, the queue side
/// checks it between chunks / progress reports.
final class DirectCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

// MARK: - Connection (GnoixOpenSSLConnection, Swift port)

/// One direct TCP connection to a service on this device,
/// optionally upgraded to mutual TLS with the Lockdown
/// record's host certificate/key. Blocking I/O: callers run
/// it on DirectLockdownClient's serial queue, never main.
final class DirectConnection {
    private var fd: Int32 = -1
    private var ctx: OpaquePointer?
    private var ssl: OpaquePointer?
    private var packetCounter: UInt64 = 0
    let stage: String
    /// User cancellation (Ann 2026-12-25): checked
    /// between chunks and while a read/write waits, so
    /// cancelling an install stops the transfer instead
    /// of finishing it in the background.
    var cancelFlag: DirectCancelFlag?
    /// Overall deadline for progress waits (install /
    /// delete): a device that keeps reporting progress
    /// must not hold the operation forever.
    var deadline: Date?

    /// Throws CancellationError when cancelled, a
    /// directError when the overall deadline passed.
    func checkCancelAndDeadline() throws {
        if cancelFlag?.isCancelled == true {
            debugLog("[DirectClient] \(stage) 已取消，停下")
            throw CancellationError()
        }
        if let deadline, Date() > deadline {
            throw directError(stage, "超过总时限还没完成，超时")
        }
    }

    init(source: String, port: Int, stage: String, timeout: TimeInterval = 6,
         destination: String = "0.0.0.0") throws {
        self.stage = stage
        let sock = socket(AF_INET6, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw directError(stage, "socket 失败 errno=\(errno)")
        }
        var ok = false
        defer {
            if !ok {
                Darwin.close(sock)
            }
        }

        var v6only: Int32 = 0
        setsockopt(sock, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
        // IPV6_BOUND_IF (125 on Darwin): out through lo0 so a
        // VPN in the way (Surge) never sees this connection.
        var loIndex = if_nametoindex("lo0")
        if setsockopt(sock, IPPROTO_IPV6, 125, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) != 0 {
            debugLog("[DirectClient] \(stage) BOUND_IF lo0 失败 errno=\(errno)")
        }
        var noSigPipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var bindAddr = sockaddr_in6()
        bindAddr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        bindAddr.sin6_family = sa_family_t(AF_INET6)
        guard inet_pton(AF_INET6, "::ffff:\(source)", &bindAddr.sin6_addr) == 1 else {
            throw directError(stage, "源地址无效 \(source)")
        }
        let bindRc = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRc == 0 else {
            throw directError(stage, "bind ::ffff:\(source) 失败 errno=\(errno)")
        }

        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = UInt16(port).bigEndian
        inet_pton(AF_INET6, "::ffff:\(destination)", &dest.sin6_addr)

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        let connectRc = withUnsafePointer(to: &dest) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if connectRc != 0 {
            guard errno == EINPROGRESS else {
                throw directError(stage, "connect 端口 \(port) 失败 errno=\(errno)")
            }
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&pfd, 1, Int32(max(1, timeout) * 1000))
            guard pr > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
                throw directError(stage, "connect 端口 \(port) 超时/失败 poll=\(pr) errno=\(errno)")
            }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
            guard soError == 0 else {
                throw directError(stage, "connect 端口 \(port) SO_ERROR=\(soError)")
            }
        }
        _ = fcntl(sock, F_SETFL, flags)
        var tv = timeval(tv_sec: 45, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var noDelay: Int32 = 1
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        fd = sock
        ok = true
        debugLog("[DirectClient] \(stage) 已连上端口 \(port)（源 \(source)，目的 \(destination)，绑 lo0）")
    }

    deinit { close() }

    func close() {
        if let ssl {
            SSL_shutdown(ssl)
            SSL_free(ssl)
            self.ssl = nil
        }
        if let ctx {
            SSL_CTX_free(ctx)
            self.ctx = nil
        }
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    func nextPacketNum() -> UInt64 {
        packetCounter += 1
        return packetCounter
    }

    /// Mutual TLS with the record's host cert/key, Gnoix's
    /// settings: verify none, security level 0, TLS1.0 floor
    /// (SSL_CTX_set_min_proto_version is a macro; the ctrl
    /// call below is what it expands to).
    func upgradeToTLS(hostCert: Data, hostKey: Data) throws {
        guard fd >= 0 else { throw directError(stage, "TLS 升级时 socket 已关闭") }
        ERR_clear_error()
        guard let ctx = SSL_CTX_new(TLS_client_method()) else {
            throw directError(stage, "SSL_CTX_new 失败：\(lastOpenSSLError())")
        }
        var ctxOwned = true
        defer { if ctxOwned { SSL_CTX_free(ctx) } }
        _ = SSL_CTX_ctrl(ctx, 123 /* SSL_CTRL_SET_MIN_PROTO_VERSION */, 0x0301 /* TLS1_VERSION */, nil)
        SSL_CTX_set_security_level(ctx, 0)
        SSL_CTX_set_verify(ctx, 0 /* SSL_VERIFY_NONE */, nil)

        guard let cert = Self.parseCertificate(hostCert) else {
            throw directError(stage, "解析 HostCertificate 失败：\(lastOpenSSLError())")
        }
        defer { X509_free(cert) }
        guard let key = Self.parsePrivateKey(hostKey) else {
            throw directError(stage, "解析 HostPrivateKey 失败：\(lastOpenSSLError())")
        }
        defer { EVP_PKEY_free(key) }
        guard SSL_CTX_use_certificate(ctx, cert) == 1 else {
            throw directError(stage, "加载 HostCertificate 失败：\(lastOpenSSLError())")
        }
        guard SSL_CTX_use_PrivateKey(ctx, key) == 1 else {
            throw directError(stage, "加载 HostPrivateKey 失败：\(lastOpenSSLError())")
        }
        guard let ssl = SSL_new(ctx) else {
            throw directError(stage, "SSL_new 失败：\(lastOpenSSLError())")
        }
        SSL_set_fd(ssl, fd)
        let rc = SSL_connect(ssl)
        guard rc == 1 else {
            let sslErr = SSL_get_error(ssl, rc)
            let detail = lastOpenSSLError()
            SSL_free(ssl)
            throw directError(stage, "TLS 握手失败 sslErr=\(sslErr) errno=\(errno)：\(detail)")
        }
        self.ctx = ctx
        ctxOwned = false
        self.ssl = ssl
        debugLog("[DirectClient] \(stage) TLS 已升级")
    }

    private static func looksLikePEM(_ data: Data) -> Bool {
        data.count >= 16 && String(bytes: data.prefix(64), encoding: .ascii)?.contains("-----BEGIN") == true
    }

    private static func parseCertificate(_ data: Data) -> OpaquePointer? {
        if looksLikePEM(data) {
            return data.withUnsafeBytes { buf in
                guard let bio = BIO_new_mem_buf(buf.baseAddress, Int32(data.count)) else { return nil }
                defer { BIO_free(bio) }
                return PEM_read_bio_X509(bio, nil, nil, nil)
            }
        }
        return data.withUnsafeBytes { buf in
            var ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return d2i_X509(nil, &ptr, data.count)
        }
    }

    private static func parsePrivateKey(_ data: Data) -> OpaquePointer? {
        if looksLikePEM(data) {
            return data.withUnsafeBytes { buf in
                guard let bio = BIO_new_mem_buf(buf.baseAddress, Int32(data.count)) else { return nil }
                defer { BIO_free(bio) }
                return PEM_read_bio_PrivateKey(bio, nil, nil, nil)
            }
        }
        return data.withUnsafeBytes { buf in
            var ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return d2i_AutoPrivateKey(nil, &ptr, data.count)
        }
    }

    func send(_ data: Data) throws {
        guard fd >= 0 else { throw directError(stage, "发送时 socket 已关闭") }
        var sent = 0
        while sent < data.count {
            try checkCancelAndDeadline()
            let chunk = min(data.count - sent, 65536)
            var n = 0
            if let ssl {
                n = data.withUnsafeBytes { buf in
                    Int(SSL_write(ssl, buf.baseAddress!.advanced(by: sent), Int32(chunk)))
                }
                if n <= 0 {
                    let sslErr = SSL_get_error(ssl, Int32(n))
                    if sslErr == SSL_ERROR_WANT_WRITE || sslErr == SSL_ERROR_WANT_READ {
                        try checkCancelAndDeadline()
                        continue
                    }
                    throw directError(stage, "TLS 写入失败 sslErr=\(sslErr) errno=\(errno)：\(lastOpenSSLError())")
                }
            } else {
                n = data.withUnsafeBytes { buf in
                    Darwin.send(fd, buf.baseAddress!.advanced(by: sent), chunk, 0)
                }
                if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    try checkCancelAndDeadline()
                    continue
                }
                guard n > 0 else {
                    throw directError(stage, "TCP 写入失败 errno=\(errno)")
                }
            }
            sent += n
        }
    }

    func receiveExact(_ count: Int, timeout: TimeInterval = 45) throws -> Data {
        guard fd >= 0 else { throw directError(stage, "读取时 socket 已关闭") }
        if count == 0 { return Data() }
        // With a cancel flag / deadline, wake every 5s
        // to check them instead of blocking out the
        // whole read timeout. Without either, the read
        // timeout is also the overall cap: a TLS read
        // that keeps timing out (WANT_READ) must end,
        // not loop forever.
        let readDeadline = deadline ?? Date().addingTimeInterval(max(5, timeout))
        let slice = (cancelFlag != nil || deadline != nil) ? min(timeout, 5) : timeout
        var tv = timeval(tv_sec: Int(max(1, slice)), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data(count: count)
        var received = 0
        while received < count {
            try checkCancelAndDeadline()
            if Date() > readDeadline {
                throw directError(stage, "读取超时 已读 \(received)/\(count)")
            }
            let chunk = min(count - received, 65536)
            var n = 0
            if let ssl {
                n = buffer.withUnsafeMutableBytes { buf in
                    Int(SSL_read(ssl, buf.baseAddress!.advanced(by: received), Int32(chunk)))
                }
                if n <= 0 {
                    let sslErr = SSL_get_error(ssl, Int32(n))
                    if sslErr == SSL_ERROR_WANT_READ || sslErr == SSL_ERROR_WANT_WRITE {
                        try checkCancelAndDeadline()
                        continue
                    }
                    throw directError(stage, "TLS 读取失败 已读 \(received)/\(count) sslErr=\(sslErr) errno=\(errno)：\(lastOpenSSLError())")
                }
            } else {
                n = buffer.withUnsafeMutableBytes { buf in
                    recv(fd, buf.baseAddress!.advanced(by: received), chunk, 0)
                }
                if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    try checkCancelAndDeadline()
                    continue
                }
                guard n > 0 else {
                    throw directError(stage, "TCP 读取失败 已读 \(received)/\(count) errno=\(errno)")
                }
            }
            received += n
        }
        return buffer
    }

    /// One raw read (debugserver speaks GDB RSP, not
    /// plists). Returns whatever one recv/SSL_read gave.
    func receiveSome(timeout: TimeInterval = 30) throws -> Data {
        guard fd >= 0 else { throw directError(stage, "读取时 socket 已关闭") }
        let readDeadline = deadline ?? Date().addingTimeInterval(max(5, timeout))
        let slice = (cancelFlag != nil || deadline != nil) ? min(timeout, 5) : timeout
        var tv = timeval(tv_sec: Int(max(1, slice)), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data(count: 8192)
        while true {
            try checkCancelAndDeadline()
            if Date() > readDeadline {
                throw directError(stage, "读取超时")
            }
            var n = 0
            if let ssl {
                n = buffer.withUnsafeMutableBytes { buf in
                    Int(SSL_read(ssl, buf.baseAddress!, 8192))
                }
                if n <= 0 {
                    let sslErr = SSL_get_error(ssl, Int32(n))
                    if sslErr == SSL_ERROR_WANT_READ || sslErr == SSL_ERROR_WANT_WRITE {
                        try checkCancelAndDeadline()
                        continue
                    }
                    throw directError(stage, "TLS 读取失败 sslErr=\(sslErr) errno=\(errno)：\(lastOpenSSLError())")
                }
            } else {
                n = buffer.withUnsafeMutableBytes { buf in
                    recv(fd, buf.baseAddress!, 8192, 0)
                }
                if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    try checkCancelAndDeadline()
                    continue
                }
                guard n > 0 else {
                    throw directError(stage, "TCP 读取失败 errno=\(errno)")
                }
            }
            return buffer.prefix(n)
        }
    }

    // MARK: Plist frames (u32 BE length + XML plist)

    func sendPlist(_ dict: [String: Any]) throws {
        let body = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        var frame = Data()
        var lengthBE = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(body)
        try send(frame)
    }

    func receivePlist(timeout: TimeInterval = 45) throws -> [String: Any] {
        let header = try receiveExact(4, timeout: timeout)
        let length = header.withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        guard length > 0, length < 10_000_000 else {
            throw directError(stage, "plist 长度异常 \(length)")
        }
        let payload = try receiveExact(Int(length), timeout: timeout)
        guard let plist = try PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any] else {
            throw directError(stage, "plist 解析失败")
        }
        return plist
    }

    func request(_ dict: [String: Any], timeout: TimeInterval = 45) throws -> [String: Any] {
        try sendPlist(dict)
        return try receivePlist(timeout: timeout)
    }
}

// MARK: - Lockdown session

/// One lockdown session on a direct connection: QueryType,
/// StartSession, TLS, then StartService per service. The
/// record comes from the Lockdown pairing file on disk
/// (legacy combined file as fallback, same files
/// DirectLockdown.hasLockdownRecord checks).
private final class DirectSession {
    let source: String
    private let hostCert: Data
    private let hostKey: Data
    private let lockdown: DirectConnection
    private var sessionID: String?
    private let escrowBag: Data?
    private var heartbeat: DirectConnection?
    private var heartbeatStopped = false

    init(source: String) throws {
        self.source = source
        let record = try Self.loadRecord()
        guard let cert = record["HostCertificate"] as? Data, !cert.isEmpty,
              let key = record["HostPrivateKey"] as? Data, !key.isEmpty,
              let hostID = record["HostID"] as? String, !hostID.isEmpty else {
            throw directError("读 Lockdown 记录", "缺 HostCertificate/HostPrivateKey/HostID")
        }
        hostCert = cert
        hostKey = key
        escrowBag = record["EscrowBag"] as? Data

        let conn = try DirectConnection(source: source, port: 62078, stage: "lockdownd")
        lockdown = conn
        do {
            let query = try conn.request(["Label": "SideStore", "Request": "QueryType"])
            guard query["Type"] as? String == "com.apple.mobile.lockdown" else {
                throw directError("QueryType", "响应异常 \(query)")
            }
            debugLog("[DirectClient] QueryType 正常")
            var start: [String: Any] = ["Label": "SideStore", "Request": "StartSession", "HostID": hostID]
            if let buid = record["SystemBUID"] as? String, !buid.isEmpty {
                start["SystemBUID"] = buid
            }
            let resp = try conn.request(start)
            if let error = resp["Error"] as? String {
                throw directError("StartSession", "被拒 \(error)")
            }
            let sid = resp["SessionID"] as? String ?? ""
            guard !sid.isEmpty || resp["Result"] as? String == "Success" else {
                throw directError("StartSession", "没返回 SessionID \(resp)")
            }
            sessionID = sid.isEmpty ? nil : sid
            let enableSSL = (resp["EnableSessionSSL"] as? Bool) ?? (resp["EnableServiceSSL"] as? Bool) ?? true
            debugLog("[DirectClient] StartSession 成功 EnableSSL=\(enableSSL)")
            if enableSSL {
                try conn.upgradeToTLS(hostCert: cert, hostKey: key)
            }
        } catch {
            conn.close()
            throw error
        }
    }

    /// Lockdown GetValue on the session (UniqueDeviceID,
    /// UniqueChipID, ProductVersion...).
    func lockdownValue(_ key: String) throws -> Any? {
        let resp = try lockdown.request(
            ["Label": "SideStore", "Request": "GetValue", "Key": key])
        if let error = resp["Error"] as? String {
            throw directError("GetValue \(key)", error)
        }
        return resp["Value"]
    }

    /// Heartbeat (siboot V classic session): answer
    /// Marco with Polo on its own thread until close.
    func startHeartbeat(destination: String) throws {
        let conn = try service("com.apple.mobile.heartbeat", destination: destination)
        heartbeat = conn
        debugLog("[DirectClient] heartbeat 已开（目的 \(destination)）")
        Thread.detachNewThread { [weak self] in
            while let self, !self.heartbeatStopped {
                do {
                    let msg = try conn.receivePlist(timeout: 45)
                    if msg["Command"] as? String == "SleepyTime" {
                        debugLog("[DirectClient] heartbeat 收到 SleepyTime，结束")
                        return
                    }
                    if msg["Interval"] != nil || msg["Command"] as? String == "Marco" {
                        try conn.sendPlist(["Command": "Polo"])
                        debugLog("[DirectClient] heartbeat Marco 已回 Polo")
                    }
                } catch {
                    if !self.heartbeatStopped {
                        debugLog("[DirectClient] heartbeat 结束：\(error)")
                    }
                    return
                }
            }
        }
    }

    func close() {
        heartbeatStopped = true
        heartbeat?.close()
        heartbeat = nil
        if let sessionID {
            _ = try? lockdown.request(
                ["Label": "SideStore", "Request": "StopSession", "SessionID": sessionID], timeout: 4)
            self.sessionID = nil
        }
        lockdown.close()
        debugLog("[DirectClient] 会话关闭")
    }

    /// StartService on the lockdown session, then a fresh
    /// direct connection to the service port (TLS when
    /// lockdownd says so). This second connection is the one
    /// minimuxer lost; here it is bound like the first.
    func service(_ name: String, destination: String = "0.0.0.0",
                 withEscrowBag: Bool = false) throws -> DirectConnection {
        var req: [String: Any] = ["Label": "SideStore", "Request": "StartService", "Service": name]
        if withEscrowBag {
            guard let escrowBag, !escrowBag.isEmpty else {
                throw directError("StartService \(name)", "记录里没有 EscrowBag")
            }
            req["EscrowBag"] = escrowBag
            debugLog("[DirectClient] StartService \(name) 带 EscrowBag \(escrowBag.count) 字节")
        }
        let resp = try lockdown.request(req)
        guard let port = resp["Port"] as? Int else {
            throw directError("StartService \(name)", "没返回端口 \(resp)")
        }
        let enableSSL = resp["EnableServiceSSL"] as? Bool ?? false
        debugLog("[DirectClient] StartService \(name) 端口=\(port) EnableSSL=\(enableSSL)")
        let conn = try DirectConnection(source: source, port: port, stage: name,
                                        destination: destination)
        if enableSSL {
            do {
                try conn.upgradeToTLS(hostCert: hostCert, hostKey: hostKey)
            } catch {
                conn.close()
                throw error
            }
        }
        return conn
    }

    private static func loadRecord() throws -> [String: Any] {
        let docs = FileManager.default.documentsDirectory
        for name in [AppConstants.Pairing.lockdownPairingFileName,
                     AppConstants.Pairing.legacyPairingFileName] {
            let url = docs.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               plist["HostCertificate"] != nil {
                debugLog("[DirectClient] Lockdown 记录读自 \(name)")
                return plist
            }
        }
        throw directError("读 Lockdown 记录", "两个配对文件都没有 Lockdown 记录")
    }
}

// MARK: - AFC (framing from Gnoix, aligned to libimobiledevice afc.c)

private enum DirectAFC {
    static func mkdir(_ conn: DirectConnection, _ path: String) throws {
        var payload = Data(path.utf8)
        payload.append(0)
        try conn.send(packet(conn, op: 0x09, payload: payload, thisLength: 40 + payload.count))
        _ = try readPacket(conn)
    }

    static func upload(_ conn: DirectConnection, remotePath: String, data: Data) throws {
        let handle = try open(conn, remotePath)
        do {
            var offset = 0
            while offset < data.count {
                try conn.checkCancelAndDeadline()
                let chunk = data.subdata(in: offset..<min(offset + 131072, data.count))
                try write(conn, handle: handle, data: chunk)
                offset += chunk.count
            }
            try closeFile(conn, handle: handle)
        } catch {
            _ = try? closeFile(conn, handle: handle)
            throw error
        }
        debugLog("[DirectClient] AFC 上传完成 \(remotePath) \(data.count) 字节")
    }

    static func uploadFile(_ conn: DirectConnection, remotePath: String, fileURL: URL) throws {
        let handle = try open(conn, remotePath)
        do {
            let file = try FileHandle(forReadingFrom: fileURL)
            defer { try? file.close() }
            var total = 0
            while true {
                try conn.checkCancelAndDeadline()
                let chunk = file.readData(ofLength: 131072)
                if chunk.isEmpty { break }
                try write(conn, handle: handle, data: chunk)
                total += chunk.count
            }
            try closeFile(conn, handle: handle)
            debugLog("[DirectClient] AFC 上传完成 \(remotePath) \(total) 字节")
        } catch {
            _ = try? closeFile(conn, handle: handle)
            throw error
        }
    }

    private static func open(_ conn: DirectConnection, _ path: String) throws -> UInt64 {
        var payload = Data()
        var mode: UInt64 = 3 // AFC_FOPEN_WRONLY: O_WRONLY|O_CREAT|O_TRUNC
        withUnsafeBytes(of: &mode) { payload.append(contentsOf: $0) }
        payload.append(Data(path.utf8))
        payload.append(0)
        try conn.send(packet(conn, op: 0x0d, payload: payload, thisLength: 40 + payload.count))
        let resp = try readPacket(conn)
        if resp.op == 0x01 { try checkStatus(resp, "打开 \(path)") }
        guard resp.payload.count >= 8 else {
            throw directError("AFC 打开 \(path)", "返回句柄长度不足")
        }
        return resp.payload.withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
    }

    private static func write(_ conn: DirectConnection, handle: UInt64, data: Data) throws {
        var payload = Data()
        var h = handle.littleEndian
        withUnsafeBytes(of: &h) { payload.append(contentsOf: $0) }
        payload.append(data)
        try conn.send(packet(conn, op: 0x10, payload: payload, thisLength: 48))
        try checkStatus(try readPacket(conn), "写入")
    }

    private static func closeFile(_ conn: DirectConnection, handle: UInt64) throws {
        var payload = Data()
        var h = handle.littleEndian
        withUnsafeBytes(of: &h) { payload.append(contentsOf: $0) }
        try conn.send(packet(conn, op: 0x14, payload: payload, thisLength: 48))
        try checkStatus(try readPacket(conn), "关闭")
    }

    private static func packet(_ conn: DirectConnection, op: UInt64, payload: Data, thisLength: Int) -> Data {
        var data = Data([0x43, 0x46, 0x41, 0x36, 0x4c, 0x50, 0x41, 0x41]) // "CFA6LPAA"
        for value in [UInt64(40 + payload.count), UInt64(thisLength), conn.nextPacketNum(), op] {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(payload)
        return data
    }

    private static func readPacket(_ conn: DirectConnection) throws -> (op: UInt64, payload: Data) {
        let header = try conn.receiveExact(40)
        guard header.prefix(8) == Data([0x43, 0x46, 0x41, 0x36, 0x4c, 0x50, 0x41, 0x41]) else {
            throw directError("AFC 读响应", "包头魔数不对")
        }
        let entireLen = header.subdata(in: 8..<16).withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
        let op = header.subdata(in: 32..<40).withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
        guard entireLen >= 40, entireLen < 64 * 1024 * 1024 else {
            throw directError("AFC 读响应", "包长度异常 \(entireLen)")
        }
        let payload = entireLen > 40 ? try conn.receiveExact(Int(entireLen) - 40) : Data()
        return (op, payload)
    }

    private static func checkStatus(_ resp: (op: UInt64, payload: Data), _ action: String) throws {
        guard resp.op == 0x01, resp.payload.count >= 8 else { return }
        let status = resp.payload.withUnsafeBytes { $0.load(as: UInt64.self) }.littleEndian
        guard status == 0 else {
            throw directError("AFC \(action)", "错误码 \(status)")
        }
    }
}

// MARK: - Client entry points

/// Direct-mode work: provisioning profile (refresh), AFC
/// staging + installation_proxy (install). Staging paths
/// match minimuxer's (PublicStaging/<bundleId>/app.ipa,
/// .../<appName>) so a direct failure can fall back to the
/// loopback path mid-install and still find the package.
enum DirectLockdownClient {
    private static let queue = DispatchQueue(label: "com.SideStore.direct-lockdown", qos: .userInitiated)
    /// Health-page checks run here, not on the work
    /// queue (Ann 2026-12-25): opening the health page
    /// during an install must not wait for the install.
    /// Safe alongside the work queue: every check opens
    /// its own session/socket/OpenSSL context, and the
    /// OpenSSL error queue is per-thread.
    private static let healthQueue = DispatchQueue(label: "com.SideStore.direct-lockdown-health", qos: .userInitiated)

    private static func run<T>(on targetQueue: DispatchQueue? = nil,
                               _ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            (targetQueue ?? queue).async {
                do { cont.resume(returning: try body()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    /// Work the user can cancel (transfer / install /
    /// delete): task cancellation sets the flag the
    /// blocking queue side checks between chunks and
    /// progress reports.
    private static func runCancellable<T>(_ body: @escaping (DirectCancelFlag) throws -> T) async throws -> T {
        let flag = DirectCancelFlag()
        return try await withTaskCancellationHandler {
            try await run { try body(flag) }
        } onCancel: {
            flag.cancel()
            debugLog("[DirectClient] 收到取消，通知直连队列停下")
        }
    }

    /// misagent three variants in order (Ann 2026-12-26):
    /// 1 destination = source address (Gnoix shape),
    /// 2 plus heartbeat (siboot V), 3 plus EscrowBag
    /// (idevice). Each variant a fresh session; the log
    /// names the variant that worked. Other services
    /// keep the proven 0.0.0.0 shape.
    private static func misagentRequest(source: String, timeout: TimeInterval,
                                        _ body: [String: Any]) throws -> [String: Any] {
        var lastError: Error?
        for variant in 1...3 {
            do {
                debugLog("[DirectClient] misagent 变体 \(variant) 开始")
                let session = try DirectSession(source: source)
                defer { session.close() }
                if variant >= 2 {
                    try session.startHeartbeat(destination: source)
                }
                let mis = try session.service("com.apple.misagent",
                                              destination: source,
                                              withEscrowBag: variant >= 3)
                defer { mis.close() }
                try mis.sendPlist(body)
                let resp = try mis.receivePlist(timeout: timeout)
                debugLog("[DirectClient] misagent 变体 \(variant) 通")
                return resp
            } catch {
                debugLog("[DirectClient] misagent 变体 \(variant) 失败：\(error)")
                lastError = error
            }
        }
        throw lastError ?? directError("misagent", "三变体全失败")
    }

    static func installProvisioningProfile(_ profileData: Data, source: String) async throws {
        try await run {
            debugLog("[DirectClient] 直连装描述文件 \(profileData.count) 字节，源 \(source)")
            let resp = try misagentRequest(source: source, timeout: 30,
                ["MessageType": "Install", "Profile": profileData, "ProfileType": "Provisioning"])
            if let status = resp["Status"] as? Int, status != 0 {
                throw directError("misagent 装描述文件", resp["Error"] as? String ?? "状态码 \(status)")
            }
            debugLog("[DirectClient] misagent 装描述文件成功")
        }
    }

    static func sendIpa(bundleId: String, data: Data, source: String) async throws {
        try await runCancellable { flag in
            debugLog("[DirectClient] 直连 AFC 传 IPA \(bundleId) \(data.count) 字节，源 \(source)")
            let session = try DirectSession(source: source)
            defer { session.close() }
            let afc = try session.service("com.apple.afc")
            afc.cancelFlag = flag
            defer { afc.close() }
            _ = try? DirectAFC.mkdir(afc, "PublicStaging")
            _ = try? DirectAFC.mkdir(afc, "PublicStaging/\(bundleId)")
            try DirectAFC.upload(afc, remotePath: "PublicStaging/\(bundleId)/app.ipa", data: data)
        }
    }

    static func sendAppBundle(bundleId: String, appURL: URL, source: String) async throws {
        try await runCancellable { flag in
            debugLog("[DirectClient] 直连 AFC 传应用包 \(bundleId) \(appURL.lastPathComponent)，源 \(source)")
            let session = try DirectSession(source: source)
            defer { session.close() }
            let afc = try session.service("com.apple.afc")
            afc.cancelFlag = flag
            defer { afc.close() }
            let remoteRoot = "PublicStaging/\(bundleId)/\(appURL.lastPathComponent)"
            _ = try? DirectAFC.mkdir(afc, "PublicStaging")
            _ = try? DirectAFC.mkdir(afc, "PublicStaging/\(bundleId)")
            _ = try? DirectAFC.mkdir(afc, remoteRoot)
            guard let enumerator = FileManager.default.enumerator(
                at: appURL, includingPropertiesForKeys: [.isDirectoryKey]) else {
                throw directError("AFC 传应用包", "枚举 \(appURL.path) 失败")
            }
            var files = 0
            for case let fileURL as URL in enumerator {
                try afc.checkCancelAndDeadline()
                guard fileURL.path.hasPrefix(appURL.path) else {
                    throw directError("AFC 传应用包", "路径对不上 \(fileURL.path)")
                }
                let relative = String(fileURL.path.dropFirst(appURL.path.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if relative.isEmpty { continue }
                let remote = "\(remoteRoot)/\(relative)"
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir)
                if isDir.boolValue {
                    _ = try? DirectAFC.mkdir(afc, remote)
                } else {
                    try DirectAFC.uploadFile(afc, remotePath: remote, fileURL: fileURL)
                    files += 1
                }
            }
            debugLog("[DirectClient] AFC 传应用包完成 \(files) 个文件")
        }
    }

    /// installation_proxy Install on an already-staged
    /// package. Self-reinstall kills this process before
    /// Complete can arrive, so Gnoix's rule (channel ends
    /// past 70% counts as done) applies ONLY to self
    /// reinstall (Ann 2026-12-25): a normal app whose
    /// channel ends early is a failure and the caller
    /// falls back to the loopback and retries.
    static func installPackage(path: String, source: String, isSelfReinstall: Bool) async throws {
        try await runCancellable { flag in
            debugLog("[DirectClient] 直连 installation_proxy 装 \(path)，源 \(source)")
            let session = try DirectSession(source: source)
            defer { session.close() }
            let proxy = try session.service("com.apple.mobile.installation_proxy")
            proxy.cancelFlag = flag
            // Overall cap (Ann 2026-12-25): progress
            // reports alone must not hold this forever.
            // 15 minutes is far past a local install;
            // past it, fail and let the caller fall back
            // to the loopback.
            proxy.deadline = Date().addingTimeInterval(15 * 60)
            defer { proxy.close() }
            try proxy.sendPlist([
                "Command": "Install",
                "PackagePath": path,
                "ClientOptions": ["PackageType": "Developer"],
            ])
            var maxPercent: Double = 0
            while true {
                try proxy.checkCancelAndDeadline()
                let resp: [String: Any]
                do {
                    resp = try proxy.receivePlist(timeout: 120)
                } catch {
                    // Cancel / overall timeout never count
                    // as the self-reinstall channel ending.
                    if error is CancellationError { throw error }
                    try proxy.checkCancelAndDeadline()
                    if isSelfReinstall && maxPercent >= 70 {
                        debugLog("[DirectClient] 自装覆盖安装进度 \(Int(maxPercent))% 后通道结束，判定完成")
                        return
                    }
                    throw error
                }
                if let error = resp["Error"] as? String {
                    throw directError("installation_proxy 装 \(path)",
                                      resp["ErrorDescription"] as? String ?? error)
                }
                let percent = (resp["PercentComplete"] as? Double)
                    ?? Double(resp["PercentComplete"] as? Int ?? 0)
                maxPercent = max(maxPercent, percent)
                let status = resp["Status"] as? String ?? ""
                debugLog("[DirectClient] 安装进度 \(status) \(Int(percent))%")
                if status == "Complete" {
                    debugLog("[DirectClient] installation_proxy 装完成 \(path)")
                    return
                }
            }
        }
    }

    // MARK: Delete / deactivate / dump (Ann 2026-12-25:
    // direct supports it -> all direct, no loopback jump)

    /// installation_proxy Uninstall, same command
    /// minimuxer's installation_proxy_uninstall sends.
    static func removeApp(bundleId: String, source: String) async throws {
        try await runCancellable { flag in
            debugLog("[DirectClient] 直连删除应用 \(bundleId)，源 \(source)")
            let session = try DirectSession(source: source)
            defer { session.close() }
            let proxy = try session.service("com.apple.mobile.installation_proxy")
            proxy.cancelFlag = flag
            // Overall cap, same reasoning as install;
            // a local uninstall is seconds, 5 minutes
            // is far past it.
            proxy.deadline = Date().addingTimeInterval(5 * 60)
            defer { proxy.close() }
            try proxy.sendPlist([
                "Command": "Uninstall",
                "ApplicationIdentifier": bundleId,
                "ClientOptions": [String: Any](),
            ])
            while true {
                try proxy.checkCancelAndDeadline()
                let resp = try proxy.receivePlist(timeout: 120)
                if let error = resp["Error"] as? String {
                    throw directError("installation_proxy 删除 \(bundleId)",
                                      resp["ErrorDescription"] as? String ?? error)
                }
                let status = resp["Status"] as? String ?? ""
                debugLog("[DirectClient] 删除进度 \(status)")
                if status == "Complete" {
                    debugLog("[DirectClient] 删除完成 \(bundleId)")
                    return
                }
            }
        }
    }

    /// Deactivate = misagent Remove by bundle identifier,
    /// same as minimuxer's misagent_remove.
    static func removeProvisioningProfile(id: String, source: String) async throws {
        try await run {
            debugLog("[DirectClient] 直连停用（删描述文件）\(id)，源 \(source)")
            let resp = try misagentRequest(source: source, timeout: 30,
                ["MessageType": "Remove", "ProfileID": id, "ProfileType": "Provisioning"])
            if let status = resp["Status"] as? Int, status != 0 {
                throw directError("misagent 删描述文件 \(id)",
                                  resp["Error"] as? String ?? "状态码 \(status)")
            }
            debugLog("[DirectClient] misagent 删描述文件成功 \(id)")
        }
    }

    // misagent CopyAll, written out exactly like the
    // minimuxer dumpProfiles (Profiles folder, one
    // mobileprovision plus plist per profile; zip mode
    // zips the folder via NSFileCoordinator forUploading).
    static func dumpProfiles(docsPath: String, mode: ProfileDumpMode, source: String) async throws -> String {
        try await run {
            debugLog("[DirectClient] 直连导出描述文件到 \(docsPath)，源 \(source)")
            let resp = try misagentRequest(source: source, timeout: 60,
                ["MessageType": "CopyAll", "ProfileType": "Provisioning"])
            if let status = resp["Status"] as? Int, status != 0 {
                throw directError("misagent CopyAll",
                                  resp["Error"] as? String ?? "状态码 \(status)")
            }
            let profiles = resp["Payload"] as? [Data] ?? []
            debugLog("[DirectClient] misagent CopyAll 拿到 \(profiles.count) 个描述文件")
            // Empty is a failure, not an empty export
            // reported as done (Ann 2026-12-25); the
            // caller falls back to the loopback.
            guard !profiles.isEmpty else {
                throw directError("misagent CopyAll", "返回 0 个描述文件")
            }

            let path = docsPath.hasPrefix("file://") ? String(docsPath.dropFirst(7)) : docsPath
            let staging: String
            switch mode {
            case .raw:
                staging = path.hasSuffix("/Profiles") || path.hasSuffix("/Profiles/")
                    ? path : "\(path)/Profiles"
            case .zip:
                staging = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathComponent("Profiles").path
            }
            try FileManager.default.createDirectory(
                atPath: staging, withIntermediateDirectories: true)
            let xmlPrefix = "<?xml version=".data(using: .utf8)!
            let xmlSuffix = "</plist>".data(using: .utf8)!
            for (i, profileData) in profiles.enumerated() {
                guard let prefixRange = profileData.range(of: xmlPrefix),
                      let suffixRange = profileData.range(
                        of: xmlSuffix, options: [],
                        in: prefixRange.lowerBound..<profileData.count) else {
                    try? profileData.write(to: URL(
                        fileURLWithPath: "\(staging)/unknown_\(i).mobileprovision"))
                    continue
                }
                let plistBytes = profileData.subdata(
                    in: prefixRange.lowerBound..<suffixRange.upperBound)
                if let inner = try? PropertyListSerialization.propertyList(
                        from: plistBytes, options: [], format: nil) as? [String: Any],
                   let uuid = inner["UUID"] as? String {
                    try? profileData.write(to: URL(
                        fileURLWithPath: "\(staging)/\(uuid).mobileprovision"))
                    try? plistBytes.write(to: URL(
                        fileURLWithPath: "\(staging)/\(uuid).plist"))
                } else {
                    try? profileData.write(to: URL(
                        fileURLWithPath: "\(staging)/unknown_\(i).mobileprovision"))
                }
            }
            switch mode {
            case .raw:
                debugLog("[DirectClient] 导出描述文件完成 \(staging)")
                return staging
            case .zip:
                let stagingURL = URL(fileURLWithPath: staging)
                defer { try? FileManager.default.removeItem(
                    at: stagingURL.deletingLastPathComponent()) }
                var zipURL: URL?
                var coordError: NSError?
                NSFileCoordinator().coordinate(
                    readingItemAt: stagingURL, options: [.forUploading],
                    error: &coordError) { url in
                    let dest = URL(fileURLWithPath: path).appendingPathComponent(
                        "Profiles-\(ISO8601DateFormatter().string(from: Date())).zip")
                    do {
                        try FileManager.default.copyItem(at: url, to: dest)
                        zipURL = dest
                    } catch {
                        debugLog("[DirectClient] 导出 zip 复制失败 \(error)")
                    }
                }
                guard let zipURL else {
                    throw directError("导出描述文件打包",
                                      coordError?.localizedDescription ?? "zip 生成失败")
                }
                debugLog("[DirectClient] 导出描述文件完成 \(zipURL.path)")
                return zipURL.path
            }
        }
    }

    /// Lockdown GetValue UniqueDeviceID over the direct
    /// session (minimuxer fetchUDID does the same query).
    static func fetchUDID(source: String) async throws -> String {
        try await run {
            let session = try DirectSession(source: source)
            defer { session.close() }
            guard let udid = try session.lockdownValue("UniqueDeviceID") as? String,
                  !udid.isEmpty else {
                throw directError("GetValue UniqueDeviceID", "返回为空")
            }
            debugLog("[DirectClient] 直连 fetchUDID 成功")
            return udid
        }
    }

    // MARK: house_arrest (write into an app container)

    /// Write a file into an app's container via classic
    /// house_arrest + AFC, siboot V's app_container_direct
    /// shape (VendContainer, VendDocuments fallback). SS
    /// itself has no caller today (it never writes a
    /// pairing file into a guest); this is the direct
    /// capability ready to wire, not a silent loopback.
    static func writeFileToAppContainer(bundleId: String, path: String,
                                        data: Data, source: String) async throws {
        try await run {
            debugLog("[DirectClient] 直连 house_arrest 写 \(bundleId)/\(path) \(data.count) 字节，源 \(source)")
            let session = try DirectSession(source: source)
            defer { session.close() }
            var lastError: Error?
            for command in ["VendContainer", "VendDocuments"] {
                let conn = try session.service("com.apple.mobile.house_arrest")
                do {
                    let resp = try conn.request(
                        ["Command": command, "Identifier": bundleId])
                    if let error = resp["Error"] as? String {
                        throw directError("house_arrest \(command) \(bundleId)", error)
                    }
                    debugLog("[DirectClient] house_arrest \(command) 成功，AFC 写 \(path)")
                    let dir = (path as NSString).deletingLastPathComponent
                    if !dir.isEmpty && dir != "." {
                        _ = try? DirectAFC.mkdir(conn, dir)
                    }
                    try DirectAFC.upload(conn, remotePath: path, data: data)
                    conn.close()
                    return
                } catch {
                    conn.close()
                    lastError = error
                    debugLog("[DirectClient] house_arrest \(command) 失败（\(error)）")
                }
            }
            throw lastError ?? directError("house_arrest", "VendContainer/VendDocuments 都失败")
        }
    }

    // MARK: JIT / debug (debugserver, GDB RSP)

    /// DDI mounted? mobile_image_mounter CopyDevices,
    /// same verdict minimuxer uses (MountPath
    /// /System/Developer + DeveloperDiskImage).
    private static func ddiMounted(_ mounter: DirectConnection) throws -> Bool {
        let resp = try mounter.request(["Command": "CopyDevices"])
        let devices = resp["EntryList"] as? [[String: Any]] ?? []
        let mounted = devices.contains {
            ($0["MountPath"] as? String) == "/System/Developer"
                && ($0["PersonalizedImageType"] as? String) == "DeveloperDiskImage"
                && (($0["DiskImageType"] as? String) == nil
                    || ($0["DiskImageType"] as? String) == "Personalized")
        }
        debugLog("[DirectClient] DDI 挂载检查：\(mounted ? "已挂" : "未挂")（\(devices.count) 个镜像）")
        return mounted
    }

    /// Health page: ask the direct client, not minimuxer,
    /// while direct mode is supported (Ann 2026-12-25).
    static func isDDIMounted(source: String) async throws -> Bool {
        try await run(on: healthQueue) {
            let session = try DirectSession(source: source)
            defer { session.close() }
            let mounter = try session.service("com.apple.mobile.mobile_image_mounter")
            defer { mounter.close() }
            return try ddiMounted(mounter)
        }
    }

    /// JIT/attach entry: DDI already mounted -> go; not
    /// mounted (first JIT after reboot) -> mount it direct
    /// instead of falling back to the loopback (Ann
    /// 2026-12-25: direct supports it -> all direct).
    /// Flow mirrors idevice's mount_personalized (the Rust
    /// library minimuxer calls): SHA384 the image, ask the
    /// device for a cached personalization manifest; on a
    /// miss the socket dies, so reopen the mounter, build a
    /// TSS request from the BuildManifest + device
    /// identifiers + QueryNonce, POST it to Apple, take
    /// ApImg4Ticket as the manifest; then ReceiveBytes
    /// upload + MountImage with the trustcache. Image files
    /// come from the same place minimuxer's Mounter gets
    /// them: Documents/DMG cache, else the doronz88
    /// DeveloperDiskImage URLs in MinimuxerConstants.
    /// Needs proper testing on device.
    private static func ensureDDIMounted(_ session: DirectSession) throws {
        let mounter = try session.service("com.apple.mobile.mobile_image_mounter")
        do {
            if try ddiMounted(mounter) {
                mounter.close()
                return
            }
        } catch {
            mounter.close()
            throw error
        }
        debugLog("[DirectClient] DDI 未挂，直连挂个性化 DDI")
        do {
            try mountPersonalizedDDI(session, mounter: mounter)
        } catch {
            mounter.close()
            throw error
        }
        mounter.close()
        // Verify on a fresh mounter connection: the mount
        // connection's state after MountImage is not
        // something to trust blindly.
        let check = try session.service("com.apple.mobile.mobile_image_mounter")
        defer { check.close() }
        guard try ddiMounted(check) else {
            throw directError("挂 DDI", "MountImage 报 Complete 但 CopyDevices 里没有")
        }
        debugLog("[DirectClient] 直连挂 DDI 成功")
    }

    private static func mountPersonalizedDDI(_ session: DirectSession,
                                             mounter firstMounter: DirectConnection) throws {
        // Pre-17 uses a signed Developer image, not a
        // personalized one; that path stays on the loopback
        // (direct mode only probes on new systems anyway).
        if let version = try? session.lockdownValue("ProductVersion") as? String,
           let major = Int(version.split(separator: ".").first ?? ""), major < 17 {
            throw directError("挂 DDI", "iOS \(version) 是 17 以下的签名镜像路，直连未写，退回环")
        }
        let (image, trustcache, manifestData) = try loadDDIFiles()
        let imageHash = Data(SHA384.hash(data: image))
        debugLog("[DirectClient] DDI 镜像 \(image.count) 字节，trustcache \(trustcache.count)，BuildManifest \(manifestData.count)")

        var mounter = firstMounter
        var manifest: Data?
        do {
            let resp = try mounter.request([
                "Command": "QueryPersonalizationManifest",
                "PersonalizedImageType": "DeveloperDiskImage",
                "ImageType": "DeveloperDiskImage",
                "ImageSignature": imageHash,
            ])
            if let cached = resp["ImageSignature"] as? Data, !cached.isEmpty {
                manifest = cached
                debugLog("[DirectClient] 设备里有现成个性化票 \(cached.count) 字节，不用问苹果")
            } else {
                debugLog("[DirectClient] 设备里没现成票（\(resp)），向苹果 TSS 要")
            }
        } catch {
            debugLog("[DirectClient] QueryPersonalizationManifest 失败（\(error)），向苹果 TSS 要")
        }
        if manifest == nil {
            // idevice: on a manifest miss the socket closes;
            // reopen the mounter before the TSS queries.
            mounter.close()
            mounter = try session.service("com.apple.mobile.mobile_image_mounter")
            manifest = try fetchManifestFromTSS(session, mounter: mounter,
                                                manifestData: manifestData)
        }
        guard let manifest else {
            throw directError("挂 DDI", "没拿到个性化票")
        }
        defer { if mounter !== firstMounter { mounter.close() } }

        // Upload: ReceiveBytes + raw image + Complete.
        let ack = try mounter.request([
            "Command": "ReceiveBytes",
            "ImageType": "Personalized",
            "ImageSize": image.count,
            "ImageSignature": manifest,
        ])
        guard ack["Status"] as? String == "ReceiveBytesAck" else {
            throw directError("DDI 上传", "ReceiveBytes 没 Ack：\(ack)")
        }
        debugLog("[DirectClient] DDI 上传开始 \(image.count) 字节")
        try mounter.send(image)
        let uploaded = try mounter.receivePlist(timeout: 120)
        guard uploaded["Status"] as? String == "Complete" else {
            throw directError("DDI 上传", "上传没 Complete：\(uploaded)")
        }
        debugLog("[DirectClient] DDI 上传完成，挂载")
        let mounted = try mounter.request([
            "Command": "MountImage",
            "ImageType": "Personalized",
            "ImageSignature": manifest,
            "ImageTrustCache": trustcache,
        ], timeout: 120)
        guard mounted["Status"] as? String == "Complete" else {
            throw directError("DDI 挂载", "MountImage 没 Complete：\(mounted)")
        }
        debugLog("[DirectClient] MountImage Complete")
    }

    /// Same files, same cache dir, same URLs as minimuxer's
    /// Mounter.loadPost17Image: Documents/DMG/{Image.dmg,
    /// Image.dmg.trustcache, BuildManifest.plist}.
    private static func loadDDIFiles() throws -> (image: Data, trustcache: Data, manifest: Data) {
        let dir = FileManager.default.documentsDirectory.appendingPathComponent("DMG")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func getOrDownload(_ urlString: String, _ name: String) throws -> Data {
            let local = dir.appendingPathComponent(name)
            if let data = try? Data(contentsOf: local), !data.isEmpty {
                debugLog("[DirectClient] DDI 文件用缓存 \(name) \(data.count) 字节")
                return data
            }
            guard let url = URL(string: urlString) else {
                throw directError("DDI 文件", "下载地址无效 \(urlString)")
            }
            debugLog("[DirectClient] DDI 文件下载 \(name) 自 \(urlString)")
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw directError("DDI 文件", "下载 \(name) 失败：\(error)")
            }
            guard !data.isEmpty else {
                throw directError("DDI 文件", "下载 \(name) 是空的")
            }
            try? data.write(to: local)
            debugLog("[DirectClient] DDI 文件下载完成 \(name) \(data.count) 字节")
            return data
        }
        return (try getOrDownload(MinimuxerConstants.ddiImageURL, "Image.dmg"),
                try getOrDownload(MinimuxerConstants.ddiTrustcacheURL, "Image.dmg.trustcache"),
                try getOrDownload(MinimuxerConstants.ddiManifestURL, "BuildManifest.plist"))
    }

    private static func uint64Value(_ value: Any?) -> UInt64? {
        switch value {
        case let n as NSNumber: return n.uint64Value
        case let s as String:
            if s.hasPrefix("0x") { return UInt64(s.dropFirst(2), radix: 16) }
            return UInt64(s)
        default: return nil
        }
    }

    /// TSS ticket, idevice get_manifest_from_tss +
    /// tss.rs populate_from_manifest, step for step:
    /// QueryPersonalizationIdentifiers + QueryNonce from
    /// the mounter, UniqueChipID from lockdownd, pick the
    /// BuildIdentity matching BoardId/ChipID, copy its
    /// Trusted manifest entries (Info stripped, restore
    /// rules applied with production/security/img4 all
    /// true), POST the XML plist to gs.apple.com, take
    /// ApImg4Ticket out of the reply.
    private static func fetchManifestFromTSS(_ session: DirectSession,
                                             mounter: DirectConnection,
                                             manifestData: Data) throws -> Data {
        let idsResp = try mounter.request(["Command": "QueryPersonalizationIdentifiers"])
        guard let identifiers = idsResp["PersonalizationIdentifiers"] as? [String: Any] else {
            throw directError("TSS", "QueryPersonalizationIdentifiers 没返回标识：\(idsResp)")
        }
        guard let boardID = uint64Value(identifiers["BoardId"]),
              let chipID = uint64Value(identifiers["ChipID"]) else {
            throw directError("TSS", "标识里缺 BoardId/ChipID：\(identifiers.keys.sorted())")
        }
        let nonceResp = try mounter.request([
            "Command": "QueryNonce",
            "PersonalizedImageType": "DeveloperDiskImage",
        ])
        guard let nonce = nonceResp["PersonalizationNonce"] as? Data, !nonce.isEmpty else {
            throw directError("TSS", "QueryNonce 没返回 nonce：\(nonceResp)")
        }
        guard let ecid = uint64Value(try session.lockdownValue("UniqueChipID")) else {
            throw directError("TSS", "lockdownd GetValue UniqueChipID 没拿到")
        }
        debugLog("[DirectClient] TSS 标识 BoardId=\(boardID) ChipID=\(chipID) ECID=\(ecid) nonce \(nonce.count) 字节")

        guard let buildManifest = try? PropertyListSerialization.propertyList(
                from: manifestData, options: [], format: nil) as? [String: Any],
              let identities = buildManifest["BuildIdentities"] as? [[String: Any]] else {
            throw directError("TSS", "BuildManifest 解析失败")
        }
        guard let identity = identities.first(where: {
            uint64Value($0["ApBoardID"]) == boardID && uint64Value($0["ApChipID"]) == chipID
        }) else {
            throw directError("TSS", "BuildManifest 里没有 BoardId=\(boardID) ChipID=\(chipID) 的 BuildIdentity（共 \(identities.count) 个）")
        }
        guard let manifest = identity["Manifest"] as? [String: Any] else {
            throw directError("TSS", "BuildIdentity 里没有 Manifest")
        }
        // Restore rules for the DDI come from the
        // LoadableTrustCache entry, per idevice.
        let ddiRules = (((manifest["LoadableTrustCache"] as? [String: Any])?["Info"]
            as? [String: Any])?["RestoreRequestRules"] as? [[String: Any]]) ?? []

        var request: [String: Any] = [
            "@HostPlatformInfo": "mac",
            "@VersionInfo": "libauthinstall-1033.0.2",
            "@UUID": UUID().uuidString.uppercased(),
            "@ApImg4Ticket": true,
            "@BBTicket": true,
            "ApBoardID": NSNumber(value: boardID),
            "ApChipID": NSNumber(value: chipID),
            "ApECID": NSNumber(value: ecid),
            "ApProductionMode": true,
            "ApSecurityDomain": 1,
            "ApSecurityMode": true,
            "UID_MODE": false,
            "ApNonce": nonce,
            "SepNonce": Data(count: 20),
        ]
        for (key, value) in identifiers where key.hasPrefix("Ap,") {
            request[key] = value
        }
        var entries = 0
        for (key, value) in manifest {
            guard let item = value as? [String: Any],
                  let info = item["Info"] as? [String: Any],
                  (item["Trusted"] as? NSNumber)?.boolValue == true else {
                continue
            }
            var entry = item
            entry.removeValue(forKey: "Info")
            let rules = (info["RestoreRequestRules"] as? [[String: Any]]) ?? ddiRules
            applyRestoreRules(&entry, rules: rules)
            if entry["Digest"] == nil {
                entry["Digest"] = Data()
            }
            request[key] = entry
            entries += 1
        }
        debugLog("[DirectClient] TSS 请求组好：\(entries) 个组件，向 gs.apple.com 要票")
        let response = try sendTSSRequest(request)
        guard let ticket = response["ApImg4Ticket"] as? Data, !ticket.isEmpty else {
            throw directError("TSS", "苹果回复里没有 ApImg4Ticket：\(response.keys.sorted())")
        }
        debugLog("[DirectClient] TSS 要票成功 \(ticket.count) 字节")
        return ticket
    }

    /// idevice apply_restore_request_rules with the DDI
    /// parameters (production/security/img4 all true).
    private static func applyRestoreRules(_ entry: inout [String: Any],
                                          rules: [[String: Any]]) {
        let parameters: [String: Bool] = [
            "ApRawProductionMode": true,
            "ApCurrentProductionMode": true,
            "ApRawSecurityMode": true,
            "ApRequiresImage4": true,
        ]
        for rule in rules {
            guard let conditions = rule["Conditions"] as? [String: Any],
                  let actions = rule["Actions"] as? [String: Any] else {
                continue
            }
            var fulfilled = true
            for (key, value) in conditions {
                guard let expected = parameters[key],
                      (value as? NSNumber)?.boolValue == expected else {
                    fulfilled = false
                    break
                }
            }
            guard fulfilled else { continue }
            for (key, value) in actions {
                if let n = value as? NSNumber, n.int64Value == 255 { continue }
                entry[key] = value
            }
        }
    }

    /// POST the TSS request plist, parse
    /// STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING=<plist>.
    /// Blocking on the client's serial queue (semaphore),
    /// same as every other direct operation.
    private static func sendTSSRequest(_ request: [String: Any]) throws -> [String: Any] {
        let body = try PropertyListSerialization.data(
            fromPropertyList: request, format: .xml, options: 0)
        var urlRequest = URLRequest(
            url: URL(string: "http://gs.apple.com/TSS/controller?action=2")!,
            timeoutInterval: 30)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        urlRequest.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("InetURL/1.0", forHTTPHeaderField: "User-Agent")
        urlRequest.httpBody = body

        var result: Result<Data, Error>?
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: urlRequest) { data, _, error in
            if let error {
                result = .failure(error)
            } else if let data {
                result = .success(data)
            } else {
                result = .failure(directError("TSS", "苹果没回复"))
            }
            semaphore.signal()
        }.resume()
        guard semaphore.wait(timeout: .now() + 35) == .success, let result else {
            throw directError("TSS", "等苹果回复超时")
        }
        let text = String(decoding: try result.get(), as: UTF8.self)
        var trimmed = text
        if trimmed.hasPrefix("STATUS=0&") { trimmed = String(trimmed.dropFirst(9)) }
        if trimmed.hasPrefix("MESSAGE=") { trimmed = String(trimmed.dropFirst(8)) }
        guard trimmed.hasPrefix("SUCCESS") else {
            let detail = text.split(separator: "&").prefix(2).joined(separator: "&")
            throw directError("TSS", "苹果拒绝：\(detail)")
        }
        guard let range = text.range(of: "REQUEST_STRING=") else {
            throw directError("TSS", "苹果回复里没有 REQUEST_STRING")
        }
        let plistText = String(text[range.upperBound...])
        guard let plist = try? PropertyListSerialization.propertyList(
                from: Data(plistText.utf8), options: [], format: nil) as? [String: Any] else {
            throw directError("TSS", "苹果回复 plist 解析失败")
        }
        return plist
    }

    /// Container + bundle path via installation_proxy
    /// Lookup (minimuxer's getAppPaths).
    private static func appPaths(_ session: DirectSession, appId: String)
        throws -> (container: String, bundlePath: String) {
        let proxy = try session.service("com.apple.mobile.installation_proxy")
        defer { proxy.close() }
        let resp = try proxy.request([
            "Command": "Lookup",
            "BundleIdentifiers": [appId],
            "ClientOptions": ["ApplicationType": "Any"],
        ])
        if let error = resp["Error"] as? String {
            throw directError("installation_proxy Lookup \(appId)",
                              resp["ErrorDescription"] as? String ?? error)
        }
        let result = (resp["LookupResult"] as? [String: Any])?[appId] as? [String: Any]
            ?? resp[appId] as? [String: Any]
        guard let container = result?["Container"] as? String, !container.isEmpty,
              let bundlePath = result?["Path"] as? String, !bundlePath.isEmpty else {
            throw directError("installation_proxy Lookup \(appId)", "没找到应用路径 \(resp)")
        }
        debugLog("[DirectClient] Lookup \(appId) 容器=\(container) 包=\(bundlePath)")
        return (container, bundlePath)
    }

    /// One GDB RSP packet: $data#checksum, wait for ack,
    /// read the $...#checksum reply, ack it. Same commands
    /// minimuxer's launchAppPre17 sends, over our bound
    /// direct socket instead of its usbmuxd connection.
    private static func gdbCommand(_ conn: DirectConnection, _ command: String) throws -> String {
        let bytes = [UInt8](command.utf8)
        let checksum = bytes.reduce(0) { ($0 + Int($1)) % 256 }
        let packet = "$\(command)#\(String(format: "%02x", checksum))"
        debugLog("[DirectClient] debugserver 发 \(command)")
        try conn.send(Data(packet.utf8))
        var buffer = Data()
        var reply: String?
        let deadline = Date().addingTimeInterval(30)
        while reply == nil {
            guard Date() < deadline else {
                throw directError("debugserver \(command)", "等回复超时，已收到 \(buffer.count) 字节")
            }
            buffer.append(try conn.receiveSome(timeout: 30))
            let text = String(decoding: buffer, as: UTF8.self)
            if text.hasPrefix("-") {
                throw directError("debugserver \(command)", "对端拒收（-）")
            }
            guard let start = text.firstIndex(of: "$"),
                  let hash = text[start...].firstIndex(of: "#"),
                  text.distance(from: hash, to: text.endIndex) >= 3 else {
                continue
            }
            reply = String(text[text.index(after: start)..<hash])
        }
        try conn.send(Data("+".utf8))
        debugLog("[DirectClient] debugserver \(command) 回复 \(reply ?? "")")
        // vAttach first emits O<hex> console-output packets;
        // the stop reply (T...) is the one that counts.
        if (reply ?? "").hasPrefix("O") {
            return try gdbReadReply(conn, command)
        }
        return reply ?? ""
    }


    private static func gdbReadReply(_ conn: DirectConnection, _ command: String) throws -> String {
        var buffer = Data()
        let deadline = Date().addingTimeInterval(30)
        while true {
            guard Date() < deadline else {
                throw directError("debugserver \(command)", "等回复超时")
            }
            buffer.append(try conn.receiveSome(timeout: 30))
            let text = String(decoding: buffer, as: UTF8.self)
            guard let start = text.firstIndex(of: "$"),
                  let hash = text[start...].firstIndex(of: "#"),
                  text.distance(from: hash, to: text.endIndex) >= 3 else {
                continue
            }
            let reply = String(text[text.index(after: start)..<hash])
            try conn.send(Data("+".utf8))
            debugLog("[DirectClient] debugserver \(command) 回复 \(reply)")
            if reply.hasPrefix("O") { buffer = Data(); continue }
            return reply
        }
    }

    private static func debugserver(_ session: DirectSession) throws -> DirectConnection {
        try ensureDDIMounted(session)
        return try session.service("com.apple.debugserver")
    }

    /// JIT by launching under debugserver (minimuxer
    /// lockdown-mode launchAppPre17): set packet size and
    /// working dir, argv = bundle path twice, launch,
    /// detach. The launch itself grants JIT.
    static func debugApp(appId: String, source: String) async throws {
        try await run {
            debugLog("[DirectClient] 直连 JIT 启动 \(appId)，源 \(source)")
            let session = try DirectSession(source: source)
            defer { session.close() }
            let (container, bundlePath) = try appPaths(session, appId: appId)
            let dbg = try debugserver(session)
            defer { dbg.close() }
            _ = try gdbCommand(dbg, "QSetMaxPacketSize:1024")
            _ = try gdbCommand(dbg, "QSetWorkingDir:\(container)")
            // A packet: argv[0] and argv[1], hex encoded.
            let hex = bundlePath.utf8.map { String(format: "%02x", $0) }.joined()
            let argv = "A\(hex.count),0,\(hex),\(hex.count),1,\(hex)"
            _ = try gdbCommand(dbg, argv)
            _ = try gdbCommand(dbg, "qLaunchSuccess")
            _ = try gdbCommand(dbg, "D")
            debugLog("[DirectClient] 直连 JIT 启动完成 \(appId)")
        }
    }

    /// Attach by PID then detach (vAttach/D). minimuxer
    /// only supports this in RemotePairing mode; direct
    /// debugserver does it the same either way.
    static func attachDebugger(pid: UInt32, source: String) async throws {
        try await run {
            debugLog("[DirectClient] 直连 attach pid=\(pid)，源 \(source)")
            let session = try DirectSession(source: source)
            defer { session.close() }
            let dbg = try debugserver(session)
            defer { dbg.close() }
            _ = try gdbCommand(dbg, "vAttach;\(String(format: "%x", pid))")
            _ = try gdbCommand(dbg, "D")
            debugLog("[DirectClient] 直连 attach 完成 pid=\(pid)")
        }
    }
}
