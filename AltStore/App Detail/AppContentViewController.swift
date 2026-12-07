//
//  AppContentViewController.swift
//  AltStore
//
//  Created by Riley Testut on 7/22/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

import Nuke

extension AppContentViewController
{
    private enum Row: Int, CaseIterable
    {
        case subtitle
        case screenshots
        case description
        case versionDescription
        #if !os(tvOS)
        case stableVersion
        #endif
        case permissions
    }
}

final class AppContentViewController: UITableViewController
{
    var app: StoreApp!
    
//     private lazy var screenshotsDataSource = self.makeScreenshotsDataSource()
    private lazy var dateFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .none
        return dateFormatter
    }()
    
    private lazy var byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        return formatter
    }()
    
    @IBOutlet private var subtitleLabel: UILabel!
//    @IBOutlet private var descriptionTextView: CollapsingTextView!
    @IBOutlet private var descriptionTextView: CollapsingMarkdownView!
//    @IBOutlet private var versionDescriptionTextView: CollapsingTextView!
    @IBOutlet private var versionDescriptionTextView: CollapsingMarkdownView!
    @IBOutlet private var versionLabel: UILabel!
    @IBOutlet private var versionDateLabel: UILabel!
    @IBOutlet private var sizeLabel: UILabel!

    // Ann's fork: the stable-version row's right-hand version text.
    // Optional on purpose: the tvOS storyboard has no such row, so
    // the outlet is never connected there.
    @IBOutlet private var stableVersionDetailLabel: UILabel?
    
    @IBOutlet private(set) var appScreenshotsViewController: AppScreenshotsViewController!
    @IBOutlet private var appScreenshotsHeightConstraint: NSLayoutConstraint!

    // Ann's fork (strategy B): the screenshots area is shown only
    // once at least one screenshot has actually loaded AND is not
    // a solid-color placeholder (upstream's combo screenshot is a
    // pure black PNG). Until the check resolves, the row stays
    // collapsed so no blank strip ever appears.
    private enum ScreenshotsVisibility { case checking, visible, hidden }
    private var screenshotsVisibility: ScreenshotsVisibility = .checking
    
    @IBOutlet private(set) var appDetailCollectionViewController: AppDetailCollectionViewController!
    @IBOutlet private var appDetailCollectionViewHeightConstraint: NSLayoutConstraint!
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        self.tableView.contentInset.bottom = 20
        
        self.subtitleLabel.text = self.app.subtitle
        let desc = self.app.localizedDescription
        self.descriptionTextView.text = desc
        
        if let version = self.app.latestAvailableVersion {
            self.versionDescriptionTextView.text = version.localizedDescription ?? "nil"
            self.versionLabel.text = String(format: NSLocalizedString("Version %@", comment: ""), version.localizedVersion)
            self.versionDateLabel.text = Date().relativeDateString(since: version.date)
            self.sizeLabel.text = ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file)
        } else {
            self.versionDescriptionTextView.text = "nil"
            self.versionLabel.text = nil
            self.versionDateLabel.text = nil
            self.sizeLabel.text = ByteCountFormatter.string(fromByteCount: 0, countStyle: .file)
        }

        #if !os(tvOS)
        // Ann's fork: the stable-version row shows the latest
        // promoted stable version. It only ever appears for
        // installed apps (see heightForRowAt); a fresh install
        // always takes the selected track's latest, so there is
        // nothing to pick until the app is on the phone.
        if self.app.installedApp != nil,
           let latestStable = self.app.stableReleases.first(where: { $0.isSupported })
        {
            self.stableVersionDetailLabel?.text = latestStable.version
        }
        #endif
        
        self.descriptionTextView.maximumNumberOfLines = 5
        self.versionDescriptionTextView.maximumNumberOfLines = 5
        
        self.descriptionTextView.toggleButton.addTarget(self, action: #selector(AppContentViewController.toggleCollapsingSection(_:)), for: .primaryActionTriggered)
        self.versionDescriptionTextView.toggleButton.addTarget(self, action: #selector(AppContentViewController.toggleCollapsingSection(_:)), for: .primaryActionTriggered)

        self.checkScreenshotsVisibility()
    }

    private func checkScreenshotsVisibility()
    {
        // Extract URLs here, on the main thread: the screenshots
        // are managed objects and must not be touched from the
        // background tasks below.
        let imageURLs = self.app.preferredScreenshots().map { $0.imageURL }
        guard !imageURLs.isEmpty else {
            self.screenshotsVisibility = .hidden
            return
        }

        Task { [weak self] in
            var resolvedCount = 0
            await withTaskGroup(of: Bool.self) { group in
                for imageURL in imageURLs {
                    group.addTask {
                        guard let image = try? await ImagePipeline.shared.image(for: imageURL) else { return false }
                        return !image.isSolidColorImage
                    }
                }
                for await isDisplayable in group {
                    resolvedCount += 1
                    if isDisplayable {
                        await MainActor.run { [weak self] in
                            guard let self, self.screenshotsVisibility == .checking else { return }
                            self.screenshotsVisibility = .visible
                            UIView.performWithoutAnimation {
                                self.tableView.reloadRows(at: [IndexPath(row: Row.screenshots.rawValue, section: 0)], with: .none)
                            }
                        }
                        group.cancelAll()
                        return
                    }
                    if resolvedCount == imageURLs.count {
                        await MainActor.run { [weak self] in
                            self?.screenshotsVisibility = .hidden
                        }
                    }
                }
            }
        }
    }
    
    override func viewDidLayoutSubviews()
    {
        super.viewDidLayoutSubviews()
        
        var needsTableViewUpdate = false
        
        let screenshotsHeight = self.appScreenshotsViewController.collectionView.contentSize.height
        if self.appScreenshotsHeightConstraint.constant != screenshotsHeight && screenshotsHeight > 0
        {
            self.appScreenshotsHeightConstraint.constant = screenshotsHeight
            needsTableViewUpdate = true
        }
        
        let permissionsHeight = self.appDetailCollectionViewController.collectionView.contentSize.height
        if self.appDetailCollectionViewHeightConstraint.constant != permissionsHeight && permissionsHeight > 0
        {
            self.appDetailCollectionViewHeightConstraint.constant = permissionsHeight
            needsTableViewUpdate = true
        }
        
        if needsTableViewUpdate
        {
            UIView.performWithoutAnimation {
                // Update row height without animation.
                self.tableView.beginUpdates()
                self.tableView.endUpdates()
            }
        }
    }
}

