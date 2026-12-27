//
//  Contexts.swift
//  AltStore
//
//  Created by Riley Testut on 6/20/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//


import Foundation
import CoreData
import Network
import SideSign
import UIKit


enum AlternateIconMode {
    case preserve
    case set(URL)
    case remove
}

fileprivate struct OperationStepItem {
    let step: any OperationStep
    let weight: Int64
    let maxReuse: Int
    let resetProgress: Bool
}

protocol WeightedOperationContext: AnyObject {
    func weightForFirstOccurrence(of step: some OperationStep) -> Int64?
    func weight(for step: some OperationStep, occurrenceNumber: Int) -> Int64?
    func consumeWeight(for step: some OperationStep) throws -> Int64
    func attachProgressSlot(for step: some OperationStep, childProgress: Progress, parentProgress: Progress) throws -> Bool
}

class OperationContext: WeightedOperationContext
{
    var error: Error?
    var dbBackgroundContext: NSManagedObjectContext
    var operationStartTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    private var stepItems: [OperationStepItem]
    private var currentIndex = 0
    private var remainingReuses: [Int: Int] = [:]
    private var stepProgressSlots: [Int: Progress] = [:]

    fileprivate init(stepItems: [OperationStepItem] = [], error: Error? = nil, dbBackgroundContext: NSManagedObjectContext)
    {
        self.stepItems = stepItems
        self.error = error
        self.dbBackgroundContext = dbBackgroundContext
        self.operationStartTime = CFAbsoluteTimeGetCurrent()
    }

    fileprivate init(context: OperationContext)
    {
        self.stepItems = context.stepItems
        self.currentIndex = context.currentIndex
        self.error = context.error
        self.dbBackgroundContext = context.dbBackgroundContext
        self.remainingReuses = context.remainingReuses
        self.stepProgressSlots = context.stepProgressSlots
        self.operationStartTime = context.operationStartTime
    }

    func weightForFirstOccurrence(of step: some OperationStep) -> Int64? {
        weight(for: step, occurrenceNumber: 1)
    }

    func weight(for step: some OperationStep, occurrenceNumber: Int) -> Int64? {
        guard let target = (step as Any) as? AnyHashable else {
            debugLog("[OperationContext] Failed to cast step '\(step)' to AnyHashable")
            return nil
        }
        var matchCount = 0
        for item in stepItems {
            if let itemTarget = (item.step as Any) as? AnyHashable, itemTarget == target {
                matchCount += 1
                if matchCount == occurrenceNumber {
                    return item.weight
                }
            }
        }
        verboseLog("[OperationContext] Weight not found for step '\(step)' (occurrence \(occurrenceNumber))")
        return nil
    }

    private func findIndex(for step: some OperationStep) -> Int? {
        guard let target = (step as Any) as? AnyHashable else { return nil }
        return stepItems.indices[currentIndex...].first(where: {
            guard let itemTarget = (stepItems[$0].step as Any) as? AnyHashable else { return false }
            return itemTarget == target
        })
    }

    @discardableResult
    func consumeWeight(for step: some OperationStep) throws -> Int64 {
        guard let index = findIndex(for: step) else {
            debugLog("[OperationContext] Failed to consume weight for step '\(step)' from index \(currentIndex)")
            throw OperationError.invalidParameters("Missing progress weight for step '\(step)' in steps list")
        }
        
        let item = stepItems[index]
        guard item.maxReuse > 0 else {
            debugLog("[OperationContext] Invalid maxReuse (\(item.maxReuse)) for step '\(step)'")
            throw OperationError.invalidParameters("Invalid maxReuse (\(item.maxReuse)) for step '\(step)' in steps list")
        }
        
        let remaining: Int
        if let existing = remainingReuses[index] {
            remaining = existing
        } else {
            remaining = item.maxReuse
            remainingReuses[index] = remaining
        }
        
        if remaining > 1 {
            remainingReuses[index] = remaining - 1
            return item.weight
        } else {
            // remaining is 1. Clear it completely from the map and advance currentIndex.
            remainingReuses[index] = nil
            currentIndex = index + 1
            purgeCompletedProgressSlots()
            return item.weight
        }
    }

