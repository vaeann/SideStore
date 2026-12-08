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
    private var autoRefreshToast: ToastView?
    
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

        // Ann's fork (2026-12-08): SS-side copy of the silent
        // auto-refresh pill (see AutoRefreshPill) — live when a
        // result lands while SS is foreground, replayed on open
        // when it landed within the last 5 minutes.
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.autoRefreshPillDidRecord(_:)), name: AutoRefreshPill.notificationName, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.autoRefreshPillDidRecord(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)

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
        self.showAutoRefreshPillIfPending()
    }

    @objc private func autoRefreshPillDidRecord(_ notification: Notification)
    {
        DispatchQueue.main.async { [weak self] in
            self?.showAutoRefreshPillIfPending()
        }
    }

    private func showAutoRefreshPillIfPending()
    {
        // Only claim the pill when it will actually be seen:
        // SS foreground, tab interface on screen, nothing modal
        // covering it. Otherwise it stays pending for replay.
        guard UIApplication.shared.applicationState == .active,
              self.view.window != nil,
              self.presentedViewController == nil,
              let pill = AutoRefreshPill.pendingPill()
        else { return }

        AutoRefreshPill.markShown()
        self.autoRefreshToast?.dismiss()

        let toastView = ToastView(text: pill.message, detailText: nil)
        toastView.pillStyle = true
        toastView.presentationEdge = .top
        toastView.edgeOffset = UIOffset(horizontal: 15, vertical: 8)
        switch pill.kind
        {
        case "success": toastView.backgroundColor = .systemGreen
        case "warning": toastView.backgroundColor = .systemOrange
        default: toastView.backgroundColor = .systemRed
        }
        toastView.addTarget(self, action: #selector(TabBarController.dismissAutoRefreshToast), for: .touchUpInside)
        self.autoRefreshToast = toastView
        toastView.show(in: self.view, duration: pill.persistent ? 0 : 3)
    }

    @objc private func dismissAutoRefreshToast()
    {
        self.autoRefreshToast?.dismiss()
        self.autoRefreshToast = nil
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
