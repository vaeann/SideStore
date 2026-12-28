//
//  RenewalLoopbackSettingsView.swift
//  SideStore
//
//  Ann (2026-12-11): 「续签与回环」page — every refresh /
//  loopback / cellular row in one group, moved out of the
//  settings root and the customizations page. UI move and
//  renames only; same UserDefaults keys and actions.
//

import SwiftUI
@preconcurrency import UIKit
#if !os(tvOS)
import WebKit
#endif

struct RenewalLoopbackSettingsView: View
{
    @ObservedObject var coordinator: SettingsRootCoordinator
    @ObservedObject private var themeManager = ThemeManager.shared

    @AppStorage("isBackgroundRefreshEnabled") private var isBackgroundRefreshEnabled: Bool = false
    @AppStorage("isIdleTimeoutDisableEnabled") private var isIdleTimeoutDisableEnabled: Bool = false
    @AppStorage("isLocalDevVPNLoopbackEnabled") private var isLocalDevVPNLoopbackEnabled: Bool = false
    @AppStorage("isAutoHotspotEnabled") private var isAutoHotspotEnabled: Bool = true
    @State private var isCellularRefreshEnabled: Bool = UserDefaults.standard.isCellularRefreshEnabled
    @State private var cellularLoopbackShortcutName: String = UserDefaults.standard.cellularLoopbackShortcutName
    @State private var turnOnBaseDelayText: String = {
        let delay = CellularRefreshManager.shared.turnOnDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOnDataBaseDelay
        return String(delay)
    }()
    @State private var turnOffBaseDelayText: String = {
        let delay = CellularRefreshManager.shared.turnOffDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOffDataBaseDelay
        return String(delay)
    }()

