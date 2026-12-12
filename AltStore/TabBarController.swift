//
//  TabBarController.swift
//  AltStore
//
//  Created by Riley Testut on 9/19/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

extension TabBarController
{
    private enum Tab: Int, CaseIterable
    {
        case sources
        case myApps
        case settings
    }
}

final class TabBarController: UITabBarController
{
    private var initialSegue: (identifier: String, sender: Any?)?

    private var _viewDidAppear = false
    
    private var sourcesViewController: SourcesViewController!
    
    required init?(coder aDecoder: NSCoder)
    {
        super.init(coder: aDecoder)
        
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.importApp(_:)), name: AppDelegate.importAppDeepLinkNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.presentSources(_:)), name: AppDelegate.addSourceDeepLinkNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.openErrorLog(_:)), name: ToastView.openErrorLogNotification, object: nil)
    }
    
    override func viewDidLoad() 
    {
        super.viewDidLoad()
        debugLog("[TabBarController] viewDidLoad()")

        // Ann's fork: app-wide attempts at the self-update offer
        // (see attemptSelfUpdateAlert below) need tab switches,
        // which only reach a delegate.
        self.delegate = self

        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.selfUpdateOfferDidBecomePossible(_:)), name: AppManager.didFetchSourceNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.selfUpdateOfferDidBecomePossible(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)

        // Ann's fork: install progress lives on the Apps
        // page's rows; MyAppsViewController tracks AppManager
        // itself, so there is nothing to start here.

        let sourcesNavigationController = self.viewControllers![Tab.sources.rawValue] as! UINavigationController
        self.sourcesViewController = sourcesNavigationController.viewControllers.first as? SourcesViewController

        // Ann's fork (2026-12-06): open on the default
        // page chosen in Settings (Display section) —
        // the raw value matches this controller's Tab
        // order; -1/absent means no preference. Deep
        // links and imports route afterwards through
        // their notifications and still win.
        if let launchTab = UserDefaults.standard.object(forKey: "vaeann.launchTab") as? Int,
           self.viewControllers?.indices.contains(launchTab) == true
        {
            self.selectedIndex = launchTab
        }

        self.applyThemeColor()
        self.installLiveContainerEntryButtons()

        #if !os(tvOS)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.themeColorDidChange(_:)), name: ThemeManager.themeDidChangeNotification, object: nil)
        #endif
    }
    
    @objc private func themeColorDidChange(_ notification: Notification)
    {
        self.applyThemeColor()
    }

    /// Ann's fork (2026-12-12): the mirror of LiveContainer's
    /// top-left SideStore entry — every tab page's top-left
    /// corner gets a LiveContainer entry that switches back
    /// to the host UI. Combined build only; standalone has
    /// no host to return to, so nothing is installed there
    /// (一码归一码). The entry sits beside the existing
    /// left button (the + on Sources / My Apps, whose
    /// activity spinner keeps working untouched) and alone
    /// on Settings.
    private func installLiveContainerEntryButtons()
    {
        #if !os(tvOS)
        guard Source.isCombinedBuild else { return }

        for case let navigationController as UINavigationController in self.viewControllers ?? []
        {
            guard let rootViewController = navigationController.viewControllers.first else { continue }

            let existingItems = rootViewController.navigationItem.leftBarButtonItems ?? []
            guard !existingItems.contains(where: { $0.accessibilityIdentifier == "vaeann.liveContainerEntry" }) else { continue }

            rootViewController.navigationItem.leftBarButtonItems = existingItems + [self.makeLiveContainerEntryButton()]
        }
        #endif
    }

    private func makeLiveContainerEntryButton() -> UIBarButtonItem
    {
        let button = UIButton(type: .system)
        button.accessibilityIdentifier = "vaeann.liveContainerEntry"
        button.accessibilityLabel = "返回 LiveContainer"
        button.addTarget(self, action: #selector(TabBarController.liveContainerEntryTapped), for: .touchUpInside)

        if let icon = Self.liveContainerHostIcon()
        {
            // The host's own icon, following the desktop
            // icon choice, rounded like an app icon.
            let resizedIcon = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
                icon.draw(in: CGRect(x: 0, y: 0, width: 24, height: 24))
            }
            button.setImage(resizedIcon.withRenderingMode(.alwaysOriginal), for: .normal)
            button.imageView?.contentMode = .scaleAspectFill
            button.imageView?.layer.cornerRadius = 24 * 0.2237
            button.imageView?.clipsToBounds = true
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        else
        {
            button.setImage(UIImage(systemName: "app.fill"), for: .normal)
        }

        let item = UIBarButtonItem(customView: button)
        item.accessibilityIdentifier = "vaeann.liveContainerEntry"
        item.accessibilityLabel = "返回 LiveContainer"
        return item
    }

    /// The host LiveContainer icon: the loose PNG bundled
    /// for the chosen desktop icon (the same copies the
    /// host card reads), falling back to the host bundle's
    /// default icon file, then the grey variant.
    private static func liveContainerHostIcon() -> UIImage?
    {
        #if !os(tvOS)
        if let name = UIApplication.shared.alternateIconName,
           let path = Bundle(for: TabBarController.self).path(forResource: name, ofType: "png")
               ?? Bundle.main.path(forResource: name, ofType: "png"),
           let icon = UIImage(contentsOfFile: path)
        {
            return icon
        }
        #endif

        for name in ["AppIcon60x60@2x", "AppIconGrey"]
        {
            if let path = Bundle.main.path(forResource: name, ofType: "png")
                ?? Bundle(for: TabBarController.self).path(forResource: name, ofType: "png"),
               let icon = UIImage(contentsOfFile: path)
            {
                return icon
            }
        }

        return nil
    }

    @objc private func liveContainerEntryTapped()
    {
        // bundle-name=ui is LiveContainer's own "launch to
        // the host UI" control URL; the guest hook switches
        // back (asking first unless the user turned the
        // switch confirmation off in LiveContainer).
        guard let url = URL(string: "livecontainer://livecontainer-launch?bundle-name=ui") else { return }
        UIApplication.shared.open(url)
    }
    
    private func applyThemeColor()
    {
        // The tab bar otherwise keeps the storyboard's fixed brand
        // purple; drive the selected-item tint and the tab badge
        // color from the user theme instead.
        self.tabBar.tintColor = .altPrimary
        
        for item in self.tabBar.items ?? []
        {
            item.badgeColor = .altPrimary
        }
    }
    
    override func viewDidAppear(_ animated: Bool)
    {
        super.viewDidAppear(animated)
        debugLog("[TabBarController] viewDidAppear() — TabBarController is now visible")
        
        _viewDidAppear = true
        
        if let (identifier, sender) = self.initialSegue
        {
            self.initialSegue = nil
            self.performSegue(withIdentifier: identifier, sender: sender)
        }

        self.attemptSelfUpdateAlert()
    }

    override func performSegue(withIdentifier identifier: String, sender: Any?)
    {
        guard _viewDidAppear else {
            self.initialSegue = (identifier, sender)
            return
        }
        
        super.performSegue(withIdentifier: identifier, sender: sender)
    }
}

