//
//  DownloadRing.swift
//  AltStore
//
//  Ann's fork (2026-12-19, reworked 2026-12-20):
//  download ring — a circular-progress button
//  top-right of the three tab roots only (Browse /
//  Apps / Settings; detail pages deliberately have
//  none). The whole download phase (preparing /
//  downloading / unpacking, failure included) lives
//  here and in its panel: app cards stay at rest
//  until installation, and a download failure keeps
//  a red ring + retry row instead of a failure card.
//  Same UI in standalone and combined builds.
//
@preconcurrency import UIKit
import Combine

struct DownloadRingTask
{
    enum State
    {
        case preparing
        case downloading
        case paused
        case unpacking
        case failed
    }

    var id: String
    var name: String
    /// Source domain, shown in the subtitle only when
    /// the name fell back to 「正在下载应用」.
    var domain: String?
    var received: Int64
    var expected: Int64
    var state: State
    /// Failed rows only: whether the left button
    /// retries (false = plain failure mark).
    var hasRetry = true
    /// Settlement key (bundle ID / link card key)
    /// for failed snapshots, so the Apps page can
    /// tell a row still owns an unsettled failure.
    var failureKey: String?
    /// Link-origin failure: a fresh link download
    /// supersedes it even when it settled on an
    /// installed row's key (Ann 2026-12-20 audit).
    var isLinkFailure = false
    /// Failure sighted before its retry snapshot is
    /// booked (Ann 2026-12-20 audit): the row holds
    /// the ring/panel in place with both buttons
    /// disabled until the snapshot replaces it under
    /// the same id, a beat later.
    var isPlaceholder = false
    var togglePause: () -> Void
    var cancel: () -> Void

    /// Same estimate as the card ring: unknown totals
    /// reckon against 100MB, capped at 95%.
    var fraction: Double
    {
        if self.state == .unpacking { return 1 }
        if self.expected > 0
        {
            return min(max(Double(self.received) / Double(self.expected), 0), 1)
        }
        return min(0.95, Double(max(0, self.received)) / (100 * 1024 * 1024))
    }
}

/// Main-thread only: every entry point asserts it.
/// Not @MainActor — that would also isolate the
/// static helpers the Apps page calls from
/// non-isolated contexts (Ann 2026-12-19 audit).
final class DownloadRingCenter
{
    static let shared = DownloadRingCenter()

    /// Link downloads live privately in
    /// MyAppsViewController; it registers this minimal
    /// read-only provider so the ring can list them
    /// without moving the ledger.
    var linkTasksProvider: (() -> [DownloadRingTask])?

    private var timer: Timer?
    private var cancellable: AnyCancellable?
    private var buttons = [DownloadRingButton]()
    /// Download-failure snapshots (Ann 2026-12-20):
    /// the job's group/task is gone by the time it
    /// fails, so the red row is kept here, in memory
    /// only, until retried, dismissed, or superseded
    /// by a new job for the same app.
    private var failures = [String: DownloadRingTask]()
    private var failureOrder = [String]()
    private var panel: DownloadRingPanel?
    private weak var panelAnchor: DownloadRingButton?

