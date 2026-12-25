//
//  HealthCheckViewModel.swift
//  SideStore
//
//  Created by Magesh K on 11/07/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import Minimuxer
import Combine

/*
 Minimuxer.shared().isReady Result Mapping to Core Requirements Statuses:
 
 | Ready Result Case                        | Network   | VPN       | IPSec     | Ping      | Pairing   | DDI       |
 | ---------------------------------------- | --------- | --------- | --------- | --------- | --------- | --------- |
 | .success                                 | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied |
 | .failure(.noConnection)                  | Failed    | Unknown   | Unknown   | Unknown   | Unknown   | Unknown   |
 | .failure(.noVPN) / .failure(.invalidVPN) | Satisfied | Failed    | Unknown   | Unknown   | Unknown   | Unknown   |
 | .failure(.pairingFile)                   | Satisfied | Satisfied | Satisfied | Satisfied | Failed    | Unknown   |
 | .failure(.invalidPairing)                | Satisfied | Satisfied | Satisfied | Satisfied | Failed    | Unknown   |
 | .failure(.mount)                         | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied | Failed    |
 | .failure(.muxerNotListening)             | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied |
 */

@MainActor
final class HealthCheckViewModel: ObservableObject {
    @Published var isWifiSatisfied = false
    @Published var isCellularSatisfied = false
    @Published var isWiredSatisfied = false
    @Published var isUsbSatisfied = false
    @Published var isBridgeSatisfied = false
    @Published var connectionMode: DeviceConnectionMode = .localVPN
    @Published var isUTunAvailable = false
    @Published var isIKEv2IPSecAvailable = false
    
    @Published var tunnelIfaceIp: String? = nil
    @Published var tunnelIfaceSubnetMask: String? = nil
    @Published var tunnelPeerIp: String? = nil
    @Published var overrideTunnelPeerIp: String = ""
    @Published var overrideTunnelPeerEffective = false
    @Published var remoteServerIp: String = ""
    @Published var remotePeerIp: String? = nil
    @Published var remoteReachable = false
    
    @Published var activeProtocol = ""
    @Published var isPingSuccessful = false
    
    @Published var isDDIMounted = false
    @Published var isPairingFileVerified = false
    @Published var isRPPairing = false
    @Published var isPairingFileLoaded = false
    
    @Published var networkSatisfied: Bool? = nil
    @Published var vpnSatisfied: Bool? = nil
    @Published var ipsecSatisfied: Bool? = nil
    @Published var pingSatisfied: Bool? = nil
    @Published var pairingSatisfied: Bool? = nil
    @Published var ddiSatisfied: Bool? = nil
    
    @Published var directStatusText = "检测中…"
    @Published var directSatisfied: Bool? = nil
    @Published var directSourceAddress: String? = nil
    @Published var isRefreshing = false
    @Published var minimuxerReadyResult: Result<Bool, MinimuxerError>? = nil
    @Published var availableInterfaces: [LocalInterfaceInfo] = []
    /// Pass counter (Ann 2026-12-26): status updates
    /// start overlapping passes; an older pass landing
    /// last overwrote a mounted DDI with not-mounted.
    /// Only the newest pass may update the page.
    private var passGeneration = 0

    init() {
        // Ann (2026-12-26): open in the mode the My
        // Apps indicator already knows. Seeding the
        // connection mode (was hardcoded .localVPN),
        // pairing kind and last probed direct status
        // means the first frame draws only this mode's
        // rows; the background pass then fills in
        // statuses without rows appearing/vanishing.
        // Rows only change if the mode really changed.
        let config = ConnectionConfig.shared
        connectionMode = config.useLocalVPN ? .localVPN : .remoteServer
        tunnelIfaceIp = config.formattedTunnelIface
        tunnelPeerIp = config.formattedTunnelPeer
        overrideTunnelPeerIp = config.overrideTunnelPeerIp
        overrideTunnelPeerEffective = config.overrideTunnelPeerReachable
        remoteServerIp = config.remoteServerIp
        isRPPairing = minimuxer.core.pairingFileType == .rppairing
        if let known = DirectLockdown.lastKnownStatus {
            directStatusText = known.healthText
            directSatisfied = known.isSupported
            if case .supported(let source) = known {
                directSourceAddress = source
            }
        }
    }

