//
//  InstallProgressOverlay.swift
//  AltStore
//
//  Ann's fork (2026-12-05): a floating install-progress card
//  that replaces the progress the app rows' pill button used
//  to squeeze in next to its countdown. The pill approach
//  never worked reliably for updates and was invisible from
//  every other page anyway, so progress now lives here: one
//  card, pinned to the top of the window, visible on all
//  pages, advancing through the pipeline's stages
//  （准备 → 下载 → 签名 → 安装； refresh skips 下载）.
//
//  Data sources, all on AppManager: the installationProgress
//  / refreshProgress dictionaries for the live fraction, and
//  activeGroups for each job's RefreshGroup — the group
//  carries the pipeline step currently executing (written by
//  PipelineExecutor) and the job's final result. Stages are
//  derived from the step, never guessed from the fraction;
//  steps without a meaningful fraction simply move the bar
//  as they complete, because each step owns a share of the
//  operation's 100 units.
//

import UIKit
import Combine

final class InstallProgressOverlay
{
    static let shared = InstallProgressOverlay()

    private enum JobKind { case install, refresh }
    private enum DisplayState { case hidden, active, succeeded, failed }

    private static let installStageNames = ["准备", "下载", "签名", "安装"]
    private static let refreshStageNames = ["准备", "签名", "安装"]

    private var cancellables = Set<AnyCancellable>()
    private var started = false

    // Card views, built lazily on first show.
    private var cardView: UIView?
    private var monogramLabel: UILabel?
    private var nameLabel: UILabel?
    private var stageLabel: UILabel?
    private var progressView: UIProgressView?
    private var dotsStack: UIStackView?
    private var closeButton: UIButton?

    private var state: DisplayState = .hidden
    private var currentBundleID: String?
    private var currentKind: JobKind = .install
    private var currentName = ""
    private var currentProgress: Progress?
    private var currentGroup: RefreshGroup?
    private var progressObservation: NSKeyValueObservation?
    private var stageTimer: Timer?
    private var highestStage = 0

    /// Refresh-all runs many apps through one group; when the
    /// shown refresh job's group covers several apps, the card
    /// aggregates them (one card, the group's own progress)
    /// instead of cycling app by app. Nil means single-app mode.
    private var aggregateBundleIDs: Set<String>?

    private init() {}

    // MARK: - Lifecycle

