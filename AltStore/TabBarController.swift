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

        // Download ring (Ann 2026-12-19): same button
        // on the three tab roots only — named
        // explicitly so a future fourth tab does not
        // silently gain one; it hides itself when
        // nothing is downloading.
        for tab in [Tab.sources, Tab.myApps, Tab.settings]
        {
            guard let viewControllers = self.viewControllers,
                  viewControllers.indices.contains(tab.rawValue),
                  let navigationController = viewControllers[tab.rawValue] as? UINavigationController,
                  let rootViewController = navigationController.viewControllers.first
            else { continue }
            DownloadRingCenter.shared.install(on: rootViewController)
        }

        // Ann (2026-12-20): load the Apps page now,
        // even when launching onto another tab. Its
        // bookkeeping (row/pending-card ledgers, link
        // provider, failure capture) starts in
        // viewDidLoad; an install started from a
        // detail page and never visiting Apps used
        // to settle with nobody recording it — no
        // failure row, no retry. Loading the view
        // does not select the tab or run the health
        // check (that stays on appear).
        if let viewControllers = self.viewControllers,
           viewControllers.indices.contains(Tab.myApps.rawValue),
           let navigationController = viewControllers[Tab.myApps.rawValue] as? UINavigationController
        {
            navigationController.viewControllers.first?.loadViewIfNeeded()
        }

        #if !os(tvOS)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.themeColorDidChange(_:)), name: ThemeManager.themeDidChangeNotification, object: nil)
        #endif
    }
    
    @objc private func themeColorDidChange(_ notification: Notification)
    {
        self.applyThemeColor()
    }

    /// Ann's fork (2026-12-12): the mirror of LiveContainer's
    /// top-left SideStore entry — the Sources and Settings
    /// pages' top-left corners get a LiveContainer entry
    /// that switches back to the host UI. My Apps already
    /// has its own LiveContainer entry at top-left, so it
    /// is skipped to avoid a duplicate. Combined build
    /// only; standalone has no host to return to, so
    /// nothing is installed there (一码归一码). The entry
    /// sits beside the existing left button (the + on
    /// Sources, whose activity spinner keeps working
    /// untouched) and alone on Settings.
    private func installLiveContainerEntryButtons()
    {
        #if !os(tvOS)
        guard Source.isCombinedBuild else { return }

        for (index, viewController) in (self.viewControllers ?? []).enumerated()
        {
            guard index != Tab.myApps.rawValue,
                  let navigationController = viewController as? UINavigationController,
                  let rootViewController = navigationController.viewControllers.first else { continue }

            let existingItems = rootViewController.navigationItem.leftBarButtonItems ?? []
            guard !existingItems.contains(where: { $0.accessibilityIdentifier == "vaeann.liveContainerEntry" }) else { continue }

            rootViewController.navigationItem.leftBarButtonItems = existingItems + [self.makeLiveContainerEntryButton()]
        }
        #endif
    }

    private func makeLiveContainerEntryButton() -> UIBarButtonItem
    {
        // The exact same "escape" symbol the host injects
        // as the return button on My Apps (SideStoreHooks
        // in LiveContainer; Ann 2026-12-12).
        let item = UIBarButtonItem(
            image: UIImage(systemName: "escape"),
            style: .plain,
            target: self,
            action: #selector(TabBarController.liveContainerEntryTapped)
        )
        item.accessibilityIdentifier = "vaeann.liveContainerEntry"
        item.accessibilityLabel = "返回 LiveContainer"
        return item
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
        
        DownloadRingCenter.shared.dismissPanel()
        self.selectedIndex = Tab.sources.rawValue
    }

    /// Show the Apps page (Ann 2026-12-08): install progress
    /// lives on the Apps page's rows, so an install started
    /// from anywhere else jumps there — select the Apps tab
    /// and pop its stack back to the list, so the progress
    /// is visible.
    func showMyApps()
    {
        DownloadRingCenter.shared.dismissPanel()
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
        DownloadRingCenter.shared.dismissPanel()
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
        DownloadRingCenter.shared.dismissPanel()
        self.selectedIndex = Tab.myApps.rawValue
    }

    @objc func openErrorLog(_ notification: Notification)
    {
        DownloadRingCenter.shared.dismissPanel()
        self.selectedIndex = Tab.settings.rawValue
    }
}