    private init()
    {
        // Wake source for pipeline downloads; the tick
        // timer itself only runs while tasks exist.
        self.cancellable = AppManager.shared.$activeGroups
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                // One main-queue hop: the Apps page
                // books a failure snapshot off the
                // same publish, and refreshing first
                // made the ring vanish / panel close
                // for a beat before the red row landed
                // (Ann 2026-12-20 audit).
                DispatchQueue.main.async { self?.refresh() }
            }
    }

    /// Install (or re-install after a page reset its
    /// right bar buttons) the ring on a page. Idempotent.
    func install(on viewController: UIViewController)
    {
        dispatchPrecondition(condition: .onQueue(.main))
        #if !os(tvOS)
        self.buttons.removeAll { $0.owner == nil }
        if !self.buttons.contains(where: { $0.owner === viewController })
        {
            let button = DownloadRingButton()
            button.owner = viewController
            button.onTap = { [weak self, weak button] in
                guard let self, let button else { return }
                self.togglePanel(anchoredTo: button)
            }
            self.buttons.append(button)
        }
        // refresh() places the button only while tasks
        // exist and removes it otherwise.
        self.refresh()
        #endif
    }

    func dismissPanel()
    {
        dispatchPrecondition(condition: .onQueue(.main))
        self.panel?.removeFromSuperview()
        self.panel = nil
        self.panelAnchor = nil
    }

    /// Books a download failure as a red panel row
    /// and wakes the ring at once — the tick may
    /// already have stopped (last job failing), and
    /// without this the ring would simply vanish,
    /// which is the bug Ann reported (2026-12-20).
    func addFailure(_ task: DownloadRingTask)
    {
        dispatchPrecondition(condition: .onQueue(.main))
        if self.failures[task.id] == nil
        {
            self.failureOrder.append(task.id)
        }
        self.failures[task.id] = task
        self.refresh()
    }

    func removeFailure(forKey key: String)
    {
        dispatchPrecondition(condition: .onQueue(.main))
        let ids = self.failures.values.filter { $0.failureKey == key }.map { $0.id }
        guard !ids.isEmpty else { return }
        for id in ids
        {
            self.failures[id] = nil
        }
        self.failureOrder.removeAll { ids.contains($0) }
        self.refresh()
    }

    /// A fresh link download supersedes earlier
    /// link failure rows, mirroring the old failure
    /// cards' rule.
    @discardableResult
    func removeLinkFailures() -> [String]
    {
        dispatchPrecondition(condition: .onQueue(.main))
        let stale = self.failures.values
            .filter { $0.isLinkFailure || $0.failureKey?.hasPrefix("link-download-") == true }
        let ids = stale.map { $0.id }
        guard !ids.isEmpty else { return [] }
        for id in ids
        {
            self.failures[id] = nil
        }
        self.failureOrder.removeAll { ids.contains($0) }
        self.refresh()
        return stale.compactMap { $0.failureKey }
    }

    /// Removes only a link-origin failure row for
    /// this key (Ann 2026-12-20 audit): a success
    /// for one app must not clear another app's
    /// link row, nor this app's pipeline row.
    @discardableResult
    func removeLinkFailure(forKey key: String) -> Bool
    {
        dispatchPrecondition(condition: .onQueue(.main))
        let ids = self.failures.values
            .filter { $0.failureKey == key && ($0.isLinkFailure || key.hasPrefix("link-download-")) }
            .map { $0.id }
        guard !ids.isEmpty else { return false }
        for id in ids
        {
            self.failures[id] = nil
        }
        self.failureOrder.removeAll { ids.contains($0) }
        self.refresh()
        return true
    }

    func hasFailure(forKey key: String) -> Bool
    {
        return self.failures.values.contains { $0.failureKey == key }
    }

    func refresh()
    {
        dispatchPrecondition(condition: .onQueue(.main))
        #if !os(tvOS)
        let tasks = self.collectTasks()
        let liveTasks = tasks.filter { $0.state != .failed }
        let hasFailure = tasks.contains { $0.state == .failed }

        if tasks.isEmpty
        {
            self.timer?.invalidate()
            self.timer = nil
            self.dismissPanel()
        }
        else if liveTasks.isEmpty
        {
            // Only failure rows left: keep ring and
            // panel, stop the tick — nothing moves
            // until the user retries or dismisses.
            self.timer?.invalidate()
            self.timer = nil
        }
        else if self.timer == nil
        {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.refresh()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        let fraction = Self.aggregateFraction(tasks)
        let allPaused = !liveTasks.isEmpty && liveTasks.allSatisfy { $0.state == .paused }
        self.buttons.removeAll { $0.owner == nil }
        for button in self.buttons
        {
            guard let owner = button.owner else { continue }
            if tasks.isEmpty
            {
                self.unplace(button, from: owner)
            }
            else
            {
                self.place(button, on: owner)
                button.update(fraction: fraction, allPaused: allPaused,
                              hasFailure: hasFailure, onlyFailures: liveTasks.isEmpty)
            }
        }

        if let panel = self.panel
        {
            if tasks.isEmpty || self.panelAnchor?.window == nil
            {
                self.dismissPanel()
            }
            else
            {
                panel.update(tasks: tasks)
            }
        }
        #endif
    }

    private func place(_ button: DownloadRingButton, on viewController: UIViewController)
    {
        let items = viewController.navigationItem.rightBarButtonItems ?? []
        guard !items.contains(where: { $0.accessibilityIdentifier == DownloadRingButton.itemIdentifier }) else { return }
        let item = UIBarButtonItem(customView: button)
        item.accessibilityIdentifier = DownloadRingButton.itemIdentifier
        // Appended, so existing right buttons (health
        // indicator, install pill) keep the corner and
        // the ring sits just left of them.
        viewController.navigationItem.rightBarButtonItems = items + [item]
    }

    private func unplace(_ button: DownloadRingButton, from viewController: UIViewController)
    {
        let items = viewController.navigationItem.rightBarButtonItems ?? []
        let kept = items.filter { $0.accessibilityIdentifier != DownloadRingButton.itemIdentifier }
        if kept.count != items.count
        {
            viewController.navigationItem.rightBarButtonItems = kept.isEmpty ? nil : kept
        }
    }

    private func togglePanel(anchoredTo button: DownloadRingButton)
    {
        if self.panel != nil
        {
            self.dismissPanel()
            return
        }
        guard let window = button.window else { return }
        let tasks = self.collectTasks()
        guard !tasks.isEmpty else { return }

        let panel = DownloadRingPanel()
        panel.onDismiss = { [weak self] in self?.dismissPanel() }
        panel.onAction = { [weak self] in
            // Let the action land, then repaint from
            // fresh task state.
            DispatchQueue.main.async { self?.refresh() }
        }
        window.addSubview(panel)
        panel.pin(in: window, anchor: button)
        panel.update(tasks: tasks)
        self.panel = panel
        self.panelAnchor = button
    }

    private func collectTasks() -> [DownloadRingTask]
    {
        var tasks = [DownloadRingTask]()

        // Pipeline downloads (source install / update /
        // reinstall), read straight from the active
        // groups. Local files and refreshes never enter.
        let manager = AppManager.shared
        let pipeline = manager.activeGroups
            .filter { bundleID, group in
                let kind = manager.activeOperationKind(forBundleID: bundleID)
                    ?? group.sharedContext.operationKind
                let isDownloadKind = ["install", "update", "reinstall"].contains(kind ?? "")
                    || (kind == nil && group.sharedContext.pendingAppName != nil)
                guard isDownloadKind, !group.sharedContext.downloadSourceIsLocalFile else { return false }
                // A download-phase failure stays as a
                // red placeholder row until the Apps
                // page books its retry snapshot —
                // excluding it at once made the ring
                // vanish for a beat, the exact bug
                // Ann reported (2026-12-20 audit).
                // User-stopped and cancelled jobs
                // vanish at once; signing/install
                // failures leave for their card.
                let shared = group.sharedContext
                guard !shared.downloadCancelledByUser else { return false }
                let step = group.currentStep
                guard step == nil || step == .downloadApp else { return false }
                var failure: Error?
                if let result = group.results[bundleID], case .failure(let error) = result
                {
                    failure = error
                }
                else if group.error != nil
                {
                    failure = group.error
                }
                if shared.downloadFailed || failure != nil
                {
                    // OperationError.cancelled is a
                    // CancellationError, so this one
                    // check covers every cancellation.
                    if let failure, failure is CancellationError
                    {
                        return false
                    }
                    return self.failures["pipeline-" + bundleID] == nil
                }
                return true
            }
            .sorted { $0.value.operationStartTime < $1.value.operationStartTime }

        for (bundleID, group) in pipeline
        {
            let shared = group.sharedContext
            let state: DownloadRingTask.State
            if shared.downloadFailed || group.error != nil
                || (group.results[bundleID].map { if case .failure = $0 { return true }; return false } ?? false)
            {
                state = .failed
            }
            else if shared.downloadFinishedAt != nil
            {
                state = .unpacking
            }
            else if shared.downloadPauseHandler == nil
            {
                state = .preparing
            }
            else
            {
                state = shared.downloadPaused ? .paused : .downloading
            }
            tasks.append(DownloadRingTask(
                id: "pipeline-" + bundleID,
                name: shared.pendingAppName ?? bundleID,
                domain: nil,
                received: shared.downloadBytesWritten,
                expected: shared.downloadBytesExpected,
                state: state,
                // A failed group sighted before the
                // Apps page books its snapshot is a
                // placeholder: buttons stay disabled
                // until the snapshot (same id) takes
                // over with the real retry/dismiss.
                hasRetry: state != .failed,
                isPlaceholder: state == .failed,
                togglePause: {
                    // Ignore a stale tap after the
                    // download finished or failed.
                    guard shared.downloadFinishedAt == nil, !shared.downloadFailed else { return }
                    shared.setDownloadPaused(!shared.downloadPaused)
                },
                cancel: {
                    // Re-check the live stage: the
                    // panel snapshot can be a tick old,
                    // and a stop must not kill a job
                    // that already finished downloading
                    // (unpacking/signing) or already
                    // failed (its failure card must
                    // survive). Preparing and paused
                    // jobs pass: the mark stops the
                    // pipeline before the download step,
                    // and the registered handler settles
                    // a paused download (Ann 2026-12-19
                    // audit).
                    let step = group.currentStep
                    guard step == nil || step == .downloadApp,
                          shared.downloadFinishedAt == nil,
                          !shared.downloadFailed,
                          !shared.downloadCancelledByUser,
                          group.error == nil
                    else { return }
                    if let result = group.results[bundleID], case .failure = result { return }
                    // User-initiated stop settles
                    // silently: no failure card, no
                    // toast (the Apps page checks the
                    // mark when the job finishes).
                    shared.cancelDownloadByUser()
                    group.cancel()
                }
            ))
        }

        tasks.append(contentsOf: self.linkTasksProvider?() ?? [])

        // Failure snapshots ride on top; a live job
        // with the same id supersedes its snapshot
        // (retry started, or the app was installed
        // from elsewhere meanwhile).
        let liveIDs = Set(tasks.filter { $0.state != .failed }.map { $0.id })
        var rows = [DownloadRingTask]()
        for id in self.failureOrder
        {
            guard let failure = self.failures[id] else { continue }
            if liveIDs.contains(id)
            {
                self.failures[id] = nil
                continue
            }
            rows.append(failure)
        }
        self.failureOrder = rows.map { $0.id }
        return rows + tasks
    }

    private static func aggregateFraction(_ tasks: [DownloadRingTask]) -> Double
    {
        var received: Double = 0
        var expected: Double = 0
        for task in tasks where task.state != .preparing && task.state != .failed
        {
            // Unknown totals weigh in at the same
            // 100MB estimate as the per-task
            // fraction, capped at 95% — counting raw
            // bytes let a >100MB unknown download
            // draw a full ring mid-download, then
            // shrink again while unpacking.
            // Unpacking counts full, even when the
            // finished size is unknown (0)
            // (Ann 2026-12-19 audit).
            let total = task.expected > 0 ? Double(task.expected) : 100 * 1024 * 1024
            received += task.fraction * total
            expected += total
        }
        guard expected > 0 else { return 0 }
        return min(received / expected, 1)
    }

    /// Name tiers for link downloads: real name, then an
    /// understandable filename, then 「正在下载应用」
    /// with the source domain in the subtitle.
    static func linkDisplayName(realName: String?, filename: String, domain: String?) -> (name: String, domain: String?)
    {
        if let realName, !realName.isEmpty
        {
            return (realName, nil)
        }
        var base = filename.removingPercentEncoding ?? filename
        if base.lowercased().hasSuffix(".ipa")
        {
            base = String(base.dropLast(4))
        }
        let hasSeparator = base.contains(where: { " -_.".contains($0) })
        let garbled = base.isEmpty
            || base.contains("%")
            || base.contains("\u{FFFD}")
            || base.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            || (base.count > 24 && !hasSeparator)
        if garbled
        {
            return ("正在下载应用", domain)
        }
        return (base, nil)
    }

    static func byteText(_ bytes: Int64) -> String
    {
        let units = ["B", "KB", "MB", "GB"]
        var value = Double(max(0, bytes))
        var unit = 0
        while value >= 1024, unit < units.count - 1
        {
            value /= 1024
            unit += 1
        }
        // Rounding must not strand the value at the
        // unit boundary: 1023.6KB is 1.0MB, 999.95MB
        // is 1.0GB, never "1024KB" / "1000MB" — the
        // card subtitle's rule (Ann 2026-12-13).
        while unit < units.count - 1
        {
            let decimals = value >= 100 || unit == 0 ? 0 : 1
            let factor = pow(10.0, Double(decimals))
            let rounded = (value * factor).rounded() / factor
            guard rounded >= 1000 else { break }
            value /= 1024
            unit += 1
        }
        let text: String
        if value >= 100 || unit == 0
        {
            text = String(format: "%.0f", value)
        }
        else if (value * 10).rounded() / 10 >= 100
        {
            text = String(format: "%.0f", value)
        }
        else
        {
            text = String(format: "%.1f", value)
        }
        return text + units[unit]
    }
}