    func attachProgressSlot(for step: some OperationStep, childProgress: Progress, parentProgress: Progress) throws -> Bool {
        guard let index = findIndex(for: step) else { return false }
        let item = stepItems[index]
        guard item.resetProgress else { return false }
        
        let slot: Progress
        if let existing = stepProgressSlots[index] {
            slot = existing
        } else {
            slot = Progress.discreteProgress(totalUnitCount: childProgress.totalUnitCount)
            parentProgress.addChild(slot, withPendingUnitCount: item.weight)
            stepProgressSlots[index] = slot
        }
        
        slot.completedUnitCount = 0
        slot.addChild(childProgress, withPendingUnitCount: childProgress.totalUnitCount)
        try consumeWeight(for: step)
        return true
    }

    private func purgeCompletedProgressSlots() {
        for slotIndex in stepProgressSlots.keys where slotIndex < currentIndex {
            stepProgressSlots[slotIndex] = nil
        }
    }
}

class StandaloneOperationContext: OperationContext
{
    let steps: [StandaloneExecutionStep]

    init(steps: [StandaloneExecutionStep], error: Error? = nil, dbBackgroundContext: NSManagedObjectContext)
    {
        self.steps = steps
        super.init(stepItems: steps.map { 
                OperationStepItem(
                    step: $0.step, 
                    weight: $0.weight, 
                    maxReuse: $0.maxReuse, 
                    resetProgress: $0.resetProgress
                ) 
            }, 
            error: error, 
            dbBackgroundContext: dbBackgroundContext
        )
    }

    init(context: StandaloneOperationContext)
    {
        self.steps = context.steps
        super.init(context: context)
    }
}

class PipelineOperationContext: OperationContext
{
    let pipelineSteps: [PipelineExecutionStep]
    let handler: PipelineExecutionHandler

    init(
        pipelineSteps: [PipelineExecutionStep],
        handler: PipelineExecutionHandler,
        error: Error? = nil,
        dbBackgroundContext: NSManagedObjectContext
    ) {
        self.pipelineSteps = pipelineSteps
        self.handler = handler
        super.init(stepItems: pipelineSteps.map { 
                OperationStepItem(
                    step: $0.step, 
                    weight: $0.weight, 
                    maxReuse: 1, 
                    resetProgress: false
                ) 
            }, 
            error: error, 
            dbBackgroundContext: dbBackgroundContext
        )
    }

    init(context: PipelineOperationContext)
    {
        self.pipelineSteps = context.pipelineSteps
        self.handler = context.handler
        super.init(context: context)
    }
}

struct PendingProfileBatch {
    let bundleID: String
    let profiles: [Data]
    let app: InstalledApp?
    let certStatus: CertificateStatus?
}

final class SharedPipelineContext: @unchecked Sendable
{
    private let lock = NSLock()
    private var rawAppIDs: [ALTAppID]?
    private var rawAppGroups: [ALTAppGroup]?

    private var rawPendingProfiles: [String: PendingProfileBatch] = [:]
    private var rawHasInjectedProfiles: Bool = false

    var pendingProfiles: [String: PendingProfileBatch] {
        get { lock.withLock { rawPendingProfiles } }
        set { lock.withLock { rawPendingProfiles = newValue } }
    }

    var hasInjectedProfiles: Bool {
        get { lock.withLock { rawHasInjectedProfiles } }
        set { lock.withLock { rawHasInjectedProfiles = newValue } }
    }

    private var rawDownloadSourceIsLocalFile: Bool = false
    private var rawOperationKind: String?

    /// Ann's fork (2026-12-20 audit): which operation
    /// this group runs ("install" / "update" /
    /// "reinstall" / "refresh"), seeded by AppManager
    /// when the group is created. The progress
    /// dictionaries only record the kind after the
    /// minimuxer readiness gate, so a preparing-phase
    /// failure used to settle with no retry captured;
    /// the group outlives that gate and carries the
    /// kind to settlement.
    var operationKind: String? {
        get { lock.withLock { rawOperationKind } }
        set { lock.withLock { rawOperationKind = newValue } }
    }

    /// Ann's fork (2026-12-06): set by
    /// DownloadAppOperation when the install's
    /// source is a file already on the device (no
    /// network involved), so progress UI can call
    /// that step "unpacking" instead of
    /// "downloading".
    var downloadSourceIsLocalFile: Bool {
        get { lock.withLock { rawDownloadSourceIsLocalFile } }
        set { lock.withLock { rawDownloadSourceIsLocalFile = newValue } }
    }

