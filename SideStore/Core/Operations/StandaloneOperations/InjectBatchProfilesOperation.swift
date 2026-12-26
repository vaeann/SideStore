//
//  InjectBatchProfilesOperation.swift
//  SideStore
//
//  Created by Magesh K on 14/09/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import CoreData
import SideSign

final class InjectBatchProfilesOperation: BaseStandaloneOperation<StandaloneOperationContext, Void>, @unchecked Sendable {
    let batches: [PendingProfileBatch]
    var onAppCompleted: (@Sendable (String) -> Void)?

    init(
        batches: [PendingProfileBatch],
        context: StandaloneOperationContext,
        onAppCompleted: (@Sendable (String) -> Void)? = nil
    ) throws {
        self.batches = batches
        self.onAppCompleted = onAppCompleted
        try super.init(context: context)
    }

    override func execute(parentProgress: Progress?) async throws {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[InjectBatchProfilesOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[InjectBatchProfilesOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)

        guard !self.batches.isEmpty else {
            debugLog("[InjectBatchProfilesOperation] No pending profiles collected across batch, skipping")
            return
        }

        debugLog("[InjectBatchProfilesOperation] Running batch injection for \(self.batches.count) app(s)")

        // Mirror RefreshAppOperation: any install failure must still restore
        // cellular data. Without the catch, a single failed profile install
        // throws out of here and skips turnOnDataIfNeeded, leaving data off
        // (the in-memory flag alone cannot recover it after a restart).
        do {
            await CellularRefreshManager.shared.turnOffDataIfNeeded()

            // Fail fast if the loopback dropped (e.g. the loopback
            // disconnected mid-run): installing profiles over a dead
            // loopback fails halfway with InvalidVPN after data has
            // already been toggled. Loopback-only probe, no network check.
            // Ann (2026-12-26): direct may work at the
            // device step; do not fail on the loopback
            // gate before it gets its turn.
            let loopbackReady = DirectLockdown.isActive || DirectLockdown.mayUseDirect
                ? true
                : await CellularRefreshManager.shared.isLoopbackReady(timeout: 2.0)
            guard loopbackReady else {
                throw OperationError.invalidVPN(reason: "回环 10.7.0.1 不通，请检查回环连接是否正常，再重试。")
            }

            for batch in self.batches {
                debugLog("[InjectBatchProfilesOperation] Installing \(batch.profiles.count) profile(s) for \(batch.bundleID)...")
                for profileData in batch.profiles {
                    try await installProvisioningProfiles(profileData)
                }

                if let installedApp = batch.app, let dbContext = installedApp.managedObjectContext {
                    debugLog("[InjectBatchProfilesOperation] Updating database record for \(batch.bundleID)...")
                    // Refresh the stored expiry from the installed profiles:
                    // installing a profile renews the app on-device, but the
                    // My Apps "days left" is computed from the database's
                    // expirationDate. Without this the display stays stale
                    // (e.g. still "6 days") even though the app was just
                    // renewed. All profiles in one batch are fetched in the
                    // same refresh, so they share the same creation and
                    // expiration dates; use the latest. Needs proper testing
                    // on device.
                    let newestProfile = batch.profiles.compactMap { try? ALTProvisioningProfile(data: $0) }.max(by: { $0.expirationDate < $1.expirationDate })
                    try await dbContext.perform {
                        if let profile = newestProfile {
                            installedApp.update(provisioningProfile: profile)
                            installedApp.cacheProvisioningProfiles(batch.profiles.compactMap { try? ALTProvisioningProfile(data: $0) })
                            for installedExtension in installedApp.appExtensions {
                                installedExtension.update(provisioningProfile: profile)
                            }
                        }
                        if let certStatus = batch.certStatus {
                            installedApp.certificateStatus = certStatus
                        }
                        if dbContext.hasChanges {
                            try dbContext.save()
                        }
                    }
                }

                self.onAppCompleted?(batch.bundleID)
                debugLog("[InjectBatchProfilesOperation] Successfully processed \(batch.bundleID)")
            }
            // Restore data left off by a previous run when Silent is ON
            // (same as RefreshAppOperation): this run never turns data
            // off itself, but a previous non-silent run may have died
            // with data off. includePersisted stays false off Silent,
            // so the non-Silent path is unchanged.
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
        } catch {
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
            throw error
        }
        debugLog("[InjectBatchProfilesOperation] Batch profile injection completed for all \(self.batches.count) app(s)")
        self.setProgress(100)
    }
}