final class DownloadRingButton: UIButton
{
    static let itemIdentifier = "vaeann.downloadRing"

    weak var owner: UIViewController?
    var onTap: (() -> Void)?

    private let trackLayer = CAShapeLayer()
    private let progressLayer = CAShapeLayer()
    private let symbolView = UIImageView()
    private let failureBadge = UIView()
    private var lastFraction: Double = 0
    private var lastAllPaused = false
    private var lastHasFailure = false
    private var lastOnlyFailures = false

    override var intrinsicContentSize: CGSize { CGSize(width: 30, height: 30) }

    init()
    {
        super.init(frame: CGRect(x: 0, y: 0, width: 30, height: 30))
        self.accessibilityLabel = "下载进度"
        self.translatesAutoresizingMaskIntoConstraints = false
        self.widthAnchor.constraint(equalToConstant: 30).isActive = true
        self.heightAnchor.constraint(equalToConstant: 30).isActive = true

        for layer in [self.trackLayer, self.progressLayer]
        {
            layer.fillColor = UIColor.clear.cgColor
            layer.lineWidth = 2.5
            layer.lineCap = .round
            self.layer.addSublayer(layer)
        }
        self.applyTrackColor()

        self.symbolView.contentMode = .center
        self.symbolView.isUserInteractionEnabled = false
        self.addSubview(self.symbolView)
        // Red dot while downloads and failures
        // coexist; failure-only turns the whole
        // ring red instead (Ann 2026-12-20).
        self.failureBadge.backgroundColor = .systemRed
        self.failureBadge.layer.cornerRadius = 4
        self.failureBadge.layer.borderWidth = 1.5
        self.failureBadge.isUserInteractionEnabled = false
        self.failureBadge.isHidden = true
        self.addSubview(self.failureBadge)
        self.addTarget(self, action: #selector(DownloadRingButton.tapped), for: .primaryActionTriggered)
        self.update(fraction: 0, allPaused: false)
    }

    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func tapped()
    {
        self.onTap?()
    }

    func update(fraction: Double, allPaused: Bool, hasFailure: Bool = false, onlyFailures: Bool = false)
    {
        self.lastFraction = fraction
        self.lastAllPaused = allPaused
        self.lastHasFailure = hasFailure
        self.lastOnlyFailures = onlyFailures
        let color: UIColor = onlyFailures ? .systemRed : (allPaused ? .systemGray : .altPrimary)
        self.progressLayer.strokeColor = color.cgColor
        self.progressLayer.strokeEnd = onlyFailures ? 1 : CGFloat(min(max(fraction, 0), 1))
        let symbol = onlyFailures ? "exclamationmark" : (allPaused ? "play.fill" : "arrow.down")
        let configuration = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        self.symbolView.image = UIImage(systemName: symbol, withConfiguration: configuration)
        self.symbolView.tintColor = color
        self.failureBadge.isHidden = !hasFailure || onlyFailures
        self.failureBadge.layer.borderColor = UIColor.systemBackground
            .resolvedColor(with: self.traitCollection).cgColor
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
        self.accessibilityValue = onlyFailures ? "下载失败"
            : hasFailure ? "\(percent)%，有下载失败"
            : allPaused ? "已暂停，\(percent)%" : "\(percent)%"
    }

    private func applyTrackColor()
    {
        // cgColor is a snapshot; re-resolve it when
        // the appearance flips (Ann 2026-12-19 audit).
        self.trackLayer.strokeColor = UIColor.systemGray.withAlphaComponent(0.3)
            .resolvedColor(with: self.traitCollection).cgColor
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?)
    {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != self.traitCollection.userInterfaceStyle
        {
            self.applyTrackColor()
            self.update(fraction: self.lastFraction, allPaused: self.lastAllPaused,
                        hasFailure: self.lastHasFailure, onlyFailures: self.lastOnlyFailures)
        }
    }

    override func layoutSubviews()
    {
        super.layoutSubviews()
        let rect = self.bounds.insetBy(dx: 3, dy: 3)
        let path = UIBezierPath(arcCenter: CGPoint(x: self.bounds.midX, y: self.bounds.midY),
                                radius: rect.width / 2,
                                startAngle: -.pi / 2,
                                endAngle: .pi * 1.5,
                                clockwise: true)
        self.trackLayer.path = path.cgPath
        self.progressLayer.path = path.cgPath
        self.symbolView.frame = self.bounds
        self.failureBadge.frame = CGRect(x: self.bounds.width - 9, y: 1, width: 8, height: 8)
    }
}

final class DownloadRingPanel: UIView
{
    var onDismiss: (() -> Void)?
    var onAction: (() -> Void)?

