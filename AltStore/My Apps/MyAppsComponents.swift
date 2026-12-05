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


/// Ann's fork (2026-12-06): footer of the Active Apps
/// section hosting the temporary install cards —
/// real InstalledAppCollectionViewCells standing in
/// for brand-new apps that have no row yet, stacked
/// directly below the last real row. When the Active
/// section is also the last section, the App IDs
/// footer rides below the cards so it keeps its
/// usual place at the very bottom.
final class PendingInstallsFooterView: UICollectionReusableView
{
    static let cardHeight: CGFloat = 88
    static let appIDsFooterHeight: CGFloat = 60.5

    private(set) var cardCells = [String: InstalledAppCollectionViewCell]()
    private(set) var cardOrder = [String]()

    var appIDsFooterView: InstalledAppsCollectionFooterView?
    {
        didSet
        {
            if oldValue !== self.appIDsFooterView
            {
                oldValue?.removeFromSuperview()
                if let appIDsFooterView = self.appIDsFooterView
                {
                    self.addSubview(appIDsFooterView)
                }
                self.setNeedsLayout()
            }
        }
    }

    func setCardIDs(_ bundleIDs: [String], makeCell: (String) -> InstalledAppCollectionViewCell)
    {
        for (bundleID, cell) in self.cardCells where !bundleIDs.contains(bundleID)
        {
            cell.removeFromSuperview()
            self.cardCells[bundleID] = nil
        }
        for bundleID in bundleIDs where self.cardCells[bundleID] == nil
        {
            let cell = makeCell(bundleID)
            self.cardCells[bundleID] = cell
            self.addSubview(cell)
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
            guard let cell = self.cardCells[bundleID] else { continue }
            cell.frame = CGRect(x: 0, y: y, width: self.bounds.width, height: Self.cardHeight)
            y += Self.cardHeight
        }
        if let appIDsFooterView = self.appIDsFooterView
        {
            appIDsFooterView.frame = CGRect(x: 0, y: y, width: self.bounds.width, height: Self.appIDsFooterHeight)
        }
    }

    override func prepareForReuse()
    {
        super.prepareForReuse()

        for cell in self.cardCells.values
        {
            cell.removeFromSuperview()
        }
        self.cardCells = [:]
        self.cardOrder = []
        self.appIDsFooterView = nil
    }
}
