//
//  StableVersionPicker.swift
//  AltStore
//
//  Ann's fork: the "pick any promoted stable version" dialog.
//
//  Turning Beta off never offers an update when the installed build
//  is equal to — or ahead of — the latest stable release, and the
//  app page has no way to install an older version at all, so the
//  user is left staring at silence. This dialog explains the state
//  in one line (same version / beta ahead / newer stable available)
//  and lists the stable channel's releases, newest first, so any
//  of them can be installed. The install pipeline itself never
//  compares versions (AppManager.update takes any AppVersion), so
//  the only thing standing between the user and an older stable
//  build was the missing entry point, not the pipeline.
//

@preconcurrency import UIKit

import SemanticVersion

enum StableVersionPicker
{
    /// How many stable releases the list shows at most. Older
    /// promotions stay on their permanent release pages and can
    /// still be installed by hand.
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
        let betaLatest = storeApp.betaTrackLatestRelease

        // Chinese literals on purpose (same call as the settings
        // page's team/email rows and SelfUpdateAlert): the
        // translation table has no entries for these strings, and
        // Chinese passes through the translator unchanged.
        let message = stateMessage(installedVersion: installedVersion, latestStable: latestStable, betaLatest: betaLatest)

        let alertController = UIAlertController(title: "选择正式版版本", message: message, preferredStyle: .alert)

        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .none

        for release in stableReleases
        {
            let isCurrent = compareVersions(release.version, installedVersion) == .orderedSame
            var title = release.version + "（" + dateFormatter.string(from: release.date) + "）"
            if isCurrent
            {
                title += "（当前版本）"
            }

            let action = UIAlertAction(title: title, style: .default) { _ in
                self.install(release, for: installedApp, from: presenter, onFinish: onFinish)
            }
            action.isEnabled = !isCurrent
            alertController.addAction(action)
        }

        alertController.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            onFinish?()
        })

        presenter.present(alertController, animated: true)
        return true
    }

    /// One line explaining where the installed build stands
    /// against the stable line and the Beta line. `betaLatest` is
    /// the selected Beta track's latest release (nil when that
    /// track has none); the stable line always exists here, since
    /// the caller already checked for at least one stable release.
    private static func stateMessage(installedVersion: String, latestStable: AppVersion, betaLatest: AppVersion?) -> String
    {
        let stable = latestStable.version
        let state: String

        switch compareVersions(installedVersion, stable)
        {
        case .orderedAscending:
            // Installed is older than stable.
            if let beta = betaLatest, compareVersions(beta.version, stable) == .orderedDescending
            {
                state = "有新正式版 \(stable)，测试版是 \(beta.version)。"
            }
            else if let beta = betaLatest, compareVersions(beta.version, stable) == .orderedSame
            {
                state = "有新版本 \(stable)，正式版与测试版相同。"
            }
            else
            {
                state = "有新正式版 \(stable)。"
            }

        case .orderedSame:
            if let beta = betaLatest, compareVersions(beta.version, stable) == .orderedDescending
            {
                state = "已是最新正式版，测试版有新版 \(beta.version)。"
            }
            else if betaLatest != nil
            {
                state = "正式版与测试版是同一版本，无需更新。"
            }
            else
            {
                state = "已是最新正式版。"
            }

        case .orderedDescending:
            // Installed is newer than stable.
            if let beta = betaLatest, compareVersions(installedVersion, beta.version) == .orderedSame
            {
                state = "已是最新测试版，正式版是 \(stable)。"
            }
            else if let beta = betaLatest, compareVersions(installedVersion, beta.version) == .orderedAscending
            {
                state = "测试版领先正式版。"
            }
            else
            {
                state = "本机版本比源里的新。"
            }
        }

        return state + "\n当前版本 \(installedVersion)。"
    }

    private static func install(_ version: AppVersion, for installedApp: InstalledApp, from presenter: UIViewController, onFinish: (() -> Void)?)
    {
        // Downgrades get one confirmation: the install itself is
        // an overwrite, so app data survives, but going back is
        // worth a deliberate tap.
        guard compareVersions(version.version, installedApp.version) == .orderedAscending else
        {
            self.update(installedApp, to: version, from: presenter, onFinish: onFinish)
            return
        }

        let confirm = UIAlertController(title: "回到旧版", message: "回到 \(version.version) 将覆盖安装，应用数据保留。", preferredStyle: .alert)
        confirm.addAction(UIAlertAction(title: "回到旧版", style: .default) { _ in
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