    private let card = UIView()
    private var cardContentView: UIView!
    private var effectView: UIVisualEffectView?
    private var lastRowCount = 0
    private let titleLabel = UILabel()
    private let scrollView = UIScrollView()
    private let rowsStack = UIStackView()
    private var scrollHeightConstraint: NSLayoutConstraint?
    /// Rows are reused by task id and updated in
    /// place (Ann 2026-12-19 audit): rebuilding the
    /// whole list every 0.25s tick destroyed the
    /// button under the user's finger and dropped
    /// taps. Views are only added/removed when the
    /// task set itself changes.
    private var rowsByID = [String: DownloadRingRowView]()
    private weak var anchorView: UIView?

    private static let rowHeight: CGFloat = 56
    private static let rowSpacing: CGFloat = 8
    private static let maxRowsHeight: CGFloat = 56 * 6 + 8 * 5
    /// Title line (~17) + stack spacing (6) +
    /// vertical margins (14 + 12), rounded up so
    /// the last row is never squeezed (Ann
    /// 2026-12-20 audit).
    private static let chromeHeight: CGFloat = 50

    init()
    {
        super.init(frame: .zero)
        let shield = UIButton(type: .custom)
        shield.addTarget(self, action: #selector(DownloadRingPanel.shieldTapped), for: .primaryActionTriggered)
        self.addSubview(shield, pinningEdgesWith: .zero)

        // Liquid Glass panel (Ann 2026-12-20):
        // UIGlassEffect on iOS 26+, system material
        // below (deployment target is iOS 15). Rows
        // are their own cards on top of the glass so
        // the list never reads as one flat slab.
        self.card.layer.cornerRadius = 20
        self.card.layer.shadowColor = UIColor.black.cgColor
        self.card.layer.shadowOpacity = 0.18
        self.card.layer.shadowRadius = 12
        self.card.layer.shadowOffset = CGSize(width: 0, height: 6)
        self.card.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.card)

        let effect: UIVisualEffect
        if #available(iOS 26.0, tvOS 26.0, *)
        {
            let glass = UIGlassEffect(style: .regular)
            // The panel is a container, not a
            // control: interactive glass would
            // react to touches meant for its rows.
            glass.isInteractive = false
            effect = glass
        }
        else
        {
            effect = UIBlurEffect(style: .systemMaterial)
        }
        let effectView = UIVisualEffectView(effect: effect)
        effectView.layer.cornerRadius = 20
        effectView.clipsToBounds = true
        effectView.layer.borderWidth = 0.5
        self.effectView = effectView
        self.applyBorderColor()
        self.card.addSubview(effectView, pinningEdgesWith: .zero)
        self.cardContentView = effectView.contentView

        self.titleLabel.font = .boldSystemFont(ofSize: 14)
        self.titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        self.rowsStack.axis = .vertical
        self.rowsStack.spacing = Self.rowSpacing
        self.scrollView.addSubview(self.rowsStack)
        self.rowsStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            self.rowsStack.leadingAnchor.constraint(equalTo: self.scrollView.contentLayoutGuide.leadingAnchor),
            self.rowsStack.trailingAnchor.constraint(equalTo: self.scrollView.contentLayoutGuide.trailingAnchor),
            self.rowsStack.topAnchor.constraint(equalTo: self.scrollView.contentLayoutGuide.topAnchor),
            self.rowsStack.bottomAnchor.constraint(equalTo: self.scrollView.contentLayoutGuide.bottomAnchor),
            self.rowsStack.widthAnchor.constraint(equalTo: self.scrollView.frameLayoutGuide.widthAnchor)
        ])
        self.scrollHeightConstraint = self.scrollView.heightAnchor.constraint(equalToConstant: Self.rowHeight)
        // Below required so a short window (rotation,
        // combined-build small window) squeezes the
        // list into scrolling instead of overflowing.
        self.scrollHeightConstraint?.priority = UILayoutPriority(999)
        self.scrollHeightConstraint?.isActive = true

