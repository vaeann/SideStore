//
//  SettingsRootView.swift
//  SideStore
//
//  SwiftUI root page for the Settings tab. It is the settings
//  navigation stack's root view controller in the Settings
//  storyboard (a SettingsHostingController scene); the legacy
//  storyboard page it replaced was removed 2026-12-06, after
//  Ann had run this page as her default for several days and
//  the row-for-row comparison came back clean.
//
//  This page mirrors the legacy page section-for-section and row-for-row.
//  Every switch reads and writes the same UserDefaults keys the legacy
//  page uses, and every row performs the same action or pushes the same
//  destination view/controller, so the two pages can be swapped freely.
//

import SwiftUI
@preconcurrency import UIKit
#if !os(tvOS)
import MessageUI
#endif
import Intents
#if !os(tvOS)
import IntentsUI
#endif

import SideSign

// MARK: - Storyboard destination wrapper

/// Hosts a view controller that lives in a storyboard (and has no other
/// home) so it can be pushed from SwiftUI navigation.
extension SettingsRootView
{
    /// A row that pushes a storyboard page, drawn like a
    /// NavigationLink (label + disclosure chevron) but
    /// pushed with UIKit through the coordinator — see
    /// SettingsRootCoordinator.pushStoryboard for why a
    /// real NavigationLink loses the page's title.
    private func storyboardRow(title: String, storyboardName: String, identifier: String) -> some View
    {
        SwiftUI.Button
        {
            self.coordinator.pushStoryboard(storyboardName, identifier: identifier)
        } label: {
            HStack
            {
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        // Button rows in a List otherwise take the app's purple
        // tint for their label; pin the tint to the default
        // label color so these rows read as plain entries.
        .tint(.primary)
    }
}

/// Reduces the gap above a List section (iOS 17+). A no-op on
/// older systems, where the default section spacing stays.
private struct CompactSectionSpacing: ViewModifier
{
    @ViewBuilder
    func body(content: Content) -> some View
    {
        if #available(iOS 17, *)
        {
            content.listSectionSpacing(8)
        }
        else
        {
            content
        }
    }
}

// MARK: - Coordinator

/// Holds the UIKit-facing state and actions for SettingsRootView:
/// account status, sign-in/out, and the actions that present UIKit
/// flows (mail composer, Siri shortcut, alerts) on behalf of the page.
final class SettingsRootCoordinator: NSObject, ObservableObject
{
    @Published var accountTeamID: String?
    @Published var accountEmail: String?
    @Published var accountType: String?
    @Published var verificationStatus: AccountVerificationRow.Status = .completed
    @Published var isDebugModeEnabled: Bool = UserDefaults.standard.isDebugModeEnabled

    weak var host: UIViewController?

    private var activeTeam: ALTTeam?
    private var verificationTask: Task<Void, Never>?

    var isSignedIn: Bool { return self.accountTeamID != nil }

    // MARK: Account

    /// Mirrors SettingsViewController.update().
    func refreshAccount()
    {
        Task { @MainActor [weak self] in
            guard let self = self else { return }

            let currentActiveTeam = try? await AuthManager.shared.getAuthenticatedTeam()

            if let team = currentActiveTeam, AuthManager.shared.isAuthenticated
            {
                self.accountTeamID = team.identifier
                self.accountEmail = AuthManager.shared.currentAppleID
                self.accountType = team.type.localizedDescription

                self.activeTeam = team
                self.startAccountVerification(for: team)
            }
            else
            {
                self.accountTeamID = nil
                self.accountEmail = nil
                self.accountType = nil

                self.activeTeam = nil
                self.verificationTask?.cancel()
                self.verificationTask = nil
                self.verificationStatus = .completed
            }
        }
    }

    private func startAccountVerification(for team: ALTTeam)
    {
        self.verificationTask?.cancel()
        self.verificationTask = Task { @MainActor [weak self] in
            guard let self = self else { return }

            if !UserDefaults.standard.isDeviceRegistered
            {
                self.verificationStatus = .checking
            }

            let status = await AccountVerificationRow.verifyStatus(for: team)
            if !Task.isCancelled
            {
                self.verificationStatus = status
            }
        }
    }

    func resolvePendingAccountActions()
    {
        guard let team = self.activeTeam, let host = self.host else { return }

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            await AccountVerificationRow.resolvePendingActions(for: self.verificationStatus, team: team, presentingViewController: host)
            self.startAccountVerification(for: team)
        }
    }

    func signIn()
    {
        guard let host = self.host else { return }

        Task { @MainActor [weak self] in
            guard let self = self else { return }

            do
            {
                _ = try await AuthManager.shared.signIn(presentingViewController: host)
            }
            catch is CancellationError
            {
                // Cancelled by the user; nothing to show.
            }
            catch
            {
                let toastView = ToastView(error: error)
                toastView.show(in: host.view)
            }

            self.refreshAccount()
        }
    }

    func signOut()
    {
        guard let host = self.host else { return }

        let contentVC = SignOutAlertViewController()

        let alertController = UIAlertController(
            title: NSLocalizedString("Sign Out", comment: ""),
            message: NSLocalizedString("Are you sure you want to sign out? You will no longer be able to install or refresh apps once you sign out.", comment: ""),
            preferredStyle: .alert
        )

        alertController.setValue(contentVC, forKey: "contentViewController")

        let cancelAction = UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel, handler: nil)

        let signOutAction = UIAlertAction(title: NSLocalizedString("Sign Out", comment: ""), style: .destructive) { [weak self] _ in
            let keepCert = contentVC.isChecked
            let keepAnisette = contentVC.isKeepAnisetteChecked
            let keepAnisetteHeaders = contentVC.isKeepAnisetteHeadersChecked
            let keepSideSignHeaders = contentVC.isKeepSideSignHeadersChecked
            Task.detached { [weak self] in
                await AuthManager.shared.signOut(
                    keepCertificate: keepCert,
                    keepAnisetteData: keepAnisette,
                    keepAnisetteHeaders: keepAnisetteHeaders,
                    keepSideSignHeaders: keepSideSignHeaders
                )
                await MainActor.run {
                    self?.refreshAccount()
                }
            }
        }

        alertController.addAction(cancelAction)
        alertController.addAction(signOutAction)

        host.present(alertController, animated: true, completion: nil)
    }

