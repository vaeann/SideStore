//
//  AppBannerView.swift
//  AltStore
//
//  Created by Riley Testut on 8/29/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

import Nuke

extension AppBannerView
{
    static let standardHeight = 88.0
    
    enum Style
    {
        case app
        case source
    }
    
    enum AppAction
    {
        case install
        case open
        case update
        case custom(String)
    }
}

class AppBannerView: NibView
{
    override var accessibilityLabel: String? {
        get { return self.accessibilityView?.accessibilityLabel }
        set { self.accessibilityView?.accessibilityLabel = newValue }
    }
    
    override open var accessibilityAttributedLabel: NSAttributedString? {
        get { return self.accessibilityView?.accessibilityAttributedLabel }
        set { self.accessibilityView?.accessibilityAttributedLabel = newValue }
    }
    
    override var accessibilityValue: String? {
        get { return self.accessibilityView?.accessibilityValue }
        set { self.accessibilityView?.accessibilityValue = newValue }
    }
    
    override open var accessibilityAttributedValue: NSAttributedString? {
        get { return self.accessibilityView?.accessibilityAttributedValue }
        set { self.accessibilityView?.accessibilityAttributedValue = newValue }
    }
    
    override open var accessibilityTraits: UIAccessibilityTraits {
        get { return self.accessibilityView?.accessibilityTraits ?? [] }
        set { self.accessibilityView?.accessibilityTraits = newValue }
    }
    
    var style: Style = .app
    
    private var originalTintColor: UIColor?

    // Row progress display (Ann's fork, 2026-12-05): a fill
    // layer under the row's content, driven by
    // MyAppsViewController via the showRowProgress API below.
    private var progressFillView: UIView?
    private var progressFillWidthConstraint: NSLayoutConstraint?
    private var progressFraction: Double = 0
    private var displayedPercent: Double = 0
    private var savedButtonLabelColor: UIColor?
    private(set) var isShowingRowProgress = false
    private var isShowingRowProgressFailure = false

    // Failure card actions (Ann 2026-12-14): the red
    // pill becomes a retry button and a gray x badge
    // rides the card's top-right corner to dismiss
    // the failure mark. Handlers are set by the
    // failure paint and cleared by every other
    // paint, so a reused banner never retries or
    // dismisses a stale job.
    private var failureRetryHandler: (() -> Void)?
    private var failureCloseHandler: (() -> Void)?

    // The pill's normal action (refresh / activate /
    // install / source details...), set by whoever
    // configures the banner and refreshed on every
    // configuration, so a reused banner never fires
    // the previous row's action. The pill button
    // itself only ever carries the banner's single
    // dispatch target (handlePillTap) — see there.
    var pillActionHandler: ((PillButton) -> Void)?
    /// Download-phase still card (Ann 2026-12-20):
    /// the row looks at rest while its download runs
    /// under the top bar, but the pill must not fire
    /// refresh/activate — that opens the loopback
    /// and kills the download (the 2026-12-16
    /// double-fire accident's cousin). Set after
    /// resetRowProgress by the still paint; every
    /// progress/failure paint clears it.
    var isPillActionBlocked = false
    {
        didSet
        {
            // VoiceOver must not offer the resting
            // pill as an action while it is blocked
            // (Ann 2026-12-20 audit).
            if self.isPillActionBlocked
            {
                self.button.accessibilityTraits.insert(.notEnabled)
            }
            else
            {
                self.button.accessibilityTraits.remove(.notEnabled)
            }
        }
    }
    private var failureCloseButton: UIButton?

    // Pending install card's icon placeholder (Ann's
    // fork, 2026-12-06); the API lives with the row
    // progress extension below.
    private var installIconPlaceholderView: InstallIconPlaceholderView?
    private var isRevealingInstallIcon = false

    // Whole-card pause tap (Ann 2026-12-13): while a
    // download can pause, tapping anywhere on the
    // card/row toggles it — no aiming at the icon.
    // The handler is the placeholder's onTap, lifted
    // to the banner; nil (not downloading) disables
    // the recognizer entirely, so normal row taps
    // and scrolling are untouched.
    private var downloadPauseTapRecognizer: UITapGestureRecognizer?
    private var downloadPauseTapHandler: (() -> Void)?
    {
        didSet { self.downloadPauseTapRecognizer?.isEnabled = self.downloadPauseTapHandler != nil }
    }

    @IBOutlet var titleLabel: UILabel!
    @IBOutlet var subtitleLabel: UILabel!
    @IBOutlet var iconImageView: AppIconImageView!
    @IBOutlet var button: PillButton!
    @IBOutlet var buttonLabel: UILabel!
    @IBOutlet var betaBadgeView: UIView!
    @IBOutlet var sourceIconImageView: AppIconImageView!
    
    @IBOutlet var backgroundEffectView: UIVisualEffectView!
    
    @IBOutlet private var vibrancyView: UIVisualEffectView!
    @IBOutlet private var stackView: UIStackView!
    @IBOutlet private var accessibilityView: UIView!
    
    @IBOutlet private var iconImageViewHeightConstraint: NSLayoutConstraint!
    
    override init(frame: CGRect)
    {
        super.init(frame: frame)
        
        self.initialize()
    }
    
    required init?(coder: NSCoder)
    {
        super.init(coder: coder)
        
        self.initialize()
    }
    
    override func layoutSubviews()
    {
        super.layoutSubviews()

        if self.isShowingRowProgress
        {
            self.progressFillWidthConstraint?.constant = self.bounds.width * CGFloat(self.progressFraction)
        }
    }