        let stack = UIStackView(arrangedSubviews: [self.titleLabel, self.scrollView])
        stack.axis = .vertical
        stack.spacing = 6
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 14, left: 12, bottom: 12, right: 12)
        self.cardContentView.addSubview(stack, pinningEdgesWith: .zero)
    }

    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }

    /// Geometry is constraints, not one-shot
    /// constants (Ann 2026-12-19 audit): the card
    /// hangs from the ring button itself, caps at
    /// 340 wide with 12pt side margins, and never
    /// runs past the window's bottom safe area, so
    /// rotation and small windows stay on screen.
    func pin(in window: UIWindow, anchor: UIView)
    {
        self.anchorView = anchor
        self.translatesAutoresizingMaskIntoConstraints = false
        let width = self.card.widthAnchor.constraint(equalToConstant: 340)
        width.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            self.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            self.trailingAnchor.constraint(equalTo: window.trailingAnchor),
            self.topAnchor.constraint(equalTo: window.topAnchor),
            self.bottomAnchor.constraint(equalTo: window.bottomAnchor),
            self.card.topAnchor.constraint(equalTo: anchor.bottomAnchor, constant: 8),
            self.card.trailingAnchor.constraint(equalTo: window.trailingAnchor, constant: -12),
            self.card.leadingAnchor.constraint(greaterThanOrEqualTo: window.leadingAnchor, constant: 12),
            self.card.bottomAnchor.constraint(lessThanOrEqualTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            width
        ])
    }

    @objc private func shieldTapped()
    {
        self.onDismiss?()
    }

    private func applyBorderColor()
    {
        // cgColor is a snapshot; re-resolve it when
        // the appearance flips.
        self.effectView?.layer.borderColor = UIColor.separator.withAlphaComponent(0.5)
            .resolvedColor(with: self.traitCollection).cgColor
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?)
    {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != self.traitCollection.userInterfaceStyle
        {
            self.applyBorderColor()
        }
        self.applyHeight()
    }

    override func layoutSubviews()
    {
        super.layoutSubviews()
        // Rotation / small-window resize with only
        // failure rows up: no tick runs then, so
        // geometry must follow bounds itself or
        // the bottom row is clipped and its ✕
        // unreachable (Ann 2026-12-20 audit).
        self.applyHeight()
    }

    private func applyHeight()
    {
        let rowsHeight = CGFloat(self.lastRowCount) * Self.rowHeight
            + CGFloat(max(self.lastRowCount - 1, 0)) * Self.rowSpacing
        var height = min(rowsHeight, Self.maxRowsHeight)
        if let window = self.window, let anchor = self.anchorView
        {
            let anchorBottom = anchor.convert(anchor.bounds, to: window).maxY
            // Room below the ring down to the bottom
            // safe area, minus the 8pt gaps above
            // and below the card and its chrome.
            let available = window.bounds.height - window.safeAreaInsets.bottom - 8
                - (anchorBottom + 8) - Self.chromeHeight
            height = min(height, max(available, 0))
        }
        if self.scrollHeightConstraint?.constant != height
        {
            self.scrollHeightConstraint?.constant = height
        }
        // No rubber-banding for a short list; scroll
        // only when rows overflow the visible height.
        self.scrollView.isScrollEnabled = height < rowsHeight
        self.scrollView.bounces = self.scrollView.isScrollEnabled && self.lastRowCount > 6
        self.scrollView.showsVerticalScrollIndicator = self.scrollView.isScrollEnabled
    }

    func update(tasks: [DownloadRingTask])
    {
        // Title says what is actually happening,
        // failures counted apart from live jobs.
        let failedCount = tasks.filter { $0.state == .failed }.count
        let live = tasks.filter { $0.state != .failed }
        if live.isEmpty
        {
            self.titleLabel.text = "下载失败 \(failedCount) 个应用"
        }
        else
        {
            let base: String
            if live.allSatisfy({ $0.state == .paused })
            {
                base = "已暂停 \(live.count) 个应用"
            }
            else if live.allSatisfy({ $0.state == .unpacking })
            {
                base = "正在解包 \(live.count) 个应用"
            }
            else
            {
                base = "正在下载 \(live.count) 个应用"
            }
            self.titleLabel.text = failedCount > 0 ? "\(base) · 失败 \(failedCount) 个" : base
        }

        // Height fixed by row count (capped at six,
        // then scrolling), and by the room actually
        // below the ring — a bare maxHeight squeezes
        // rows away, a fixed height overflows small
        // windows. Recomputed on bounds/trait
        // changes too (see applyHeight).
        self.lastRowCount = tasks.count
        self.applyHeight()

        let ids = tasks.map { $0.id }
        let currentIDs = self.rowsStack.arrangedSubviews.compactMap { ($0 as? DownloadRingRowView)?.taskID }
        if currentIDs != ids
        {
            for view in self.rowsStack.arrangedSubviews
            {
                self.rowsStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            self.rowsByID = self.rowsByID.filter { ids.contains($0.key) }
            for task in tasks
            {
                let row = self.rowsByID[task.id] ?? DownloadRingRowView()
                row.taskID = task.id
                self.rowsByID[task.id] = row
                self.rowsStack.addArrangedSubview(row)
            }
        }
        for task in tasks
        {
            self.rowsByID[task.id]?.update(task) { [weak self] in
                self?.onAction?()
            }
        }
    }

    static func subtitle(_ task: DownloadRingTask) -> String
    {
        let bytes = task.expected > 0
            ? "\(DownloadRingCenter.byteText(min(max(task.received, 0), task.expected)))/\(DownloadRingCenter.byteText(task.expected))"
            : DownloadRingCenter.byteText(task.received)
        let percent = Int((task.fraction * 100).rounded())
        let body: String
        switch task.state
        {
        case .preparing: body = "准备中"
        case .unpacking: body = "正在解包 · \(bytes) · 100%"
        case .paused: body = task.expected > 0 ? "暂停下载 · \(bytes) · \(percent)%" : "暂停下载 · \(bytes) · 估算中"
        case .downloading: body = task.expected > 0 ? "\(bytes) · \(percent)%" : "\(bytes) · 估算中"
        case .failed: body = task.expected > 0 ? "下载失败 · \(bytes) · \(percent)%" : "下载失败 · \(bytes)"
        }
        guard let domain = task.domain else { return body }
        // A long domain must not push the percent
        // off the end of the subtitle.
        let shown = domain.count > 24
            ? String(domain.prefix(11)) + "…" + String(domain.suffix(12))
            : domain
        return "\(shown) · \(body)"
    }
}

