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

    /// The legacy (storyboard) settings root, kept so the SwiftUI pilot
    /// page can be swapped back out without reloading the storyboard.
    private var legacySettingsRootViewController: UIViewController?
    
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

        // Ann's fork: start the floating install-progress card;
        // it watches AppManager from here on and shows itself
        // over whichever page is up whenever a job runs.
        InstallProgressOverlay.shared.start()
        
        let sourcesNavigationController = self.viewControllers![Tab.sources.rawValue] as! UINavigationController
        self.sourcesViewController = sourcesNavigationController.viewControllers.first as? SourcesViewController

        self.applySettingsTabPreference()
        
        self.applyThemeColor()
        
        #if !os(tvOS)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.themeColorDidChange(_:)), name: ThemeManager.themeDidChangeNotification, object: nil)
        #endif
    }
    
    @objc private func themeColorDidChange(_ notification: Notification)
    {
        self.applyThemeColor()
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
    /// Installs the settings tab's root page according to the
    /// `useSwiftUISettings` preference: the SwiftUI pilot page when on,
    /// the legacy storyboard page when off. The navigation controller
    /// (and with it the tab bar item) is left untouched either way.
    func applySettingsTabPreference()
    {
        guard let settingsNavigationController = self.viewControllers?[Tab.settings.rawValue] as? UINavigationController else { return }

        if UserDefaults.standard.useSwiftUISettings
        {
            guard !(settingsNavigationController.viewControllers.first is SettingsHostingController) else { return }

            if self.legacySettingsRootViewController == nil
            {
                self.legacySettingsRootViewController = settingsNavigationController.viewControllers.first
            }

            let hostingController = SettingsHostingController()
            settingsNavigationController.setViewControllers([hostingController], animated: false)
        }
        else if settingsNavigationController.viewControllers.first is SettingsHostingController
        {
            let legacyRoot = self.legacySettingsRootViewController
                ?? (UIStoryboard(name: "Settings", bundle: nil).instantiateInitialViewController() as? UINavigationController)?.viewControllers.first
            if let legacyRoot
            {
                settingsNavigationController.setViewControllers([legacyRoot], animated: false)
            }
        }
    }

    /// Re-applies the settings tab preference on the live tab bar
    /// controller, if one is on screen. Called when the preference is
    /// toggled from either settings page; if no tab bar controller is
    /// found, the preference simply takes effect on next launch.
    static func refreshSettingsTabFromPreference()
    {
        for scene in UIApplication.shared.connectedScenes
        {
            guard let windowScene = scene as? UIWindowScene else { continue }

            for window in windowScene.windows
            {
                if let tabBarController = window.rootViewController as? TabBarController
                {
                    tabBarController.applySettingsTabPreference()
                    return
                }

                if let tabBarController = window.rootViewController?.children.first(where: { $0 is TabBarController }) as? TabBarController
                {
                    tabBarController.applySettingsTabPreference()
                    return
                }
            }
        }
    }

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

        SelfUpdateAlert.presentAutoIfNeeded(from: visibleViewController)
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
