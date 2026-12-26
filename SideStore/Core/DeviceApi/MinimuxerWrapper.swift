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

func getDeviceConnectionMode() async -> DeviceConnectionMode {
    return await minimuxer.core.getConnectionMode()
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

func reinitializePairingData(pairingFile: String) async throws {
    defer { debugLog("[SideStore] reinitializePairingData(pairingFile) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] reinitializePairingData(pairingFile) is no-op on simulator")
    #else
    debugLog("[SideStore] reinitializePairingData(pairingFile) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.reinitializePairingData(pairingFile: pairingFile)
    }
    #endif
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

/// Loopback call after direct did not run: do the setup
/// the early gates deferred, in cellular order — turn
/// cellular data off first (Ann's 关蜂窝 branch opens
/// the loopback itself, and the workflow coordinator
/// owns that toggle in the background), then open the
/// loopback only if it is still not up (Wi-Fi line).
/// Both stay up for the rest of the operation; cleanup
/// is the lease end / the operation's own turn-on, in
/// close-loopback-then-restore-data order.
private func loopbackAfterDirect<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
    if Task.isCancelled { throw CancellationError() }
    if CellularRefreshManager.shared.isEnabled && UserDefaults.standard.enableEMPforWireguard {
        throw OperationError.invalidVPN(
            reason: "WireGuard VPN is not supported with Cellular Refresh because iOS pauses the WireGuard tunnel when cellular data is toggled off."
        )
    }
    await CellularRefreshManager.shared.turnOffDataIfNeeded()
    if Task.isCancelled { throw CancellationError() }
    let loopbackStarted = try await LocalDevVPNLoopbackManager.shared.beginIfNeeded()
    if loopbackStarted { DirectLockdown.markFallbackLoopbackStarted() }
    if Task.isCancelled { throw CancellationError() }
    await ensureLoopbackHandshake(name, tunnelJustStarted: loopbackStarted)
    if Task.isCancelled { throw CancellationError() }
    return try await body()
}

/// Ann (2026-12-26): interface up + TCP reachable does
/// not prove the loopback works — device log 11:39,
/// pure cellular with the hotspot switch off: 关蜂窝
/// ran, the 10.7 interface was up, TCP to 10.7.0.1
/// answered, and misagent still died BrokenPipe
/// because every lockdownd session was dropped
/// (early eof). Verify the real handshake once per
/// lease before the device work, under one total
/// deadline of about 8 seconds shared by every phase
/// (settle wait, the one handshake request, the
/// 开回环 repair jump, and the wait after it). Exactly
/// one handshake request is sent per lease — the
/// deduped loopbackHandshake() below — never a fresh
/// fetchUDID every few seconds stacking on a hung
/// predecessor (the tunnel fetch ignores cancellation,
/// so a timed-out fetch is still running). Still
/// failing at the deadline: run the work anyway — its
/// own error is the real verdict, and a flaky
/// handshake alone must not block it.
private func ensureLoopbackHandshake(_ name: String, tunnelJustStarted: Bool) async {
    // One total budget from the entry: the gate checks
    // below and every later phase share it, so the
    // whole verification stays within about 8 seconds
    // instead of the checks stacking on top.
    let deadline = Date().addingTimeInterval(8)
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
    let pairingPresent = PairingFileManager.shared.hasPairingFile()
        || PairingFileManager.shared.hasPairingFile(for: .rppairing)
        || PairingFileManager.shared.hasPairingFile(for: .lockdown)
        || PairingFileManager.shared.hasPairingFile(for: .unknown)
    guard !UserDefaults.standard.enableEMPforWireguard,
          pairingPresent,
          manager.isEnabled || tunnelPresent
    else {
        debugLog("[SideStore] \(name)：回环握手不验（EMProxy/缺配对/开关关且无隧道），照常干活")
        return
    }
    // Budget already spent on the gate checks: do not
    // claim this lease's one check or send a request
    // nobody will wait for; a later step may verify.
    guard Date() < deadline else { return }
    guard DirectLockdown.claimLoopbackCheck() else { return }

    // Auto switch on but no tunnel at all: a handshake
    // cannot succeed, jump 开回环 first (reserving part
    // of the budget), then send the one handshake.
    if manager.isEnabled, !tunnelPresent {
        debugLog("[SideStore] \(name)：回环隧道不在，先跳开回环")
        guard await jumpOpenLoopback(name, deadline: deadline.addingTimeInterval(-2)) else { return }
        let handshake = loopbackHandshake()
        switch await waitLoopbackHandshake(handshake, until: deadline) {
        case .some(true):
            debugLog("[SideStore] \(name)：开回环后握手正常")
        case .some(false), .none:
            debugLog("[SideStore] \(name)：开回环后握手仍不通，照常干活看真错误")
        }
        return
    }

    // A tunnel that appeared seconds ago may drop the
    // first session while it settles; give it a moment
    // before the one request instead of spending the
    // request and then jumping 开回环 unnecessarily.
    if tunnelJustStarted {
        await sleepUntil(min(deadline, Date().addingTimeInterval(1.5)))
        if Task.isCancelled { return }
    }
    let handshake = loopbackHandshake()
    // Wait for that same request while the tunnel
    // settles: a hung fetch may still succeed, a fast
    // early-eof failure answers at once. Either way no
    // second request is sent.
    let firstWaitUntil = min(deadline, Date().addingTimeInterval(3))
    var handshakePending = false
    switch await waitLoopbackHandshake(handshake, until: firstWaitUntil) {
    case .some(true):
        debugLog("[SideStore] \(name)：回环握手正常")
        return
    case .some(false):
        debugLog("[SideStore] \(name)：回环握手不通")
    case .none:
        if Task.isCancelled { return }
        handshakePending = true
        debugLog("[SideStore] \(name)：回环握手等不到结果")
    }
    if Task.isCancelled { return }
    guard manager.isEnabled else {
        debugLog("[SideStore] \(name)：自动开关回环关着，不跳开回环，照常干活")
        return
    }
    // Repair once, inside the same total budget.
    guard await jumpOpenLoopback(name, deadline: deadline) else { return }
    if handshakePending {
        // The one request is still in flight: keep
        // waiting on it — the repair may let it through.
        switch await waitLoopbackHandshake(handshake, until: deadline) {
        case .some(true):
            debugLog("[SideStore] \(name)：开回环后握手正常")
        case .some(false), .none:
            debugLog("[SideStore] \(name)：开回环后握手仍不通，照常干活看真错误")
        }
    } else {
        // The request already failed; no second one is
        // sent. Give the 开回环 branch a few seconds
        // (inside the budget) to take effect, then let
        // the work itself be the verdict.
        await sleepUntil(min(deadline, Date().addingTimeInterval(3)))
        debugLog("[SideStore] \(name)：开回环后照常干活看真错误")
    }
}

/// Jump 开回环 once, bounded by the shared deadline:
/// beginForced's tunnel-appearance poll gets whatever
/// budget is left. False when the jump could not run
/// (background workflow / shortcut missing) — the work
/// below reports the real error instead.
private func jumpOpenLoopback(_ name: String, deadline: Date) async -> Bool {
    let remaining = deadline.timeIntervalSinceNow
    guard remaining > 0, !Task.isCancelled else { return false }
    do {
        let started = try await LocalDevVPNLoopbackManager.shared.beginForced(timeout: remaining)
        if started { DirectLockdown.markFallbackLoopbackStarted() }
        return true
    } catch {
        debugLog("[SideStore] \(name)：开回环没跳成（\(error)），照常干活")
        return false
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

func attachDebugger(_ pid: UInt32) async throws {
    defer { debugLog("[SideStore] attachDebugger(pid) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] attachDebugger(pid) is no-op on simulator")
    #else
    debugLog("[SideStore] attachDebugger(pid) invoked")
    try await directOrLoopback("attachDebugger",
        direct: { source in
            if Task.isCancelled { throw CancellationError() }
            debugLog("[SideStore] attachDebugger：直连 RSD 隧道（源 \(source)）")
            try await minimuxer.core.attachDebugger(pid: pid)
        },
        loopback: {
            try await withRemotePairingRetry {
                try await minimuxer.core.attachDebugger(pid: pid)
            }
        })
    #endif
}

func safeAttachDebugger(_ pid: UInt32) async throws {
    try await DirectLockdown.withUse {
        try await ensureMinimuxerReady()
        try await attachDebugger(pid)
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
/// One handshake request in flight, ever: the tunnel
/// fetch ignores cancellation, so a caller that times
/// out leaves its fetch running, and the next caller
/// must wait on that same request instead of stacking
/// a second fetchUDID on top of it. loopbackHandshake
/// hands out the in-flight request (starting it only
/// when none is running); it is cleared by the
/// request itself when it finally answers, however
/// long that takes. Direct core call, not the
/// fetchUDID() wrapper — that would re-enter
/// directOrLoopback and deadlock on the device step.
private struct LoopbackHandshake {
    let generation: Int
    let task: Task<Bool, Never>
}

private let verifyLoopbackLock = NSLock()
private var verifyLoopbackTask: Task<Bool, Never>?
private var verifyLoopbackGeneration = 0
private var verifyLoopbackResult: Bool?

private func loopbackHandshake() -> LoopbackHandshake {
    verifyLoopbackLock.lock()
    defer { verifyLoopbackLock.unlock() }
    if let running = verifyLoopbackTask {
        return LoopbackHandshake(generation: verifyLoopbackGeneration, task: running)
    }
    verifyLoopbackGeneration += 1
    let generation = verifyLoopbackGeneration
    verifyLoopbackResult = nil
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

/// Wait on the one handshake request until the
/// deadline: true/false when it answered, nil when
/// the deadline (or cancellation) came first. The
/// request itself is never cancelled and never
/// duplicated; a later wait on the same handle sees
/// its answer whenever it lands.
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
            // Superseded only after this request
            // answered and cleared itself, so its value
            // is already there.
            return await handshake.task.value
        }
        if Task.isCancelled || Date() >= deadline {
            return nil
        }
        let remaining = deadline.timeIntervalSinceNow
        try? await Task.sleep(nanoseconds: UInt64(min(remaining, 0.05) * 1_000_000_000))
    }
}

func verifyLoopback(timeout: TimeInterval = 2) async -> Bool {
    await waitLoopbackHandshake(loopbackHandshake(), until: Date().addingTimeInterval(timeout)) == true
}