extension TabBarController
{
    @objc func presentSources(_ sender: Any)
    {
        if let presentedViewController = self.presentedViewController
        {
            presentedViewController.dismiss(animated: true) {
                self.presentSources(sender)
            }
            
            return
        }
                
        if let notification = (sender as? Notification), let sourceURL = notification.userInfo?[AppDelegate.addSourceDeepLinkURLKey] as? URL
        {
            self.sourcesViewController?.deepLinkSourceURL = sourceURL
        }
        
        self.selectedIndex = Tab.sources.rawValue
    }

    /// Show the Apps page (Ann 2026-12-08): install progress
    /// lives on the Apps page's rows, so an install started
    /// from anywhere else jumps there — select the Apps tab
    /// and pop its stack back to the list, so the progress
    /// is visible.
    func showMyApps()
    {
        self.selectedIndex = Tab.myApps.rawValue

        if let navigationController = self.viewControllers?[Tab.myApps.rawValue] as? UINavigationController
        {
            navigationController.popToRootViewController(animated: true)
        }
    }
}

extension TabBarController: UITabBarControllerDelegate
{
    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController)
    {
        // Let the switch settle first — the newly selected page
        // may still be dismissing something of its own.
        DispatchQueue.main.async { [weak self] in
            self?.attemptSelfUpdateAlert()
        }
    }
}

private extension TabBarController
{
    @objc func selfUpdateOfferDidBecomePossible(_ notification: Notification)
    {
        DispatchQueue.main.async { [weak self] in
            self?.attemptSelfUpdateAlert()
        }
    }

    /// Ann's fork (2026-12-05): the self-update alert used to be
    /// offered only by the Apps page, so opening the app onto the
    /// Sources page never surfaced it. The tab bar controller now
    /// attempts the shared offer whenever an opportunity appears —
    /// first appearance, tab switches, returning to the foreground,
    /// a source fetch landing — presenting from whichever page is
    /// currently on top. An attempt made while something is
    /// presented above the tab bar is skipped without spending the
    /// once-per-launch offer.
    func attemptSelfUpdateAlert()
    {
        guard self.presentedViewController == nil,
              let navigationController = self.selectedViewController as? UINavigationController,
              let visibleViewController = navigationController.visibleViewController,
              visibleViewController.presentedViewController == nil
        else { return }

        // Jump to the Apps page so the update progress is visible
        // when the alert was shown on any page other than the
        // Apps page itself (Ann 2026-12-08).
        SelfUpdateAlert.presentAutoIfNeeded(from: visibleViewController, onUpdateStarted: { [weak self] in
            self?.showMyApps()
        })
    }

    @objc func importApp(_ notification: Notification)
    {
        self.selectedIndex = Tab.myApps.rawValue
    }

    @objc func openErrorLog(_ notification: Notification)
    {
        self.selectedIndex = Tab.settings.rawValue
    }
}