    // MARK: Actions ported from SettingsViewController

    func showAnisetteResetToast()
    {
        guard let host = self.host else { return }
        ToastView(text: "Cleared adi.pb!", detailText: "You will need to log back into Apple ID in SideStore.")
            .show(in: host)
    }

    func sendFeedback()
    {
        guard let host = self.host else { return }

        let alertController = UIAlertController(title: NSLocalizedString("Send Feedback", comment: ""), message: NSLocalizedString("Choose a method to send feedback:", comment: ""), preferredStyle: .actionSheet)

        // Option 1: GitHub
        alertController.addAction(UIAlertAction(title: "GitHub", style: .default) { _ in
            host.openWebURL(AppConstants.URLs.sideStoreIssues, preferredTintColor: .altPrimary)
        })

        // Option 2: Discord
        alertController.addAction(UIAlertAction(title: "Discord", style: .default) { _ in
            host.openWebURL(AppConstants.URLs.sideStoreDiscord, preferredTintColor: .altPrimary)
        })

        #if !os(tvOS)
        // Option 3: Mail
        alertController.addAction(UIAlertAction(title: NSLocalizedString("Send Email", comment: ""), style: .default) { [weak self] _ in
            guard let self = self else { return }

            if MFMailComposeViewController.canSendMail()
            {
                let mailViewController = MFMailComposeViewController()
                mailViewController.mailComposeDelegate = self
                mailViewController.setToRecipients(["support@sidestore.io"])

                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                {
                    mailViewController.setSubject("SideStore Beta \(version) Feedback")
                }
                else
                {
                    mailViewController.setSubject("SideStore Beta Feedback")
                }

                host.present(mailViewController, animated: true, completion: nil)
            }
            else
            {
                let toastView = ToastView(text: NSLocalizedString("Cannot Send Mail", comment: ""), detailText: nil)
                toastView.show(in: host)
            }
        })
        #endif

        // Cancel action
        alertController.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel, handler: nil))

        // For iPad: Set the source view if presenting on iPad to avoid crashes
        if let popoverController = alertController.popoverPresentationController
        {
            popoverController.sourceView = host.view
            popoverController.sourceRect = host.view.bounds
        }

        host.present(alertController, animated: true, completion: nil)
    }

    func clearCache()
    {
        guard let host = self.host else { return }

        let makeCacheTitle: (String) -> String = { sizeString in
            String(format: NSLocalizedString("Are you sure you want to clear SideStore's cache?\n\nCache Size: %@", comment: ""), sizeString)
        }
        let alertController = UIAlertController(title: makeCacheTitle(NSLocalizedString("Calculating…", comment: "")),
                                                message: NSLocalizedString("This will remove all temporary files as well as cached images.", comment: ""),
                                                preferredStyle: .actionSheet)
        alertController.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: UIAlertAction.cancel.style, handler: nil))
        alertController.addAction(UIAlertAction(title: NSLocalizedString("Clear Cache", comment: ""), style: .destructive) { _ in
            AppManager.shared.clearAppCache(includeUninstalledBackups: false) { result in
                DispatchQueue.main.async {
                    switch result
                    {
                    case .success: break
                    case .failure(let error):
                        let alertController = UIAlertController(title: NSLocalizedString("Unable to Clear Cache", comment: ""), message: error.localizedDescription, preferredStyle: .alert)
                        alertController.addAction(.ok)
                        host.present(alertController, animated: true)
                    }
                }
            }
        })

        if let popoverController = alertController.popoverPresentationController
        {
            popoverController.sourceView = host.view
            popoverController.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 0, height: 0)
        }

        host.present(alertController, animated: true)

        // Update title once the actual cache size is computed in background
        CacheManager.shared.formattedCacheSize(includeUninstalledBackups: false) { [weak alertController] sizeString in
            DispatchQueue.main.async {
                alertController?.title = makeCacheTitle(sizeString)
            }
        }
    }

    #if !os(tvOS)
    func addRefreshAppsShortcut()
    {
        guard let host = self.host else { return }
        guard let shortcut = INShortcut(intent: INInteraction.refreshAllApps().intent) else { return }

        let viewController = INUIAddVoiceShortcutViewController(shortcut: shortcut)
        viewController.delegate = self
        viewController.modalPresentationStyle = .formSheet
        host.present(viewController, animated: true, completion: nil)
    }
    #endif

    // MARK: Storage Explorer

    /// Mirrors the legacy page's folder navigation: each folder opens as
    /// its own hosted page pushed onto the same navigation stack.
    /// Pushes a storyboard page with UIKit, the way the
    /// old settings page's segues did. A SwiftUI
    /// NavigationLink would host the controller inside a
    /// hosting controller instead, and the navigation bar
    /// then answers to the host — the pushed page's own
    /// title and bar buttons, which live on its
    /// navigationItem in the storyboard, never show
    /// (Ann 2026-12-01: the error log had no title when
    /// entered from the new page, but did from the old).
    func pushStoryboard(_ storyboardName: String, identifier: String)
    {
        guard let navigationController = self.host?.navigationController else { return }

        let viewController = UIStoryboard(name: storyboardName, bundle: nil)
            .instantiateViewController(withIdentifier: identifier)
        navigationController.pushViewController(viewController, animated: true)
    }

    func pushStorageExplorerFolder(_ targetURL: URL)
    {
        guard let navigationController = self.host?.navigationController else { return }

        let view = DirectoryExplorerView(url: targetURL, onSelectFolder: { [weak self] url in
            self?.pushStorageExplorerFolder(url)
        })
        let childVC = UIHostingController(rootView: view)
        navigationController.pushViewController(childVC, animated: true)
    }

    // MARK: Credits links

    func openTwitter(username: String)
    {
        let twitterAppURL = URL(string: "twitter://user?screen_name=" + username)!
        UIApplication.shared.open(twitterAppURL, options: [:]) { (success) in
            if !success
            {
                let safariURL = URL(string: "https://twitter.com/" + username)!
                self.host?.openWebURL(safariURL, preferredTintColor: .altPrimary)
            }
        }
    }

}