    private func initialize()
    {
        self.accessibilityView.accessibilityTraits.formUnion(.button)
        
        self.isAccessibilityElement = false
        self.accessibilityElements = [self.accessibilityView, self.button].compactMap { $0 }
        
        self.betaBadgeView.isHidden = true

        // "version · bundleID" subtitles (Ann
        // 2026-12-14): a long bundle ID truncates in
        // the middle, so the version at the head and
        // the bundle tail both survive and the pill
        // button is never crowded out.
        self.subtitleLabel.lineBreakMode = .byTruncatingMiddle
        
        self.sourceIconImageView.style = .circular
        self.sourceIconImageView.isHidden = true
        
        self.layoutMargins = self.stackView.layoutMargins
        self.insetsLayoutMarginsFromSafeArea = false
        
        self.stackView.isLayoutMarginsRelativeArrangement = true
        self.stackView.preservesSuperviewLayoutMargins = true

        let tap = UITapGestureRecognizer(target: self, action: #selector(AppBannerView.handleDownloadPauseTap))
        tap.delegate = self
        tap.isEnabled = false
        self.addGestureRecognizer(tap)
        self.downloadPauseTapRecognizer = tap

        // One tap, one action (Ann 2026-12-16, device
        // video): the pill used to carry two targets
        // at once — the failure retry and the row's
        // normal refresh/activate — and both fired on
        // one tap. Retry cleared the failure mark
        // first, so the refresh action's mark guard
        // passed and a refresh ran alongside the retry
        // download, opening the loopback, evicting
        // Surge and killing the download's proxy. So
        // the pill now carries exactly one target,
        // the banner's own dispatch, and nobody else
        // may addTarget/addAction to it: configuration
        // hands its normal action in through
        // pillActionHandler instead.
        self.button.addTarget(self, action: #selector(AppBannerView.handlePillTap), for: .primaryActionTriggered)
    }

    /// Single dispatch for every pill tap, decided by
    /// the banner's own paint state: failure paint
    /// retries (or does nothing when the failure has
    /// no retry), progress paint ignores taps (the
    /// percentage pill is display only; pausing is
    /// the whole-card tap), anything else runs the
    /// configured normal action.
    @objc private func handlePillTap()
    {
        if self.isShowingRowProgressFailure
        {
            self.failureRetryHandler?()
        }
        else if !self.isShowingRowProgress, !self.isPillActionBlocked
        {
            self.pillActionHandler?(self.button)
        }
    }

    @objc private func handleFailureCloseTap()
    {
        self.failureCloseHandler?()
    }

    private func failureCloseBadge() -> UIButton
    {
        if let button = self.failureCloseButton
        {
            return button
        }
        let button = UIButton(type: .custom)
        button.translatesAutoresizingMaskIntoConstraints = false
        // LiveContainer's red badge parameters (Ann
        // 2026-12-15): 24pt red circle (icon 60 × 0.4),
        // white x, soft shadow, inside a 44pt touch
        // target so the corner overhang stays tappable.
        let circle = CALayer()
        circle.backgroundColor = UIColor.red.cgColor
        circle.cornerRadius = 12
        circle.frame = CGRect(x: 10, y: 10, width: 24, height: 24)
        circle.shadowColor = UIColor.black.withAlphaComponent(0.25).cgColor
        circle.shadowRadius = 2
        circle.shadowOffset = CGSize(width: 0, height: 1)
        circle.shadowOpacity = 1
        button.layer.insertSublayer(circle, at: 0)
        // The x is its own image view above the circle:
        // as the button's image it ended up under the
        // circle layer on device (Ann 2026-12-15, twice).
        let xView = UIImageView(image: UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)))
        xView.tintColor = .white
        xView.isUserInteractionEnabled = false
        xView.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(xView)
        NSLayoutConstraint.activate([
            xView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            xView.centerYAnchor.constraint(equalTo: button.centerYAnchor)
        ])
        button.accessibilityLabel = "关闭失败提示"
        button.addTarget(self, action: #selector(AppBannerView.handleFailureCloseTap), for: .primaryActionTriggered)
        button.isHidden = true
        self.failureCloseButton = button
        self.attachFailureCloseBadge()
        return button
    }

    /// LiveContainer badge placement (Ann 2026-12-15):
    /// overhang is a quarter of the badge size, so the
    /// center sits 6pt inside each edge of the corner.
    /// The banner clips to its corner radius, so the
    /// badge lives in the superview.
    private func attachFailureCloseBadge()
    {
        guard let button = self.failureCloseButton,
              let superview = self.superview,
              button.superview !== superview
        else { return }
        button.removeFromSuperview()
        superview.addSubview(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
            button.centerXAnchor.constraint(equalTo: self.trailingAnchor, constant: -6),
            button.centerYAnchor.constraint(equalTo: self.topAnchor, constant: 6)
        ])
    }

    override func didMoveToSuperview()
    {
        super.didMoveToSuperview()
        self.attachFailureCloseBadge()
    }

    private func clearFailureActions()
    {
        if self.failureRetryHandler != nil
        {
            self.button.accessibilityLabel = nil
        }
        self.failureRetryHandler = nil
        self.failureCloseHandler = nil
        self.failureCloseButton?.isHidden = true
    }

    @objc private func handleDownloadPauseTap()
    {
        self.downloadPauseTapHandler?()
    }
    
    override func tintColorDidChange()
    {
        super.tintColorDidChange()
        
        if self.tintAdjustmentMode != .dimmed
        {
            self.originalTintColor = self.tintColor
        }
        
        self.update()
    }
}

extension AppBannerView: UIGestureRecognizerDelegate
{
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool
    {
        // The pill button keeps its own touches; every
        // other point on the card is the pause tap
        // (Ann 2026-12-13).
        var view = touch.view
        while let current = view
        {
            if current === self.button || current === self.failureCloseButton { return false }
            view = current.superview
        }
        return true
    }
}