    private var rawPendingAppName: String?
    private var rawPendingAppDeveloperName: String?
    private var rawPendingAppTintColor: UIColor?
    private var rawPendingAppIconURL: URL?
    private var rawPendingAppIcon: UIImage?
    private var rawPendingAppVersion: String?
    private var rawPendingAppBundleID: String?
    private var rawPendingFinalBundleID: String?
    private var rawNetworkDownloadStarted = false
    private var rawDownloadBytesWritten: Int64 = 0
    private var rawDownloadBytesExpected: Int64 = 0
    private var rawDownloadFinishedAt: Date?
    private var rawDownloadFailed = false
    private var rawDownloadOrUnpackFailed = false
    private var rawDownloadRetryVersionID: URL?
    private var rawDownloadResumeEntries = [String: UUID]()
    private var rawDownloadFailurePromptID: UUID?
    private var rawDownloadTemporaryDirectory: URL?
    private var rawDownloadedPackageURL: URL?
    private var rawDownloadFailurePromptHandledExternally = false
    private var rawDownloadPaused = false
    private var rawDownloadCancelledByUser = false
    private var rawDownloadPauseHandler: ((Bool) -> Void)?
    private var rawDownloadCancelHandler: (() -> Void)?

    /// Ann's fork (2026-12-06): identity for the Apps
    /// page's temporary install card, which stands in
    /// for a brand-new app that has no row yet.
    /// AppManager fills name/developer/tint/icon URL
    /// when the install starts (from the store app
    /// when there is one); PipelineExecutor fills the
    /// real name and the icon once the downloaded
    /// bundle is in hand.
    var pendingAppName: String? {
        get { lock.withLock { rawPendingAppName } }
        set { lock.withLock { rawPendingAppName = newValue } }
    }

    var pendingAppDeveloperName: String? {
        get { lock.withLock { rawPendingAppDeveloperName } }
        set { lock.withLock { rawPendingAppDeveloperName = newValue } }
    }

    var pendingAppTintColor: UIColor? {
        get { lock.withLock { rawPendingAppTintColor } }
        set { lock.withLock { rawPendingAppTintColor = newValue } }
    }

    var pendingAppIconURL: URL? {
        get { lock.withLock { rawPendingAppIconURL } }
        set { lock.withLock { rawPendingAppIconURL = newValue } }
    }

    var pendingAppIcon: UIImage? {
        get { lock.withLock { rawPendingAppIcon } }
        set { lock.withLock { rawPendingAppIcon = newValue } }
    }

    // Ann (2026-12-13): the app card's subtitle is the
    // version; while downloading it shows bytes instead
    // (see MyAppsViewController).
    var pendingAppVersion: String? {
        get { lock.withLock { rawPendingAppVersion } }
        set { lock.withLock { rawPendingAppVersion = newValue } }
    }

    // Ann's fork (2026-12-14): which installed row a
    // link install's progress belongs on. The real
    // bundle ID is published once the downloaded
    // bundle is in hand; the final ID after the
    // customization step (the user may have changed
    // the bundle ID there, which retargets the
    // install at a different app). Display matching
    // only — pipeline identity is untouched.
    var pendingAppBundleID: String? {
        get { lock.withLock { rawPendingAppBundleID } }
        set { lock.withLock { rawPendingAppBundleID = newValue } }
    }

    var pendingFinalBundleID: String? {
        get { lock.withLock { rawPendingFinalBundleID } }
        set { lock.withLock { rawPendingFinalBundleID = newValue } }
    }

    /// Ann's fork (2026-12-20 audit): the network
    /// download itself has started. The step alone
    /// is reached before the unsupported-version
    /// confirmation; bytes alone would wait for the
    /// first byte on a slow connection.
    var networkDownloadStarted: Bool {
        get { lock.withLock { rawNetworkDownloadStarted } }
        set { lock.withLock { rawNetworkDownloadStarted = newValue } }
    }

    var downloadBytesWritten: Int64 {
        get { lock.withLock { rawDownloadBytesWritten } }
        set { lock.withLock { rawDownloadBytesWritten = newValue } }
    }

    var downloadBytesExpected: Int64 {
        get { lock.withLock { rawDownloadBytesExpected } }
        set { lock.withLock { rawDownloadBytesExpected = newValue } }
    }

    var downloadFinishedAt: Date? {
        get { lock.withLock { rawDownloadFinishedAt } }
        set { lock.withLock { rawDownloadFinishedAt = newValue } }
    }

    /// The network download itself failed, so the card
    /// subtitle can say "下载失败" instead of freezing
    /// on the last byte count (Ann 2026-12-13).
    var downloadFailed: Bool {
        get { lock.withLock { rawDownloadFailed } }
        set { lock.withLock { rawDownloadFailed = newValue } }
    }

