//
//  InstalledAppsCollectionHeaderView.swift
//  AltStore
//
//  Created by Riley Testut on 3/9/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

final class InstalledAppsCollectionHeaderView: UICollectionReusableView
{
    let textLabel: UILabel
    let button: UIButton
    /// Current anisette server status (Ann 2026-12-09,
    /// plan B): dot + name + latency after the title.
    let serverStatusLabel: UILabel
    let serverStatusSpinner: UIActivityIndicatorView
    var onServerStatusTap: (() -> Void)?
    var serverStatusLabelLeading: NSLayoutConstraint!
    
    override init(frame: CGRect)
    {
        self.textLabel = UILabel()
        self.textLabel.translatesAutoresizingMaskIntoConstraints = false
        // Section titles read as quiet group labels (small, gray),
        // not as headlines competing with the app names below them.
        self.textLabel.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        self.textLabel.textColor = .secondaryLabel
        self.textLabel.accessibilityTraits.insert(.header)
        
        self.serverStatusLabel = UILabel()
        self.serverStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        self.serverStatusLabel.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        self.serverStatusLabel.textColor = .secondaryLabel
        self.serverStatusLabel.isHidden = true
        self.serverStatusLabel.lineBreakMode = .byTruncatingTail
        self.serverStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        self.serverStatusSpinner = UIActivityIndicatorView(style: .medium)
        self.serverStatusSpinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
        self.serverStatusSpinner.translatesAutoresizingMaskIntoConstraints = false
        self.serverStatusSpinner.hidesWhenStopped = true

        self.button = UIButton(type: .system)
        self.button.translatesAutoresizingMaskIntoConstraints = false
        self.button.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .medium)
        
        super.init(frame: frame)
        
        self.addSubview(self.textLabel)
        self.addSubview(self.serverStatusLabel)
        self.addSubview(self.serverStatusSpinner)
        self.addSubview(self.button)
        
        // The label hugs the bottom of the header (with a small gap
        // to the first cell), so the header's extra height becomes
        // breathing room above the title, separating the groups.
        NSLayoutConstraint.activate([self.textLabel.leadingAnchor.constraint(equalTo: self.layoutMarginsGuide.leadingAnchor),
                                     self.textLabel.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -6)])
        
        self.serverStatusLabelLeading = self.serverStatusLabel.leadingAnchor.constraint(equalTo: self.textLabel.trailingAnchor, constant: 10)
        NSLayoutConstraint.activate([self.serverStatusLabelLeading,
                                     self.serverStatusLabel.centerYAnchor.constraint(equalTo: self.textLabel.centerYAnchor),
                                     self.serverStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: self.button.leadingAnchor, constant: -8)])

        NSLayoutConstraint.activate([self.serverStatusSpinner.leadingAnchor.constraint(equalTo: self.textLabel.trailingAnchor, constant: 10),
                                     self.serverStatusSpinner.centerYAnchor.constraint(equalTo: self.textLabel.centerYAnchor)])

        NSLayoutConstraint.activate([self.button.trailingAnchor.constraint(equalTo: self.layoutMarginsGuide.trailingAnchor),
                                     self.button.centerYAnchor.constraint(equalTo: self.textLabel.centerYAnchor),
                                     self.button.heightAnchor.constraint(equalToConstant: 24)])
        
        self.preservesSuperviewLayoutMargins = true
        self.serverStatusLabel.isUserInteractionEnabled = true
        self.serverStatusLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(serverStatusTapped)))
    }
    
    @objc private func serverStatusTapped()
    {
        self.onServerStatusTap?()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    /// Styles the button as plain text (used for the "Refresh All"
    /// action): no background fill, just the title in the theme
    /// color. The title size stays at the 13pt semibold the
    /// earlier filled-pill style used.
    func applyTextStyle()
    {
        self.button.backgroundColor = nil
        self.button.setTitleColor(.altPrimary, for: .normal)
        self.button.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        self.button.layer.cornerRadius = 0
        self.button.layer.masksToBounds = false
        self.button.contentEdgeInsets = .zero
    }
}
