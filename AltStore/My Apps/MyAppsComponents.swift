//
//  MyAppsComponents.swift
//  AltStore
//
//  Created by Riley Testut on 7/17/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

final class InstalledAppCollectionViewCell: UICollectionViewCell
{
    var bundleIdentifier: String?
    private(set) var deactivateBadge: UIView?
    private(set) var updateMarkerView: UIStackView?
    private(set) var updateMarkerLabel: UILabel?

    @IBOutlet var bannerView: AppBannerView!

    override func awakeFromNib()
    {
        super.awakeFromNib()

        self.contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.contentView.preservesSuperviewLayoutMargins = true

        // Ann's fork: inline update marker (red dot + "可更新到
        // X.Y.Z") sitting right after the app name. Replaces the
        // update cards that used to live in their own section —
        // other apps are now marked on their own rows, and the
        // update itself happens on the app's detail page.
        let updateDot = UIView()
        updateDot.translatesAutoresizingMaskIntoConstraints = false
        updateDot.backgroundColor = .systemRed
        updateDot.layer.cornerRadius = 4
        NSLayoutConstraint.activate([
            updateDot.widthAnchor.constraint(equalToConstant: 8),
            updateDot.heightAnchor.constraint(equalToConstant: 8)
        ])

        let updateLabel = UILabel()
        updateLabel.font = UIFont.systemFont(ofSize: 11)
        updateLabel.textColor = .secondaryLabel
        updateLabel.lineBreakMode = .byTruncatingTail

        let updateMarker = UIStackView(arrangedSubviews: [updateDot, updateLabel])
        updateMarker.translatesAutoresizingMaskIntoConstraints = false
        updateMarker.axis = .horizontal
        updateMarker.alignment = .center
        updateMarker.spacing = 4
        updateMarker.isHidden = true
        self.addSubview(updateMarker)

        NSLayoutConstraint.activate([
            updateMarker.leadingAnchor.constraint(equalTo: self.bannerView.titleLabel.trailingAnchor, constant: 6),
            updateMarker.centerYAnchor.constraint(equalTo: self.bannerView.titleLabel.centerYAnchor),
            updateMarker.trailingAnchor.constraint(lessThanOrEqualTo: self.bannerView.button.leadingAnchor, constant: -8)
        ])

        self.updateMarkerView = updateMarker
        self.updateMarkerLabel = updateLabel
        
        let deactivateBadge = UIView()
        deactivateBadge.translatesAutoresizingMaskIntoConstraints = false
        deactivateBadge.isHidden = true
        self.addSubview(deactivateBadge)
        
        // Solid background to make the X opaque white.
        let backgroundView = UIView()
        backgroundView.translatesAutoresizingMaskIntoConstraints = false
        backgroundView.backgroundColor = .white
        deactivateBadge.addSubview(backgroundView)
                    
        let badgeView = UIImageView(image: UIImage(systemName: "xmark.circle.fill"))
        badgeView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(scale: .large)
        badgeView.tintColor = .systemRed
        deactivateBadge.addSubview(badgeView, pinningEdgesWith: .zero)
        
        NSLayoutConstraint.activate([
            deactivateBadge.centerXAnchor.constraint(equalTo: self.bannerView.iconImageView.trailingAnchor),
            deactivateBadge.centerYAnchor.constraint(equalTo: self.bannerView.iconImageView.topAnchor),
            
            backgroundView.centerXAnchor.constraint(equalTo: badgeView.centerXAnchor),
            backgroundView.centerYAnchor.constraint(equalTo: badgeView.centerYAnchor),
            backgroundView.widthAnchor.constraint(equalTo: badgeView.widthAnchor, multiplier: 0.5),
            backgroundView.heightAnchor.constraint(equalTo: badgeView.heightAnchor, multiplier: 0.5)
        ])
        
        self.deactivateBadge = deactivateBadge
    }
    
    override func prepareForReuse() {
        super.prepareForReuse()
        self.bannerView?.pillActionHandler = nil
        self.bannerView?.button?.resetDisplayState()
        self.setUpdateMarker(version: nil)
    }

    /// Shows or hides the inline update marker. Pass the new
    /// version's display string, or nil for no marker.
    func setUpdateMarker(version: String?)
    {
        if let version
        {
            // Chinese literal on purpose: no translation-table
            // entry, and Chinese passes through unchanged.
            self.updateMarkerLabel?.text = "可更新到 \(version)"
            self.updateMarkerView?.isHidden = false
        }
        else
        {
            self.updateMarkerLabel?.text = nil
            self.updateMarkerView?.isHidden = true
        }
    }
}

final class InstalledAppsCollectionFooterView: UICollectionReusableView
{
    @IBOutlet var textLabel: UILabel!
    @IBOutlet var button: UIButton!
}

final class NoUpdatesCollectionViewCell: UICollectionViewCell
{
    @IBOutlet var blurView: UIVisualEffectView!
    @IBOutlet var textLabel: UILabel!
    @IBOutlet var button: UIButton!
    