extension AppBannerView
{
    func configure(for app: AppProtocol, action: AppAction? = nil, showSourceIcon: Bool = true)
    {
        struct AppValues
        {
            var name: String
            var developerName: String? = nil
            var isBeta: Bool = false
            
            init(app: AppProtocol)
            {
                self.name = app.name
                                
                guard let storeApp = (app as? StoreApp) ?? (app as? InstalledApp)?.storeApp else { return }
                self.developerName = storeApp.developerName

                // Determine the beta badge using a fallback chain:
                // 1. For installed apps: use the persisted releaseTrack (the track it was installed from)
                // 2. For store apps / update banners: use latestSupportedVersion.channel
                // 3. If neither is available, assume stable (no badge)
                let track: ReleaseTrackType?
                if let installedApp = app as? InstalledApp {
                    if let persistedTrack = installedApp.releaseTrack?.type {
                        track = persistedTrack
                    } else {
                        track = ReleaseTrackType.from(version: installedApp.version)
                    }
                } else {
                    track = storeApp.latestSupportedVersion?.channel
                }

                if let track, ReleaseTrackType.betaTracks.contains(track)
                {
                    self.name = String(format: NSLocalizedString("%@ beta", comment: ""), app.name)
                    self.isBeta = true
                }
            }
        }
        
        self.style = .app
        self.hideInstallIconPlaceholder()

        let values = AppValues(app: app)
        self.titleLabel.text = app.name // Don't use values.name since that already includes "beta".
        self.betaBadgeView.isHidden = !values.isBeta

        if let developerName = values.developerName
        {
            self.subtitleLabel.text = developerName
            self.accessibilityLabel = String(format: NSLocalizedString("%@ by %@", comment: ""), values.name, developerName)
        }
        else
        {
            self.subtitleLabel.text = NSLocalizedString("Sideloaded", comment: "")
            self.accessibilityLabel = values.name
        }
        self.buttonLabel.isHidden = true
        
        if let source = app.storeApp?.source, showSourceIcon
        {
            self.sourceIconImageView.isHidden = false
            self.sourceIconImageView.backgroundColor = source.effectiveTintColor?.adjustedForDisplay ?? .altPrimary
            
            if let iconURL = source.effectiveIconURL
            {
                if let cached = ImagePipeline.shared.cache[iconURL]
                {
                    self.sourceIconImageView.backgroundColor = .white
                    self.sourceIconImageView.image = cached.image
                }
                else
                {
                    self.sourceIconImageView.image = nil
                    
                    Task { [weak self] in
                        do
                        {
                            let image = try await ImagePipeline.shared.image(for: iconURL)
                            guard let self else { return }
                            self.sourceIconImageView.image = image
                            self.sourceIconImageView.backgroundColor = .white
                        }
                        catch
                        {
                            debugLog("Failed to fetch source icon from \(iconURL). \(error.localizedDescription)")
                        }
                    }
                }
            }
        }
        else
        {
            self.sourceIconImageView.isHidden = true
        }
        
        let buttonAction: AppAction
        
        if let action
        {
            buttonAction = action
        }
        else if let storeApp = app.storeApp
        {
            if let installedApp = storeApp.installedApp
            {
                // App is installed
                
                // if installedApp.isUpdateAvailable
                if installedApp.hasUpdate
                {
                    buttonAction = .update
                }
                else
                {
                    buttonAction = .open
                }
            }
            else
            {
                // App is not installed
                buttonAction = .install
            }
        }
        else
        {
            // App is not from a source, fall back to .open
            buttonAction = .open
        }
        
        UIView.performWithoutAnimation {
            if case .custom = buttonAction {} else {
                self.button.resetDisplayState()
            }
            
            switch buttonAction
            {
            case .open:
                let buttonTitle = NSLocalizedString("Open", comment: "")
                self.button.setTitle(buttonTitle.uppercased(), for: .normal)
                self.button.accessibilityLabel = String(format: NSLocalizedString("Open %@", comment: ""), values.name)
                self.button.accessibilityValue = buttonTitle
                
                self.button.countdownDate = nil
                
            case .update:
                let buttonTitle = NSLocalizedString("Update", comment: "")
                self.button.setTitle(buttonTitle.uppercased(), for: .normal)
                self.button.accessibilityLabel = String(format: NSLocalizedString("Update %@", comment: ""), values.name)
                self.button.accessibilityValue = buttonTitle
                
                self.button.countdownDate = nil
                
            case .custom(let buttonTitle):
                self.button.setTitle(buttonTitle, for: .normal)
                self.button.accessibilityLabel = buttonTitle
                self.button.accessibilityValue = buttonTitle
                
                self.button.countdownDate = nil
                
            case .install:
                if let storeApp = app.storeApp, storeApp.isPledgeRequired
                {
                    // Pledge required
                    
                    if storeApp.isPledged
                    {
                        let buttonTitle = NSLocalizedString("Install", comment: "")
                        self.button.setTitle(buttonTitle.uppercased(), for: .normal)
                        self.button.accessibilityLabel = String(format: NSLocalizedString("Install %@", comment: ""), app.name)
                        self.button.accessibilityValue = buttonTitle
                    }
                    else
                    {
                        let buttonTitle = NSLocalizedString("Pledge", comment: "")
                        self.button.setTitle(buttonTitle.uppercased(), for: .normal)
                        self.button.accessibilityLabel = buttonTitle
                        self.button.accessibilityValue = buttonTitle
                    }
                }
                else
                {
                    // Free app
                    
                    let buttonTitle = NSLocalizedString("Free", comment: "")
                    self.button.setTitle(buttonTitle.uppercased(), for: .normal)
                    self.button.accessibilityLabel = String(format: NSLocalizedString("Download %@", comment: ""), app.name)
                    self.button.accessibilityValue = buttonTitle
                }
                
                if let versionDate = app.storeApp?.latestSupportedVersion?.date, versionDate > Date()
                {
                    self.button.countdownDate = versionDate
                }
                else
                {
                    self.button.countdownDate = nil
                }
            }
            
            // Ensure PillButton is correct size before assigning progress.
            self.layoutIfNeeded()
        }
        
        // Ann's fork (2026-12-05): the pill button's own
        // internal progress bar stays unbound — progress is
        // drawn on the whole row instead (see showRowProgress
        // below), driven by MyAppsViewController.
    }
    
    func configure(for source: Source)
    {
        self.style = .source
        self.hideInstallIconPlaceholder()
        
        let subtitle: String
        if let text = source.subtitle
        {
            subtitle = text
        }
        else if let scheme = source.sourceURL.scheme
        {
            subtitle = source.sourceURL.absoluteString.replacingOccurrences(of: scheme + "://", with: "")
        }
        else
        {
            subtitle = source.sourceURL.absoluteString
        }
        
        self.titleLabel.text = source.name
        self.subtitleLabel.text = subtitle
        
        let tintColor = source.effectiveTintColor ?? .altPrimary
        self.tintColor = tintColor
        
        let accessibilityLabel = source.name + "\n" + subtitle
        self.accessibilityLabel = accessibilityLabel
    }
}

