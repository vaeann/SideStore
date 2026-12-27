//
//  MinimuxerWrapper.swift
//
//  Created by Magesh K on 22/02/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit
import Network
import Minimuxer
import MinimuxerCommon
import Combine

public var selectedGatewayBackendCache: GatewayBackend = .idevice
public var remotePairingPortCache: UInt16 = AppConstants.Minimuxer.remotePairingPort
public var deviceProbeTimeoutCache: Int = AppConstants.Minimuxer.defaultTCPProbeTimeoutMs

public func syncMinimuxerBackendFromUserDefaults() {
    let raw = UserDefaults.standard.minimuxerGatewayBackend
    selectedGatewayBackendCache = GatewayBackend(rawValue: raw) ?? .idevice

    let overridePort = UserDefaults.standard.remotePairingPortOverride
    if overridePort > 0 && overridePort <= 65535 {
        remotePairingPortCache = UInt16(overridePort)
    } else {
        let lastDiscovered = UserDefaults.standard.lastDiscoveredRemotePairingPort
        if lastDiscovered > 0 && lastDiscovered <= 65535 {
            remotePairingPortCache = UInt16(lastDiscovered)
        } else {
            remotePairingPortCache = AppConstants.Minimuxer.remotePairingPort
        }
    }

    let overrideTimeout = UserDefaults.standard.deviceProbeTimeoutOverride
    if overrideTimeout > 0 {
        deviceProbeTimeoutCache = overrideTimeout
    } else {
        deviceProbeTimeoutCache = AppConstants.Minimuxer.defaultTCPProbeTimeoutMs
    }

    minimuxer.set(MinimuxerParams(
        backend: selectedGatewayBackendCache,
        remotePairingPort: remotePairingPortCache,
        deviceProbeTimeout: deviceProbeTimeoutCache
    ))
}

var minimuxer: any MinimuxerFacade {
    Minimuxer.shared
}

func minimuxerPairingProtocol() -> PairingProtocol {
    minimuxer.core.pairingFileType
}

var ddiMountPath: String {
    FileManager.default.documentsDirectory.absoluteString
}

private func resolveDiscoveredRemotePairingPort() async -> UInt16? {
    guard UserDefaults.standard.isAutoRetryRemotePairingPortEnabled else {
        return nil
    }
    let overridePort = UserDefaults.standard.remotePairingPortOverride
    if overridePort > 0 && overridePort <= 65535 {
        return UInt16(overridePort)
    }
    if let resolved = await BonjourDiscoveryManager.resolveFirstService(
        ofType: AppConstants.Minimuxer.remotePairingDaemonServiceType,
        timeout: AppConstants.Bonjour.defaultDiscoveryTimeout,
        isPreferredCandidate: { res in
            res.interfaces.contains { $0.name == "lo0" || $0.name.hasPrefix("lo") }
        }
    ) {
        debugLog("[SideStore] Discovered RemotePairing port via Bonjour: \(resolved.port)")
        UserDefaults.standard.lastDiscoveredRemotePairingPort = Int(resolved.port)
        return resolved.port
    }
    return nil
}

private var lastRemotePairingPortResolveTime: Date = .distantPast
private var activeRemotePairingPortResolveTask: Task<UInt16?, Never>?

private func resolveDiscoveredRemotePairingPortThrottled() async -> UInt16? {
    let overridePort = UserDefaults.standard.remotePairingPortOverride
    if overridePort > 0 && overridePort <= 65535 {
        return UInt16(overridePort)
    }

    let now = Date()
    guard now.timeIntervalSince(lastRemotePairingPortResolveTime) > 5.0 else {
        return nil
    }

    if let inFlight = activeRemotePairingPortResolveTask {
        return await inFlight.value
    }

    let task = Task<UInt16?, Never> {
        defer {
            activeRemotePairingPortResolveTask = nil
            lastRemotePairingPortResolveTime = Date()
        }
        return await resolveDiscoveredRemotePairingPort()
    }
    activeRemotePairingPortResolveTask = task
    return await task.value
}

private func isRetriableRemotePairingError(_ error: Error) -> Bool {
    if let minErr = error as? MinimuxerError {
        switch minErr {
        case .noDevice, .notReachable:
            return true
        default:
            return false
        }
    }
    if let opErr = error as? OperationError {
        switch opErr {
        case .noDevice, .notReachable, .unknownUDID:
            return true
        default:
            return false
        }
    }
    return true
}

private func withRemotePairingRetry<T>(_ operation: () async throws -> T) async throws -> T {
    do {
        return try await operation()
    } catch {
        guard UserDefaults.standard.isAutoRetryRemotePairingPortEnabled,
              minimuxer.gateway.pairingFileType == .rppairing,
              isRetriableRemotePairingError(error) else 
        {
            throw error
        }

        if let newPort = await resolveDiscoveredRemotePairingPortThrottled(), newPort != remotePairingPortCache {
            debugLog("[SideStore] Operation failed with retriable error (\(error)), updating RemotePairing port from \(remotePairingPortCache) -> \(newPort) and retrying...")
            remotePairingPortCache = newPort
            minimuxer.set(MinimuxerParams(remotePairingPort: newPort))
            return try await operation()
        }
        throw error
    }
}

public var minimuxerStatusPublisher: AnyPublisher<Result<Bool, Error>, Never> {
    minimuxer.core.statusPublisher
        .flatMap { result -> AnyPublisher<Result<Bool, Error>, Never> in
            switch result
            {
            case .success:
                return Just(result.mapError { $0 as Error })
                    .eraseToAnyPublisher()
                
            case .failure:
                // Ann's fork: a failure send usually means a transient
                // path event just cleared the endpoint registration, not
                // that the path is broken. Heal (re-bind + re-check,
                // inside isMinimuxerReady) and publish the healed
                // verdict instead of leaving a stale failure on screen.
                return Future { promise in
                    Task {
                        let healed = await isMinimuxerReady()
                        promise(.success(healed.mapError { $0 as Error }))
                    }
                }
                .eraseToAnyPublisher()
            }
        }
        .eraseToAnyPublisher()
}