    func start()
    {
        guard !self.started else { return }
        self.started = true

        let manager = AppManager.shared
        for publisher in [manager.$installationProgress.eraseToAnyPublisher(),
                          manager.$refreshProgress.eraseToAnyPublisher()]
        {
            publisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.reconcile() }
                .store(in: &self.cancellables)
        }
        manager.$activeGroups
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconcile() }
            .store(in: &self.cancellables)
    }

    // MARK: - Job tracking

    private func reconcile()
    {
        let manager = AppManager.shared

        var jobs: [(bundleID: String, progress: Progress, kind: JobKind)] = []
        for (bundleID, progress) in manager.installationProgress
        {
            jobs.append((bundleID, progress, .install))
        }
        for (bundleID, progress) in manager.refreshProgress where manager.installationProgress[bundleID] == nil
        {
            jobs.append((bundleID, progress, .refresh))
        }
        jobs.sort { $0.bundleID < $1.bundleID }

        if let currentBundleID = self.currentBundleID
        {
            let stillActive: Bool
            if let aggregateBundleIDs = self.aggregateBundleIDs
            {
                stillActive = aggregateBundleIDs.contains { manager.refreshProgress[$0] != nil }
            }
            else
            {
                stillActive = jobs.contains(where: { $0.bundleID == currentBundleID })
            }

            if stillActive
            {
                self.updateNameLabel(jobCount: jobs.count)
                // The group can register a beat after the
                // progress does; adopt it whenever it lands.
                if self.currentGroup == nil
                {
                    self.currentGroup = manager.activeGroups[currentBundleID]
                    self.upgradeToAggregateIfNeeded()
                }
                return
            }

            // The current job's progress is gone: it ended.
            // A terminal state already on screen finishes on
            // its own schedule; an active card first gives the
            // pipeline's bookkeeping a moment to record the
            // result on the group, then reads it.
            if self.state == .active
            {
                self.state = .succeeded // placeholder; resolved below
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.finishCurrentJob()
                }
            }
            return
        }

        guard self.state == .hidden, let job = jobs.first else { return }
        self.show(job: job, jobCount: jobs.count)
    }

    private func show(job: (bundleID: String, progress: Progress, kind: JobKind), jobCount: Int)
    {
        self.currentBundleID = job.bundleID
        self.currentKind = job.kind
        self.currentProgress = job.progress
        self.currentGroup = AppManager.shared.activeGroups[job.bundleID]
        self.currentName = self.appName(for: job.bundleID)
        self.highestStage = 0
        self.state = .active
        self.aggregateBundleIDs = nil

        self.ensureCard()
        self.rebuildDots()
        self.monogramLabel?.text = String(self.currentName.prefix(1))
        self.updateNameLabel(jobCount: jobCount)
        self.stageLabel?.textColor = .secondaryLabel
        self.stageLabel?.numberOfLines = 1
        self.progressView?.progressTintColor = .altPrimary
        self.closeButton?.isHidden = true
        self.cardView?.isUserInteractionEnabled = false

        self.observe(progress: job.progress)

        self.stageTimer?.invalidate()
        self.stageTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.tick()
        }

        self.upgradeToAggregateIfNeeded()
        self.attachCard()
        self.refreshStageUI()
    }

    private func observe(progress: Progress)
    {
        self.progressObservation = progress.observe(\.fractionCompleted, options: [.initial, .new]) { [weak self] (progress, _) in
            DispatchQueue.main.async {
                self?.refreshProgressUI(progress: progress)
            }
        }
    }

    /// If the shown refresh job turns out to belong to a
    /// refresh-all group, switch the card to the group's
    /// aggregate progress and identity.
    private func upgradeToAggregateIfNeeded()
    {
        guard self.state == .active,
              self.currentKind == .refresh,
              self.aggregateBundleIDs == nil,
              let group = self.currentGroup
        else { return }

        let manager = AppManager.shared
        let siblings = Set(manager.refreshProgress.keys.filter { manager.activeGroups[$0] === group })
        guard siblings.count > 1 else { return }

        self.aggregateBundleIDs = siblings
        self.currentName = "全部应用"
        self.nameLabel?.text = "全部应用（\(siblings.count) 个）"
        self.monogramLabel?.text = "刷"
        self.currentProgress = group.progress
        self.observe(progress: group.progress)
        self.refreshProgressUI(progress: group.progress)
    }

    private func tick()
    {
        guard self.state == .active else { return }

        if self.currentGroup == nil, let bundleID = self.currentBundleID
        {
            self.currentGroup = AppManager.shared.activeGroups[bundleID]
        }
        // Cheap and self-guarding: also covers a refresh-all
        // group whose sibling apps registered a beat later.
        self.upgradeToAggregateIfNeeded()
        if let progress = self.currentProgress
        {
            self.refreshProgressUI(progress: progress)
        }
        self.refreshStageUI()
    }

    private func finishCurrentJob()
    {
        guard let bundleID = self.currentBundleID else { return }

        var failure: Error?
        if let group = self.currentGroup
        {
            if let aggregateBundleIDs = self.aggregateBundleIDs
            {
                // Aggregate: the first failure stands for the
                // batch (the per-app outcomes live in the
                // refresh records, as before).
                for id in aggregateBundleIDs.sorted()
                {
                    if let result = group.results[id], case .failure(let error) = result
                    {
                        failure = error
                        break
                    }
                }
                if failure == nil, let error = group.error
                {
                    failure = error
                }
            }
            else if let result = group.results[bundleID], case .failure(let error) = result
            {
                failure = error
            }
            else if group.results[bundleID] == nil, let error = group.error
            {
                failure = error
            }
        }

        if let error = failure
        {
            // OperationError.cancelled is literally a
            // CancellationError (a static factory, not a case),
            // so this one check covers every cancellation.
            if error is CancellationError
            {
                self.hide()
                return
            }

            self.state = .failed
            self.stageTimer?.invalidate()
            self.progressObservation = nil
            self.stageLabel?.text = (self.currentKind == .install ? "安装失败：" : "刷新失败：")
                + error.localizedDescription.components(separatedBy: "\n").first!
            self.stageLabel?.textColor = .systemRed
            self.stageLabel?.numberOfLines = 2
            self.progressView?.progressTintColor = .systemRed
            self.closeButton?.isHidden = false
            self.cardView?.isUserInteractionEnabled = true
            return
        }

        self.state = .succeeded
        self.stageTimer?.invalidate()
        self.progressObservation = nil
        self.progressView?.setProgress(1.0, animated: true)
        self.setDots(stage: self.stageNames.count) // all done
        self.monogramLabel?.text = "✓"
        self.stageLabel?.text = (self.currentKind == .install ? "安装完成" : "刷新完成")

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self, self.state == .succeeded else { return }
            self.hide()
        }
    }

    private func hide()
    {
        self.stageTimer?.invalidate()
        self.stageTimer = nil
        self.progressObservation = nil
        self.currentBundleID = nil
        self.currentProgress = nil
        self.currentGroup = nil
        self.aggregateBundleIDs = nil
        self.state = .hidden

        guard let cardView = self.cardView, cardView.superview != nil else { return }
        UIView.animate(withDuration: 0.3, animations: {
            cardView.alpha = 0
            cardView.transform = CGAffineTransform(translationX: 0, y: -14)
        }, completion: { _ in
            cardView.isHidden = true
        })

        // Pick up a queued job, if one is still running.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.reconcile()
        }
    }

    // MARK: - Stage derivation

    private var stageNames: [String]
    {
        self.currentKind == .install ? Self.installStageNames : Self.refreshStageNames
    }

    private static func stageIndex(for step: PipelineStep?, kind: JobKind) -> Int
    {
        guard let step else { return 0 }

        switch step
        {
        case .downloadApp:
            // Refresh operations never download; clamped anyway.
            return kind == .install ? 1 : 0

        case .removeAppExtensions, .patchInfoPlist, .verifyApp, .resignApp,
             .embedSigningCert, .updateAppCertificate, .createIPA,
             .cacheResignedMetadata, .exportResignedIPA:
            return kind == .install ? 2 : 1

        case .sendApp, .installApp, .refreshApp, .cleanStagedApp,
             .stageBackupApp, .backupAppData, .restoreAppData,
             .deactivateApp, .markAppInactive, .changeAppIcon,
             .removeApp, .uninstallApp, .removeBackupData:
            return kind == .install ? 3 : 2

        default:
            // preflightChecks, userCustomization, verifyCertificate,
            // cacheSigningCert, fetchProvisioningProfiles,
            // prepareAppExtensionBundleIDs, cacheApp, stageApp.
            return 0
        }
    }

    private func refreshStageUI()
    {
        guard self.state == .active else { return }

        let stage = Self.stageIndex(for: self.currentGroup?.currentStep, kind: self.currentKind)
        self.highestStage = max(self.highestStage, stage)
        self.setDots(stage: self.highestStage)

        if let progress = self.currentProgress
        {
            let percent = Int((progress.fractionCompleted * 100).rounded())
            self.stageLabel?.text = "\(self.stageNames[self.highestStage])中 · \(percent)%"
        }
    }

    private func refreshProgressUI(progress: Progress)
    {
        guard self.state == .active else { return }
        self.progressView?.setProgress(Float(progress.fractionCompleted), animated: true)
    }

    private func setDots(stage: Int)
    {
        guard let dotsStack = self.dotsStack else { return }

        for (index, column) in dotsStack.arrangedSubviews.enumerated()
        {
            guard let dot = column.subviews.first, let label = column.subviews.last as? UILabel else { continue }

            if index < stage
            {
                dot.backgroundColor = .altPrimary
                label.textColor = .secondaryLabel
            }
            else if index == stage
            {
                dot.backgroundColor = .altPrimary
                label.textColor = .label
            }
            else
            {
                dot.backgroundColor = .systemFill
                label.textColor = .tertiaryLabel
            }
        }
    }

    // MARK: - Card construction

    private func updateNameLabel(jobCount: Int)
    {
        // Aggregate mode sets its own name text (with its app
        // count); the suffix below is for unrelated jobs
        // running alongside a single-app card.
        guard self.aggregateBundleIDs == nil else { return }

        if jobCount > 1
        {
            self.nameLabel?.text = "\(self.currentName)（共 \(jobCount) 个任务）"
        }
        else
        {
            self.nameLabel?.text = self.currentName
        }
    }

    private func rebuildDots()
    {
        guard let dotsStack = self.dotsStack else { return }

        for subview in dotsStack.arrangedSubviews
        {
            dotsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        for name in self.stageNames
        {
            let dot = UIView()
            dot.layer.cornerRadius = 3.5
            dot.backgroundColor = .systemFill
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 7).isActive = true

            let label = UILabel()
            label.text = name
            label.font = .systemFont(ofSize: 10)
            label.textColor = .tertiaryLabel

            let column = UIStackView(arrangedSubviews: [dot, label])
            column.axis = .vertical
            column.alignment = .center
            column.spacing = 3
            dotsStack.addArrangedSubview(column)
        }
    }

    private func ensureCard()
    {
        guard self.cardView == nil else { return }

        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 18
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.18
        card.layer.shadowRadius = 16
        card.layer.shadowOffset = CGSize(width: 0, height: 6)
        card.layer.borderWidth = 0.5
        card.layer.borderColor = UIColor.separator.cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        let monogram = UILabel()
        monogram.font = .systemFont(ofSize: 17, weight: .semibold)
        monogram.textAlignment = .center
        monogram.backgroundColor = .systemFill
        monogram.layer.cornerRadius = 10
        monogram.layer.masksToBounds = true
        monogram.translatesAutoresizingMaskIntoConstraints = false
        monogram.widthAnchor.constraint(equalToConstant: 40).isActive = true
        monogram.heightAnchor.constraint(equalToConstant: 40).isActive = true
        self.monogramLabel = monogram

        let name = UILabel()
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        self.nameLabel = name

        let stage = UILabel()
        stage.font = .systemFont(ofSize: 12.5)
        stage.textColor = .secondaryLabel
        stage.lineBreakMode = .byTruncatingTail
        self.stageLabel = stage

        let textStack = UIStackView(arrangedSubviews: [name, stage])
        textStack.axis = .vertical
        textStack.spacing = 2

        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        close.tintColor = .secondaryLabel
        close.isHidden = true
        close.addTarget(self, action: #selector(InstallProgressOverlay.closeButtonTapped), for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        close.widthAnchor.constraint(equalToConstant: 28).isActive = true
        close.heightAnchor.constraint(equalToConstant: 28).isActive = true
        self.closeButton = close

        let headerStack = UIStackView(arrangedSubviews: [monogram, textStack, close])
        headerStack.axis = .horizontal
        headerStack.alignment = .center
        headerStack.spacing = 10

        let progress = UIProgressView(progressViewStyle: .default)
        progress.trackTintColor = .systemFill
        progress.progressTintColor = .altPrimary
        progress.layer.cornerRadius = 2
        progress.clipsToBounds = true
        self.progressView = progress

        let dots = UIStackView()
        dots.axis = .horizontal
        dots.distribution = .equalSpacing
        self.dotsStack = dots

        let mainStack = UIStackView(arrangedSubviews: [headerStack, progress, dots])
        mainStack.axis = .vertical
        mainStack.spacing = 8
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            mainStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            mainStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            mainStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
        ])

        self.cardView = card
    }

    private func attachCard()
    {
        guard let card = self.cardView else { return }

        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?.windows.first
        guard let window else { return }

        if card.superview !== window
        {
            card.removeFromSuperview()
            window.addSubview(card)
            NSLayoutConstraint.activate([
                card.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 8),
                card.leadingAnchor.constraint(equalTo: window.leadingAnchor, constant: 14),
                card.trailingAnchor.constraint(equalTo: window.trailingAnchor, constant: -14),
            ])
        }

        card.isHidden = false
        card.alpha = 0
        card.transform = CGAffineTransform(translationX: 0, y: -14)
        UIView.animate(withDuration: 0.45, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.4, options: [], animations: {
            card.alpha = 1
            card.transform = .identity
        })
    }

    @objc private func closeButtonTapped()
    {
        self.hide()
    }

    // MARK: - Names

    private func appName(for bundleID: String) -> String
    {
        let context = DatabaseManager.shared.viewContext
        var name: String?

        context.performAndWait {
            let predicate = NSPredicate(format: "%K == %@", #keyPath(InstalledApp.bundleIdentifier), bundleID)
            if let installedApp = InstalledApp.all(satisfying: predicate, in: context).first
            {
                name = installedApp.name
            }
            else
            {
                let storePredicate = NSPredicate(format: "%K == %@", #keyPath(StoreApp.bundleIdentifier), bundleID)
                name = StoreApp.all(satisfying: storePredicate, in: context).first?.name
            }
        }

        return name ?? bundleID.components(separatedBy: ".").last ?? bundleID
    }
}