    struct HealthCheckMetrics {
        let connectionMode: DeviceConnectionMode
        let wifi: Bool
        let cellular: Bool
        let wired: Bool
        let usb: Bool
        let bridge: Bool
        let utun: Bool
        let ipsec: Bool
        let tunnelIfaceIp: String?
        let tunnelIfaceSubnetMask: String?
        let tunnelPeerIp: String?
        let overrideTunnelPeerIp: String?
        let overrideTunnelPeerEffective: Bool
        let remoteServerIp: String
        let remotePeerIp: String?
        let remoteReachable: Bool
        let protocolStr: String
        let pingSuccess: Bool
        let ddi: Bool
        let pairingVerified: Bool
        let isRpPairing: Bool
        let isPairingLoaded: Bool
        let readyResult: Result<Bool, MinimuxerError>
        let scanned: [LocalInterfaceInfo]
    }

    nonisolated private func fetchMetrics() async -> HealthCheckMetrics {
        let mode = await minimuxer.core.getConnectionMode()
        // Ann's fork (2026-12-06): the connection
        // manager's reachable record is only rebuilt
        // on a re-bind (what Connection Config's
        // Confirm button does) or a network change,
        // so it can sit stale at "not reachable" long
        // after the loopback is fine again — and the
        // readiness verdict below then overrules this
        // pass's own live probe. Heal a dead record
        // before anything is read, so every verdict
        // in this pass is computed from live state.
        if mode == .remoteServer, !ConnectionConfig.shared.remoteReachable {
            await bindConnectionConfig()
        }
        let wifi = minimuxer.network.isWifiSatisfied
        let cellular = minimuxer.network.isCellularSatisfied
        let wired = minimuxer.network.isWiredSatisfied
        let usb = minimuxer.network.isUsbSatisfied
        let bridge = minimuxer.network.isBridgeSatisfied
        let utun = minimuxer.network.isUTunAvailable
        let ipsec = minimuxer.network.isIKEv2IPSecAvailable
        
        let tunnelIfaceIp = ConnectionConfig.shared.formattedTunnelIface
        let tunnelIfaceSubnetMask = ConnectionConfig.shared.tunnelIfaceSubnetMask
        let tunnelPeerIp = ConnectionConfig.shared.formattedTunnelPeer
        let overrideTunnelPeerIp = ConnectionConfig.shared.overrideTunnelPeerIp
        let overrideTunnelPeerEffective = ConnectionConfig.shared.overrideTunnelPeerReachable
        let remoteServerIp = ConnectionConfig.shared.remoteServerIp
        let remotePeerIp = ConnectionConfig.shared.remotePeerIp
        let remoteReachable = ConnectionConfig.shared.remoteReachable
        
        let pairingType = minimuxer.core.pairingFileType
        let protocolStr: String
        switch pairingType {
        case .rppairing:
            protocolStr = "Remote Pairing"
        case .lockdown:
            protocolStr = "Lockdown"
        case .unknown:
            protocolStr = "Unknown"
        }
        
        let targetIp = mode == .localVPN ? (overrideTunnelPeerEffective ? overrideTunnelPeerIp : (ConnectionConfig.shared.tunnelPeerIp ?? "")) : remoteServerIp
        let scannedEarly = minimuxer.network.activeInterfaces
        let hasLoopbackEarly = scannedEarly.contains { $0.ip.hasPrefix("10.7.") }
        let pingSuccess = hasLoopbackEarly && !targetIp.isEmpty && minimuxer.core.testDeviceConnection(ifaddr: targetIp)
        
        // Ann (2026-12-11): without a real 10.7.0.x
        // loopback tunnel the deep checks below each
        // try to build a tunnel and wait out its
        // failure (a proxy accepting the probe makes
        // them all run), so the page crawls. Skip
        // them and report not-connected directly.
        let scanned = minimuxer.network.activeInterfaces
        let hasLoopback = scanned.contains { $0.ip.hasPrefix("10.7.") } || minimuxer.network.isUTunAvailable
        // Ann (2026-12-11): verify first (2s cap);
        // if the loopback is dead the rest would
        // only fail slowly, so skip them.
        let pairingVerified = hasLoopback ? await verifyLoopback() : false
        // Ann (2026-12-25): direct supported -> ask the
        // direct client whether the DDI is mounted, not
        // minimuxer (its second connection dies direct).
        let ddi: Bool
        if case .supported(let source) = await DirectLockdown.evaluateAsync() {
            ddi = (try? await DirectLockdownClient.isDDIMounted(source: source)) ?? false
        } else {
            ddi = pairingVerified ? ((try? await minimuxer.core.isDDIMounted()) ?? false) : false
        }
        let isRpPairing = minimuxer.core.pairingFileType == .rppairing
        let isPairingLoaded = minimuxer.core.isPairingFileLoaded
        let readyResult: Result<Bool, MinimuxerError> = pairingVerified
            ? await minimuxer.core.isReady(withDDIMountCheck: true)
            : .failure(.noVPN(NSLocalizedString("Loopback is not connected", comment: "")))
        
        return HealthCheckMetrics(
            connectionMode: mode,
            wifi: wifi, cellular: cellular, wired: wired, usb: usb, bridge: bridge, utun: utun, ipsec: ipsec,
            tunnelIfaceIp: tunnelIfaceIp, tunnelIfaceSubnetMask: tunnelIfaceSubnetMask, tunnelPeerIp: tunnelPeerIp,
            overrideTunnelPeerIp: overrideTunnelPeerIp, overrideTunnelPeerEffective: overrideTunnelPeerEffective,
            remoteServerIp: remoteServerIp, remotePeerIp: remotePeerIp, remoteReachable: remoteReachable,
            protocolStr: protocolStr, pingSuccess: pingSuccess,
            ddi: ddi, pairingVerified: pairingVerified, isRpPairing: isRpPairing, isPairingLoaded: isPairingLoaded,
            readyResult: readyResult, scanned: scanned
        )
    }