extension AppBannerView
{
    // Ann's fork (2026-12-05): install/update/refresh progress
    // lives on the app's own row, not in a floating card. The
    // row's background fills with the app's own tint color
    // (deepened one shade) up to the job's fraction; the small
    // label above the pill trades its "Expires in" for the
    // current pipeline stage; the pill itself trades its day
    // count for the percentage. MyAppsViewController drives
    // this from AppManager's progress dictionaries — the
    // banner only knows how to draw the three states.

    func showRowProgress(fraction: Double, stageText: String, tintColor: UIColor)
    {
        self.isPillActionBlocked = false
        self.clearFailureActions()
        // Clamp so a weight-sum slip can never display over 100%.
        let fraction = min(max(fraction, 0), 1)
        // Crossfade the label/pill on entry (Ann
        // 2026-12-09): the card stays put, only the
        // expiry label and day pill trade for the
        // stage text and percentage.
        let entering = !self.isShowingRowProgress
        // A new job starting on a card/row still showing
        // the failure mark starts from zero — the fill
        // and percentage must not roll back from the
        // failure's full red (Ann 2026-12-13).
        let restartingAfterFailure = self.isShowingRowProgressFailure
        self.isShowingRowProgressFailure = false
        self.isShowingRowProgress = true
        self.progressFraction = fraction

        let deepened = tintColor.deepenedForProgress
        let fill = self.rowProgressFillView()
        fill.backgroundColor = deepened.withAlphaComponent(0.30)
        fill.isHidden = false
        // Ann's fork (2026-12-06): the pipeline reports
        // its fraction in coarse steps, so snapping the
        // fill to each report made the bar hop. Glide
        // to the new width instead; each tick retargets
        // the glide from wherever the fill currently is.
        let targetWidth = self.bounds.width * CGFloat(fraction)
        if restartingAfterFailure
        {
            self.progressFillWidthConstraint?.constant = 0
            self.displayedPercent = 0
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                self.progressFillWidthConstraint?.constant = targetWidth
                self.layoutIfNeeded()
            }
        }
        else if entering
        {
            // A card taking over mid-job (link download
            // handing to the pipeline) starts at the
            // current fraction, not back at zero.
            self.progressFillWidthConstraint?.constant = targetWidth
            self.displayedPercent = fraction * 100
        }
        else if abs(targetWidth - (self.progressFillWidthConstraint?.constant ?? 0)) < 0.5
        {
            self.progressFillWidthConstraint?.constant = targetWidth
        }
        else
        {
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                self.progressFillWidthConstraint?.constant = targetWidth
                self.layoutIfNeeded()
            }
        }

        if self.savedButtonLabelColor == nil
        {
            self.savedButtonLabelColor = self.buttonLabel.textColor
        }
        self.buttonLabel.isHidden = false
        self.buttonLabel.textColor = self.savedButtonLabelColor

        // Write the percentage before the entry
        // crossfade (Ann 2027-01-01): on a reused
        // or reset row the configure path has just
        // written the day count, and a snapshot
        // taken before this write faded the day
        // count in and out over the percentage —
        // the pill appeared to jump between the
        // two, worst when several reloads landed
        // together on returning to the foreground.
        self.button.isIndicatingActivity = false
        self.button.progress = nil
        // No numeric roll (Ann 2026-12-15): the
        // percentage changes in place, and only
        // when it actually changes.
        self.displayedPercent = fraction * 100
        let percentTitle = "\(Int((fraction * 100).rounded()))%"
        if self.button.title(for: .normal) != percentTitle
        {
            UIView.performWithoutAnimation {
                self.button.setTitle(percentTitle, for: .normal)
                self.button.layoutIfNeeded()
            }
        }

        if entering
        {
            UIView.transition(with: self.buttonLabel, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.buttonLabel.text = stageText
            }
            UIView.transition(with: self.button, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.button.tintColor = deepened
            }
        }
        else
        {
            self.buttonLabel.text = stageText
            self.button.tintColor = deepened
        }
    }

    /// Deletion paint (Ann 2026-12-20): no
    /// percentage — 正在删除 inside the pill, the
    /// label above it hidden, no progress fill.
    /// isShowingRowProgress stays true so pill taps
    /// are ignored and resetRowProgress hands the
    /// label/pill back as usual.
    func showRowDeleting(tintColor: UIColor)
    {
        self.isPillActionBlocked = false
        self.clearFailureActions()
        self.isShowingRowProgressFailure = false
        self.isShowingRowProgress = true
        self.progressFraction = 0
        self.displayedPercent = 0
        self.progressFillView?.layer.removeAllAnimations()
        self.progressFillView?.isHidden = true
        if self.savedButtonLabelColor == nil
        {
            self.savedButtonLabelColor = self.buttonLabel.textColor
        }
        self.buttonLabel.isHidden = true
        self.button.isIndicatingActivity = false
        self.button.progress = nil
        self.button.tintColor = tintColor.deepenedForProgress
        self.button.setTitle("正在删除", for: .normal)
        self.button.accessibilityLabel = "正在删除"
    }

    func showRowProgressFailure(text: String, onRetry: (() -> Void)? = nil, onClose: (() -> Void)? = nil)
    {
        self.isPillActionBlocked = false
        // No target surgery here: handlePillTap routes
        // taps to the retry while this paint is up.
        self.failureRetryHandler = onRetry
        self.failureCloseHandler = onClose
        self.failureCloseBadge().isHidden = onClose == nil
        if onClose != nil
        {
            self.attachFailureCloseBadge()
            self.superview?.bringSubviewToFront(self.failureCloseBadge())
        }
        self.isShowingRowProgress = true
        self.isShowingRowProgressFailure = true
        self.progressFraction = 1

        let fill = self.rowProgressFillView()
        fill.backgroundColor = UIColor.systemRed.withAlphaComponent(0.16)
        fill.isHidden = false
        fill.layer.removeAllAnimations()
        self.progressFillWidthConstraint?.constant = self.bounds.width

        if self.savedButtonLabelColor == nil
        {
            self.savedButtonLabelColor = self.buttonLabel.textColor
        }
        self.buttonLabel.isHidden = false
        self.buttonLabel.textColor = .systemRed
        self.buttonLabel.text = text

        self.button.isIndicatingActivity = false
        self.button.progress = nil
        self.button.tintColor = .systemRed
        // The red pill is the retry button when the
        // job can be retried (Ann 2026-12-14); a
        // failure with nothing left to retry keeps
        // the plain failure mark.
        self.button.setTitle(onRetry != nil ? "重试" : "✗", for: .normal)
        self.button.accessibilityLabel = onRetry != nil ? "重试" : nil
    }

    /// Hides the fill and hands the label/pill back to the
    /// normal configure path, which re-sets their text and
    /// colors on the next cell configuration.
    func resetRowProgress()
    {
        self.isPillActionBlocked = false
        self.clearFailureActions()
        let leaving = self.isShowingRowProgress
        self.isShowingRowProgress = false
        self.isShowingRowProgressFailure = false
        if leaving
        {
            // Crossfade back to the expiry label/day
            // pill the configure path re-sets next.
            UIView.transition(with: self.buttonLabel, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {}
            UIView.transition(with: self.button, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {}
        }
        self.progressFraction = 0
        self.displayedPercent = 0
        self.progressFillView?.layer.removeAllAnimations()
        self.progressFillView?.isHidden = true
        self.hideInstallIconPlaceholder()
        if let savedButtonLabelColor = self.savedButtonLabelColor
        {
            self.buttonLabel.textColor = savedButtonLabelColor
        }
    }

    // MARK: - Pending install icon placeholder (Ann's fork, 2026-12-06)
    //
    // The temporary install card is a real banner, but a
    // brand-new app's icon only exists once its bundle
    // has been downloaded and unpacked. Until then the
    // icon frame carries this placeholder — Apple's
    // icon-template grid drawn in code (Ann
    // 2026-12-13: the faint theme tile sat too close to
    // the card color), a thin theme-color progress
    // ring around a pause symbol — pinned exactly over
    // the icon image view. Tapping anywhere on the
    // card pauses/resumes the download while one is
    // running (onTap nil = not tappable); paused, ring
    // and symbol go gray and the symbol becomes a play
    // triangle;
    // downloaded and unpacking, the full ring carries a
    // checkmark; a failed card keeps just the grid
    // tile. When the real icon is ready, it fades in
    // from slightly small as the placeholder fades
    // out, same frame and corner radius, so nothing
    // jumps.

    /// `overIcon` (Ann 2026-12-13): an update already
    /// has a real icon underneath, so no surveying
    /// tile covers it — just a light dim with the
    /// ring and symbol over the icon itself. The
    /// temporary cards (no icon yet) keep the tile.
    func showInstallIconPlaceholder(progress: Double, state: InstallIconPlaceholderState, overIcon: Bool = false, onTap: (() -> Void)? = nil)
    {
        let placeholder: InstallIconPlaceholderView
        let wasHidden: Bool
        if let existing = self.installIconPlaceholderView
        {
            placeholder = existing
            wasHidden = existing.isHidden
        }
        else
        {
            placeholder = InstallIconPlaceholderView()
            placeholder.translatesAutoresizingMaskIntoConstraints = false
            self.addSubview(placeholder)
            NSLayoutConstraint.activate([
                placeholder.leadingAnchor.constraint(equalTo: self.iconImageView.leadingAnchor),
                placeholder.trailingAnchor.constraint(equalTo: self.iconImageView.trailingAnchor),
                placeholder.topAnchor.constraint(equalTo: self.iconImageView.topAnchor),
                placeholder.bottomAnchor.constraint(equalTo: self.iconImageView.bottomAnchor)
            ])
            self.installIconPlaceholderView = placeholder
            wasHidden = true
        }
        // A fresh show cancels any reveal still running
        // (cell reuse mid-animation). A placeholder that
        // was hidden positions its ring directly — a
        // reused card must not sweep backwards from the
        // previous job's ring (Ann 2026-12-13); the
        // paint tick's continuous updates still glide.
        placeholder.layer.removeAllAnimations()
        placeholder.alpha = 1
        self.iconImageView.layer.removeAllAnimations()
        self.iconImageView.alpha = 1
        self.iconImageView.transform = .identity
        self.isRevealingInstallIcon = false
        placeholder.isOverIcon = overIcon
        placeholder.state = state
        // The tap target is the whole card (Ann
        // 2026-12-13); the tile itself takes no touches
        // (one recognizer, one toggle — never double),
        // it only carries the VoiceOver element.
        placeholder.onTap = onTap
        self.downloadPauseTapHandler = onTap
        placeholder.isUserInteractionEnabled = false
        placeholder.isAccessibilityElement = onTap != nil
        placeholder.accessibilityTraits = onTap != nil ? .button : .none
        placeholder.setProgress(min(max(progress, 0), 1), animated: !wasHidden)
        placeholder.isHidden = false
        // VoiceOver must reach the pause button
        // (Ann 2026-12-13).
        self.accessibilityElements = onTap != nil
            ? [self.accessibilityView, placeholder, self.button].compactMap { $0 }
            : [self.accessibilityView, self.button].compactMap { $0 }
    }

    /// Just the grid tile, no ring or symbol — a failed
    /// card with no icon yet, or an installed app whose
    /// icon never loaded, instead of the icon view's
    /// blank white (Ann 2026-12-13).
    func showInstallIconPlaceholderBase()
    {
        self.showInstallIconPlaceholder(progress: 0, state: .baseOnly)
    }

    /// Hides the placeholder. With `animated` and the
    /// placeholder on screen, the real icon (the passed
    /// image, or the one already underneath for rows)
    /// fades in from 94% scale while the placeholder
    /// fades out (Ann 2026-12-13). Callers only pass an
    /// image once it is actually loaded, so the swap
    /// never flashes blank; repeated calls on the paint
    /// tick are no-ops once the reveal has run.
    func hideInstallIconPlaceholder(revealingIcon image: UIImage? = nil, animated: Bool = false)
    {
        if let image
        {
            self.iconImageView.image = image
        }
        guard let placeholder = self.installIconPlaceholderView, !placeholder.isHidden else
        {
            self.downloadPauseTapHandler = nil
            self.installIconPlaceholderView?.onTap = nil
            self.installIconPlaceholderView?.isAccessibilityElement = false
            self.iconImageView.alpha = 1
            self.iconImageView.transform = .identity
            self.accessibilityElements = [self.accessibilityView, self.button].compactMap { $0 }
            return
        }
        self.downloadPauseTapHandler = nil
        placeholder.onTap = nil
        placeholder.isAccessibilityElement = false
        self.accessibilityElements = [self.accessibilityView, self.button].compactMap { $0 }
        guard animated, !self.isRevealingInstallIcon else
        {
            if !animated
            {
                placeholder.layer.removeAllAnimations()
                placeholder.alpha = 1
                placeholder.isHidden = true
                placeholder.resetProgress()
                self.iconImageView.layer.removeAllAnimations()
                self.iconImageView.alpha = 1
                self.iconImageView.transform = .identity
                self.isRevealingInstallIcon = false
            }
            return
        }
        self.isRevealingInstallIcon = true
        placeholder.isUserInteractionEnabled = false
        if placeholder.isOverIcon, image == nil
        {
            // The real icon was visible under the dim
            // all along (update row): only the dim,
            // ring and symbol fade out — no icon
            // fade/scale, nothing flashes.
            UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                placeholder.alpha = 0
            } completion: { _ in
                placeholder.isHidden = true
                placeholder.alpha = 1
                placeholder.resetProgress()
                self.isRevealingInstallIcon = false
            }
            return
        }
        self.iconImageView.alpha = 0
        self.iconImageView.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            placeholder.alpha = 0
            self.iconImageView.alpha = 1
            self.iconImageView.transform = .identity
        } completion: { _ in
            placeholder.isHidden = true
            placeholder.alpha = 1
            placeholder.resetProgress()
            self.isRevealingInstallIcon = false
        }
    }

    private func rowProgressFillView() -> UIView
    {
        if let progressFillView = self.progressFillView
        {
            return progressFillView
        }

        let fill = UIView()
        fill.isHidden = true
        // The fill is pure decoration above the card
        // content; it must never eat touches meant
        // for the pill (failure retry, Ann 2026-12-16).
        fill.isUserInteractionEnabled = false
        fill.translatesAutoresizingMaskIntoConstraints = false
        self.insertSubview(fill, aboveSubview: self.backgroundEffectView)

        let width = fill.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            fill.topAnchor.constraint(equalTo: self.topAnchor),
            fill.bottomAnchor.constraint(equalTo: self.bottomAnchor),
            width,
        ])

        self.progressFillView = fill
        self.progressFillWidthConstraint = width
        return fill
    }
}

