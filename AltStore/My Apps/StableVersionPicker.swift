//
//  StableVersionPicker.swift
//  AltStore
//
//  Ann's fork: the "pick any promoted stable version" dialog.
//
//  Turning Beta off never offers an update when the installed build
//  is equal to — or ahead of — the latest stable release, and the
//  app page has no way to install an older version at all, so the
//  user is left staring at silence. This dialog shows just two
//  numbers — the installed version and the latest version on the
//  track being followed (the stable line when Beta is off, the
//  Beta track's latest when it is on; equal versions get
//  "当前是最新版" instead of the number twice) — then lists the
//  stable channel's releases, newest first, so any of them can be
//  installed. The list shows version numbers only; the alert
//  scrolls on its own if the feed ever keeps more than a
//  screenful. A final "其他版本" action opens the product's
//  releases list (LiveContainer's for the combined app,
//  SideStore's standalone) for any promotion older than the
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
    /// no stable release to offer, so callers can fall back to
    /// their plain "already the latest" answer. `onFinish` runs
    /// after any action (including Cancel) so callers can refresh.
    @discardableResult
    static func present(for installedApp: InstalledApp, from presenter: UIViewController, onFinish: (() -> Void)? = nil) -> Bool
    {
        guard let storeApp = installedApp.storeApp else { return false }

        let stableReleases = storeApp.stableReleases.filter { $0.isSupported }.prefix(maxListedVersions)
        guard let latestStable = stableReleases.first else { return false }

        let installedVersion = installedApp.version

        // "最新版本" is the latest release on the track the user
        // is following: the selected Beta track when Beta updates
        // are on (beta = nightly's latest), the stable line when
        // they are off. Equal versions get "当前是最新版" instead
        // of the same number twice.
        let latestVersion: String
        if UserDefaults.standard.isBetaUpdatesEnabled,
           let betaLatest = storeApp.betaTrackLatestRelease
        {
            latestVersion = betaLatest.version
        }
        else
        {
            latestVersion = latestStable.version
        }

        // Chinese literals on purpose (same call as the settings
        // page's team/email rows and SelfUpdateAlert): the
        // translation table has no entries for these strings, and
        // Chinese passes through the translator unchanged.
        let message: String
        if compareVersions(installedVersion, latestVersion) == .orderedSame
        {
            message = "当前版本 \(installedVersion)\n当前是最新版"
        }
        else
        {
            message = "当前版本 \(installedVersion)\n最新版本 \(latestVersion)"
        }

        let alertController = UIAlertController(title: "选择正式版版本", message: message, preferredStyle: .alert)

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
        // page, so offer the full releases list for anything
        // older. The page depends on the product: the combined
        // app's builds live in the LiveContainer repo, the
        // standalone's in the SideStore repo.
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

        alertController.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            onFinish?()
        })

        presenter.present(alertController, animated: true)
        return true
    }

    /// True when the app has a source entry but no installable
    /// stable release at all, so callers can answer "暂无正式版"
    /// instead of "已是最新版本" when present() shows nothing.
    /// False covers both "no source entry" and "has a stable
    /// release" — present() already handled the latter.
    static func hasNoStableRelease(for installedApp: InstalledApp) -> Bool
    {
        guard let storeApp = installedApp.storeApp else { return false }
        return storeApp.stableReleases.first(where: { $0.isSupported }) == nil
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
        // second install while one is already running.
        guard AppManager.shared.installationProgress(for: installedApp) == nil else { return }

        AppManager.shared.update(installedApp, to: version, presentingViewController: presenter) { (result) in
            DispatchQueue.main.async {
                switch result
                {
                case .success:
                    debugLog("Updated app from StableVersionPicker: \(installedApp.bundleIdentifier)")
                case .failure(let error) where error is CancellationError:
                    break
                case .failure(let error):
                    let toastView = ToastView(error: error)
                    toastView.opensErrorLog = true
                    toastView.show(in: presenter)
                }

                onFinish?()
            }
        }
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