    @MainActor
    private func nextPassGeneration() -> Int {
        passGeneration += 1
        return passGeneration
    }

    @MainActor
    private func isCurrentPass(_ generation: Int) -> Bool {
        generation == passGeneration
    }

    /// 免回环直连 row only: real probe, async, so a
    /// slow/unreachable probe never drags the page.
    func refreshDirectStatus() async {
        let status = await DirectLockdown.evaluateAsync()
        self.directStatusText = status.healthText
        self.directSatisfied = status.isSupported
        if case .supported(let source) = status {
            self.directSourceAddress = source
        } else {
            self.directSourceAddress = nil
        }
    }

    /// Manual re-check for the page's refresh button
    /// (Ann 2026-12-05): one full diagnostic pass, the
    /// same pass the page opens with.
    @MainActor
    func refresh() async {
        self.isRefreshing = true
        defer { self.isRefreshing = false }
        Task { await self.refreshDirectStatus() }
        passGeneration += 1
        let generation = passGeneration
        let metrics = await self.fetchMetrics()
        guard generation == passGeneration else { return }
        let status = self.computeStatuses(metrics)
        self.updateUI(metrics: metrics, status: status)
    }

    func observeMetrics() async {
        // Direct probe runs alongside: the row shows
        // 检测中… until it lands, the page never waits.
        Task { await self.refreshDirectStatus() }
        // Perform initial diagnostics load
        passGeneration += 1
        let initialGeneration = passGeneration
        let initialMetrics = await self.fetchMetrics()
        if initialGeneration == passGeneration {
            let initialStatus = self.computeStatuses(initialMetrics)
            self.updateUI(metrics: initialMetrics, status: initialStatus)
        }
        
        await withTaskGroup(of: Void.self) { group in
            // Immediate Network & Interface Updates (Wi-Fi, interfaces, VPN tunnel presence)
            group.addTask {
                for await _ in minimuxer.network.pathPublisher.values {
                    guard !Task.isCancelled else { break }
                    await self.updateNetworkState()
                }
            }

            // Minimuxer Readiness Updates (Ping, DDI mount, Pairing verification, Muxer status)
            group.addTask {
                for await _ in minimuxerStatusPublisher.values {
                    guard !Task.isCancelled else { break }
                    Task { await self.refreshDirectStatus() }
                    let generation = await self.nextPassGeneration()
                    let metrics = await self.fetchMetrics()
                    guard await self.isCurrentPass(generation) else { continue }
                    let status = self.computeStatuses(metrics)
                    await self.updateUI(metrics: metrics, status: status)
                }
            }
        }
    }