    struct EditDialogState: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let placeholder: String
        let keyboardType: UIKeyboardType
        let onSave: (String) -> Void
    }

    @State private var editDialog: EditDialogState? = nil
    @State private var editingValueText: String = ""
    @State private var showsShortcutGuide: Bool = false

    /// Mirrors AppRefreshRow's condition for showing "Disable App Limit".
    private var showsDisableAppLimit: Bool
    {
        return UserDefaults.standard.isCowExploitSupported || !ProcessInfo().sparseRestorePatched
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

    private func rowLabel(_ title: String, _ detail: String) -> some View
    {
        VStack(alignment: .leading, spacing: 2)
        {
            Text(title)
            Text(detail)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
    }

    var body: some View
    {
        List
        {
            Section
            {
                Toggle(isOn: self.$isBackgroundRefreshEnabled)
                {
                    self.rowLabel("后台刷新", "连接 Wi-Fi 时自动在后台续签应用")
                }
                .disabled(Source.isCombinedBuild)

                Toggle(isOn: self.$isIdleTimeoutDisableEnabled)
                {
                    self.rowLabel("禁用空闲超时", "安装/刷新期间设备不会锁屏")
                }

                #if !os(tvOS)
                Toggle(isOn: self.$isLocalDevVPNLoopbackEnabled)
                {
                    self.rowLabel("使用 LocalDevVPN 回环", "前台续签/安装/停用/删除自动开关回环")
                }

                SwiftUI.Button
                {
                    self.coordinator.addRefreshAppsShortcut()
                } label: {
                    self.rowLabel("允许 Siri 刷新应用", "可以用 Siri 喊刷新")
                }
                #endif

                Toggle(isOn: Binding(
                    get: { isCellularRefreshEnabled },
                    set: { newValue in
                        isCellularRefreshEnabled = newValue
                        CellularRefreshManager.shared.setEnabled(newValue)
                    }
                )) {
                    self.rowLabel("蜂窝网络刷新", "允许蜂窝网络下进行安装、签名、续签操作")
                }

                // Ann (2026-12-26): below 蜂窝网络刷新.
                // Hidden without a Lockdown record, where
                // direct cannot work and the switch would
                // do nothing; the stored value is kept.
                if DirectLockdown.hasLockdownRecord(log: false) {
                    Toggle(isOn: self.$isAutoHotspotEnabled)
                    {
                        self.rowLabel("自动开启热点", "纯蜂窝时用快捷指令开启个人热点，免回环直连")
                    }
                }

                // Ann (2026-12-11): one shortcut for loopback
                // and cellular on/off; always shown, not tied
                // to the loopback toggle above.
                SwiftUI.Button(action: openCellularLoopbackShortcutDialog) {
                    HStack {
                        self.rowLabel("蜂窝回环快捷指令名称", "用于前台操作时调用对应的快捷指令")
                        Spacer()
                        Text(cellularLoopbackShortcutName.isEmpty ? AppConstants.Shortcuts.defaultCellularLoopbackShortcutName : cellularLoopbackShortcutName)
                            .foregroundColor(.secondary)
                    }
                }

                #if !os(tvOS)
                // 快捷指令下载入口（Ann 2026-12-26 定：蜂窝回环与后台
                // 续签两个快捷指令合并一个入口，打开 GitHub 上的教程页，
                // 页里分两部分放图片和快捷指令链接，换图换链接只改仓库
                // 不用重新打包；页面不进 IPA，包里只有这个页面链接。
                // 应用内弹窗打开，不跳 Safari：jsDelivr 把 HTML 当纯文本
                // 发，打开是页面源码，所以页面走 GitHub Pages 渲染，
                // 页里图片是相对路径跟着同一站加载；后面补图只改仓库
                // 页面，不用重新构建）。
                SwiftUI.Button
                {
                    self.showsShortcutGuide = true
                } label: {
                    self.rowLabel("快捷指令下载", "蜂窝回环与后台续签快捷指令")
                }
                #endif

                SwiftUI.Button(action: openTurnOnBaseDelayDialog) {
                    HStack {
                        self.rowLabel("开启蜂窝基础延迟", "开数据后等待秒数")
                        Spacer()
                        Text(turnOnBaseDelayText.isEmpty ? String(AppConstants.Shortcuts.defaultTurnOnDataBaseDelay) : "\(turnOnBaseDelayText) s")
                            .foregroundColor(.secondary)
                    }
                }

                SwiftUI.Button(action: openTurnOffBaseDelayDialog) {
                    HStack {
                        self.rowLabel("关闭蜂窝基础延迟", "关数据后等待秒数")
                        Spacer()
                        Text(turnOffBaseDelayText.isEmpty ? String(AppConstants.Shortcuts.defaultTurnOffDataBaseDelay) : "\(turnOffBaseDelayText) s")
                            .foregroundColor(.secondary)
                    }
                }

                SwiftUI.Button(action: resetCellularDefaults) {
                    self.rowLabel("恢复默认设置", "蜂窝相关恢复默认")
                        .foregroundColor(.red)
                }

                if self.showsDisableAppLimit
                {
                    Toggle(NSLocalizedString("Disable App Limit", comment: ""), isOn: self.disableAppLimitBinding)
                }
            } header: {
                Text("续签与回环")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("续签与回环")
        .tint(Color(uiColor: themeManager.primaryColor))
        #if !os(tvOS)
        .sheet(isPresented: self.$showsShortcutGuide)
        {
            if let url = URL(string: "https://vaeann.github.io/AltSource/cellular-loopback/")
            {
                ShortcutGuideCardView(url: url)
            }
        }
        #endif
        .alert(
            editDialog?.title ?? "",
            isPresented: Binding(
                get: { editDialog != nil },
                set: { if !$0 { editDialog = nil } }
            )
        ) {
            TextField(editDialog?.placeholder ?? "", text: $editingValueText)
                #if !os(tvOS)
                .keyboardType(editDialog?.keyboardType ?? .default)
                #endif
            SwiftUI.Button("OK") {
                if let dialog = editDialog {
                    dialog.onSave(editingValueText)
                }
                editDialog = nil
            }
            SwiftUI.Button("Cancel", role: .cancel) {
                editDialog = nil
            }
        } message: {
            Text(editDialog?.message ?? "")
        }
    }

    private func openCellularLoopbackShortcutDialog() {
        editingValueText = cellularLoopbackShortcutName
        editDialog = EditDialogState(
            title: "蜂窝回环快捷指令名称",
            message: "用于前台操作时调用对应的快捷指令",
            placeholder: AppConstants.Shortcuts.defaultCellularLoopbackShortcutName,
            keyboardType: .default,
            onSave: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = trimmed.isEmpty ? AppConstants.Shortcuts.defaultCellularLoopbackShortcutName : trimmed
                let sanitized = CellularRefreshManager.sanitizeShortcutName(resolved, fallback: AppConstants.Shortcuts.defaultCellularLoopbackShortcutName)
                cellularLoopbackShortcutName = sanitized
                CellularRefreshManager.shared.setCellularLoopbackShortcutName(sanitized)
            }
        )
    }

    private func openTurnOnBaseDelayDialog() {
        editingValueText = turnOnBaseDelayText
        editDialog = EditDialogState(
            title: "开启蜂窝基础延迟",
            message: "开数据后等待秒数",
            placeholder: String(AppConstants.Shortcuts.defaultTurnOnDataBaseDelay),
            keyboardType: .decimalPad,
            onSave: { newValue in
                let filtered = newValue.filter { "0123456789.".contains($0) }
                if let delay = Double(filtered), delay >= 0 {
                    turnOnBaseDelayText = String(delay)
                    CellularRefreshManager.shared.setTurnOnDataBaseDelayOverride(delay)
                } else {
                    turnOnBaseDelayText = String(AppConstants.Shortcuts.defaultTurnOnDataBaseDelay)
                    CellularRefreshManager.shared.setTurnOnDataBaseDelayOverride(nil)
                }
            }
        )
    }

    private func openTurnOffBaseDelayDialog() {
        editingValueText = turnOffBaseDelayText
        editDialog = EditDialogState(
            title: "关闭蜂窝基础延迟",
            message: "关数据后等待秒数",
            placeholder: String(AppConstants.Shortcuts.defaultTurnOffDataBaseDelay),
            keyboardType: .decimalPad,
            onSave: { newValue in
                let filtered = newValue.filter { "0123456789.".contains($0) }
                if let delay = Double(filtered), delay >= 0 {
                    turnOffBaseDelayText = String(delay)
                    CellularRefreshManager.shared.setTurnOffDataBaseDelayOverride(delay)
                } else {
                    turnOffBaseDelayText = String(AppConstants.Shortcuts.defaultTurnOffDataBaseDelay)
                    CellularRefreshManager.shared.setTurnOffDataBaseDelayOverride(nil)
                }
            }
        )
    }

    private func resetCellularDefaults() {
        CellularRefreshManager.shared.resetToDefaults()
        cellularLoopbackShortcutName = AppConstants.Shortcuts.defaultCellularLoopbackShortcutName
        turnOnBaseDelayText = String(AppConstants.Shortcuts.defaultTurnOnDataBaseDelay)
        turnOffBaseDelayText = String(AppConstants.Shortcuts.defaultTurnOffDataBaseDelay)
    }
}

#if !os(tvOS)
/// Shortcut guide as an in-app card (Ann 2026-12-28): same
/// full-page sheet size as the old Safari popup, but no browser
/// chrome — just a title, a close button, and the page itself.
/// Shortcut import links leave the app; the full-size action
/// images open inside the card with a back button.
struct ShortcutGuideCardView: View
{
    let url: URL
    var title: String = "快捷指令下载"

    @Environment(\.dismiss) private var dismiss
    @State private var isLoading: Bool = true
    @State private var loadFailed: Bool = false
    @State private var canGoBack: Bool = false
    @State private var currentPath: String = ""
    @State private var goBackToken: Int = 0
    @State private var reloadToken: Int = 0

    /// Title follows the page actually showing: jumping from
    /// the tutorial to the shortcut guide (or back) renames
    /// the card instead of keeping the entry title
    /// (Ann 2026-12-28).
    private var displayTitle: String
    {
        if self.currentPath.contains("cellular-loopback")
        {
            return "快捷指令下载"
        }
        if self.currentPath.contains("/tutorial")
        {
            return "操作教程说明"
        }
        return self.title
    }

    /// Native liquid-glass round button (iOS 26+), same
    /// component and size on both sides; older systems get
    /// a plain filled circle (Ann 2026-12-28).
    @ViewBuilder
    private func glassRoundButton(systemName: String, action: @escaping () -> Void) -> some View
    {
        if #available(iOS 26.0, *)
        {
            SwiftUI.Button(action: action)
            {
                Image(systemName: systemName)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.primary)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
        }
        else
        {
            SwiftUI.Button(action: action)
            {
                Image(systemName: systemName)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color(.secondarySystemFill)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
    }

    var body: some View
    {
        VStack(spacing: 0)
        {
            ZStack
            {
                Text(self.displayTitle)
                    .font(.system(size: 17, weight: .semibold))

                HStack
                {
                    // Equal-width zones both sides so the title
                    // stays truly centred whether or not the
                    // back button is showing.
                    ZStack(alignment: .leading)
                    {
                        if self.canGoBack
                        {
                            self.glassRoundButton(systemName: "chevron.left")
                            {
                                self.goBackToken += 1
                            }
                        }
                    }
                    .frame(width: 72, alignment: .leading)

                    Spacer()

                    ZStack(alignment: .trailing)
                    {
                        self.glassRoundButton(systemName: "xmark")
                        {
                            self.dismiss()
                        }
                    }
                    .frame(width: 72, alignment: .trailing)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 60)

            Divider()

            ZStack
            {
                ShortcutGuideWebView(
                    url: self.url,
                    isLoading: self.$isLoading,
                    loadFailed: self.$loadFailed,
                    canGoBack: self.$canGoBack,
                    currentPath: self.$currentPath,
                    goBackToken: self.goBackToken,
                    reloadToken: self.reloadToken
                )

                if self.loadFailed
                {
                    VStack(spacing: 12)
                    {
                        Text("页面加载失败")
                            .foregroundColor(.secondary)

                        SwiftUI.Button("重试")
                        {
                            self.loadFailed = false
                            self.reloadToken += 1
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemBackground))
                }
                else if self.isLoading
                {
                    ProgressView()
                }
            }
        }
    }
}

private struct ShortcutGuideWebView: UIViewRepresentable
{
    let url: URL
    @Binding var isLoading: Bool
    @Binding var loadFailed: Bool
    @Binding var canGoBack: Bool
    @Binding var currentPath: String
    let goBackToken: Int
    let reloadToken: Int

    func makeCoordinator() -> Coordinator
    {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView
    {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: self.url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context)
    {
        context.coordinator.parent = self

        if context.coordinator.lastGoBackToken != self.goBackToken
        {
            context.coordinator.lastGoBackToken = self.goBackToken
            if webView.canGoBack
            {
                webView.goBack()
            }
        }

        if context.coordinator.lastReloadToken != self.reloadToken
        {
            context.coordinator.lastReloadToken = self.reloadToken
            webView.load(URLRequest(url: self.url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate
    {
        var parent: ShortcutGuideWebView
        var lastGoBackToken: Int = 0
        var lastReloadToken: Int = 0

        init(_ parent: ShortcutGuideWebView)
        {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void)
        {
            guard let url = navigationAction.request.url else
            {
                decisionHandler(.allow)
                return
            }

            // Import links and anything off the guide site leave
            // the app; the guide page and its images stay inside.
            if url.host != self.parent.url.host
            {
                decisionHandler(.cancel)
                UIApplication.shared.open(url)
                return
            }

            // Image links use target="_blank"; load them in this
            // same web view so back returns to the guide.
            if navigationAction.targetFrame == nil
            {
                decisionHandler(.cancel)
                webView.load(navigationAction.request)
                return
            }

            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!)
        {
            self.parent.isLoading = true
            self.parent.canGoBack = webView.canGoBack
            self.parent.currentPath = webView.url?.path ?? ""
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!)
        {
            self.parent.isLoading = false
            self.parent.loadFailed = false
            self.parent.canGoBack = webView.canGoBack
            self.parent.currentPath = webView.url?.path ?? ""
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error)
        {
            self.handleFailure(webView, error: error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error)
        {
            self.handleFailure(webView, error: error)
        }

        private func handleFailure(_ webView: WKWebView, error: Error)
        {
            // Going back or cancelling a load reports as cancelled;
            // that is not a failure worth showing retry for.
            if (error as NSError).code == NSURLErrorCancelled
            {
                return
            }

            self.parent.isLoading = false
            self.parent.loadFailed = true
            self.parent.canGoBack = webView.canGoBack
        }
    }
}
#endif