func bindConnectionConfig() async {
    defer { debugLog("[SideStore] bindTunnelConfig() completed") }

    debugLog("[SideStore] bindTunnelConfig() invoked")
    let config = ConnectionConfig.shared
    let configBinding = ConnectionConfigBinding(
        setTunnelIfaceIp: { value in Task { @MainActor in config.tunnelIfaceIp = value } },
        setTunnelPeerIp: { value in Task { @MainActor in config.tunnelPeerIp = value } },
        setTunnelPeerSubnetMask: { value in Task { @MainActor in config.tunnelPeerSubnetMask = value } },
        setTunnelPeerReachable: { value in Task { @MainActor in config.tunnelPeerReachable = value } },
        setTunnelIfaceSubnetMask: { value in Task { @MainActor in config.tunnelIfaceSubnetMask = value } },
        // Ann (2026-12-25): direct mode points the endpoint
        // at this device itself; user config is untouched.
        getRemoteServerIp: { DirectLockdown.activeEndpoint ?? config.remoteServerIp },
        setRemoteReachable: { value in Task { @MainActor in config.remoteReachable = value } },
        getOverrideTunnelPeerIp: { config.overrideTunnelPeerIp },
        setOverrideTunnelPeerReachable: { value in Task { @MainActor in config.overrideTunnelPeerReachable = value } },
        getConnectionMode: { DirectLockdown.isActive ? .remoteServer : (config.useLocalVPN ? .localVPN : .remoteServer) },
        resolveServicePort: { failed in
            guard UserDefaults.standard.isAutoRetryRemotePairingPortEnabled else {
                return failed
            }
            switch failed.protocolType {
                case .rppairing:
                    if let discovered = await resolveDiscoveredRemotePairingPort() {
                        remotePairingPortCache = discovered
                        minimuxer.set(MinimuxerParams(remotePairingPort: discovered))
                        return ServicePort(protocolType: .rppairing, port: discovered)
                    }
                    return failed
                case .lockdown:
                    return ServicePort(protocolType: .lockdown, port: AppConstants.Minimuxer.lockdowndPort)
                case .unknown:
                    return failed
            }
        }
    )
    await minimuxer.core.bindConnectionConfig(configBinding)
}

public func isMinimuxerReady() async -> Result<Bool, MinimuxerError> {
    // Ann (2026-12-11): without a real loopback
    // tunnel the readiness check waits out a tunnel
    // failure and the heal re-bind loops it. Report
    // not-ready immediately.
    // Ann (2026-12-25): direct mode needs no loopback
    // interface; its endpoint is this device itself.
    guard DirectLockdown.isActive || minimuxer.network.activeInterfaces.contains(where: { $0.ip.hasPrefix("10.7.") }) || minimuxer.network.isUTunAvailable else {
        return .failure(.noVPN(NSLocalizedString("Loopback is not connected", comment: "")))
    }
    let isEnabled = CellularRefreshManager.shared.isEnabled
    let result = await minimuxer.core.isReady(withNetworkCheck: !isEnabled)
    
    if case .failure(let error) = result
    {
        // Ann's fork: a failed verdict is most often a stale endpoint
        // registration (cleared by a transient path event during
        // startup), not a broken path — the same reason tapping
        // Confirm in Connection Config turns its indicator green:
        // that button re-binds the config and re-checks. Do that here
        // before reporting failure, so no caller (status dot, refresh
        // gate, intents) ever acts on a stale verdict.
        debugLog("[SideStore] isMinimuxerReady: initial check failed (\(error)); re-binding connection config and re-checking")
        await bindConnectionConfig()
        
        let retryResult = await minimuxer.core.isReady(withNetworkCheck: !isEnabled)
        if case .failure(let retryError) = retryResult
        {
            debugLog("[SideStore] isMinimuxerReady: still failing after re-bind (\(retryError))")
        }
        return retryResult
    }
    
    return result
}

public func ensureMinimuxerReady() async throws {
    // Ann (2026-12-26): direct is decided at the device
    // step (directOrLoopback), not here — opening the
    // hotspot at the pipeline gate jumped before signing
    // / downloading even started. Direct live, or the
    // flowchart head says it may work: pass, and the
    // device step probes / opens the hotspot / falls
    // back to the loopback there.
    if DirectLockdown.isActive || DirectLockdown.mayUseDirect {
        debugLog("[SideStore] ensureMinimuxerReady: 直连已就绪或可能直连，设备步再定")
        return
    }
    if CellularRefreshManager.shared.isEnabled && UserDefaults.standard.enableEMPforWireguard {
        throw OperationError.invalidVPN(
            reason: "WireGuard VPN is not supported with Cellular Refresh because iOS pauses the WireGuard tunnel when cellular data is toggled off."
        )
    }
    if !CellularRefreshManager.shared.isEnabled {
        try await withRemotePairingRetry {
            if case .failure(let error) = await isMinimuxerReady() {
                throw error.asOperationError
            }
        }
    } else {
        // Ann's fork (2026-12-06): cellular mode keeps
        // this gate from ever blocking — the workflow
        // owns readiness there, and with data on, the
        // pairing door is shut, so a verdict would be
        // a false failure anyway. But skipping the
        // check wholesale also skipped its heal, so a
        // connection-manager reachability record that
        // went stale while the app sat in the
        // background was never repaired on this path,
        // and in-app renewals on plain Wi-Fi marched
        // in and failed step by step. Run the same
        // check-and-heal best-effort instead: on Wi-Fi
        // it unsticks the record before work starts;
        // on cellular it costs a probe and changes
        // nothing. The result is deliberately ignored
        // — this branch must never throw.
        _ = await isMinimuxerReady()
    }
}

extension MinimuxerError {
    var asOperationError: OperationError {
        switch self {
        case .noDevice(let reason):             return .noDevice(reason: reason)
        case .noConnection(let reason):         return .noConnection(reason: reason)
        case .notReachable(let reason):         return .notReachable(reason: reason)
        case .noVPN(let reason):                return .noVPN(reason: reason)
        case .invalidVPN(let reason):           return .invalidVPN(reason: reason)
        case .invalidPairing(_, let reason):    return .invalidPairingFile(reason: reason)
        case .notStarted(let reason):           return .minimuxerNotStarted(reason: reason)
        case .pairingNotLoaded(let reason):            return .pairingNotComplete(reason: reason)
        case .connectionModeNotConfigured(let reason): return .invalidParameters(reason)
        default:                                       return .invalidParameters(self.description)
        }
    }
}