    /// Ann's fork (2026-12-20): the download/unpack
    /// operation itself failed (network download,
    /// unzip, dependency download), as opposed to
    /// preflight / login / loopback preparation
    /// before it or signing/install after it.
    /// DownloadAppOperation sets this; every entry
    /// point reads it to keep a download failure to
    /// the unified retry prompt instead of stacking
    /// its own detailed error on top.
    var downloadOrUnpackFailed: Bool {
        get { lock.withLock { rawDownloadOrUnpackFailed } }
        set { lock.withLock { rawDownloadOrUnpackFailed = newValue } }
    }

    /// Exact version targeted, fallback included.
    var downloadRetryVersionID: URL? {
        get { lock.withLock { rawDownloadRetryVersionID } }
        set { lock.withLock { rawDownloadRetryVersionID = newValue } }
    }

    /// Resume leftovers this job stored, by key and
    /// generation. Prompt "no" discards only its
    /// own generation, never a newer job's.
    var downloadResumeEntries: [String: UUID] {
        get { lock.withLock { rawDownloadResumeEntries } }
        set { lock.withLock { rawDownloadResumeEntries = newValue } }
    }

    func recordDownloadResumeEntry(key: String, generation: UUID) {
        lock.withLock { rawDownloadResumeEntries[key] = generation }
    }

    /// Identity of this job's download failure, so
    /// the same failure settling through two
    /// channels prompts once, while a later failure
    /// of the same app prompts again.
    var downloadFailurePromptID: UUID? {
        get { lock.withLock { rawDownloadFailurePromptID } }
        set { lock.withLock { rawDownloadFailurePromptID = newValue } }
    }

    /// Temp directory holding the downloaded package.
    var downloadTemporaryDirectory: URL? {
        get { lock.withLock { rawDownloadTemporaryDirectory } }
        set { lock.withLock { rawDownloadTemporaryDirectory = newValue } }
    }

    /// Resign-host screen prompts with its own retry.
    /// The downloaded .ipa in the context temp
    /// directory, published so a signing/install
    /// failure can keep it for retry instead of
    /// downloading again (Ann 2026-12-28).
    var downloadedPackageURL: URL? {
        get { lock.withLock { rawDownloadedPackageURL } }
        set { lock.withLock { rawDownloadedPackageURL = newValue } }
    }

    var downloadFailurePromptHandledExternally: Bool {
        get { lock.withLock { rawDownloadFailurePromptHandledExternally } }
        set { lock.withLock { rawDownloadFailurePromptHandledExternally = newValue } }
    }

    /// Ann (2026-12-13): tapping the download card's
    /// icon placeholder pauses/resumes the network
    /// download. DownloadAppOperation registers the
    /// handler while its task runs (suspend/resume);
    /// the card flips the flag through
    /// setDownloadPaused and paints gray + play symbol
    /// while paused. Handler nil means nothing
    /// pausable is running, so the icon is not tappable.
    var downloadPaused: Bool {
        get { lock.withLock { rawDownloadPaused } }
        set { lock.withLock { rawDownloadPaused = newValue } }
    }

    /// Ann's fork (2026-12-19): set when the user
    /// stops the download, so the job settles
    /// silently — no failure card, no prompt —
    /// instead of reading as a failure.
    var downloadCancelledByUser: Bool {
        get { lock.withLock { rawDownloadCancelledByUser } }
        set { lock.withLock { rawDownloadCancelledByUser = newValue } }
    }

    var downloadPauseHandler: ((Bool) -> Void)? {
        get { lock.withLock { rawDownloadPauseHandler } }
        set { lock.withLock { rawDownloadPauseHandler = newValue } }
    }

    /// Ann's fork (2026-12-19 audit): the stop
    /// counterpart of downloadPauseHandler.
    /// DownloadAppOperation registers the real
    /// URLSession cancellation here while its
    /// download runs; cancelling the group's Swift
    /// task alone never reaches the download
    /// continuation, so a stop used to do nothing.
    /// Nil while preparing — the mark
    /// alone then stops the pipeline before the
    /// download step (PipelineExecutor checks it).
    var downloadCancelHandler: (() -> Void)? {
        get { lock.withLock { rawDownloadCancelHandler } }
        set { lock.withLock { rawDownloadCancelHandler = newValue } }
    }