#if !os(tvOS)
extension SettingsRootCoordinator: MFMailComposeViewControllerDelegate
{
    func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?)
    {
        if let error = error, let host = self.host
        {
            let toastView = ToastView(error: error)
            toastView.show(in: host)
        }

        controller.dismiss(animated: true, completion: nil)
    }
}

extension SettingsRootCoordinator: INUIAddVoiceShortcutViewControllerDelegate
{
    func addVoiceShortcutViewController(_ controller: INUIAddVoiceShortcutViewController, didFinishWith voiceShortcut: INVoiceShortcut?, error: Error?)
    {
        controller.dismiss(animated: true, completion: nil)

        guard let error = error, let host = self.host else { return }

        let toastView = ToastView(error: error)
        toastView.show(in: host)
    }

    func addVoiceShortcutViewControllerDidCancel(_ controller: INUIAddVoiceShortcutViewController)
    {
        controller.dismiss(animated: true, completion: nil)
    }
}
#endif

// MARK: - Root view

struct SettingsRootView: View
{
    @ObservedObject var coordinator: SettingsRootCoordinator

    @AppStorage("isBackgroundRefreshEnabled") private var isBackgroundRefreshEnabled: Bool = false
    @AppStorage("isIdleTimeoutDisableEnabled") private var isIdleTimeoutDisableEnabled: Bool = false
    // Ann's fork (2026-12-11): auto-toggle the
    // LocalDevVPN loopback around refresh / install.
    @AppStorage("isLocalDevVPNLoopbackEnabled") private var isLocalDevVPNLoopbackEnabled: Bool = false
    @AppStorage("turnOnLocalDevVPNShortcutName") private var turnOnLocalDevVPNShortcutName: String = "TurnOnLocalDevVPN"
    @AppStorage("turnOffLocalDevVPNShortcutName") private var turnOffLocalDevVPNShortcutName: String = "TurnOffLocalDevVPN"
    @AppStorage("isBetaUpdatesEnabled") private var isBetaUpdatesEnabled: Bool = false
    @AppStorage("betaUdpatesTrack") private var betaUpdatesTrack: String = ""
    @AppStorage(RenewalNotificationMode.userDefaultsKey) private var renewalNotificationModeRaw: String = RenewalNotificationMode.on.rawValue
    /// Ann's fork (2026-12-06): the page the app opens
    /// on at launch, as a TabBarController tab index;
    /// -1 means no preference.
    @AppStorage("vaeann.launchTab") private var launchTab: Int = -1

    /// The 续签通知 preference as its mode type; an
    /// unreadable stored value falls back to on, matching
    /// the senders' own fallback.
    private var renewalNotificationMode: Binding<RenewalNotificationMode>
    {
        Binding(
            get: { RenewalNotificationMode(rawValue: self.renewalNotificationModeRaw) ?? .on },
            set: { self.renewalNotificationModeRaw = $0.rawValue }
        )
    }

    @State private var versionCopied: Bool = false

    // Ann's fork: state for the footer's Check for Updates row —
    // whether the host app's own update is known to be available
    // (red dot), the version shown on the row's right side, the
    // in-flight flag, and the one-line result alert's text.
    @State private var hasSelfUpdate: Bool = false
    @State private var currentVersionText: String = ""
    @State private var isCheckingForUpdates: Bool = false
    @State private var checkFeedback: String?
    // Ann's fork: state for the "历史版本" row below it — whether
    // a promoted stable release exists to offer, and the latest
    // one's version for the row's right side.
    @State private var hasStableRelease: Bool = false
    @State private var latestStableVersionText: String = ""
    @State private var appBackupsSizeText: String?

    private var currentBetaTrack: String
    {
        return self.betaUpdatesTrack.isEmpty ? UserDefaults.defaultBetaUpdatesTrack : self.betaUpdatesTrack
    }

    private var betaTrackOptions: [String]
    {
        let currentTrack = self.currentBetaTrack
        return [currentTrack] + ReleaseTrackType.betaTracks.map { $0.rawValue }.filter { $0 != currentTrack }
    }

    /// Mirrors AppRefreshRow's condition for showing "Disable App Limit".
    private var showsDisableAppLimit: Bool
    {
        return UserDefaults.standard.isCowExploitSupported || !ProcessInfo().sparseRestorePatched
    }

    /// Mirrors AdvancedSettingsRow's condition for showing "Anisette Servers".
    private var showsAnisetteServers: Bool
    {
        return !UserDefaults.standard.useOnDeviceAnisette
    }