    /// One-shot overall verdict for the My Apps health
    /// indicator (Ann 2026-12-05): runs the same single
    /// diagnostic pass this page opens with, then reduces
    /// the six core statuses the way the page's rows read.
    /// Any failure is unhealthy; a ready muxer with no
    /// failures is healthy; anything else (muxer not
    /// started, pairing not loaded — the all-unknown
    /// table) stays undetermined.
    /// Ann (2026-12-06): the My Apps indicator answers one
    /// question only — is the tunnel that carries the
    /// loopback up? In her setup that is Surge's utun
    /// interface, checked by a local interface scan, so the
    /// verdict reads the same on Wi-Fi and on cellular.
    /// Nothing else is consulted.
    func evaluateOverallHealth() async -> Bool? {
        // Ann (2026-12-10): four-state verdict.
        // A 10.7.0.x tunnel is a real loopback
        // (LocalDevVPN/StosVPN): healthy on any
        // network. A proxy loopback is invisible on
        // the interface list, so on Wi-Fi a live
        // ping to the endpoint proves it. A tunnel
        // that cannot be verified is unknown
        // (orange); no tunnel is unhealthy.
        // Ann (2026-12-25): direct supported is healthy
        // even with no loopback tunnel.
        if await DirectLockdown.evaluateAsync().isSupported {
            return true
        }
        let interfaces = minimuxer.network.activeInterfaces
        if interfaces.contains(where: { $0.ip.hasPrefix("10.7.") }) {
            return true
        }
        if minimuxer.network.isUTunAvailable
        {
            // Proxy loopback (e.g. Surge reflect) has
            // no 10.7. interface; verify by really
            // connecting to the developer service.
            return await verifyLoopback() ? true : nil
        }
        return false
    }

    @MainActor
    private func updateNetworkState() {
        let network = minimuxer.network
        self.isWifiSatisfied = network.isWifiSatisfied
        self.isCellularSatisfied = network.isCellularSatisfied
        self.isWiredSatisfied = network.isWiredSatisfied
        self.isUsbSatisfied = network.isUsbSatisfied
        self.isBridgeSatisfied = network.isBridgeSatisfied
        self.isUTunAvailable = network.isUTunAvailable
        self.isIKEv2IPSecAvailable = network.isIKEv2IPSecAvailable
        self.availableInterfaces = network.activeInterfaces
        // Ann (2026-12-09): cellular counts as connected
        // on this page — her cellular refresh works via
        // the data-toggle workflow, so a red row on 5G
        // only misleads.
        self.networkSatisfied = network.isWifiSatisfied || network.isCellularSatisfied
        // Ann (2026-12-06): the tunnel row is shown in every
        // mode now, so keep its state fresh in every mode.
        // (In local-VPN mode this assigns the same value the
        // mode branch used to assign.)
        self.vpnSatisfied = network.isUTunAvailable
        if self.connectionMode == .localVPN {
            if !self.isRPPairing {
                self.ipsecSatisfied = network.isIKEv2IPSecAvailable
            }
        }
    }
    