private extension AppBannerView
{
    func update()
    {
        self.clipsToBounds = true
        self.layer.cornerRadius = 22
        
        let tintColor = self.originalTintColor ?? self.tintColor
        // Lift dark tints in dark mode so the subtitle
        // stays readable (Ann 2026-12-13).
        self.subtitleLabel.textColor = tintColor?.adjustedForDisplay
        
        switch self.style
        {
        case .app:
            self.directionalLayoutMargins.trailing = self.stackView.directionalLayoutMargins.trailing
            
            self.iconImageViewHeightConstraint.constant = 60
            self.iconImageView.style = .icon
            
            self.titleLabel.textColor = .label
            
            self.button.style = .pill
            
            // LC banner style (Ann 2026-12-10): plain
            // translucent tint, no blur, so the card
            // edge stays crisp.
            self.backgroundEffectView.effect = nil
            self.backgroundEffectView.contentView.backgroundColor = .clear
            self.backgroundEffectView.backgroundColor = tintColor?.withAlphaComponent(0.32)
            
        case .source:
            self.directionalLayoutMargins.trailing = 20
            
            self.iconImageViewHeightConstraint.constant = 44
            self.iconImageView.style = .circular
            
            self.titleLabel.textColor = .white
            
            self.button.style = .custom
            
            self.backgroundEffectView.effect = UIBlurEffect(style: .systemChromeMaterial)
            self.backgroundEffectView.contentView.backgroundColor = tintColor?.adjustedForDisplay
            self.backgroundEffectView.backgroundColor = nil
            
            #if !os(tvOS)
            if let tintColor, tintColor.isTooBright
            {
                let textVibrancyEffect = UIVibrancyEffect(blurEffect: .init(style: .systemChromeMaterialLight), style: .fill)
                self.vibrancyView.effect = textVibrancyEffect
            }
            else
            {
                // Thinner == more dull
                let textVibrancyEffect = UIVibrancyEffect(blurEffect: .init(style: .systemThinMaterialDark), style: .secondaryLabel)
                self.vibrancyView.effect = textVibrancyEffect
            }
            #else
            let textVibrancyEffect = UIVibrancyEffect(blurEffect: UIBlurEffect(style: .dark))
            self.vibrancyView.effect = textVibrancyEffect
            #endif
        }
    }
}