    /// Mirrors SettingsViewController.toggleDisableAppLimit(_:), including
    /// the active-apps-limit refresh side effect.
    private var disableAppLimitBinding: Binding<Bool>
    {
        Binding(
            get: { UserDefaults.standard.isAppLimitDisabled },
            set: { newValue in
                UserDefaults.standard.isAppLimitDisabled = newValue

                if UserDefaults.standard.activeAppsLimit != nil
                {
                    UserDefaults.standard.activeAppsLimit = InstalledApp.freeAccountActiveAppsLimit
                }
            }
        )
    }

    var body: some View
    {
        List
        {
            self.accountSection
            self.launchSection
            // Ann's fork: the DISPLAY section's only row is
            // Change App Icon, which cannot work inside the
            // LiveContainer combined app (it errors), so the
            // whole section hides itself there.
            if !Source.isCombinedBuild
            {
                self.displaySection
            }
            self.appRefreshSection
            self.techyThingsSection
            self.betaTestingSection
            self.advancedSettingsSection

            if self.coordinator.isDebugModeEnabled
            {
                self.diagnosticsSection
            }

            self.creditsSection
            self.footerSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("Settings", comment: ""))
        .onAppear
        {
            self.coordinator.refreshAccount()
            self.refreshSelfUpdateState()
        }
        .alert("检查更新", isPresented: Binding(
            get: { self.checkFeedback != nil },
            set: { if !$0 { self.checkFeedback = nil } }
        ))
        {
            SwiftUI.Button("好")
            {
                self.checkFeedback = nil
            }
        } message: {
            Text(self.checkFeedback ?? "")
        }
    }

    // MARK: Account

    @ViewBuilder
    private var accountSection: some View
    {
        if self.coordinator.isSignedIn
        {
            Section
            {
                // Ann's fork: this row shows the team identifier, not the
                // team name — Apple freezes a free personal team's name at
                // creation and never follows Apple ID renames, so the name
                // can be permanently stale while the ID is stable. The
                // title is a Chinese literal on purpose: the translation
                // table has no bare "Team" entry (an NSLocalizedString
                // would render in English), and Chinese passes through
                // the translator unchanged.
                self.accountRow(title: "团队", value: self.coordinator.accountTeamID)
                // Ann's fork: Chinese literal on purpose, same as the
                // team row above — the table renders "Email" as
                // 电子邮箱, and she wants the short form 邮箱.
                self.accountRow(title: "邮箱", value: self.coordinator.accountEmail)
                self.accountRow(title: NSLocalizedString("Type", comment: ""), value: self.coordinator.accountType)

                if self.coordinator.verificationStatus != .completed
                {
                    self.verificationRow
                }
            } header: {
                Text(NSLocalizedString("ACCOUNT", comment: ""))
            }

            Section
            {
                SwiftUI.Button(role: .destructive)
                {
                    self.coordinator.signOut()
                } label: {
                    Text(NSLocalizedString("Sign Out", comment: ""))
                        .frame(maxWidth: .infinity)
                }
            }
            .modifier(CompactSectionSpacing())
        }
        else
        {
            Section
            {
                SwiftUI.Button
                {
                    self.coordinator.signIn()
                } label: {
                    Text(NSLocalizedString("Sign in with Apple ID", comment: ""))
                }
            } header: {
                Text(NSLocalizedString("ACCOUNT", comment: ""))
            } footer: {
                Text(NSLocalizedString("Sign in with your Apple ID to download apps from SideStore.", comment: ""))
            }
        }
    }