    typealias CoreRequirementStatuses = (
        netSat: Bool?,
        vpnSat: Bool?,
        ipsecSat: Bool?,
        pingSat: Bool?,
        pairingSat: Bool?,
        ddiSat: Bool?
    )

    nonisolated private func computeStatuses(
        _ m: HealthCheckMetrics
    ) -> CoreRequirementStatuses {
        let netSat = m.wifi || m.cellular
        let vpnSat = m.utun
        let isRp = m.protocolStr == "Remote Pairing"
        let ipsecSat = isRp ? nil : m.ipsec

        switch m.readyResult {
        case .success:
            let pingSat = m.pingSuccess
            let isPairingLoaded = minimuxer.core.isPairingFileLoaded
            let pairingSat: Bool? = m.pairingVerified ? true : (isPairingLoaded ? nil : false)
            let ddiSat = m.ddi
            return (netSat, vpnSat, ipsecSat, pingSat, pairingSat, ddiSat)

        case .failure(let error):
            var pingSat: Bool? = m.pingSuccess
            let isPairingLoaded = minimuxer.core.isPairingFileLoaded
            var pairingSat: Bool? = m.pairingVerified ? true : (isPairingLoaded ? nil : false)
            var ddiSat: Bool? = m.ddi

            switch error {
            case .noConnection:
                // Ann's fork (2026-12-06): no more
                // blanket-unknown. This error only says
                // the Wi-Fi gate failed (e.g. cellular);
                // the tunnel / ping / pairing / DDI
                // metrics were still measured, so fall
                // through and show them as they are.
                break
            case .notStarted, .pairingNotLoaded:
                return (nil, nil, nil, nil, nil, nil)
            case .noVPN, .invalidVPN:
                return (netSat, false, nil, nil, nil, nil)
            case .noDevice, .notReachable:
                pingSat = false
                pairingSat = nil
                ddiSat = nil
            case .invalidPairing:
                pairingSat = false
                ddiSat = nil
            case .mount:
                ddiSat = false
            case .muxerNotListening:
                break
            default:
                break
            }

            return (netSat, vpnSat, ipsecSat, pingSat, pairingSat, ddiSat)
        }
    }
    
    @MainActor
    func updateUI(metrics: HealthCheckMetrics, status: CoreRequirementStatuses) {
        self.connectionMode = metrics.connectionMode
        self.isWifiSatisfied = metrics.wifi
        self.isCellularSatisfied = metrics.cellular
        self.isWiredSatisfied = metrics.wired
        self.isUsbSatisfied = metrics.usb
        self.isBridgeSatisfied = metrics.bridge
        self.isUTunAvailable = metrics.utun
        self.isIKEv2IPSecAvailable = metrics.ipsec
        
        self.tunnelIfaceIp = metrics.tunnelIfaceIp
        self.tunnelIfaceSubnetMask = metrics.tunnelIfaceSubnetMask
        self.tunnelPeerIp = metrics.tunnelPeerIp
        self.overrideTunnelPeerIp = metrics.overrideTunnelPeerIp ?? "N/A"
        self.overrideTunnelPeerEffective = metrics.overrideTunnelPeerEffective
        self.remoteServerIp = metrics.remoteServerIp
        self.remotePeerIp = metrics.remotePeerIp
        self.remoteReachable = metrics.remoteReachable
        
        self.activeProtocol = metrics.protocolStr
        self.isPingSuccessful = metrics.pingSuccess
        
        self.isDDIMounted = metrics.ddi
        self.isPairingFileVerified = metrics.pairingVerified
        self.isRPPairing = metrics.isRpPairing
        self.isPairingFileLoaded = metrics.isPairingLoaded
        
        self.networkSatisfied = status.netSat
        self.vpnSatisfied = status.vpnSat
        self.ipsecSatisfied = status.ipsecSat
        self.pingSatisfied = status.pingSat
        self.pairingSatisfied = status.pairingSat
        self.ddiSatisfied = status.ddiSat
        
        self.minimuxerReadyResult = metrics.readyResult
        self.availableInterfaces = metrics.scanned
    }
}