/// What the placeholder tile is saying right now
/// (Ann 2026-12-13).
enum InstallIconPlaceholderState
{
    /// Download running: ring sweeps, pause symbol,
    /// tappable.
    case downloading
    /// Download paused: ring and play symbol gray,
    /// tappable.
    case paused
    /// Download done, unpacking/installing: full ring,
    /// checkmark, not tappable — never a dead pause
    /// symbol.
    case downloaded
    /// Ring only, no symbol (a local file unpacking:
    /// nothing to pause, nothing downloaded yet).
    case progressOnly
    /// Just the grid tile (failed card / icon never
    /// loaded), no ring or symbol.
    case baseOnly
}

/// Ann's fork (2026-12-06): the placeholder shown in a
/// pending install card's icon frame until the real
/// icon exists, in the shape of an app icon. Final
/// design (Ann 2026-12-13): Apple's icon-template
/// grid — off-white tile, faint blue surveying lines
/// (grid, concentric circles, diagonals) — drawn in
/// code, dark gray with dimmed lines in dark mode.
/// The thin progress ring and center symbol wear the
/// theme color (Ann 2026-12-13, back from black/
/// white); paused, they go gray. Tapping
/// pauses/resumes the download while one is running.
final class InstallIconPlaceholderView: UIView
{
    var state: InstallIconPlaceholderState = .downloading
    {
        didSet {
            // Every paint tick re-sets the state; the
            // appearance cache inside decides whether
            // anything actually changed — including a
            // mid-download theme change, which must
            // recolor the ring on the next tick even
            // though the state itself did not move
            // (Ann 2026-12-13).
            self.updateAppearance()
        }
    }