    override func awakeFromNib()
    {
        super.awakeFromNib()
        
        self.contentView.preservesSuperviewLayoutMargins = true
        
        let font = self.textLabel.font ?? UIFont.systemFont(ofSize: 17)
        let configuration = UIImage.SymbolConfiguration(font: font)
        let image = UIImage(systemName: "ellipsis.circle", withConfiguration: configuration)
        
        self.button.setTitle("", for: .normal)
        self.button.setImage(image, for: .normal)
    }
}


/// Ann's fork (2026-12-06): one temporary install
/// card — a plain container holding a real
/// AppBannerView, laid out exactly as the banner sits
/// inside a real app cell (pinned to the container's
/// horizontal margins, full height). The first build
/// dequeued real cells and the real App IDs footer
/// and embedded them here; a dequeued view must be
/// returned to the collection view, and embedding
/// them crashed the app on its first fresh install —
/// so the card now builds its banner directly (the
/// banner is a NibView and loads its own interface,
/// the very same one the cells carry).
final class PendingInstallCardView: UIView
{
    var bundleIdentifier: String?
    let bannerView = AppBannerView()

    override init(frame: CGRect)
    {
        super.init(frame: frame)

        self.preservesSuperviewLayoutMargins = true

        self.bannerView.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.bannerView)
        NSLayoutConstraint.activate([
            self.bannerView.leadingAnchor.constraint(equalTo: self.layoutMarginsGuide.leadingAnchor),
            self.bannerView.trailingAnchor.constraint(equalTo: self.layoutMarginsGuide.trailingAnchor),
            self.bannerView.topAnchor.constraint(equalTo: self.topAnchor),
            self.bannerView.bottomAnchor.constraint(equalTo: self.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Ann's fork (2026-12-06): footer of the Active Apps
/// section hosting the temporary install cards,
/// stacked directly below the last real row. When
/// the Active section is also the last section, an
/// App IDs strip rides below the cards so it keeps
/// its usual place at the very bottom — replicated
/// with plain views (same count text from the view
/// controller, button firing the same segue), for
/// the dequeue reason given above.
final class PendingInstallsFooterView: UICollectionReusableView
{
    static let cardHeight: CGFloat = 88
    static let appIDsFooterHeight: CGFloat = 60.5

    private(set) var cardViews = [String: PendingInstallCardView]()
    private(set) var cardOrder = [String]()

    let appIDsStripView = UIView()
    let appIDsLabel = UILabel()
    let appIDsButton = UIButton(type: .system)
    var showsAppIDsStrip = false
    {
        didSet { self.setNeedsLayout() }
    }
    var onAppIDsButtonTapped: (() -> Void)?

    override init(frame: CGRect)
    {
        super.init(frame: frame)

        self.appIDsLabel.font = .systemFont(ofSize: 17)
        self.appIDsLabel.textAlignment = .center
        self.appIDsStripView.addSubview(self.appIDsLabel)

        self.appIDsButton.titleLabel?.font = .systemFont(ofSize: 16)
        self.appIDsButton.setTitle(NSLocalizedString("View App IDs", comment: ""), for: .normal)
        self.appIDsButton.addTarget(self, action: #selector(PendingInstallsFooterView.appIDsButtonTapped), for: .touchUpInside)
        self.appIDsStripView.addSubview(self.appIDsButton)

        self.addSubview(self.appIDsStripView)
    }

    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func appIDsButtonTapped()
    {
        self.onAppIDsButtonTapped?()
    }

    func setCardIDs(_ bundleIDs: [String], makeCard: (String) -> PendingInstallCardView)
    {
        for (bundleID, card) in self.cardViews where !bundleIDs.contains(bundleID)
        {
            card.removeFromSuperview()
            self.cardViews[bundleID] = nil
        }
        for bundleID in bundleIDs where self.cardViews[bundleID] == nil
        {
            let card = makeCard(bundleID)
            self.cardViews[bundleID] = card
            self.addSubview(card)
        }
        self.cardOrder = bundleIDs
        self.setNeedsLayout()
    }

    override func layoutSubviews()
    {
        super.layoutSubviews()

        var y: CGFloat = 0
        for bundleID in self.cardOrder
        {
            guard let card = self.cardViews[bundleID] else { continue }
            card.frame = CGRect(x: 0, y: y, width: self.bounds.width, height: Self.cardHeight)
            y += Self.cardHeight
        }

        self.appIDsStripView.isHidden = !self.showsAppIDsStrip
        if self.showsAppIDsStrip
        {
            self.appIDsStripView.frame = CGRect(x: 0, y: y, width: self.bounds.width, height: Self.appIDsFooterHeight)
            self.appIDsLabel.frame = CGRect(x: 0, y: 4, width: self.bounds.width, height: 20.5)
            self.appIDsButton.frame = CGRect(x: 0, y: 24.5, width: self.bounds.width, height: 32)
        }
    }

    override func prepareForReuse()
    {
        super.prepareForReuse()

        for card in self.cardViews.values
        {
            card.removeFromSuperview()
        }
        self.cardViews = [:]
        self.cardOrder = []
        self.showsAppIDsStrip = false
        self.onAppIDsButtonTapped = nil
    }
}