func minimuxerStart(_ pairingFile: String, preferred: PairingProtocol? = nil) async throws {
    defer { debugLog("[SideStore] minimuxerStart(pairingFile) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] minimuxerStart(pairingFile) is no-op on simulator")
    await bindConnectionConfig()
    await minimuxer.network.start()
    #else
    await bindConnectionConfig()
    debugLog("[SideStore] minimuxerStart(pairingFile) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.start(pairingFile: pairingFile, mountPath: ddiMountPath, preferred: preferred)
    }
    #endif
}

func minimuxerStop() async throws {
    defer { debugLog("[SideStore] minimuxerStop() completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] minimuxerStop() is no-op on simulator")
    #else
    debugLog("[SideStore] minimuxerStop() invoked")
    try await minimuxer.core.stop()
    #endif
}

/// Ann (2026-12-26): the one direct entry, at the
/// device step. Flowchart head first (version, record,
/// address / hotspot switch, probe 62078): direct live
/// runs the direct call; anything else runs the
/// loopback call, with the deferred loopback setup
/// (open loopback, turn cellular data off) done here.
/// A direct failure exits direct and retries the same
/// call once on the loopback. Cancel never falls back.
private func directOrLoopback<T>(
    _ name: String,
    direct: (String) async throws -> T,
    loopback: () async throws -> T
) async throws -> T {
    // Already inside a device step (this task holds
    // it): queueing would wait on ourselves — the
    // protocol switch inside activation/exit reaches
    // device calls again. Run on the route the outer
    // step already decided: direct while the endpoint
    // is live, loopback otherwise (mid-switch and
    // mid-exit the endpoint is not live, so the core
    // loopback call is the right one). No second
    // activation, no second fallback: a failure here
    // propagates to the outer step, which owns the
    // mark / exit / loopback retry for the whole step.
    if DirectLockdown.isInDeviceStep {
        if Task.isCancelled { throw CancellationError() }
        if let source = DirectLockdown.activeSource {
            return try await direct(source)
        }
        return try await loopback()
    }
    // No lease of our own: exactly the old loopback
    // path, even while another operation holds a
    // lease — joining its device step would let a
    // lease-less caller probe / prompt / mark on
    // somebody else's operation, and its fallback
    // setup checks mayUseDirect against a lease it
    // does not hold, so they would defer forever.
    guard DirectLockdown.currentLeaseID != nil else {
        if Task.isCancelled { throw CancellationError() }
        return try await loopback()
    }
    // One device step at a time: the direct endpoint is
    // global, so concurrent operations queue here
    // instead of probing / jumping / toasting twice.
    // Queueing is cancellable (withDeviceStep).
    return try await DirectLockdown.withDeviceStep {
        try await directOrLoopbackLocked(name, direct: direct, loopback: loopback)
    }
}

private func directOrLoopbackLocked<T>(
    _ name: String,
    direct: (String) async throws -> T,
    loopback: () async throws -> T
) async throws -> T {
    if Task.isCancelled { throw CancellationError() }
    // Throws only when the 开启个人热点 prompt's
    // 取消操作 ends the task: no work, no fallback.
    _ = try await DirectLockdown.activateIfPossible()
    // Cancelled while probing / opening the hotspot /
    // queueing: stop here, never start the work and
    // never fall back.
    if Task.isCancelled { throw CancellationError() }
    guard let source = DirectLockdown.activeSource else {
        return try await loopbackAfterDirect(name, loopback)
    }
    do {
        debugLog("[SideStore] \(name)：直连执行（源 \(source)）")
        return try await direct(source)
    } catch {
        if error is CancellationError || Task.isCancelled {
            debugLog("[SideStore] \(name)：已取消，不退回环")
            throw CancellationError()
        }
        debugLog("[SideStore] \(name)：直连失败（\(error)），退回环重试")
        DirectLockdown.markUnavailableThisOperation()
        DirectLockdown.showLoopbackToast("直连失败，走回环")
        await DirectLockdown.deactivate(reason: "\(name) 直连失败")
        if Task.isCancelled { throw CancellationError() }
        return try await loopbackAfterDirect(name, loopback)
    }
}

/// Loopback call after direct did not run, in one
/// fixed order: 关蜂窝 first (Ann's branch is Enable
/// LocalDevVPN then close cellular data, in one jump,
/// and turnOffDataIfNeeded waits for the branch to
/// return to the foreground), then 开回环 only if no
/// tunnel is up yet (Wi-Fi line), then restore the
/// old loopback protocol (RemotePairing when a record
/// exists), then a fresh handshake verify
/// (ensureLoopbackHandshake). Both stay up for the
/// rest of the operation; cleanup is the lease end /
/// the operation's own turn-on, in
/// close-loopback-then-restore-data order.
private func loopbackAfterDirect<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
    if Task.isCancelled { throw CancellationError() }
    if CellularRefreshManager.shared.isEnabled && UserDefaults.standard.enableEMPforWireguard {
        throw OperationError.invalidVPN(
            reason: "WireGuard VPN is not supported with Cellular Refresh because iOS pauses the WireGuard tunnel when cellular data is toggled off."
        )
    }
    let dataTurnedOff = await CellularRefreshManager.shared.turnOffDataIfNeeded()
    if Task.isCancelled { throw CancellationError() }
    let loopbackStarted = try await LocalDevVPNLoopbackManager.shared.beginIfNeeded()
    if loopbackStarted { DirectLockdown.markFallbackLoopbackStarted() }
    if Task.isCancelled { throw CancellationError() }
    let protocolSwitched = try await restoreRemotePairingForLoopback(name)
    if Task.isCancelled { throw CancellationError() }
    try await ensureLoopbackHandshake(
        name,
        setupJustRan: dataTurnedOff || loopbackStarted || protocolSwitched
    )
    if Task.isCancelled { throw CancellationError() }
    return try await body()
}

/// Ann (2026-12-26): direct mode switches minimuxer to
/// the Lockdown record, and a process death / missed
/// exit can leave that protocol active at the next
/// launch. The old cellular loopback line never
/// switched protocols: it started on RemotePairing
/// (49152) and stayed there. Device log 18:42 showed
/// the residue plainly — before any shortcut jump,
/// 10.7.0.1:62078 answered TCP while every Lockdown
/// session died early-eof / BrokenPipe, and the
/// fallback then verified and repaired on that same
/// wrong protocol. Restore RemotePairing for the
/// loopback whenever a record exists — the persisted
/// preferred protocol cannot be trusted as an explicit
/// choice here, since a process death mid-switch can
/// leave it pinned to Lockdown too. The switch runs
/// after the setup jumps above have returned, so its
/// restart / validation rides the tunnel that is
/// actually up instead of the pre-jump network, and
/// before the handshake verify, so the verify and the
/// work both use 49152. A failed switch is not fatal
/// here: the Lockdown loopback may still work, and
/// the verify / work below remains the verdict.
/// Needs proper testing on device.
private func restoreRemotePairingForLoopback(_ name: String) async throws -> Bool {
    guard minimuxerPairingProtocol() != .rppairing,
          PairingFileManager.shared.hasPairingFile(for: .rppairing)
    else {
        return false
    }
    debugLog("[SideStore] \(name)：回环前切回 RemotePairing 记录（当前 \(minimuxerPairingProtocol())）")
    // Pin the preferred protocol during the switch the
    // same way DirectLockdown.switchProtocol does:
    // startMinimuxer reads it, and the user's own
    // preference must come back untouched afterwards.
    let saved = PairingFileManager.shared.preferredProtocol
    PairingFileManager.shared.preferredProtocol = .rppairing
    defer { PairingFileManager.shared.preferredProtocol = saved }
    do {
        try await minimuxerSwitchPairingProtocol(to: .rppairing)
        debugLog("[SideStore] \(name)：已切回 RemotePairing 记录")
        return true
    } catch {
        if error is CancellationError || Task.isCancelled {
            throw CancellationError()
        }
        debugLog("[SideStore] \(name)：切回 RemotePairing 失败（\(error)），按当前协议继续")
        return false
    }
}

/// Ann (2026-12-26): the fresh handshake stays (a
/// request sent before the network / tunnel changed
/// proves nothing — device log 16:20 waited on exactly
/// such a stale request), but the hard gate built on
/// it does not. The pre-direct cellular line accepted
/// either a full handshake success OR a TCP-reachable
/// peer: on cellular the UDID handshake flakes for
/// seconds at a time while the bare TCP probe to the
/// same peer succeeds, and gating the install on the
/// handshake failed refreshes that would have
/// succeeded — the install's own retry covers a flaky
/// first connect. Device log 18:42 showed the hard
/// gate stopping the work before misagent ever tried:
/// TCP answered, every handshake died, clear error.
///
/// Sequence, once per lease: after the setup jumps
/// above have returned to the foreground, send a FRESH
/// handshake. Answered failure gets one settle retry,
/// still fresh. Handshake still failing or timed out
/// but TCP to the current protocol's port reachable:
/// proceed, no extra jump. Only TCP unreachable too
/// is a proven-broken loopback and fails here with a
/// clear error. While a tunnel is present there is
/// never a repair jump — 关蜂窝 already enabled
/// LocalDevVPN in the same jump, and jumping 开回环
/// on top only adds a third jump; the jump remains
/// solely for no tunnel at all with the auto switch
/// on. Each phase has its own budget.
private func ensureLoopbackHandshake(_ name: String, setupJustRan: Bool) async throws {
    // Gate first, claim after: a skipped check must not
    // consume this lease's one check, a later step with
    // the tunnel up still gets verified. EMProxy and
    // missing pairing never verify and never jump
    // 开回环 — the handshake cannot succeed there and
    // the jump is the wrong repair. With the auto
    // loopback switch off and no tunnel present there
    // is nothing to verify either; a manually opened
    // tunnel (switch off) is verified but never
    // repaired by a jump the user did not enable.
    let manager = LocalDevVPNLoopbackManager.shared
    let tunnelPresent = manager.isLoopbackTunnelUp || minimuxer.network.isUTunAvailable
    let pairingPresent = PairingFileManager.shared.hasPairingFile(for: .rppairing)
        || PairingFileManager.shared.hasPairingFile(for: .lockdown)
        || PairingFileManager.shared.hasPairingFile(for: .unknown)
    guard !UserDefaults.standard.enableEMPforWireguard,
          pairingPresent,
          manager.isEnabled || tunnelPresent
    else {
        debugLog("[SideStore] \(name)：回环握手不验（EMProxy/缺配对/开关关且无隧道），照常干活")
        return
    }
    // A lease whose verify already proved the loopback
    // broken fails fast on later steps too, instead of
    // each step sending its work in to hit the same way.
    if DirectLockdown.loopbackCheckFailedThisOperation {
        throw OperationError.invalidVPN(reason: "回环握手不通，请检查回环连接是否正常，再重试。")
    }
    guard DirectLockdown.claimLoopbackCheck() else { return }

    // Auto switch on but no tunnel at all: a handshake
    // cannot succeed, jump 开回环 first (waiting for
    // the branch), then verify fresh.
    if manager.isEnabled, !tunnelPresent {
        debugLog("[SideStore] \(name)：回环隧道不在，先跳开回环")
        try await jumpOpenLoopback(name)
        try await verifyAfterRepair(name)
        return
    }

    // A tunnel / network that changed seconds ago may
    // drop the first session while it settles; give it
    // a moment before the fresh request.
    if setupJustRan {
        await sleepUntil(Date().addingTimeInterval(1))
        if Task.isCancelled { throw CancellationError() }
    }
    let firstPhase = await freshHandshakePhase(name, phase: "首次")
    switch firstPhase {
    case .some(true):
        debugLog("[SideStore] \(name)：回环握手正常")
        return
    case .some(false):
        debugLog("[SideStore] \(name)：回环握手不通")
    case .none:
        if Task.isCancelled { throw CancellationError() }
        debugLog("[SideStore] \(name)：回环握手等不到结果")
    }
    if Task.isCancelled { throw CancellationError() }
    // Old acceptance: handshake flaking but TCP to the
    // current protocol's port reachable proceeds — the
    // work's own retry is the verdict, and a present
    // tunnel gets no extra 开回环 jump on top of the
    // 关蜂窝 jump that already enabled LocalDevVPN.
    if await loopbackTCPReachable() {
        debugLog("[SideStore] \(name)：回环握手不通但 TCP 通，照常干活")
        return
    }
    if Task.isCancelled { throw CancellationError() }
    // TCP unreachable too. A tunnel that is present
    // still gets no repair jump (above), and a manually
    // opened tunnel never gets a jump the user did not
    // enable: proven broken, fail clearly here. The
    // jump remains only for the tunnel having dropped
    // entirely with the auto switch on.
    let tunnelStillPresent = manager.isLoopbackTunnelUp || minimuxer.network.isUTunAvailable
    guard manager.isEnabled, !tunnelStillPresent else {
        DirectLockdown.markLoopbackCheckFailed()
        throw OperationError.invalidVPN(reason: "回环握手不通，请检查回环连接是否正常，再重试。")
    }
    debugLog("[SideStore] \(name)：回环隧道已掉，先跳开回环")
    try await jumpOpenLoopback(name)
    try await verifyAfterRepair(name)
}

/// Verify after an 开回环 jump (no tunnel before it):
/// fresh handshake phase, then the same old
/// acceptance as above — TCP reachable proceeds even
/// when the handshake flakes; only TCP unreachable
/// too is proven broken and fails clearly here.
private func verifyAfterRepair(_ name: String) async throws {
    switch await freshHandshakePhase(name, phase: "开回环后") {
    case .some(true):
        debugLog("[SideStore] \(name)：开回环后握手正常")
        return
    case .some(false):
        debugLog("[SideStore] \(name)：开回环后握手仍不通")
    case .none:
        if Task.isCancelled { throw CancellationError() }
        debugLog("[SideStore] \(name)：开回环后握手等不到结果")
    }
    if Task.isCancelled { throw CancellationError() }
    if await loopbackTCPReachable() {
        debugLog("[SideStore] \(name)：开回环后握手不通但 TCP 通，照常干活")
        return
    }
    if Task.isCancelled { throw CancellationError() }
    DirectLockdown.markLoopbackCheckFailed()
    throw OperationError.invalidVPN(reason: "回环握手不通，请检查回环连接是否正常，再重试。")
}

/// TCP-level reachability of the loopback endpoint the
/// work will actually use, on the current protocol's
/// port (testDeviceConnection probes the gateway's
/// service port, so after the RemotePairing restore
/// this is 49152, not the Lockdown 62078 residue).
/// The candidate mirrors minimuxer's endpoint choice:
/// local-VPN mode takes the pinned override peer when
/// set (exclusive, never silently replaced), else the
/// discovered tunnel peer; remote-server mode takes
/// the configured remote server IP. Retried briefly
/// (the old isLoopbackReady window) so one flaky probe
/// right after a network change does not condemn a
/// settling tunnel. Needs proper testing on device.
/// Internal (not private) so 检查续签模式 can reuse the
/// same probe to tell whether the loopback is already
/// open; behavior unchanged, worst case ~2s of retries
/// when the tunnel is down.
func loopbackTCPReachable() async -> Bool {
    let deadline = Date().addingTimeInterval(2)
    while true {
        await minimuxer.network.refreshEndpoint()
        // The endpoint bindings land on the MainActor
        // (Task hop in bindConnectionConfig); yield once
        // so a just-discovered peer is readable here.
        await MainActor.run { }
        let config = ConnectionConfig.shared
        let candidate: String?
        if config.useLocalVPN {
            let override = config.overrideTunnelPeerIp
                .trimmingCharacters(in: .whitespacesAndNewlines)
            candidate = override.isEmpty ? config.tunnelPeerIp : override
        } else {
            let remote = config.remoteServerIp
                .trimmingCharacters(in: .whitespacesAndNewlines)
            candidate = remote.isEmpty ? nil : remote
        }
        if let candidate, !candidate.isEmpty,
           minimuxer.core.testDeviceConnection(ifaddr: candidate) {
            debugLog("[SideStore] 回环 TCP 通（\(candidate)，协议 \(minimuxerPairingProtocol())）")
            return true
        }
        if Task.isCancelled || Date() >= deadline {
            return false
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
}

/// One verify phase: a fresh handshake request (never
/// one sent before the last network/tunnel change),
/// and on an answered failure one settle retry, also
/// fresh. True/false when a request answered, nil
/// when a request only timed out — no retry then,
/// the timed-out fetch may still be running and
/// stacking another on it is what this replaces.
/// Bounded: at most two requests per phase.
private func freshHandshakePhase(_ name: String, phase: String) async -> Bool? {
    let deadline = Date().addingTimeInterval(5)
    await minimuxer.network.refreshEndpoint()
    let first = await waitLoopbackHandshake(
        loopbackHandshake(fresh: true),
        until: min(deadline, Date().addingTimeInterval(3)))
    if first != false { return first }
    if Task.isCancelled { return nil }
    debugLog("[SideStore] \(name)：\(phase)握手不通，稳定后新发一次")
    await sleepUntil(min(deadline, Date().addingTimeInterval(1)))
    if Task.isCancelled || Date() >= deadline { return false }
    await minimuxer.network.refreshEndpoint()
    // An answered failure already stands: a retry
    // that only times out does not wash it away.
    return await waitLoopbackHandshake(loopbackHandshake(fresh: true), until: deadline) ?? false
}

/// Jump 开回环 once with its own budget: beginForced
/// waits for the branch to return to the foreground,
/// for the tunnel, and to settle. Its error (shortcut
/// missing / tunnel never appeared) is the clear
/// verdict — propagate it instead of sending the
/// device work in blind.
private func jumpOpenLoopback(_ name: String) async throws {
    if Task.isCancelled { throw CancellationError() }
    debugLog("[SideStore] \(name)：跳开回环修复")
    do {
        let started = try await LocalDevVPNLoopbackManager.shared.beginForced(timeout: 30)
        if started { DirectLockdown.markFallbackLoopbackStarted() }
    } catch {
        // The lease already claimed its one check:
        // record the failure so later steps fail fast
        // with the same error instead of skipping the
        // verify and sending work in blind.
        if !(error is CancellationError) {
            DirectLockdown.markLoopbackCheckFailed()
        }
        throw error
    }
}

private func sleepUntil(_ date: Date) async {
    let remaining = date.timeIntervalSinceNow
    guard remaining > 0 else { return }
    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
}

func installProvisioningProfiles(_ profileData: Data) async throws {
    defer { debugLog("[SideStore] installProvisioningProfiles(profileData) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] installProvisioningProfiles(profileData) is no-op on simulator")
    #else
    debugLog("[SideStore] installProvisioningProfiles(profileData) invoked")
    try await directOrLoopback("installProvisioningProfiles",
        direct: { source in
            // Ann (2026-12-26): misagent classic 62078 +
            // heartbeat (154 device-proved); tunnel-internal
            // misagent writes time out.
            debugLog("[SideStore] installProvisioningProfiles：直连经典+heartbeat（源 \(source)）")
            try await minimuxer.core.installProvisioningProfile(profile: profileData)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.installProvisioningProfile(profile: profileData)
            }
        })
    #endif
}

func removeProvisioningProfile(_ id: String) async throws {
    defer { debugLog("[SideStore] removeProvisioningProfile(id) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] removeProvisioningProfile(id) is no-op on simulator")
    #else
    debugLog("[SideStore] removeProvisioningProfile(id) invoked")
    // Ann (2026-12-25): direct supported -> all direct;
    // loopback only when direct truly fails.
    try await directOrLoopback("removeProvisioningProfile",
        direct: { source in
            debugLog("[SideStore] removeProvisioningProfile：直连经典+heartbeat（源 \(source)）")
            try await minimuxer.core.removeProvisioningProfile(id: id)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.removeProvisioningProfile(id: id)
            }
        })
    #endif
}

func removeApp(_ bundleId: String) async throws {
    defer { debugLog("[SideStore] removeApp(bundleId) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] removeApp(bundleId) is no-op on simulator")
    #else
    debugLog("[SideStore] removeApp(bundleId) invoked")
    try await directOrLoopback("removeApp",
        direct: { source in
            debugLog("[SideStore] removeApp：直连 RSD 隧道（源 \(source)）")
            try await minimuxer.core.removeApp(bundleId: bundleId)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.removeApp(bundleId: bundleId)
            }
        })
    #endif
}

func sendIpaAfc(_ bundleId: String, _ rawBytes: Data) async throws {
    defer { debugLog("[SideStore] sendIpaAfc(bundleId, rawBytes) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] sendIpaAfc(bundleId, rawBytes) is no-op on simulator")
    #else
    debugLog("[SideStore] sendIpaAfc(bundleId, rawBytes) invoked")
    try await directOrLoopback("sendIpaAfc",
        direct: { source in
            debugLog("[SideStore] sendIpaAfc：直连经典+heartbeat（源 \(source)）")
            try await minimuxer.core.sendIpaAfc(bundleId: bundleId, ipaBytes: rawBytes)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.sendIpaAfc(bundleId: bundleId, ipaBytes: rawBytes)
            }
        })
    #endif
}

func sendAppBundleAfc(_ bundleId: String, at appURL: URL) async throws {
    defer { debugLog("[SideStore] sendAppBundleAfc(bundleId, appURL) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] sendAppBundleAfc(bundleId, appURL) is no-op on simulator")
    #else
    debugLog("[SideStore] sendAppBundleAfc(bundleId, appURL) invoked")
    try await directOrLoopback("sendAppBundleAfc",
        direct: { source in
            debugLog("[SideStore] sendAppBundleAfc：直连经典+heartbeat（源 \(source)）")
            try await minimuxer.core.sendAppBundleAfc(bundleId: bundleId, appURL: appURL)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.sendAppBundleAfc(bundleId: bundleId, appURL: appURL)
            }
        })
    #endif
}

func installIPA(_ bundleId: String) async throws {
    defer { debugLog("[SideStore] installIPA(bundleId) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] installIPA(bundleId) is no-op on simulator")
    #else
    debugLog("[SideStore] installIPA(bundleId) invoked")
    try await directOrLoopback("installIPA",
        direct: { source in
            debugLog("[SideStore] installIPA：直连经典+heartbeat（源 \(source)）")
            try await minimuxer.core.installIpa(bundleId: bundleId)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.installIpa(bundleId: bundleId)
            }
        })
    #endif
}

func installAppBundle(_ bundleId: String, appName: String) async throws {
    defer { debugLog("[SideStore] installAppBundle(bundleId, appName) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] installAppBundle(bundleId, appName) is no-op on simulator")
    #else
    debugLog("[SideStore] installAppBundle(bundleId, appName) invoked")
    try await directOrLoopback("installAppBundle",
        direct: { source in
            debugLog("[SideStore] installAppBundle：直连经典+heartbeat（源 \(source)）")
            try await minimuxer.core.installAppBundle(bundleId: bundleId, appName: appName)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.installAppBundle(bundleId: bundleId, appName: appName)
            }
        })
    #endif
}

@discardableResult
func fetchUDID(forceLive: Bool = false) async throws -> String {
    defer { debugLog("[SideStore] fetchUDID() completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] fetchUDID() is no-op on simulator")
    return "00008030-001234567890ABCD"
    
    #else
    if !forceLive, let cachedUDID = Keychain.shared.deviceUDID, !cachedUDID.isEmpty {
        debugLog("[SideStore] fetchUDID() returning cached UDID from Keychain: \(cachedUDID)")
        return cachedUDID
    }
    debugLog("[SideStore] fetchUDID() invoked (forceLive: \(forceLive))")
    func minimuxerUDID() async throws -> String {
        try await withRemotePairingRetry {
            let udid = try await minimuxer.core.fetchUDID()
            guard !udid.isEmpty else {
                throw OperationError.unknownUDID(reason: "Minimuxer returned empty UDID.")
            }
            Keychain.shared.deviceUDID = udid
            return udid
        }
    }
    // Holding a lease this is a device step, so it
    // runs the flowchart like every other device call
    // (safeFetchUDID holds the lease). No lease
    // (health/boot/settings, even while another
    // operation runs) keeps the old query below and
    // never queues behind that operation's step.
    if DirectLockdown.currentLeaseID != nil {
        return try await directOrLoopback("fetchUDID",
            direct: { source in
                let udid = try await DirectLockdownClient.fetchUDID(source: source)
                Keychain.shared.deviceUDID = udid
                return udid
            },
            loopback: { try await minimuxerUDID() })
    }
    if let source = DirectLockdown.activeSource {
        do {
            let udid = try await DirectLockdownClient.fetchUDID(source: source)
            Keychain.shared.deviceUDID = udid
            return udid
        } catch {
            debugLog("[SideStore] fetchUDID 直连失败（\(error)），改问 minimuxer")
        }
    }
    return try await minimuxerUDID()
    #endif
}

@discardableResult
func safeFetchUDID(forceLive: Bool = false) async throws -> String {
    try await DirectLockdown.withUse {
        try await ensureMinimuxerReady()
        return try await fetchUDID(forceLive: forceLive)
    }
}

func debugApp(_ appId: String) async throws {
    defer { debugLog("[SideStore] debugApp(appId) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] debugApp(appId) is no-op on simulator")
    #else
    debugLog("[SideStore] debugApp(appId) invoked")
    try await directOrLoopback("debugApp",
        direct: { source in
            if Task.isCancelled { throw CancellationError() }
            debugLog("[SideStore] debugApp：直连 RSD 隧道（源 \(source)）")
            try await minimuxer.core.debugApp(appId: appId)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.debugApp(appId: appId)
            }
        })
    #endif
}

func safeDebugApp(_ appId: String) async throws {
    try await DirectLockdown.withUse {
        try await ensureMinimuxerReady()
        try await debugApp(appId)
    }
}

func dumpProfiles(_ docsPath: String, mode: ProfileDumpMode = .zip) async throws -> String {
    defer { debugLog("[SideStore] dumpProfiles(docsPath) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] dumpProfiles(docsPath) is no-op on simulator")
    return ""
    #else
    debugLog("[SideStore] dumpProfiles(docsPath) invoked")
    return try await directOrLoopback("dumpProfiles",
        direct: { source in
            debugLog("[SideStore] dumpProfiles：直连 RSD 隧道（源 \(source)）")
            return try await minimuxer.core.dumpProfiles(docsPath: docsPath, mode: mode)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.dumpProfiles(docsPath: docsPath, mode: mode)
            }
        })
    #endif
}

func safeDumpProfiles(_ docsPath: String, mode: ProfileDumpMode = .zip) async throws -> String {
    try await DirectLockdown.withUse {
        try await ensureMinimuxerReady()
        return try await dumpProfiles(docsPath, mode: mode)
    }
}

func minimuxerSetLogging(_ enabled: Bool) {
    defer { debugLog("[SideStore] minimuxerSetLogging(enabled) completed") }
    debugLog("[SideStore] minimuxerSetLogging(enabled) invoked")
    #if !targetEnvironment(simulator)
    minimuxer.core.setLogging(enabled)
    #endif
}

public func minimuxerGetDeviceProbeTimeout() -> Int {
    #if targetEnvironment(simulator)
    return deviceProbeTimeoutCache
    #else
    return minimuxer.core.deviceProbeTimeout
    #endif
}

public func minimuxerSetDeviceProbeTimeout(_ timeoutMs: Int) {
    defer { debugLog("[SideStore] minimuxerSetDeviceProbeTimeout(\(timeoutMs)) completed") }
    debugLog("[SideStore] minimuxerSetDeviceProbeTimeout(\(timeoutMs)) invoked")
    deviceProbeTimeoutCache = timeoutMs
    UserDefaults.standard.deviceProbeTimeoutOverride = (timeoutMs == AppConstants.Minimuxer.defaultTCPProbeTimeoutMs) ? 0 : timeoutMs
    #if !targetEnvironment(simulator)
    minimuxer.set(MinimuxerParams(deviceProbeTimeout: timeoutMs))
    #endif
}

extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

func minimuxerSwitchPairingProtocol(to proto: PairingProtocol) async throws {
    defer { debugLog("[SideStore] minimuxerSwitchPairingProtocol(.\(proto)) completed") }
    debugLog("[SideStore] minimuxerSwitchPairingProtocol(.\(proto)) invoked")
    PairingFileManager.shared.persistedActiveProtocol = proto
    #if !targetEnvironment(simulator)
    try await withRemotePairingRetry {
        debugLog("[SideStore] switchPairingProtocol(to: \(proto.rawValue)) entered")
        guard let pf = PairingFileManager.shared.fetchPairingFile(for: proto) else {
            throw MinimuxerError.pairingNotLoaded("Missing pairing file for \(proto.rawValue)")
        }
        try await minimuxerStop()
        try await AppBootManager.shared.startMinimuxer(pairingFile: pf)
    }
    #endif
}

public struct MinimuxerPairedDevice: Codable, Sendable {
    public let name: String
    public let model: String
    public let pairingFilePath: String
    
    public init(name: String, model: String, pairingFilePath: String) {
        self.name = name
        self.model = model
        self.pairingFilePath = pairingFilePath
    }
}

public final class WirelessPairWrapper {
    public static let shared = WirelessPairWrapper()
    
    private init() {}
    
    public var onPinReceived: ((String) -> Void)? {
        get {
            #if !targetEnvironment(simulator)
            return minimuxer.wirelessPair.onPinReceived
            #else
            return nil
            #endif
        }
        set {
            #if !targetEnvironment(simulator)
            minimuxer.wirelessPair.onPinReceived = newValue
            #endif
        }
    }
    
    public var onReadyToPair: ((String, Int) -> Void)? {
        get {
            #if !targetEnvironment(simulator)
            return minimuxer.wirelessPair.onReadyToPair
            #else
            return nil
            #endif
        }
        set {
            #if !targetEnvironment(simulator)
            minimuxer.wirelessPair.onReadyToPair = newValue
            #endif
        }
    }
    
    public var onRequestPin: ((@escaping (String) -> Void) -> Void)? {
        get {
            #if !targetEnvironment(simulator)
            return minimuxer.wirelessPair.onRequestPin
            #else
            return nil
            #endif
        }
        set {
            #if !targetEnvironment(simulator)
            minimuxer.wirelessPair.onRequestPin = newValue
            #endif
        }
    }
    
    public func start(
        outPath: String,
        resolveFileName: (@Sendable (String, String) -> String)? = nil,
        completion: @escaping (Result<MinimuxerPairedDevice, Error>) -> Void
    ) {
        debugLog("[WirelessPairWrapper] start(outPath: '\(outPath)')")
        #if !targetEnvironment(simulator)
        minimuxer.wirelessPair.start(outPath: outPath, resolveFileName: resolveFileName) { result in
            debugLog("[WirelessPairWrapper] start callback received: result=\(result)")
            switch result {
            case .success(let device):
                completion(.success(MinimuxerPairedDevice(
                    name: device.name,
                    model: device.model,
                    pairingFilePath: device.pairingFilePath
                )))
            case .failure(let error):
                completion(.failure(error))
            }
        }
        #else
        completion(.failure(OperationError.invalidParameters("Wireless pairing is not supported on simulator.")))
        #endif
    }

    public func trigger(
        targetIp: String,
        targetPort: UInt16,
        hostName: String = AppConstants.Minimuxer.defaultHostName,
        hostModel: String = AppConstants.Minimuxer.defaultHostModel,
        outPath: String,
        resolveFileName: (@Sendable (String, String) -> String)? = nil,
        completion: @escaping (Result<MinimuxerPairedDevice, Error>) -> Void
    ) {
        debugLog("[WirelessPairWrapper] trigger(targetIp: '\(targetIp)', targetPort: \(targetPort), hostName: '\(hostName)', hostModel: '\(hostModel)', outPath: '\(outPath)')")
        #if !targetEnvironment(simulator)
        minimuxer.wirelessPair.trigger(
            targetIp: targetIp,
            targetPort: targetPort,
            hostName: hostName,
            hostModel: hostModel,
            outPath: outPath,
            resolveFileName: resolveFileName
        ) { result in
            debugLog("[WirelessPairWrapper] trigger callback received: result=\(result)")
            switch result {
            case .success(let device):
                completion(.success(MinimuxerPairedDevice(
                    name: device.name,
                    model: device.model,
                    pairingFilePath: device.pairingFilePath
                )))
            case .failure(let error):
                completion(.failure(error))
            }
        }
        #else
        completion(.failure(OperationError.invalidParameters("Wireless pairing is not supported on simulator.")))
        #endif
    }
    
    public func stop() {
        debugLog("[WirelessPairWrapper] stop() invoked")
        #if !targetEnvironment(simulator)
        minimuxer.wirelessPair.stop()
        #endif
    }
}

let wirelessPairing = WirelessPairWrapper.shared

/// Ann (2026-12-11): proxy-loopback verification
/// with a hard cap so a dead loopback reports fast
/// instead of waiting out tunnel timeouts.
///
/// One handshake request is handed out at a time:
/// the tunnel fetch ignores cancellation, so a caller
/// that times out leaves its fetch running, and the
/// next caller normally waits on that same request
/// instead of stacking a second fetchUDID on it.
/// The one exception is fresh: after the network or
/// tunnel changed （关蜂窝 / 开回环 branch returned),
/// a request sent before the change proves nothing
/// about the loopback now — device log 2026-12-26
/// 16:20 waited on exactly such a stale request and
/// never verified the repair. fresh invalidates the
/// old request (its answer, whenever it lands, is
/// discarded by the generation check) and sends a
/// new one. Callers bound how often they ask fresh
/// (ensureLoopbackHandshake: at most two per phase),
/// so this cannot stack without limit. Direct core
/// call, not the fetchUDID() wrapper — that would
/// re-enter directOrLoopback and deadlock on the
/// device step.
private struct LoopbackHandshake {
    let generation: Int
    let task: Task<Bool, Never>
}

private let verifyLoopbackLock = NSLock()
private var verifyLoopbackTask: Task<Bool, Never>?
private var verifyLoopbackGeneration = 0
private var verifyLoopbackResult: Bool?

private func loopbackHandshake(fresh: Bool = false) -> LoopbackHandshake {
    verifyLoopbackLock.lock()
    defer { verifyLoopbackLock.unlock() }
    if fresh {
        // Invalidate whatever came before: the old
        // task keeps running (the fetch ignores
        // cancellation) but its cleanup sees a newer
        // generation and discards its answer.
        verifyLoopbackTask = nil
        verifyLoopbackResult = nil
    } else if let running = verifyLoopbackTask {
        return LoopbackHandshake(generation: verifyLoopbackGeneration, task: running)
    }
    verifyLoopbackGeneration += 1
    let generation = verifyLoopbackGeneration
    verifyLoopbackResult = nil
    debugLog("[SideStore] 回环握手新发（第 \(generation) 次\(fresh ? "，旧请求作废" : "")）")
    // The lock is held across creation and assignment:
    // a fetch that answers instantly blocks in its
    // cleanup until the assignment lands, so it can
    // never clear a slot that was not filled yet and
    // leave a completed request cached forever.
    let task = Task<Bool, Never> {
        let ok = (try? await minimuxer.core.fetchUDID())?.isEmpty == false
        verifyLoopbackLock.lock()
        if verifyLoopbackGeneration == generation {
            verifyLoopbackResult = ok
            verifyLoopbackTask = nil
        }
        verifyLoopbackLock.unlock()
        return ok
    }
    verifyLoopbackTask = task
    return LoopbackHandshake(generation: generation, task: task)
}

/// Wait on a handshake request until the deadline:
/// true/false when it answered, nil when the
/// deadline, cancellation, or a fresh invalidation
/// came first. A superseded request's answer no
/// longer counts, so its waiters return nil at once
/// instead of hanging on a discarded fetch.
private func waitLoopbackHandshake(_ handshake: LoopbackHandshake, until deadline: Date) async -> Bool? {
    while true {
        verifyLoopbackLock.lock()
        let generation = verifyLoopbackGeneration
        let result = verifyLoopbackResult
        verifyLoopbackLock.unlock()
        if generation == handshake.generation, let result {
            return result
        }
        if generation != handshake.generation {
            return nil
        }
        if Task.isCancelled || Date() >= deadline {
            return nil
        }
        let remaining = deadline.timeIntervalSinceNow
        try? await Task.sleep(nanoseconds: UInt64(min(remaining, 0.05) * 1_000_000_000))
    }
}

func verifyLoopback(timeout: TimeInterval = 2, fresh: Bool = false) async -> Bool {
    await waitLoopbackHandshake(loopbackHandshake(fresh: fresh), until: Date().addingTimeInterval(timeout)) == true
}