    private func accountRow(title: String, value: String?) -> some View
    {
        HStack
        {
            Text(title)
            Spacer()
            Text(value ?? "")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var verificationRow: some View
    {
        switch self.coordinator.verificationStatus
        {
        case .completed:
            EmptyView()

        case .checking:
            HStack
            {
                VStack(alignment: .leading, spacing: 2)
                {
                    Text(NSLocalizedString("Account Verification", comment: ""))
                        .fontWeight(.semibold)
                    Text(NSLocalizedString("Verifying account status...", comment: ""))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ProgressView()
            }

        case .actionRequired(let certMissing, let deviceUnregistered):
            SwiftUI.Button
            {
                self.coordinator.resolvePendingAccountActions()
            } label: {
                HStack
                {
                    VStack(alignment: .leading, spacing: 2)
                    {
                        Text(NSLocalizedString("Action Required", comment: ""))
                            .fontWeight(.semibold)
                            .foregroundStyle(.orange)
                        Text(self.verificationSubtitle(certMissing: certMissing, deviceUnregistered: deviceUnregistered))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func verificationSubtitle(certMissing: Bool, deviceUnregistered: Bool) -> String
    {
        if certMissing && deviceUnregistered
        {
            return NSLocalizedString("Signing certificate & device registration pending", comment: "")
        }
        else if certMissing
        {
            return NSLocalizedString("Active signing certificate pending", comment: "")
        }
        else
        {
            return NSLocalizedString("Device registration pending", comment: "")
        }
    }

    // MARK: Display

    private var displaySection: some View
    {
        Section
        {
            self.storyboardRow(title: NSLocalizedString("Change App Icon", comment: ""), storyboardName: "Settings", identifier: "altAppIconsViewController")
        } header: {
            Text(NSLocalizedString("DISPLAY", comment: ""))
        } footer: {
            Text(NSLocalizedString("Personalize your SideStore experience by choosing an alternate app icon.", comment: ""))
        }
    }

    // MARK: Launch

    /// Ann's fork (2026-12-06): the page the app opens
    /// on at launch. This gets its own section because
    /// the DISPLAY section hides itself in the combined
    /// build — the picker started life in there and was
    /// invisible exactly where Ann runs the app. Values
    /// are the tab bar controller's tab indices; -1 =
    /// no preference (the app's built-in default).
    private var launchSection: some View
    {
        Section
        {
            Picker(selection: self.$launchTab)
            {
                Text("不设置").tag(-1)
                Text("应用").tag(1)
                Text("设置").tag(2)
            } label: {
                Text("启动默认页")
            }
            .onAppear
            {
                // 浏览（源页）就是应用的默认落点，不再单列一个
                // 选项；以前选过它的人存的是 0，归一回不设置
                // （Ann 2026-12-06 定）。
                if self.launchTab == 0
                {
                    self.launchTab = -1
                }
            }
        } header: {
            Text("显示")
        }
    }

    // MARK: App Refresh

    private var appRefreshSection: some View
    {
        Section
        {
            Toggle(NSLocalizedString("Background Refresh", comment: ""), isOn: self.$isBackgroundRefreshEnabled)
            Toggle(NSLocalizedString("Disable Idle Timeout", comment: ""), isOn: self.$isIdleTimeoutDisableEnabled)

            #if !os(tvOS)
            Toggle(NSLocalizedString("Use LocalDevVPN Loopback", comment: ""), isOn: self.$isLocalDevVPNLoopbackEnabled)
            Text("前台续签/安装/停用/删除调用回环开启/关闭")
                .font(.footnote)
                .foregroundColor(.secondary)

            if self.isLocalDevVPNLoopbackEnabled
            {
                HStack
                {
                    Text(NSLocalizedString("Turn On Shortcut", comment: ""))
                    Spacer()
                    TextField("TurnOnLocalDevVPN", text: self.$turnOnLocalDevVPNShortcutName)
                        .multilineTextAlignment(.trailing)
                        .foregroundColor(.secondary)
                        .autocorrectionDisabled()
                }

                HStack
                {
                    Text(NSLocalizedString("Turn Off Shortcut", comment: ""))
                    Spacer()
                    TextField("TurnOffLocalDevVPN", text: self.$turnOffLocalDevVPNShortcutName)
                        .multilineTextAlignment(.trailing)
                        .foregroundColor(.secondary)
                        .autocorrectionDisabled()
                }
            }
            #endif

            #if !os(tvOS)
            SwiftUI.Button
            {
                self.coordinator.addRefreshAppsShortcut()
            } label: {
                Text(NSLocalizedString("Allow Siri To Refresh Apps…", comment: ""))
            }

            // 后台续签快捷指令的安装入口（iCloud 链接）。两个形态
            // 的动作同名，快捷指令按装了哪个应用就绑哪个，所以一支
            // 通用、两个形态都显示这一行（Ann 2026-12-06 定）。
            SwiftUI.Button
            {
                if let url = URL(string: "https://www.icloud.com/shortcuts/56494e2917ed4217a434ad605f6d4070")
                {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("后台续签快捷指令")
            }

            // 上面那支快捷指令里没有打开回环软件的步骤，靠回环
            // 软件联网的人要自己往指令里加（Ann 2026-12-06 定）。
            Text("快捷指令内未包含LocalDevVPN的开关步骤，请手动添加。")
                .font(.footnote)
                .foregroundColor(.secondary)
            #endif

            if self.showsDisableAppLimit
            {
                Toggle(NSLocalizedString("Disable App Limit", comment: ""), isOn: self.disableAppLimitBinding)
            }

            NavigationLink
            {
                TutorialView()
            } label: {
                Text("操作教程合集")
            }
        } header: {
            Text(NSLocalizedString("REFRESHING APPS", comment: ""))
        } footer: {
            Text(NSLocalizedString("Enable Background Refresh to automatically refresh apps in the background when connected to Wi-Fi. \n\nEnable Disable Idle Timeout to allow SideStore to keep your device awake during a refresh or install of any apps.", comment: ""))
        }
    }

    // MARK: Techy Things

    private var techyThingsSection: some View
    {
        Section
        {
            NavigationLink
            {
                HealthCheckView()
            } label: {
                Text(NSLocalizedString("Health Check", comment: ""))
            }

            // Ann renamed this entry to just "Error Log"; the
            // literal Chinese title is used because the
            // translation module keys off the English source
            // string and would render "View Error Log" again.
            self.storyboardRow(title: "错误日志", storyboardName: "Settings", identifier: "errorLogViewController")

            NavigationLink
            {
                StorageExplorerView(onSelectFolder: { url in
                    self.coordinator.pushStorageExplorerFolder(url)
                })
                .onAppear
                {
                    StorageExplorerView.clearCache()
                }
            } label: {
                Text(NSLocalizedString("Storage Explorer", comment: ""))
            }

            // Ann moved "How it works" here from its own section,
            // directly under Storage Explorer.
            self.storyboardRow(title: NSLocalizedString("How it works", comment: ""), storyboardName: "Authentication", identifier: "instructionsViewController")

            SwiftUI.Button
            {
                self.coordinator.clearCache()
            } label: {
                Text(NSLocalizedString("Clear Data Cache…", comment: ""))
            }

            // Ann's fork (2026-12-05): backups left the
            // combined cache clear and got their own page,
            // where each one can be deleted individually.
            NavigationLink
            {
                AppBackupsView()
            } label: {
                HStack
                {
                    Text(NSLocalizedString("App Backups", comment: ""))
                    Spacer()
                    if let appBackupsSizeText
                    {
                        Text(appBackupsSizeText)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .task {
                CacheManager.shared.formattedAllBackupsSize { sizeString in
                    DispatchQueue.main.async {
                        self.appBackupsSizeText = sizeString
                    }
                }
            }
        } header: {
            Text(NSLocalizedString("TECHY THINGS", comment: ""))
        } footer: {
            Text(NSLocalizedString("Free up disk space by removing non-essential data, such as temporary files and cached images.", comment: ""))
        }
    }

    // MARK: Credits

    private var creditsSection: some View
    {
        Section
        {
            self.creditRow(role: NSLocalizedString("Developers", comment: ""), name: "SideStore Team")
            {
                self.coordinator.openTwitter(username: "sidestoreio")
            }

            self.creditRow(role: NSLocalizedString("UI Designer", comment: ""), name: "Fabian (thdev)")
            {
                self.coordinator.openTwitter(username: "sidestoreio")
            }

            self.creditRow(role: NSLocalizedString("Asset Designer", comment: ""), name: "Chris (LitRitt)")
            {
                self.coordinator.openTwitter(username: "lit_ritt")
            }

            self.storyboardRow(title: NSLocalizedString("Licenses", comment: ""), storyboardName: "Settings", identifier: "licensesViewController")
        } header: {
            Text(NSLocalizedString("CREDITS", comment: ""))
        }
    }

    private func creditRow(role: String, name: String, action: @escaping () -> Void) -> some View
    {
        SwiftUI.Button(action: action)
        {
            HStack
            {
                Text(role)
                Spacer()
                Text(name)
            }
        }
    }

    // MARK: Beta Testing

    private var betaTestingSection: some View
    {
        Section
        {
            Toggle(NSLocalizedString("Enable Beta Updates", comment: ""), isOn: self.$isBetaUpdatesEnabled)

            HStack
            {
                Text(NSLocalizedString("Beta Updates Track", comment: ""))
                Spacer()
                Menu
                {
                    ForEach(self.betaTrackOptions, id: \.self) { channel in
                        SwiftUI.Button
                        {
                            self.betaUpdatesTrack = channel
                        } label: {
                            if channel == self.currentBetaTrack
                            {
                                Label(channel, systemImage: "checkmark")
                            }
                            else
                            {
                                Text(channel)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4)
                    {
                        Text(self.currentBetaTrack)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!self.isBetaUpdatesEnabled)
            }
        } header: {
            Text(NSLocalizedString("BETA TESTING", comment: ""))
        } footer: {
            Text(NSLocalizedString(
                """
                Opt in for beta testing to receive regular updates and early previews of upcoming releases.\n
                Please note that these builds are experimental and may be unstable or break unexpectedly.
                """,
                comment: ""
            ))
        }
    }

    // MARK: Advanced Settings

    private var advancedSettingsSection: some View
    {
        Section
        {
            SwiftUI.Button
            {
                self.coordinator.sendFeedback()
            } label: {
                Text(NSLocalizedString("Send Feedback", comment: ""))
            }

            // Ann 2026-12-05: the renewal notifications'
            // three-way switch, directly under Send
            // Feedback. Literal Chinese like the tab name:
            // it passes the translator untouched, and the
            // senders read the same stored value.
            Picker(selection: self.renewalNotificationMode)
            {
                Text("关闭通知").tag(RenewalNotificationMode.off)
                Text("开启通知").tag(RenewalNotificationMode.on)
                Text("仅通知失败").tag(RenewalNotificationMode.failuresOnly)
            } label: {
                Text("续签通知")
            }

            self.storyboardRow(title: NSLocalizedString("View Refresh Attempts", comment: ""), storyboardName: "Settings", identifier: "refreshAttemptsViewController")

            NavigationLink
            {
                SideJITServerConfigView()
            } label: {
                Text(NSLocalizedString("SideJITServer", comment: ""))
            }

            NavigationLink
            {
                PairingFileManagementView()
            } label: {
                Text(NSLocalizedString("Pairing File Management", comment: ""))
            }

            if self.showsAnisetteServers
            {
                NavigationLink
                {
                    AnisetteServersView(
                        selected: UserDefaults.standard.menuAnisetteURL,
                        onResetAdiPb: {
                            self.coordinator.showAnisetteResetToast()
                        }
                    )
                } label: {
                    Text(NSLocalizedString("Anisette Servers", comment: ""))
                }
            }

            NavigationLink
            {
                ConnectionConfigView()
            } label: {
                Text(NSLocalizedString("Connection Config", comment: ""))
            }

            NavigationLink
            {
                BonjourDiscoveryView()
                    .navigationTitle(NSLocalizedString("Network Discovery", comment: ""))
            } label: {
                Text(NSLocalizedString("Network Discovery (mDNS)", comment: ""))
            }

            NavigationLink
            {
                DeveloperServicesView(presentingViewController: self.coordinator.host)
            } label: {
                Text(NSLocalizedString("Developer Portal Services", comment: ""))
            }

            NavigationLink
            {
                ProfileManagementView(presentingViewController: self.coordinator.host)
            } label: {
                Text(NSLocalizedString("Profiles Management", comment: ""))
            }

            NavigationLink
            {
                CertificatesView(presentingViewController: self.coordinator.host)
            } label: {
                Text(NSLocalizedString("Certificate Management", comment: ""))
            }

            NavigationLink
            {
                BackupAndRestoreView()
            } label: {
                Text(NSLocalizedString("Backup & Restore", comment: ""))
            }

            NavigationLink
            {
                UserCustomizationsView()
            } label: {
                Text(NSLocalizedString("User Customizations", comment: ""))
            }
        } header: {
            Text(NSLocalizedString("ADVANCED SETTINGS", comment: ""))
        }
    }

    // MARK: Diagnostics

    private var diagnosticsSection: some View
    {
        Section
        {
            NavigationLink
            {
                DeveloperOptionsView()
            } label: {
                Text(NSLocalizedString("Developer Options", comment: ""))
            }

            NavigationLink
            {
                ExperimentalFeaturesView()
            } label: {
                Text(NSLocalizedString("Experimental Features", comment: ""))
            }
        } header: {
            Text(NSLocalizedString("DIAGNOSTICS", comment: ""))
        }
    }

    // MARK: Footer (check for updates + version)

    private var appVersionText: String
    {
        return Bundle.Info.activeBundleVersion
    }

    private var iosVersionText: String
    {
        return "iOS \(UIDevice.current.systemVersion) (\(ProcessInfo.processInfo.operatingSystemBuild))"
    }

    /// The combined build's three-line version text (an LC
    /// line, an SS line, an iOS line), seeded into defaults
    /// by the LiveContainer hooks when the guest starts —
    /// the same string the old settings page's hooked label
    /// shows and copies. Absent in the standalone build,
    /// where the two lines above are the whole footer.
    private var combinedVersionLines: [String]?
    {
        guard let combined = UserDefaults.standard.string(forKey: "vaeann.combinedVersionString") else { return nil }
        let lines = combined.components(separatedBy: "\n")
        return lines.count == 3 ? lines : nil
    }

    private var footerSection: some View
    {
        Group
        {
            // Ann's fork: the social icon row and its "Follow
            // SideStore for updates" line are gone; a Check for
            // Updates row sits here instead, right below Credits.
            Section
            {
                SwiftUI.Button
                {
                    self.checkForUpdates()
                } label: {
                    HStack
                    {
                        // Chinese literals on purpose for this
                        // whole feature: no translation-table
                        // entries, and Chinese passes through.
                        Text("检查更新")
                            .foregroundStyle(.primary)
                        Spacer()
                        if self.hasSelfUpdate
                        {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                        }
                        Text(self.currentVersionText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if self.isCheckingForUpdates
                        {
                            ProgressView()
                        }
                    }
                }
                .disabled(self.isCheckingForUpdates)

                // Ann's fork: the stable picker lives on its
                // own row — tap it to browse and install any
                // promoted stable version. It is separate from
                // the update check, so the check flow never mixes
                // in version switching. Only while Beta is off:
                // history versions are all stable-line versions.
                // Also hidden while no stable release exists yet.
                if !self.isBetaUpdatesEnabled, self.hasStableRelease
                {
                    SwiftUI.Button
                    {
                        self.showHistoryVersions()
                    } label: {
                        HStack
                        {
                            Text("历史版本")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(self.latestStableVersionText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(self.isCheckingForUpdates)
                }
            }

            Section
            {
                VStack(spacing: 10)
                {
                    SwiftUI.Button
                    {
                        self.copyVersion()
                    } label: {
                        if self.versionCopied
                        {
                            HStack(spacing: 4)
                            {
                                Text(NSLocalizedString("Copied!", comment: ""))
                                    .font(.subheadline)
                                Text("✓")
                                    .foregroundStyle(.green)
                            }
                        }
                        else
                        {
                            VStack(spacing: 4)
                            {
                                if let lines = self.combinedVersionLines
                                {
                                    Text(lines[0])
                                        .font(.subheadline)
                                    Text(lines[1])
                                        .font(.subheadline)
                                    Text(lines[2])
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                else
                                {
                                    Text(self.appVersionText)
                                        .font(.subheadline)
                                    Text(self.iosVersionText)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
    }

    /// Refreshes the Check for Updates row's red dot and
    /// version text from the host app's own entry — the same
    /// InstalledApp.fetchAltStore lookup the Apps page uses, so
    /// both places always agree about which entry is "itself"
    /// (standalone SideStore, or the LiveContainer combo when
    /// running as its guest). Also refreshes the "历史版本"
    /// row's visibility and label from the same lookup.
    private func refreshSelfUpdateState()
    {
        let context = DatabaseManager.shared.viewContext
        if let installedApp = InstalledApp.fetchAltStore(in: context)
        {
            self.hasSelfUpdate = installedApp.hasUpdate
            self.currentVersionText = installedApp.version
            if let latestStable = installedApp.storeApp?.stableReleases.first(where: { $0.isSupported })
            {
                self.hasStableRelease = true
                self.latestStableVersionText = latestStable.version
            }
            else
            {
                self.hasStableRelease = false
                self.latestStableVersionText = ""
            }
        }
        else
        {
            self.hasSelfUpdate = false
            self.currentVersionText = Bundle.Info.activeBundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            self.hasStableRelease = false
            self.latestStableVersionText = ""
        }
    }

    /// Opens the stable-version picker for the host app itself.
    /// Called from the "历史版本" row only — it never runs as
    /// part of the update check, so the check flow stays exactly
    /// as it was.
    private func showHistoryVersions()
    {
        guard let host = self.coordinator.host,
              let installedApp = InstalledApp.fetchAltStore(in: DatabaseManager.shared.viewContext)
        else { return }

        StableVersionPicker.present(for: installedApp, from: host, onFinish: {
            self.refreshSelfUpdateState()
        })
    }

    /// Settings › Check for Updates: an explicit manual check,
    /// so — exactly like pull-to-refresh on the Apps page — it
    /// revives updates ignored earlier, and it stamps the
    /// shared last-check time so the Apps page's hourly
    /// auto-check doesn't immediately repeat the work. Found
    /// updates get the same alert the Apps page pops; no update
    /// answers with the stable-version picker instead of the
    /// old one-line "already the latest", and failures answer
    /// with a one-line alert.
    private func checkForUpdates()
    {
        guard !self.isCheckingForUpdates else { return }
        self.isCheckingForUpdates = true

        InstalledApp.clearIgnoredUpdates()
        UserDefaults.standard.set(Date(), forKey: "vaeann.lastUpdateCheckDate")

        Task { @MainActor in
            defer { self.isCheckingForUpdates = false }

            do
            {
                let (_, context) = try await AppManager.shared.fetchSources()
                try await context.performAsync {
                    try context.save()
                }
            }
            catch
            {
                self.refreshSelfUpdateState()
                self.checkFeedback = (error as NSError).localizedDescription
                return
            }

            self.refreshSelfUpdateState()

            guard let host = self.coordinator.host,
                  let installedApp = InstalledApp.fetchAltStore(in: DatabaseManager.shared.viewContext)
            else
            {
                self.checkFeedback = "已是最新版本"
                return
            }

            guard self.hasSelfUpdate else
            {
                // No update on the selected track: the check
                // just says so, exactly as it always did.
                // Version switching lives on the separate
                // "历史版本" row (Beta off only) now.
                self.checkFeedback = "已是最新版本"
                return
            }

            // Jump to the Apps page when the update starts
            // (Ann 2026-12-08): the update's progress shows
            // on the app's own row on the Apps page, and from
            // Settings you cannot see it unless you jump there.
            // Same hop as the detail/source/history-version
            // entries (TabBarController.showMyApps).
            let presented = SelfUpdateAlert.present(for: installedApp, from: host, onUpdateStarted: {
                (host.tabBarController as? TabBarController)?.showMyApps()
            }, onFinish: {
                self.refreshSelfUpdateState()
            })
            if !presented
            {
                self.checkFeedback = "已是最新版本"
            }
        }
    }

    /// Mirrors SettingsViewController.copyVersionLabelTapped().
    private func copyVersion()
    {
        #if !os(tvOS)
        let fullText = self.combinedVersionLines?.joined(separator: "\n") ?? "\(self.appVersionText)\n\(self.iosVersionText)"
        UIPasteboard.general.string = fullText.hasPrefix("Version ") ? String(fullText.dropFirst("Version ".count)) : fullText
        #endif

        self.versionCopied = true

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.versionCopied = false
        }
    }
}

// MARK: - Hosting controller

/// Hosts SettingsRootView as the root of the settings navigation stack.
/// Owns the pieces that belong to the view controller rather than the
/// view: the three-finger debug gesture and the deep link that targets
/// a page inside Settings (error log).
final class SettingsHostingController: UIHostingController<SettingsRootView>
{
    private var coordinator: SettingsRootCoordinator!
    private var debugGestureCounter = 0
    private weak var debugGestureTimer: Timer?

    init()
    {
        let coordinator = SettingsRootCoordinator()
        super.init(rootView: SettingsRootView(coordinator: coordinator))
        self.coordinator = coordinator

        self.title = NSLocalizedString("Settings", comment: "")
        self.navigationItem.largeTitleDisplayMode = .always
    }

    @MainActor
    required dynamic init?(coder aDecoder: NSCoder)
    {
        let coordinator = SettingsRootCoordinator()
        super.init(coder: aDecoder, rootView: SettingsRootView(coordinator: coordinator))
        self.coordinator = coordinator

        self.title = NSLocalizedString("Settings", comment: "")
        self.navigationItem.largeTitleDisplayMode = .always
    }

    override func viewDidLoad()
    {
        super.viewDidLoad()

        self.coordinator.host = self

        // Follow the theme color on this host's own view: the
        // page's button rows take their color from the host's
        // tint, and a window-level tint change does not reliably
        // reach this page (inside LiveContainer the window even
        // belongs to the host app). Rows Ann pinned to a fixed
        // color keep their own tint and are unaffected.
        self.view.tintColor = ThemeManager.shared.primaryColor
        NotificationCenter.default.addObserver(self, selector: #selector(SettingsHostingController.themeDidChange(_:)), name: ThemeManager.themeDidChangeNotification, object: nil)

        #if !os(tvOS)
        // --- iOS 26 fix (same as SettingsViewController) ---
        if #available(iOS 26.0, *)
        {
            let appearance = UINavigationBarAppearance()
            appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
            appearance.largeTitleTextAttributes = [.foregroundColor: UIColor.label]
            self.navigationController?.navigationBar.standardAppearance = appearance
            self.navigationController?.navigationBar.scrollEdgeAppearance = appearance
        }
        #endif

        let debugModeGestureRecognizer = UISwipeGestureRecognizer(target: self, action: #selector(SettingsHostingController.handleDebugModeGesture(_:)))
        debugModeGestureRecognizer.delegate = self
        debugModeGestureRecognizer.direction = .up
        #if !os(tvOS)
        debugModeGestureRecognizer.numberOfTouchesRequired = 3
        #endif
        self.view.addGestureRecognizer(debugModeGestureRecognizer)

        NotificationCenter.default.addObserver(self, selector: #selector(SettingsHostingController.openErrorLog(_:)), name: ToastView.openErrorLogNotification, object: nil)
    }

    @objc private func handleDebugModeGesture(_ gestureRecognizer: UISwipeGestureRecognizer)
    {
        self.debugGestureCounter += 1
        self.debugGestureTimer?.invalidate()

        if self.debugGestureCounter >= 3
        {
            self.debugGestureCounter = 0

            UserDefaults.standard.isDebugModeEnabled.toggle()
            self.coordinator.isDebugModeEnabled = UserDefaults.standard.isDebugModeEnabled
        }
        else
        {
            self.debugGestureTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] (timer) in
                self?.debugGestureCounter = 0
            }
        }
    }

    @objc private func themeDidChange(_ notification: Notification)
    {
        self.view.tintColor = ThemeManager.shared.primaryColor
    }

    @objc private func openErrorLog(_ notification: Notification)
    {
        guard self.presentedViewController == nil else { return }

        self.navigationController?.popViewController(animated: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            let viewController = UIStoryboard(name: "Settings", bundle: nil)
                .instantiateViewController(withIdentifier: "errorLogViewController")
            self?.navigationController?.pushViewController(viewController, animated: true)
        }
    }
}

extension SettingsHostingController: UIGestureRecognizerDelegate
{
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool
    {
        return true
    }
}