/// One panel row, reused across ticks by task id;
/// update() repaints it in place so a finger
/// already on a button keeps its target.
final class DownloadRingRowView: UIStackView
{
    var taskID: String?

    private let pauseButton = UIButton(type: .custom)
    private let nameLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let cancelButton = UIButton(type: .custom)
    private var togglePause: (() -> Void)?
    private var cancel: (() -> Void)?
    private var onAction: (() -> Void)?

    init()
    {
        super.init(frame: .zero)
        self.axis = .horizontal
        self.alignment = .center
        self.spacing = 10
        self.isLayoutMarginsRelativeArrangement = true
        self.layoutMargins = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 6)
        self.layer.cornerRadius = 14
        self.layer.borderWidth = 0.5
        self.heightAnchor.constraint(equalToConstant: 56).isActive = true

        self.pauseButton.layer.cornerRadius = 14
        self.pauseButton.tintColor = .white
        self.pauseButton.addAction(UIAction { [weak self] _ in
            self?.togglePause?()
            self?.onAction?()
        }, for: .primaryActionTriggered)
        self.pauseButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        self.pauseButton.heightAnchor.constraint(equalToConstant: 28).isActive = true

        self.nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        self.nameLabel.lineBreakMode = .byTruncatingMiddle
        self.nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.subtitleLabel.font = .systemFont(ofSize: 11)
        self.subtitleLabel.textColor = .secondaryLabel
        self.subtitleLabel.lineBreakMode = .byTruncatingMiddle
        let labels = UIStackView(arrangedSubviews: [self.nameLabel, self.subtitleLabel])
        labels.axis = .vertical
        labels.spacing = 2