    /// Marks the job user-stopped and fires the
    /// registered download cancellation, if any.
    /// Mark and handler are swapped under the same
    /// lock DownloadAppOperation registers through,
    /// so a stop racing registration is never lost:
    /// either the handler is grabbed here, or the
    /// operation sees the mark right after
    /// registering and cancels itself.
    func cancelDownloadByUser() {
        let handler = lock.withLock { () -> (() -> Void)? in
            rawDownloadCancelledByUser = true
            return rawDownloadCancelHandler
        }
        handler?()
    }

    func setDownloadPaused(_ paused: Bool) {
        let handler = lock.withLock {
            rawDownloadPaused = paused
            return rawDownloadPauseHandler
        }
        handler?(paused)
    }

    var appIDs: [ALTAppID]? {
        get { lock.withLock { rawAppIDs } }
        set { lock.withLock { rawAppIDs = newValue } }
    }

    var appGroups: [ALTAppGroup]? {
        get { lock.withLock { rawAppGroups } }
        set { lock.withLock { rawAppGroups = newValue } }
    }

    func appendAppID(_ appID: ALTAppID) {
        lock.withLock { rawAppIDs = (rawAppIDs ?? []) + [appID] }
    }

    func appendAppGroup(_ appGroup: ALTAppGroup) {
        lock.withLock { rawAppGroups = (rawAppGroups ?? []) + [appGroup] }
    }

    func addPendingProfileBatch(_ batch: PendingProfileBatch) {
        lock.withLock { rawPendingProfiles[batch.bundleID] = batch }
    }
}

class InstallAppOperationContext: PipelineOperationContext
{
    let bundleIdentifier: String
    var customBundleIdentifier: String?
    var customInfoPlistByBundleID: [String: [String: any Sendable]] = [:]
    var customEntitlementsByBundleID: [String: [String: any Sendable]] = [:]
    var isStoreUpdate: Bool = false
    var targetAppBundle: ALTApplication?

    var provisioningProfiles: [String: ALTProvisioningProfile]?
    var appexBundleIds: [String: String]?
    var useMainProfile = false
    var isFinished = false
    var isCellularRefreshGroup: Bool = false
    var groupOperationsCount: Int = 1

    var overrideSigningCertificate: ALTCertificate?
    var overrideProvisioningProfile: ALTProvisioningProfile?
    let activeSigningCertificate: ALTCertificate?

    var targetSigningCertificate: ALTCertificate? {
        overrideSigningCertificate ?? activeSigningCertificate
    }

    var targetCertStatus: CertificateStatus?
    var appendTeamID: Bool = true

    let sharedContext: SharedPipelineContext

    var targetBundleIdentifier: String { customBundleIdentifier ?? bundleIdentifier }

    lazy var temporaryDirectory: URL = {
        let temporaryDirectory = FileManager.default.uniqueTemporaryURL()
        do {
            try FileManager.default.createDirectory(at: temporaryDirectory,
                                                    withIntermediateDirectories: true,
                                                    attributes: nil)
        }
        catch { self.error = error }
        return temporaryDirectory
    }()

    var ipaURL: URL?
    var resignedAppBundle: ALTApplication?
    var installedApp: InstalledApp?
    var appBundleFingerprint: String?
    var releaseTrack: ReleaseTrack?
    var additionalEntitlements: [ALTEntitlement: any Sendable] = [:]
    
    var beginInstallationHandler: ((InstalledApp) -> Void)?

    var alternateIconMode: AlternateIconMode = .preserve

    var alternateIconURL: URL? {
        switch self.alternateIconMode {
        case .set(let url):
            return url
        case .preserve:
            if let installedApp = self.installedApp, installedApp.hasAlternateIcon {
                return installedApp.alternateIconURL
            }
            return nil
        case .remove:
            return nil
        }
    }

    // Non-nil when installing from a source.
    @AsyncManaged
    var appVersion: AppVersion?

    init(
        pipelineSteps: [PipelineExecutionStep],
        bundleIdentifier: String,
        dbBackgroundContext: NSManagedObjectContext,
        sharedContext: SharedPipelineContext,
        handler: PipelineExecutionHandler,
        additionalEntitlements: [ALTEntitlement: any Sendable] = [:],
        activeSigningCertificate: ALTCertificate? = nil,
        overrideSigningCertificate: ALTCertificate? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.sharedContext = sharedContext
        self.additionalEntitlements = additionalEntitlements
        self.activeSigningCertificate = activeSigningCertificate
        self.overrideSigningCertificate = overrideSigningCertificate
        super.init(
            pipelineSteps: pipelineSteps,
            handler: handler,
            error: nil,
            dbBackgroundContext: dbBackgroundContext
        )
    }
}
