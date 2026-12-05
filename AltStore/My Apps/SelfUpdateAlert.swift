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
    /// "Update Now" and the update has been kicked off, so the
    /// caller can surface the progress the usual way (the app
    /// row's progress bar only binds when the row is
    /// reconfigured, which nothing else triggers on this path).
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
            AppManager.shared.update(installedApp, presentingViewController: presenter) { (result) in
                DispatchQueue.main.async {
                    switch result
                    {
                    case .failure(let error) where error is CancellationError:
                        break
                    case .failure(let error):
                        ToastView(error: error, opensLog: true).show(in: presenter)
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
}
