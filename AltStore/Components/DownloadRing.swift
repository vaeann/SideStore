//
//  DownloadRing.swift
//  AltStore
//
//  Ann's fork (2026-12-19): simple download ring — a
//  circular-progress button top-right of the three tab
//  roots only (Browse / Apps / Settings; detail pages
//  deliberately have none), visible only
//  while downloading; tap expands a panel with pause /
//  stop per task. Add-on only: cards, top thin bar,
//  failure cards and tap-card pause are untouched;
//  failure stays on the Apps page failure card, and
//  the ring vanishes once unpacking finishes. Same UI
//  in standalone and combined builds.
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
    }

    var id: String
    var name: String
    /// Source domain, shown in the subtitle only when
    /// the name fell back to 「正在下载应用」.
    var domain: String?
    var received: Int64
    var expected: Int64
    var state: State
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
    private var panel: DownloadRingPanel?
    private weak var panelAnchor: DownloadRingButton?

    private init()
    {
        // Wake source for pipeline downloads; the tick
        // timer itself only runs while tasks exist.
        self.cancellable = AppManager.shared.$activeGroups
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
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

    func refresh()
    {
        dispatchPrecondition(condition: .onQueue(.main))
        #if !os(tvOS)
        let tasks = self.collectTasks()

        if tasks.isEmpty
        {
            self.timer?.invalidate()
            self.timer = nil
            self.dismissPanel()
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
        let allPaused = !tasks.isEmpty && tasks.allSatisfy { $0.state == .paused }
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
                button.update(fraction: fraction, allPaused: allPaused)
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
                let isDownloadKind = ["install", "update", "reinstall"].contains(kind ?? "")
                    || (kind == nil && group.sharedContext.pendingAppName != nil)
                guard isDownloadKind, !group.sharedContext.downloadSourceIsLocalFile else { return false }
                // A failed download leaves the panel
                // immediately (the failure card takes
                // over); without this the row flipped
                // to "准备中" for a beat and its ✕
                // could swallow the failure card.
                // User-stopped jobs vanish at once too
                // (Ann 2026-12-19 audit).
                let shared = group.sharedContext
                guard !shared.downloadFailed, !shared.downloadCancelledByUser, group.error == nil else { return false }
                if let result = group.results[bundleID], case .failure = result { return false }
                let step = group.currentStep
                return step == nil || step == .downloadApp
            }
            .sorted { $0.value.operationStartTime < $1.value.operationStartTime }

        for (bundleID, group) in pipeline
        {
            let shared = group.sharedContext
            let state: DownloadRingTask.State
            if shared.downloadFinishedAt != nil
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
        return tasks
    }

    private static func aggregateFraction(_ tasks: [DownloadRingTask]) -> Double
    {
        var received: Double = 0
        var expected: Double = 0
        for task in tasks where task.state != .preparing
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
    private var lastFraction: Double = 0
    private var lastAllPaused = false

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

    func update(fraction: Double, allPaused: Bool)
    {
        self.lastFraction = fraction
        self.lastAllPaused = allPaused
        let color: UIColor = allPaused ? .systemGray : .altPrimary
        self.progressLayer.strokeColor = color.cgColor
        self.progressLayer.strokeEnd = CGFloat(min(max(fraction, 0), 1))
        let symbol = allPaused ? "play.fill" : "arrow.down"
        let configuration = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        self.symbolView.image = UIImage(systemName: symbol, withConfiguration: configuration)
        self.symbolView.tintColor = color
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
        self.accessibilityValue = allPaused ? "已暂停，\(percent)%" : "\(percent)%"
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
            self.update(fraction: self.lastFraction, allPaused: self.lastAllPaused)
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
    }
}

final class DownloadRingPanel: UIView
{
    var onDismiss: (() -> Void)?
    var onAction: (() -> Void)?

    private let card = UIView()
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

    private static let rowHeight: CGFloat = 52
    private static let maxRowsHeight: CGFloat = 52 * 6
    /// Title + stack spacing + vertical margins.
    private static let chromeHeight: CGFloat = 44

    init()
    {
        super.init(frame: .zero)
        let shield = UIButton(type: .custom)
        shield.addTarget(self, action: #selector(DownloadRingPanel.shieldTapped), for: .primaryActionTriggered)
        self.addSubview(shield, pinningEdgesWith: .zero)

        self.card.backgroundColor = .secondarySystemBackground
        self.card.layer.cornerRadius = 16
        self.card.layer.shadowColor = UIColor.black.cgColor
        self.card.layer.shadowOpacity = 0.18
        self.card.layer.shadowRadius = 12
        self.card.layer.shadowOffset = CGSize(width: 0, height: 6)
        self.card.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.card)

        self.titleLabel.font = .boldSystemFont(ofSize: 13)
        self.titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        self.rowsStack.axis = .vertical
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
        stack.layoutMargins = UIEdgeInsets(top: 12, left: 14, bottom: 8, right: 14)
        self.card.addSubview(stack, pinningEdgesWith: .zero)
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

    func update(tasks: [DownloadRingTask])
    {
        // Title says what is actually happening.
        if tasks.allSatisfy({ $0.state == .paused })
        {
            self.titleLabel.text = "已暂停 \(tasks.count) 个应用"
        }
        else if tasks.allSatisfy({ $0.state == .unpacking })
        {
            self.titleLabel.text = "正在解包 \(tasks.count) 个应用"
        }
        else
        {
            self.titleLabel.text = "正在下载 \(tasks.count) 个应用"
        }

        // Height fixed by row count (capped at six,
        // then scrolling), and by the room actually
        // below the ring — a bare maxHeight squeezes
        // rows away, a fixed height overflows small
        // windows.
        let rowsHeight = CGFloat(tasks.count) * Self.rowHeight
        var height = min(rowsHeight, Self.maxRowsHeight)
        if let window = self.window, let anchor = self.anchorView
        {
            let anchorBottom = anchor.convert(anchor.bounds, to: window).maxY
            let available = window.bounds.height - anchorBottom - 8 - Self.chromeHeight - 12
            height = min(height, max(available, 0))
        }
        self.scrollHeightConstraint?.constant = height
        // No rubber-banding for a short list; scroll
        // only when rows overflow the visible height.
        self.scrollView.bounces = tasks.count > 6
        self.scrollView.isScrollEnabled = height < rowsHeight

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
        self.heightAnchor.constraint(equalToConstant: 52).isActive = true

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

        let paused = task.state == .paused
        let pauseEnabled = task.state == .downloading || paused
        self.pauseButton.backgroundColor = paused ? .systemGray : .altPrimary
        self.pauseButton.alpha = pauseEnabled ? 1 : 0.35
        self.pauseButton.isEnabled = pauseEnabled
        let symbol = paused ? "play.fill" : (task.state == .unpacking ? "checkmark" : (task.state == .preparing ? "ellipsis" : "pause.fill"))
        self.pauseButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)), for: .normal)
        self.pauseButton.accessibilityLabel = paused ? "继续下载" : "暂停下载"

        self.nameLabel.text = task.name
        self.subtitleLabel.text = DownloadRingPanel.subtitle(task)

        self.cancelButton.isEnabled = task.state != .unpacking
        self.cancelButton.alpha = self.cancelButton.isEnabled ? 1 : 0.3
    }
}
