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
    private var percentRollTimer: Timer?
    private var savedButtonLabelColor: UIColor?
    private(set) var isShowingRowProgress = false

    // Pending install card's icon placeholder (Ann's
    // fork, 2026-12-06); the API lives with the row
    // progress extension below.
    private var installIconPlaceholderView: InstallIconPlaceholderView?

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
        
        self.sourceIconImageView.style = .circular
        self.sourceIconImageView.isHidden = true
        
        self.layoutMargins = self.stackView.layoutMargins
        self.insetsLayoutMarginsFromSafeArea = false
        
        self.stackView.isLayoutMarginsRelativeArrangement = true
        self.stackView.preservesSuperviewLayoutMargins = true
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
        // Clamp so a weight-sum slip can never display over 100%.
        let fraction = min(max(fraction, 0), 1)
        // Crossfade the label/pill on entry (Ann
        // 2026-12-09): the card stays put, only the
        // expiry label and day pill trade for the
        // stage text and percentage.
        let entering = !self.isShowingRowProgress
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
        if abs(targetWidth - (self.progressFillWidthConstraint?.constant ?? 0)) < 0.5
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

        self.button.isIndicatingActivity = false
        self.button.progress = nil
        // Roll the number instead of snapping it (Ann
        // 2026-12-09), in step with the fill glide.
        self.rollPercent(to: fraction * 100)
    }

    private func rollPercent(to target: Double)
    {
        percentRollTimer?.invalidate()
        let start = displayedPercent
        guard abs(target - start) > 0.5 else
        {
            displayedPercent = target
            self.button.setTitle("\(Int(target.rounded()))%", for: .normal)
            return
        }
        let startTime = Date()
        percentRollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let elapsed = Date().timeIntervalSince(startTime)
            let t = min(elapsed / 0.3, 1)
            let eased = 1 - pow(1 - t, 3)
            self.displayedPercent = start + (target - start) * eased
            self.button.setTitle("\(Int(self.displayedPercent.rounded()))%", for: .normal)
            if t >= 1 { timer.invalidate() }
        }
    }

    func showRowProgressFailure(text: String)
    {
        self.isShowingRowProgress = true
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
        self.button.setTitle("✗", for: .normal)
    }

    /// Hides the fill and hands the label/pill back to the
    /// normal configure path, which re-sets their text and
    /// colors on the next cell configuration.
    func resetRowProgress()
    {
        let leaving = self.isShowingRowProgress
        self.isShowingRowProgress = false
        if leaving
        {
            // Crossfade back to the expiry label/day
            // pill the configure path re-sets next.
            UIView.transition(with: self.buttonLabel, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {}
            UIView.transition(with: self.button, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {}
        }
        self.progressFraction = 0
        self.displayedPercent = 0
        self.percentRollTimer?.invalidate()
        self.percentRollTimer = nil
        self.progressFillView?.layer.removeAllAnimations()
        self.progressFillView?.isHidden = true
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
    // icon frame carries this placeholder — an
    // App Store-style progress ring with a download
    // arrow — pinned exactly over the icon image view,
    // so the real icon later fades in without anything
    // moving.

    func showInstallIconPlaceholder(progress: Double, tintColor: UIColor, usesDownloadArrowSymbol: Bool = false)
    {
        let placeholder: InstallIconPlaceholderView
        if let existing = self.installIconPlaceholderView
        {
            placeholder = existing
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
        }
        placeholder.tintColor = tintColor
        placeholder.usesDownloadArrowSymbol = usesDownloadArrowSymbol
        placeholder.progress = min(max(progress, 0), 1)
        placeholder.isHidden = false
    }

    func hideInstallIconPlaceholder()
    {
        self.installIconPlaceholderView?.isHidden = true
    }

    private func rowProgressFillView() -> UIView
    {
        if let progressFillView = self.progressFillView
        {
            return progressFillView
        }

        let fill = UIView()
        fill.isHidden = true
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
        self.subtitleLabel.textColor = tintColor
        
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
            self.backgroundEffectView.backgroundColor = tintColor?.withAlphaComponent(0.5)
            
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


/// Ann's fork (2026-12-06): the placeholder shown in a
/// pending install card's icon frame until the real
/// icon exists — a circular progress ring around a
/// download arrow, in the shape of an app icon.
final class InstallIconPlaceholderView: UIView
{
    var progress: Double = 0
    {
        didSet {
            // Ann's fork (2026-12-06): glide the ring to
            // each new value from wherever it currently
            // renders, instead of snapping step to step.
            let target = CGFloat(max(0, min(1, self.progress)))
            let current = (self.progressLayer.presentation() as? CAShapeLayer)?.strokeEnd ?? self.progressLayer.strokeEnd
            self.progressLayer.strokeEnd = target
            if abs(target - current) > 0.001
            {
                let animation = CABasicAnimation(keyPath: "strokeEnd")
                animation.fromValue = current
                animation.toValue = target
                animation.duration = 0.3
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.progressLayer.add(animation, forKey: "strokeEnd")
            }
        }
    }

    override var tintColor: UIColor!
    {
        didSet { self.progressLayer.strokeColor = self.tintColor.cgColor }
    }

    /// Link downloads (Ann 2026-12-12): the whole
    /// placeholder is one download-arrow symbol
    /// (arrow.down.circle) instead of the progress
    /// ring — the card's fill and percent already
    /// carry the download progress.
    var usesDownloadArrowSymbol = false
    {
        didSet { self.updateArrowStyle() }
    }

    private func updateArrowStyle()
    {
        self.trackLayer.isHidden = self.usesDownloadArrowSymbol
        self.progressLayer.isHidden = self.usesDownloadArrowSymbol
        let configuration = UIImage.SymbolConfiguration(pointSize: self.usesDownloadArrowSymbol ? 36 : 17, weight: .semibold)
        self.arrowImageView.image = UIImage(systemName: self.usesDownloadArrowSymbol ? "arrow.down.circle" : "arrow.down", withConfiguration: configuration)
        self.arrowImageView.tintColor = self.usesDownloadArrowSymbol ? self.tintColor : .secondaryLabel
    }

    private let trackLayer = CAShapeLayer()
    private let progressLayer = CAShapeLayer()
    private let arrowImageView = UIImageView()

    override init(frame: CGRect)
    {
        super.init(frame: frame)

        self.backgroundColor = .tertiarySystemFill
        self.clipsToBounds = true

        for layer in [self.trackLayer, self.progressLayer]
        {
            layer.fillColor = nil
            layer.lineWidth = 3
            layer.lineCap = .round
            self.layer.addSublayer(layer)
        }
        self.trackLayer.strokeColor = UIColor.systemGray4.cgColor
        self.progressLayer.strokeColor = self.tintColor.cgColor
        self.progressLayer.strokeEnd = 0
        // Start the arc at the top.
        self.progressLayer.transform = CATransform3DMakeRotation(-.pi / 2, 0, 0, 1)

        let configuration = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        self.arrowImageView.image = UIImage(systemName: "arrow.down", withConfiguration: configuration)
        self.arrowImageView.tintColor = .secondaryLabel
        self.arrowImageView.contentMode = .center
        self.arrowImageView.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.arrowImageView)
        NSLayoutConstraint.activate([
            self.arrowImageView.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.arrowImageView.centerYAnchor.constraint(equalTo: self.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews()
    {
        super.layoutSubviews()

        self.layer.cornerRadius = self.bounds.width * 0.225
        let inset = self.bounds.width * 0.17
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
