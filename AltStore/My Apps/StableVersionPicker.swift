//
//  StableVersionPicker.swift
//  AltStore
//
//  Ann's fork: the "pick any promoted stable version" dialog.
//
//  Turning Beta off never offers an update when the installed build
//  is equal to — or ahead of — the latest stable release, and the
//  app page has no way to install an older version at all, so the
//  user is left staring at silence. This dialog is just the list:
//  the stable channel's releases, newest first, version numbers
//  only, at most five rows, the installed one marked "当前" up
//  front and greyed out. No state lines — the list itself says
//  which version is installed and which is newest. When the feed
//  holds more than the five shown, a final "其他版本" action opens
//  the product's releases list (LiveContainer's for the combined
//  app, SideStore's standalone) for any promotion older than the
//  listed few — download the IPA there and install it with "+".
//  The install pipeline itself never compares versions
//  (AppManager.update takes any AppVersion), so the only thing
//  standing between the user and an older stable build was the
//  missing entry point, not the pipeline.
//

@preconcurrency import UIKit

import SemanticVersion

enum StableVersionPicker
{
    /// How many stable releases the list shows at most. Older
    /// promotions stay on their permanent release pages — the
    /// "其他版本" action below opens the full releases list for
    /// them — and can still be installed by hand.
    static let maxListedVersions = 5

    /// Presents the picker for an installed app. Returns false —
    /// and presents nothing — when the app has no source entry or
    /// no stable release to offer. `onFinish` runs after any
    /// action (including Cancel) so callers can refresh.
    @discardableResult
    static func present(for installedApp: InstalledApp, from presenter: UIViewController, onFinish: (() -> Void)? = nil) -> Bool
    {
        guard let storeApp = installedApp.storeApp else { return false }

        // At most five version rows; anything older is reached
        // through "其他版本" below, which only appears when the
        // feed holds more than the list shows.
        let allStableReleases = storeApp.stableReleases.filter { $0.isSupported }
        guard !allStableReleases.isEmpty else { return false }
        let stableReleases = allStableReleases.prefix(maxListedVersions)

        let installedVersion = installedApp.version

        // Chinese literals on purpose (same call as the settings
        // page's team/email rows and SelfUpdateAlert): the
        // translation table has no entries for these strings, and
        // Chinese passes through the translator unchanged.
        let alertController = UIAlertController(title: "选择正式版版本", message: nil, preferredStyle: .alert)

        for release in stableReleases
        {
            // Version number only — the date made the rows long
            // enough to wrap, and it adds nothing next to a
            // version the user already knows. The installed
            // version is marked "当前" up front and greyed out.
            let isCurrent = compareVersions(release.version, installedVersion) == .orderedSame
            let title = isCurrent ? "当前 \(release.version)" : release.version

            let action = UIAlertAction(title: title, style: .default) { _ in
                self.install(release, for: installedApp, from: presenter, onFinish: onFinish)
            }
            action.isEnabled = !isCurrent
            alertController.addAction(action)
        }

        // The feed only lists the latest few promoted builds;
        // every older promotion still has its permanent release
        // page. "其他版本" opens the full releases list for
        // anything older — but only when there is anything older
        // than the five shown, so the dialog never grows a row
        // for a case that cannot happen. The page depends on the
        // product: the combined app's builds live in the
        // LiveContainer repo, the standalone's in the SideStore
        // repo.
        if allStableReleases.count > maxListedVersions
        {
            let releasesURLString = Source.isCombinedBuild
                ? "https://github.com/vaeann/LiveContainer/releases"
                : "https://github.com/vaeann/SideStore/releases"
            if let releasesURL = URL(string: releasesURLString)
            {
                alertController.addAction(UIAlertAction(title: "其他版本", style: .default) { _ in
                    UIApplication.shared.open(releasesURL)
                    onFinish?()
                })
            }
        }

        alertController.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            onFinish?()
        })

        presenter.present(alertController, animated: true)
        return true
    }

    private static func install(_ version: AppVersion, for installedApp: InstalledApp, from presenter: UIViewController, onFinish: (() -> Void)?)
    {
        // Every install gets one confirmation: tapping a version
        // starts an overwrite install at once, and a mis-tap
        // would install the wrong build. Newer builds say
        // "安装新版", older ones "回到旧版"; either way the data
        // survives the overwrite.
        let isDowngrade = compareVersions(version.version, installedApp.version) == .orderedAscending
        let title = isDowngrade ? "回到旧版" : "安装新版"
        let message = isDowngrade
            ? "回到 \(version.version)，覆盖安装，数据保留"
            : "安装 \(version.version)，覆盖安装，数据保留"

        let confirm = UIAlertController(title: title, message: message, preferredStyle: .alert)
        confirm.addAction(UIAlertAction(title: title, style: .default) { _ in
            self.update(installedApp, to: version, from: presenter, onFinish: onFinish)
        })
        confirm.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            onFinish?()
        })
        presenter.present(confirm, animated: true)
    }

    private static func update(_ installedApp: InstalledApp, to version: AppVersion, from presenter: UIViewController, onFinish: (() -> Void)?)
    {
        // Same guard as AppViewController.updateApp: never start a
        // second install while one is already running. Say so
        // instead of silently doing nothing — the user confirmed
        // this install a tap ago.
        guard AppManager.shared.installationProgress(for: installedApp) == nil else
        {
            let toastView = ToastView(text: "正在安装，请稍候", detailText: nil)
            toastView.show(in: presenter)
            onFinish?()
            return
        }

        var group: RefreshGroup?
        group = AppManager.shared.update(installedApp, to: version, presentingViewController: presenter) { (result) in
            DispatchQueue.main.async {
                switch result
                {
                case .success:
                    debugLog("Updated app from StableVersionPicker: \(installedApp.bundleIdentifier)")
                case .failure(let error) where error is CancellationError:
                    break
                case .failure(let error):
                    // Download/unpack failure: unified
                    // retry prompt only (Ann 2026-12-20).
                    if group?.isDownloadOrUnpackFailure != true
                    {
                        let toastView = ToastView(error: error)
                        toastView.opensErrorLog = true
                        toastView.show(in: presenter)
                    }
                }

                onFinish?()
            }
        }

        // Stay on this page (Ann 2026-12-19); the
        // download bar lives on the Apps page.
    }

    /// Compares two version strings the way hasUpdate does: by
    /// major.minor.patch first, then by the numeric fourth
    /// component (our release builds' build number), which plain
    /// SemVer precedence ignores. Falls back to plain string
    /// comparison when either side does not parse.
    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult
    {
        guard let left = SemanticVersion(appVersion: lhs),
              let right = SemanticVersion(appVersion: rhs)
        else
        {
            if lhs == rhs { return .orderedSame }
            return lhs < rhs ? .orderedAscending : .orderedDescending
        }

        if left.major != right.major { return left.major < right.major ? .orderedAscending : .orderedDescending }
        if left.minor != right.minor { return left.minor < right.minor ? .orderedAscending : .orderedDescending }
        if left.patch != right.patch { return left.patch < right.patch ? .orderedAscending : .orderedDescending }

        let leftBuild = Int(left.build) ?? 0
        let rightBuild = Int(right.build) ?? 0
        if leftBuild != rightBuild { return leftBuild < rightBuild ? .orderedAscending : .orderedDescending }

        return .orderedSame
    }
}