        self.cancelButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)), for: .normal)
        self.cancelButton.tintColor = .secondaryLabel
        self.cancelButton.accessibilityLabel = "停止下载"
        self.cancelButton.addAction(UIAction { [weak self] _ in
            self?.cancel?()
            self?.onAction?()
        }, for: .primaryActionTriggered)
        self.cancelButton.widthAnchor.constraint(equalToConstant: 30).isActive = true
        self.cancelButton.heightAnchor.constraint(equalToConstant: 30).isActive = true

        self.addArrangedSubview(self.pauseButton)
        self.addArrangedSubview(labels)
        self.addArrangedSubview(self.cancelButton)
    }

    required init(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ task: DownloadRingTask, onAction: @escaping () -> Void)
    {
        self.togglePause = task.togglePause
        self.cancel = task.cancel
        self.onAction = onAction

        // Independent card per row (Ann 2026-12-20):
        // a dynamic fill that lifts off the glass in
        // both appearances; failure rows wash red.
        let failed = task.state == .failed
        self.backgroundColor = UIColor { traits in
            if failed
            {
                return UIColor.systemRed.withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.22 : 0.12)
            }
            return traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.12)
                : UIColor.white.withAlphaComponent(0.72)
        }
        self.applyBorderColor()

        let paused = task.state == .paused
        let pauseEnabled = !task.isPlaceholder && (failed ? task.hasRetry : (task.state == .downloading || paused))
        self.pauseButton.backgroundColor = failed ? .systemRed : (paused ? .systemGray : .altPrimary)
        self.pauseButton.alpha = pauseEnabled ? 1 : 0.35
        self.pauseButton.isEnabled = pauseEnabled
        let symbol = failed ? (task.hasRetry ? "arrow.clockwise" : "exclamationmark")
            : paused ? "play.fill" : (task.state == .unpacking ? "checkmark" : (task.state == .preparing ? "ellipsis" : "pause.fill"))
        self.pauseButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)), for: .normal)
        self.pauseButton.accessibilityLabel = failed ? "重试下载" : (paused ? "继续下载" : "暂停下载")

        self.nameLabel.text = task.name
        self.nameLabel.textColor = .label
        self.subtitleLabel.text = DownloadRingPanel.subtitle(task)
        self.subtitleLabel.textColor = failed ? .systemRed : .secondaryLabel

        self.cancelButton.isEnabled = task.state != .unpacking && !task.isPlaceholder
        self.cancelButton.alpha = self.cancelButton.isEnabled ? 1 : 0.3
        self.cancelButton.accessibilityLabel = failed ? "清除失败" : "停止下载"
    }

    private func applyBorderColor()
    {
        // cgColor is a snapshot; re-resolve it when
        // the appearance flips.
        self.layer.borderColor = UIColor.separator.withAlphaComponent(0.35)
            .resolvedColor(with: self.traitCollection).cgColor
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?)
    {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != self.traitCollection.userInterfaceStyle
        {
            self.applyBorderColor()
        }
    }
}