private extension AppContentViewController
{
    @IBSegueAction
    func makeAppScreenshotsViewController(_ coder: NSCoder, sender: Any?) -> UIViewController?
    {
        let appScreenshotsViewController = AppScreenshotsViewController(app: self.app, coder: coder)
        self.appScreenshotsViewController = appScreenshotsViewController
        return appScreenshotsViewController
    }
    
    func makePermissionsDataSource() -> ArrayCollectionViewDataSource<AppPermission>
    {        
        let dataSource = ArrayCollectionViewDataSource(items: Array(self.app.permissions))
        dataSource.cellConfigurationHandler = { (cell, permission, indexPath) in
            let cell = cell as! PermissionCollectionViewCell
            // cell.button.setImage(permission.type.icon, for: .normal)
            // cell.button.tintColor = .label
            // cell.textLabel.text = permission.type.localizedShortName ?? permission.type.localizedName
            
            let icon = UIImage(systemName: permission.symbolName ?? "lock")
            cell.button.setImage(icon, for: .normal)
            
            cell.textLabel.text = permission.localizedDisplayName
        }
        
        return dataSource
    }
    
    @IBSegueAction
    func makeAppDetailCollectionViewController(_ coder: NSCoder, sender: Any?) -> UIViewController?
    {
        let appDetailViewController = AppDetailCollectionViewController(app: self.app, coder: coder)
        self.appDetailCollectionViewController = appDetailViewController
        return appDetailViewController
    }
}

private extension AppContentViewController
{
    @objc func toggleCollapsingSection(_ sender: UIButton)
    {
        let indexPath: IndexPath
        
        switch sender
        {
        case self.descriptionTextView.toggleButton:
            indexPath = IndexPath(row: Row.description.rawValue, section: 0)
            
        case self.versionDescriptionTextView.toggleButton:
            indexPath = IndexPath(row: Row.versionDescription.rawValue, section: 0)

        default: return
        }
        
        // Disable animations to prevent some potentially strange ones.
        UIView.performWithoutAnimation {
            self.tableView.reloadRows(at: [indexPath], with: .none)
        }
    }
}

extension AppContentViewController
{
    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath)
    {
        cell.tintColor = self.app.tintColor
    }
    
    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat
    {
        switch Row.allCases[indexPath.row]
        {
        case .screenshots:
            guard self.screenshotsVisibility == .visible else { return 0.0 }
            return UITableView.automaticDimension
            
        case .permissions:
            guard !self.app.permissions.isEmpty else { return 0.0 }
            return UITableView.automaticDimension

        #if !os(tvOS)
        case .stableVersion:
            // Ann's fork: only installed apps with a stable release
            // to offer get the row; everyone else sees no row at all.
            guard self.app.installedApp != nil,
                  !self.app.stableReleases.filter({ $0.isSupported }).isEmpty
            else { return 0.0 }
            return super.tableView(tableView, heightForRowAt: indexPath)
        #endif
            
        default:
            return super.tableView(tableView, heightForRowAt: indexPath)
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath)
    {
        tableView.deselectRow(at: indexPath, animated: true)

        #if !os(tvOS)
        // Ann's fork: the stable-version row opens the picker for
        // the installed app. Every other row ignores taps.
        guard Row.allCases[indexPath.row] == .stableVersion,
              let installedApp = self.app.installedApp
        else { return }

        StableVersionPicker.present(for: installedApp, from: self)
        #endif
    }
}

private extension UIImage
{
    /// Whether the image is (nearly) a single flat color — e.g.
    /// the pure-black placeholder PNG upstream ships as the
    /// combo's screenshot. Downsamples to 16×16 and checks that
    /// every sampled pixel stays within a small tolerance of the
    /// average color. Real screenshots always contain text or
    /// artwork that breaks the tolerance somewhere.
    var isSolidColorImage: Bool
    {
        guard let cgImage = self.cgImage else { return false }

        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels,
                                      width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        let count = side * side
        var sumR = 0, sumG = 0, sumB = 0
        for i in stride(from: 0, to: pixels.count, by: 4)
        {
            sumR += Int(pixels[i]); sumG += Int(pixels[i + 1]); sumB += Int(pixels[i + 2])
        }
        let avgR = sumR / count, avgG = sumG / count, avgB = sumB / count

        let tolerance = 8
        for i in stride(from: 0, to: pixels.count, by: 4)
        {
            if abs(Int(pixels[i]) - avgR) > tolerance ||
               abs(Int(pixels[i + 1]) - avgG) > tolerance ||
               abs(Int(pixels[i + 2]) - avgB) > tolerance
            {
                return false
            }
        }
        return true
    }
}