    /// Over-icon mode (Ann 2026-12-13): no surveying
    /// tile, just a light dim plus ring and symbol
    /// over the real icon an update already has.
    var isOverIcon = false
    {
        didSet {
            if self.isOverIcon != oldValue
            {
                self.updateAppearance()
            }
        }
    }

    /// Pause toggle, fired by the banner's whole-card
    /// tap and by VoiceOver activation on this tile.
    var onTap: (() -> Void)?

    private(set) var progress: Double = 0

    func setProgress(_ progress: Double, animated: Bool)
    {
        self.progress = min(max(progress, 0), 1)
        let target = CGFloat(self.progress)
        self.progressLayer.removeAnimation(forKey: "strokeEnd")
        guard animated else
        {
            // Fresh show / reuse: position directly, no
            // sweep backwards from a previous job's ring
            // (Ann 2026-12-13).
            self.progressLayer.strokeEnd = target
            return
        }
        // Glide the ring to each new value from wherever
        // it currently renders, instead of snapping step
        // to step on the paint tick. Linear timing (Ann
        // 2026-12-13, smoother): the tick lands every
        // 0.25s, so a constant speed retargeted from the
        // presentation value reads as one continuous
        // sweep, where easeOut pulsed on every tick.
        // When paused the bytes stop, so the target
        // stops moving and the ring settles where it is.
        let current = (self.progressLayer.presentation() as? CAShapeLayer)?.strokeEnd ?? self.progressLayer.strokeEnd
        self.progressLayer.strokeEnd = target
        if abs(target - current) > 0.001
        {
            let animation = CABasicAnimation(keyPath: "strokeEnd")
            animation.fromValue = current
            animation.toValue = target
            animation.duration = 0.3
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            self.progressLayer.add(animation, forKey: "strokeEnd")
        }
    }

    func resetProgress()
    {
        self.setProgress(0, animated: false)
    }

    private let gridLayer = CAShapeLayer()
    private let trackLayer = CAShapeLayer()
    private let progressLayer = CAShapeLayer()
    private let symbolImageView = UIImageView()

    override init(frame: CGRect)
    {
        super.init(frame: frame)

        self.clipsToBounds = true
        self.layer.cornerCurve = .continuous
        self.isUserInteractionEnabled = false
        self.isAccessibilityElement = false

        self.gridLayer.fillColor = nil
        self.gridLayer.lineWidth = 0.75
        self.layer.addSublayer(self.gridLayer)

        for layer in [self.trackLayer, self.progressLayer]
        {
            layer.fillColor = nil
            // Ann (2026-12-14): 2pt read too thin; track
            // and progress ring widen together to 3pt.
            layer.lineWidth = 3
            layer.lineCap = .round
            self.layer.addSublayer(layer)
        }
        self.progressLayer.strokeEnd = 0
        // Start the arc at the top.
        self.progressLayer.transform = CATransform3DMakeRotation(-.pi / 2, 0, 0, 1)

        self.symbolImageView.contentMode = .center
        self.symbolImageView.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.symbolImageView)
        NSLayoutConstraint.activate([
            self.symbolImageView.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.symbolImageView.centerYAnchor.constraint(equalTo: self.centerYAnchor)
        ])

