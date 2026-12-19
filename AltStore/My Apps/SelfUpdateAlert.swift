//
//  SelfUpdateAlert.swift
//  AltStore
//
//  Ann's fork: the "new version available" alert for the host
//  app itself — standalone SideStore, or the LiveContainer +
//  SideStore combo when running as its guest. Which entry is
//  "itself" is not hard-coded: it is whatever
//  InstalledApp.fetchAltStore finds via
//  Bundle.Info.appbundleIdentifier (the LiveContainer hooks
//  retarget that identifier at the host app), the same entry
//  the old update card treated as the app's own.
//
//  Replaces the update card that used to sit at the top of the
//  Apps page. Presented from two places: the Apps page (once
//  per launch, when an update is already known) and Settings ›
//  Check for Updates (on demand). A system alert has no public
//  API for embedding the app icon, so the app name in the
//  message carries the identity instead.
//

@preconcurrency import UIKit

enum SelfUpdateAlert
{
    /// Presents the alert for an installed app with a pending,
    /// non-ignored update. Returns false (and presents nothing)
    /// when the app has no offerable update. `onFinish` runs
    /// after any action so callers can refresh badges/dots.
    /// `onUpdateStarted` runs right after the user picks
    /// "Update Now" and the update has been kicked off.
    /// Settings › Check for Updates uses it to jump to the
    /// Apps page (TabBarController.showMyApps) so the
    /// update's progress is visible; the progress itself
    /// surfaces on the app's own row on the Apps page
    /// (MyAppsViewController watches AppManager).
    @discardableResult
    static func present(for installedApp: InstalledApp, from presenter: UIViewController, onUpdateStarted: (() -> Void)? = nil, onFinish: @escaping () -> Void) -> Bool
    {
        guard installedApp.hasUpdate,
              let storeApp = installedApp.storeApp,
              let latestVersion = storeApp.latestSupportedVersion,
              let message = installedApp.updateAlertMessage()
        else { return false }

        // Chinese literals on purpose (same call as the settings
        // page's team/email rows): the translation table has no
        // entries for these strings, and Chinese passes through
        // the translator unchanged.
        let alertController = UIAlertController(title: "发现新版本", message: message, preferredStyle: .alert)

        alertController.addAction(UIAlertAction(title: "立即更新", style: .default) { _ in
            var group: RefreshGroup?
            group = AppManager.shared.update(installedApp, presentingViewController: presenter) { (result) in
                DispatchQueue.main.async {
                    switch result
                    {
                    case .failure(let error) where error is CancellationError:
                        break
                    case .failure(let error):
                        // Download/unpack failure:
                        // unified retry prompt only
                        // (Ann 2026-12-20).
                        if group?.isDownloadOrUnpackFailure != true
                        {
                            ToastView(error: error, opensLog: true).show(in: presenter)
                        }
                    case .success:
                        break
                    }
                    onFinish()
                }
            }
            onUpdateStarted?()
        })

        alertController.addAction(UIAlertAction(title: "查看更新日志", style: .default) { _ in
            // The app detail page shows the full release notes
            // and carries its own update button, so nothing the
            // old card offered is lost by going there.
            let appViewController = AppViewController.makeAppViewController(app: storeApp)
            presenter.navigationController?.pushViewController(appViewController, animated: true)
            onFinish()
        })

        alertController.addAction(UIAlertAction(title: "忽略此版本", style: .default) { _ in
            InstalledApp.ignoreUpdate(for: installedApp.bundleIdentifier, version: latestVersion.version)
            onFinish()
        })

        alertController.addAction(UIAlertAction(title: "稍后再说", style: .cancel) { _ in
            onFinish()
        })

        presenter.present(alertController, animated: true)
        return true
    }

    /// Whether the automatic offer has already been presented
    /// since launch. The manual Settings › 检查更新 check
    /// calls present() directly and never touches this.
    private static var didAutoPresentThisLaunch = false

    /// The automatic, app-wide offer (Ann 2026-12-05: the
    /// alert used to be reachable only from the Apps page, so
    /// opening the app onto the Sources page never surfaced
    /// it). Callers: the tab bar controller (first appearance,
    /// tab switches, foregrounding, a source fetch landing)
    /// and the Apps page itself. Every failed guard is a
    /// silent skip that does NOT spend the once-per-launch
    /// offer, so the next opportunity can still make it.
    /// `onUpdateStarted` runs right after the user picks
    /// "Update Now" and the update has been kicked off.
    /// The tab bar controller passes the jump to the Apps
    /// page (TabBarController.showMyApps) so the update's
    /// progress is visible when the alert was shown on any
    /// page other than the Apps page itself; the Apps page's
    /// own call leaves it out (already there).
    static func presentAutoIfNeeded(from presenter: UIViewController, onUpdateStarted: (() -> Void)? = nil, onFinish: (() -> Void)? = nil)
    {
        // Ann (2026-12-11): auto-check toggle off =
        // no update prompts at all.
        guard UserDefaults.standard.object(forKey: "isAutoCheckUpdatesEnabled") as? Bool ?? true else { return }
        guard !didAutoPresentThisLaunch else { return }
        guard !AppManager.shared.isActivelyManagingAnyApp else { return }
        guard let installedApp = InstalledApp.fetchAltStore(in: DatabaseManager.shared.viewContext) else { return }

        if present(for: installedApp, from: presenter, onUpdateStarted: onUpdateStarted, onFinish: { onFinish?() })
        {
            didAutoPresentThisLaunch = true
        }
    }
}
