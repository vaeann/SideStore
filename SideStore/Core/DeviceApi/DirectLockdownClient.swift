//
//  DirectLockdownClient.swift
//  SideStore
//
//  Ann's fork (2026-12-25, slimmed 2026-12-26): only
//  the two read-only direct queries stay hand-written
//  — fetchUDID and the health page's DDI check, which
//  must ask by source address without activating
//  direct mode. All direct work (misagent, afc,
//  installation_proxy, debugserver, DDI mount,
//  house_arrest) runs inside a CoreDeviceProxy RSD
//  tunnel in IdeviceGateway: iOS 17.4+ closes classic
//  62078 services, every loopback-free client
//  (Gnoix/PPSign/SideInstaller) does it that way.
//  Session/TLS flow adapted from Gnoix (AGPL-3.0,
//  same license as SideStore). Socket shape is
//  PPSign's: bound to lo0, sourced from the
//  Wi-Fi/bridge address, aimed at ::ffff:<address>.
//  Needs proper testing on device.
//

import Foundation
import Darwin
import OpenSSL
import MinimuxerCommon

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

// MARK: - Connection (GnoixOpenSSLConnection, Swift port)

/// One direct TCP connection to a service on this device,
/// optionally upgraded to mutual TLS with the Lockdown
/// record's host certificate/key. Blocking I/O: callers run
/// it on DirectLockdownClient's serial queue, never main.
final class DirectConnection {
    private var fd: Int32 = -1
    private var ctx: OpaquePointer?
    private var ssl: OpaquePointer?
    let stage: String

    init(source: String, port: Int, stage: String, timeout: TimeInterval = 6) throws {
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
        var noSigPipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // PPSign shape (Ann 2026-12-26): out through
        // lo0, sourced from the Wi-Fi/bridge address,
        // aimed at ::ffff:<that address> — same shape
        // the probe proved, so a VPN never sees it.
        var loIndex = if_nametoindex("lo0")
        if setsockopt(sock, IPPROTO_IPV6, 125 /* IPV6_BOUND_IF */, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) != 0 {
            debugLog("[DirectClient] \(stage) BOUND_IF lo0 失败 errno=\(errno)，继续")
        }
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
            throw directError(stage, "bind 源地址 \(source) 失败 errno=\(errno)")
        }

        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = UInt16(port).bigEndian
        guard inet_pton(AF_INET6, "::ffff:\(source)", &dest.sin6_addr) == 1 else {
            throw directError(stage, "目的地址无效 \(source)")
        }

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
        debugLog("[DirectClient] \(stage) 已连上端口 \(port)（绑 lo0+源 \(source)，目的 ::ffff:\(source)）")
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
            let chunk = min(data.count - sent, 65536)
            var n = 0
            if let ssl {
                n = data.withUnsafeBytes { buf in
                    Int(SSL_write(ssl, buf.baseAddress!.advanced(by: sent), Int32(chunk)))
                }
                if n <= 0 {
                    let sslErr = SSL_get_error(ssl, Int32(n))
                    if sslErr == SSL_ERROR_WANT_WRITE || sslErr == SSL_ERROR_WANT_READ {
                        // Wait for writability instead of
                        // busy-spinning (Ann 2026-12-26).
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&pfd, 1, 5000)
                        continue
                    }
                    throw directError(stage, "TLS 写入失败 sslErr=\(sslErr) errno=\(errno)：\(lastOpenSSLError())")
                }
            } else {
                n = data.withUnsafeBytes { buf in
                    Darwin.send(fd, buf.baseAddress!.advanced(by: sent), chunk, 0)
                }
                if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&pfd, 1, 5000)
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
        // The read timeout is also the overall cap: a
        // TLS read that keeps timing out (WANT_READ)
        // must end, not loop forever.
        let readDeadline = Date().addingTimeInterval(max(5, timeout))
        var tv = timeval(tv_sec: Int(max(1, timeout)), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data(count: count)
        var received = 0
        while received < count {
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
                        continue
                    }
                    throw directError(stage, "TLS 读取失败 已读 \(received)/\(count) sslErr=\(sslErr) errno=\(errno)：\(lastOpenSSLError())")
                }
            } else {
                n = buffer.withUnsafeMutableBytes { buf in
                    recv(fd, buf.baseAddress!.advanced(by: received), chunk, 0)
                }
                if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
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

    func close() {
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
    /// lockdownd says so), Gnoix shape like the first.
    func service(_ name: String) throws -> DirectConnection {
        let req: [String: Any] = ["Label": "SideStore", "Request": "StartService", "Service": name]
        let resp = try lockdown.request(req)
        guard let port = resp["Port"] as? Int else {
            throw directError("StartService \(name)", "没返回端口 \(resp)")
        }
        let enableSSL = resp["EnableServiceSSL"] as? Bool ?? false
        debugLog("[DirectClient] StartService \(name) 端口=\(port) EnableSSL=\(enableSSL)")
        let conn = try DirectConnection(source: source, port: port, stage: name)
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


// MARK: - Client entry points

enum DirectLockdownClient {
    private static let queue = DispatchQueue(label: "com.SideStore.direct-lockdown", qos: .userInitiated)
    /// Health-page checks run here, not on the work
    /// queue (Ann 2026-12-25): opening the health page
    /// during an install must not wait for the install.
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

    /// Health page: ask by source address while direct
    /// is supported, without activating direct mode
    /// (Ann 2026-12-25). mobile_image_mounter
    /// CopyDevices, same verdict minimuxer uses.
    static func isDDIMounted(source: String) async throws -> Bool {
        try await run(on: healthQueue) {
            let session = try DirectSession(source: source)
            defer { session.close() }
            let mounter = try session.service("com.apple.mobile.mobile_image_mounter")
            defer { mounter.close() }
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
    }
}