        self.updateAppearance()
    }

    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }

    // VoiceOver double-tap toggles pause, same as
    // tapping the card (Ann 2026-12-13).
    override func accessibilityActivate() -> Bool
    {
        guard let onTap = self.onTap else { return false }
        onTap()
        return true
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?)
    {
        super.traitCollectionDidChange(previousTraitCollection)

        if self.traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection)
        {
            // Layer colors are resolved cgColors; they do
            // not follow the trait change on their own.
            self.lastAppearance = nil
            self.updateAppearance()
        }
    }

    private var lastAppearance: (state: InstallIconPlaceholderState, style: UIUserInterfaceStyle, theme: UIColor, overIcon: Bool)?

    private func updateAppearance()
    {
        let style = self.traitCollection.userInterfaceStyle
        let theme = UIColor.altPrimary
        // The paint tick re-sets state every 0.25s;
        // only rebuild on an actual change — state,
        // light/dark, the theme color itself, or the
        // over-icon mode (cell reuse across modes).
        if let last = self.lastAppearance, last.state == self.state, last.style == style, last.theme.isEqual(theme), last.overIcon == self.isOverIcon
        {
            return
        }
        self.lastAppearance = (self.state, style, theme, self.isOverIcon)
        let dark = style == .dark

        if self.isOverIcon
        {
            // No tile over a real icon: a light dim
            // only, so the ring and symbol read on a
            // busy icon while the icon stays itself.
            self.backgroundColor = UIColor.black.withAlphaComponent(0.25)
            self.gridLayer.isHidden = true
        }
        else
        {
            // Apple's icon-template tile: off-white with
            // faint blue surveying lines; dark gray with
            // dimmed lines in dark mode (Ann 2026-12-13).
            self.backgroundColor = dark
                ? UIColor(red: 44 / 255, green: 44 / 255, blue: 48 / 255, alpha: 1)
                : UIColor(red: 252 / 255, green: 252 / 255, blue: 250 / 255, alpha: 1)
            self.gridLayer.isHidden = false
            self.gridLayer.strokeColor = (dark
                ? UIColor(red: 90 / 255, green: 120 / 255, blue: 160 / 255, alpha: 1)
                : UIColor(red: 111 / 255, green: 183 / 255, blue: 245 / 255, alpha: 1)).cgColor
        }

        // Ring and symbol wear the theme color, the
        // track a faint layer of it; gray while paused
        // (Ann 2026-12-13). Light theme colors (teal,
        // gold) wash out on the off-white tile and
        // dark ones vanish on the dark tile, so the
        // foreground is luminance-clamped against the
        // tile; saturated mid tones (purple, red,
        // blue, pink) pass through untouched.
        let foreground: UIColor
        let track: UIColor
        switch self.state
        {
        case .paused:
            foreground = .systemGray
            // Over a dimmed icon the track needs the
            // dark-tile weight in either appearance.
            track = (dark || self.isOverIcon)
                ? UIColor(red: 72 / 255, green: 72 / 255, blue: 78 / 255, alpha: 1)
                : UIColor(red: 216 / 255, green: 216 / 255, blue: 222 / 255, alpha: 1)
        case .downloading, .downloaded, .progressOnly, .baseOnly:
            // Over-icon sits on a dimmed icon, so the
            // theme color is clamped as on the dark
            // tile — lifted, never darkened into it.
            foreground = Self.contrastAdjusted(theme.resolvedColor(with: self.traitCollection), darkTile: dark || self.isOverIcon)
            track = foreground.withAlphaComponent(0.30)
        }
        self.trackLayer.strokeColor = track.cgColor
        self.progressLayer.strokeColor = foreground.cgColor
        self.symbolImageView.tintColor = foreground

        let ringHidden = self.state == .baseOnly
        self.trackLayer.isHidden = ringHidden
        self.progressLayer.isHidden = ringHidden

        switch self.state
        {
        case .downloading:
            self.accessibilityLabel = "暂停下载"
            let configuration = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            self.symbolImageView.image = UIImage(systemName: "pause.fill", withConfiguration: configuration)
            self.symbolImageView.isHidden = false
        case .paused:
            self.accessibilityLabel = "继续下载"
            let configuration = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            self.symbolImageView.image = UIImage(systemName: "play.fill", withConfiguration: configuration)
            self.symbolImageView.isHidden = false
        case .downloaded:
            self.accessibilityLabel = nil
            let configuration = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
            self.symbolImageView.image = UIImage(systemName: "checkmark", withConfiguration: configuration)
            self.symbolImageView.isHidden = false
        case .progressOnly, .baseOnly:
            self.accessibilityLabel = nil
            self.symbolImageView.image = nil
            self.symbolImageView.isHidden = true
        }
    }

    /// Clamps a theme color's luminance so the ring
    /// and symbol stay readable on the tile: darken
    /// toward black on the light tile, lift toward
    /// white on the dark tile, only as far as needed.
    private static func contrastAdjusted(_ color: UIColor, darkTile: Bool) -> UIColor
    {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return color }
        func linear(_ component: CGFloat) -> CGFloat
        {
            return component <= 0.03928 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        if darkTile
        {
            // Below this the ring sinks into the dark
            // tile; blend toward white to reach it.
            let floor: CGFloat = 0.10
            guard luminance < floor else { return color }
            let lift = min(0.55, (floor - luminance) * 2.2)
            return UIColor(red: red + (1 - red) * lift,
                           green: green + (1 - green) * lift,
                           blue: blue + (1 - blue) * lift,
                           alpha: alpha)
        }
        else
        {
            // Above this the ring washes out on the
            // off-white tile; scale toward black.
            let ceiling: CGFloat = 0.34
            guard luminance > ceiling else { return color }
            let scale = sqrt(ceiling / luminance)
            return UIColor(red: red * scale, green: green * scale, blue: blue * scale, alpha: alpha)
        }
    }

    override func layoutSubviews()
    {
        super.layoutSubviews()

        // Same corner radius as the real icon
        // (AppIconImageView: 16pt on a 60pt icon), so
        // the reveal swap does not jump.
        self.layer.cornerRadius = self.bounds.width * 16 / 60

        // Apple's icon-template surveying lines: grid,
        // three concentric circles, both diagonals.
        let width = self.bounds.width
        let height = self.bounds.height
        let grid = UIBezierPath()
        for fraction in [0.155, 0.27, 0.385, 0.5, 0.615, 0.73, 0.845]
        {
            let x = width * CGFloat(fraction)
            grid.move(to: CGPoint(x: x, y: 0))
            grid.addLine(to: CGPoint(x: x, y: height))
            let y = height * CGFloat(fraction)
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: width, y: y))
        }
        let center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        for fraction in [0.425, 0.305, 0.13]
        {
            let radius = width * CGFloat(fraction)
            grid.addArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: true)
        }
        grid.move(to: .zero)
        grid.addLine(to: CGPoint(x: width, y: height))
        grid.move(to: CGPoint(x: width, y: 0))
        grid.addLine(to: CGPoint(x: 0, y: height))
        self.gridLayer.path = grid.cgPath
        self.gridLayer.frame = self.bounds

        let inset = self.bounds.width * 0.20
        let rect = self.bounds.insetBy(dx: inset, dy: inset)
        let path = UIBezierPath(ovalIn: rect)
        self.trackLayer.path = path.cgPath
        self.progressLayer.path = path.cgPath
        // Keep both layers centered on the view (via
        // bounds + position, not frame — the progress
        // layer carries a rotation transform).
        for layer in [self.trackLayer, self.progressLayer]
        {
            layer.bounds = CGRect(origin: .zero, size: self.bounds.size)
            layer.position = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        }
    }
}

extension UIImage
{
    /// Card tint sampled from the icon itself
    /// (Ann 2026-12-15: every app card takes its
    /// color from its icon, like LiveContainer's
    /// two-column cards, instead of the source's
    /// declared tint or the theme fallback).
    /// Plain average over a 16x16 downscale,
    /// skipping (near-)transparent pixels; nil
    /// when the average is too white, too black
    /// or too gray to tint a card — the caller
    /// falls back to the theme color then.
    var cardTintColor: UIColor?
    {
        guard let cgImage = self.cgImage else { return nil }
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4)
        {
            let alpha = Double(pixels[index + 3]) / 255
            guard alpha > 0.1 else { continue }
            red += Double(pixels[index]) / 255 / alpha
            green += Double(pixels[index + 1]) / 255 / alpha
            blue += Double(pixels[index + 2]) / 255 / alpha
            count += 1
        }
        guard count > 0 else { return nil }
        let color = UIColor(red: min(red / count, 1),
                            green: min(green / count, 1),
                            blue: min(blue / count, 1),
                            alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &a)
        // Min channel separates white artwork from
        // vivid color (a saturated blue has one
        // channel at 1.0 but is not "too white").
        guard min(r, g, b) < 0.92, brightness > 0.10, saturation > 0.10 else { return nil }
        return color
    }
}
