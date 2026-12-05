//
//  UserCustomizationsView.swift
//  SideStore
//
//  Created by Magesh K on 8/2/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import Minimuxer

struct UserCustomizationsView: View {
    // Observed so the rows that read the theme color directly
    // (theme swatch, checkmarks) repaint when it changes.
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var selectedBackend: GatewayBackend = selectedGatewayBackendCache
    @State private var isBackgroundServiceEnabled: Bool = UserDefaults.standard.isBackgroundServiceEnabled
    @State private var selectedBackgroundServiceMode: BackgroundServiceMode = UserDefaults.standard.backgroundServiceMode
    @State private var useOnDeviceAnisette: Bool = UserDefaults.standard.useOnDeviceAnisette
    @State private var showAnisetteRestartConfirmation: Bool = false
    @State private var customizeInfoPlist: Bool = UserDefaults.standard.customizeInfoPlist
    @State private var preferSheetForInfoPlistCustomization: Bool = UserDefaults.standard.preferSheetForInfoPlistCustomization
    @State private var customizeEntitlements: Bool = UserDefaults.standard.customizeEntitlements
    @State private var preferSheetForEntitlementsCustomization: Bool = UserDefaults.standard.preferSheetForEntitlementsCustomization
    @State private var customizeAppId: Bool = UserDefaults.standard.customizeAppId
    @State private var customizeAppIcon: Bool = UserDefaults.standard.customizeAppIcon
    @State private var customizeProvisioningProfile: Bool = UserDefaults.standard.customizeProvisioningProfile
    @State private var customizeAppExtensions: AppExtensionCustomization = UserDefaults.standard.customizeAppExtensions
    @State private var appImportSourceMode: AppImportSourceMode = UserDefaults.standard.appImportSourceMode
    @State private var isInstallConfirmationEnabled: Bool = UserDefaults.standard.isInstallConfirmationEnabled
    @State private var isClearCustomizationsOnUninstallEnabled: Bool = UserDefaults.standard.isClearCustomizationsOnUninstallEnabled
    @State private var isAutoLaunchAppAfterInstallEnabled: Bool = UserDefaults.standard.isAutoLaunchAppAfterInstallEnabled
    @State private var autoFixAppGroupIDs: Bool = UserDefaults.standard.autoFixAppGroupIDs
    @State private var preferResignedIPA: Bool = UserDefaults.standard.preferResignedIPA
    @State private var pendingPreferIPAOngoing: Bool = false
    @State private var showPreferIPAToggleAlert: Bool = false
    @State private var isExportResignedAppEnabled: Bool = UserDefaults.standard.isExportResignedAppEnabled
    @State private var enableEMPforWireguard: Bool = UserDefaults.standard.enableEMPforWireguard
    @State private var pendingEMPOption: Bool = false
    @State private var showEMPRestartConfirmation: Bool = false
    @State private var pendingBackendOption: GatewayBackend? = nil
    @State private var showBackendRestartConfirmation: Bool = false
    @State private var skipNonCopyableFiles: Bool = UserDefaults.standard.skipNonCopyableBackupFiles
    @State private var appVerificationDisabled: Bool = UserDefaults.standard.appVerificationDisabled
    @State private var isBundleIDVerificationEnabled: Bool = UserDefaults.standard.isBundleIDVerificationEnabled
    @State private var isiOSVersionVerificationEnabled: Bool = UserDefaults.standard.isiOSVersionVerificationEnabled
    @State private var isAppVersionVerificationEnabled: Bool = UserDefaults.standard.isAppVersionVerificationEnabled
    @State private var isChecksumVerificationEnabled: Bool = UserDefaults.standard.isChecksumVerificationEnabled
    @State private var isFileSizeVerificationEnabled: Bool = UserDefaults.standard.isFileSizeVerificationEnabled
    @State private var permissionCheckingDisabled: Bool = UserDefaults.standard.permissionCheckingDisabled
    @State private var isCellularRefreshEnabled: Bool = UserDefaults.standard.isCellularRefreshEnabled
    @State private var turnOnDataShortcutName: String = UserDefaults.standard.turnOnDataShortcutName
    @State private var turnOffDataShortcutName: String = UserDefaults.standard.turnOffDataShortcutName
    @State private var turnOnBaseDelayText: String = {
        let delay = CellularRefreshManager.shared.turnOnDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOnDataBaseDelay
        return String(delay)
    }()
    @State private var turnOffBaseDelayText: String = {
        let delay = CellularRefreshManager.shared.turnOffDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOffDataBaseDelay
        return String(delay)
    }()
    @State private var wireGuardExportURL: URL? = nil

    @State private var isFreeAccount: Bool = false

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

    var body: some View {
        List {
            Section {
                NavigationLink(destination: ThemePickerView()) {
                    HStack {
                        Text("Theme Manager")
                        Spacer()
                        Circle()
                            .fill(Color(uiColor: themeManager.primaryColor))
                            .frame(width: 14, height: 14)
                    }
                }
            } header: {
                Text("APPEARANCE & THEMES")
            }

            Section {
                Toggle(isOn: Binding(
                    get: { useOnDeviceAnisette },
                    set: { newValue in
                        useOnDeviceAnisette = newValue
                        showAnisetteRestartConfirmation = true
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("On-Device Anisette")
                        Text("Run ADI emulation directly on device instead of remote servers")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                }

                NavigationLink(destination: AnisetteDataView()) {
                    Text("Anisette Client Configuration")
                }

                SwiftUI.Button(role: .destructive) {
                    presentResetAdiDialog()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reset adi.pb")
                        Text("Clear local Anisette provisioning data from Keychain")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("ANISETTE")
            }

            Section {
                NavigationLink(destination: SideSignConfigurationView()) {
                    Text("SideSign Client Configuration")
                }
            } header: {
                Text("SIDESIGN")
            }

            generalSection

            Section {
                Toggle("Disable All Verifications", isOn: Binding(
                    get: { appVerificationDisabled },
                    set: { newValue in
                        appVerificationDisabled = newValue
                        UserDefaults.standard.appVerificationDisabled = newValue
                    }
                ))

                Group {
                    Toggle("Bundle Identifier Check", isOn: Binding(
                        get: { isBundleIDVerificationEnabled },
                        set: { newValue in
                            isBundleIDVerificationEnabled = newValue
                            UserDefaults.standard.isBundleIDVerificationEnabled = newValue
                        }
                    ))

                    Toggle("iOS Version Check", isOn: Binding(
                        get: { isiOSVersionVerificationEnabled },
                        set: { newValue in
                            isiOSVersionVerificationEnabled = newValue
                            UserDefaults.standard.isiOSVersionVerificationEnabled = newValue
                        }
                    ))

                    Toggle("App Version Check", isOn: Binding(
                        get: { isAppVersionVerificationEnabled },
                        set: { newValue in
                            isAppVersionVerificationEnabled = newValue
                            UserDefaults.standard.isAppVersionVerificationEnabled = newValue
                        }
                    ))

                    Toggle("Checksum (SHA-256) Check", isOn: Binding(
                        get: { isChecksumVerificationEnabled },
                        set: { newValue in
                            isChecksumVerificationEnabled = newValue
                            UserDefaults.standard.isChecksumVerificationEnabled = newValue
                        }
                    ))

                    Toggle("App File Size Check", isOn: Binding(
                        get: { isFileSizeVerificationEnabled },
                        set: { newValue in
                            isFileSizeVerificationEnabled = newValue
                            UserDefaults.standard.isFileSizeVerificationEnabled = newValue
                        }
                    ))

                    Toggle("Permission Checks", isOn: Binding(
                        get: { !permissionCheckingDisabled },
                        set: { newValue in
                            permissionCheckingDisabled = !newValue
                            UserDefaults.standard.permissionCheckingDisabled = !newValue
                        }
                    ))
                }
                .disabled(appVerificationDisabled)
                .opacity(appVerificationDisabled ? 0.5 : 1.0)
            } header: {
                Text("APP VERIFICATION")
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Export WireGuard Config")
                        Text("Exports SideStore.conf to import into WireGuard VPN app")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    SwiftUI.Button(action: { exportWireGuardConfig() }) {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundColor(Color(uiColor: themeManager.primaryColor))
                    }
                }

                Toggle(isOn: Binding(
                    get: { enableEMPforWireguard },
                    set: { newValue in
                        pendingEMPOption = newValue
                        showEMPRestartConfirmation = true
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("EMProxy (WireGuard) Server")
                        Text("Restart required to apply changes")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("EMPROXY & WIREGUARD")
            }

            cellularRefreshShortcutsSection

            Section {
                ForEach(GatewayBackend.allCases, id: \.self) { backend in
                    SwiftUI.Button(action: {
                        if selectedBackend != backend {
                            if UserDefaults.standard.isMinimuxerBackendHotswapEnabled {
                                applyBackendChange(backend, restartRequired: false)
                            } else {
                                pendingBackendOption = backend
                                showBackendRestartConfirmation = true
                            }
                        }
                    }) {
                        HStack {
                            Text(backend.rawValue)
                                .foregroundColor(Color(uiColor: themeManager.primaryColor))
                            Spacer()
                            if selectedBackend == backend {
                                Image(systemName: "checkmark")
                                    .foregroundColor(Color(uiColor: themeManager.primaryColor))
                            }
                        }
                    }
                }
            } header: {
                Text("MINIMUXER BACKEND")
            }

            Section {
                Toggle("Enable Background Keepalive", isOn: Binding(
                    get: { isBackgroundServiceEnabled },
                    set: { newValue in
                        isBackgroundServiceEnabled = newValue
                        BackgroundServiceManager.setEnabled(newValue)
                    }
                ))

                ForEach(BackgroundServiceMode.allCases, id: \.self) { mode in
                    SwiftUI.Button(action: {
                        selectedBackgroundServiceMode = mode
                        BackgroundServiceManager.switchTo(mode: mode)
                    }) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(mode.displayName)
                                    .foregroundColor(Color(uiColor: themeManager.primaryColor))
                                Text(mode.subtitle)
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary.opacity(isBackgroundServiceEnabled ? 1.0 : 0.5))
                            }
                            Spacer()
                            if selectedBackgroundServiceMode == mode {
                                Image(systemName: "checkmark")
                                    .foregroundColor(isBackgroundServiceEnabled ? Color(uiColor: themeManager.primaryColor) : Color(UIColor { traits in traits.userInterfaceStyle == .dark ? UIColor.white.withAlphaComponent(0.3) : UIColor.black.withAlphaComponent(0.3) }))
                            }
                        }
                    }
                    .disabled(!isBackgroundServiceEnabled)
                }
            } header: {
                Text("BACKGROUND SERVICE")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("User Customizations")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .alert("Restart Required", isPresented: $showAnisetteRestartConfirmation) {
            SwiftUI.Button("Restart Now", role: .destructive) {
                Task {
                    await AuthManager.shared.signOut(keepCertificate: true, keepAnisetteData: false)
                    UserDefaults.standard.useOnDeviceAnisette = useOnDeviceAnisette
                    exit(0)
                }
            }
            SwiftUI.Button("Cancel", role: .cancel) {
                useOnDeviceAnisette = UserDefaults.standard.useOnDeviceAnisette
            }
        } message: {
            Text("Changing Anisette config will invalidate your current provisioned Anisette data and you will be signed out.\n\nThis action will require a restart, do you want to proceed?")
        }
        .alert("Restart Required", isPresented: $showEMPRestartConfirmation) {
            SwiftUI.Button("Restart Now", role: .destructive) {
                enableEMPforWireguard = pendingEMPOption
                UserDefaults.standard.enableEMPforWireguard = pendingEMPOption
                exit(0)
            }
            SwiftUI.Button("Cancel", role: .cancel) {}
        } message: {
            Text("Changing the EMProxy setting requires restarting SideStore. If canceled, changes will not be saved.")
        }
        .alert("Restart Required", isPresented: $showBackendRestartConfirmation) {
            SwiftUI.Button("Restart Now", role: .destructive) {
                if let newBackend = pendingBackendOption {
                    applyBackendChange(newBackend, restartRequired: true)
                }
            }
            SwiftUI.Button("Cancel", role: .cancel) {
                pendingBackendOption = nil
            }
        } message: {
            Text("Changing the Minimuxer backend requires restarting SideStore. If canceled, changes will not be saved.")
        }
        .alert(pendingPreferIPAOngoing ? "Prefer Resigned IPA" : "Prefer App Bundle", isPresented: $showPreferIPAToggleAlert) {
            SwiftUI.Button("Switch") {
                preferResignedIPA = pendingPreferIPAOngoing
                UserDefaults.standard.preferResignedIPA = pendingPreferIPAOngoing
            }
            SwiftUI.Button("Cancel", role: .cancel) {
                pendingPreferIPAOngoing = preferResignedIPA
            }
        } message: {
            if pendingPreferIPAOngoing {
                Text("Switching to Resigned IPA prioritizes install speed (~40% faster) by packaging an uncompressed IPA for fast transfer, but temporarily uses additional disk space during packaging.")
            } else {
                Text("Switching to App Bundle prioritizes storage efficiency by transferring the app bundle directly without packaging a temporary IPA, but transfer speeds will be noticeably slower.")
            }
        }
        .sheet(isPresented: Binding<Bool>(
            get: { wireGuardExportURL != nil },
            set: { if !$0 { wireGuardExportURL = nil } }
        )) {
            if let url = wireGuardExportURL {
                ActivityViewController(activityItems: [url])
            }
        }
        .alert(
            editDialog?.title ?? "",
            isPresented: Binding<Bool>(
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
        .task {
            isFreeAccount = (try? await AuthManager.shared.getAuthenticatedTeam())?.type == .free
        }
    }

    @ViewBuilder
    private var cellularRefreshShortcutsSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { isCellularRefreshEnabled },
                set: { newValue in
                    isCellularRefreshEnabled = newValue
                    CellularRefreshManager.shared.setEnabled(newValue)
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cellular Refresh")
                    Text("Automatically toggle cellular data via Shortcuts during refresh")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            SwiftUI.Button(action: openTurnOnShortcutDialog) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Turn On Cellular Shortcut")
                            .foregroundColor(Color(uiColor: themeManager.primaryColor))
                        Text("Name of the shortcut in Apple Shortcuts app")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(turnOnDataShortcutName.isEmpty ? AppConstants.Shortcuts.defaultTurnOnDataShortcutName : turnOnDataShortcutName)
                        .foregroundColor(.secondary)
                }
            }

            SwiftUI.Button(action: openTurnOffShortcutDialog) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Turn Off Cellular Shortcut")
                            .foregroundColor(Color(uiColor: themeManager.primaryColor))
                        Text("Name of the shortcut in Apple Shortcuts app")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(turnOffDataShortcutName.isEmpty ? AppConstants.Shortcuts.defaultTurnOffDataShortcutName : turnOffDataShortcutName)
                        .foregroundColor(.secondary)
                }
            }

            SwiftUI.Button(action: openTurnOnBaseDelayDialog) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Turn On Base Delay")
                            .foregroundColor(Color(uiColor: themeManager.primaryColor))
                        Text("Base wait time after turning on data (seconds, ≥ 0)")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(turnOnBaseDelayText.isEmpty ? String(AppConstants.Shortcuts.defaultTurnOnDataBaseDelay) : "\(turnOnBaseDelayText) s")
                        .foregroundColor(.secondary)
                }
            }

            SwiftUI.Button(action: openTurnOffBaseDelayDialog) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Turn Off Base Delay")
                            .foregroundColor(Color(uiColor: themeManager.primaryColor))
                        Text("Base wait time after turning off data (seconds, ≥ 0)")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(turnOffBaseDelayText.isEmpty ? String(AppConstants.Shortcuts.defaultTurnOffDataBaseDelay) : "\(turnOffBaseDelayText) s")
                        .foregroundColor(.secondary)
                }
            }

            SwiftUI.Button(action: resetCellularDefaults) {
                Text("Reset to Defaults")
                    .foregroundColor(.red)
            }
        } header: {
            Text("CELLULAR REFRESH")
        }
    }

    private func openTurnOnShortcutDialog() {
        editingValueText = turnOnDataShortcutName
        editDialog = EditDialogState(
            title: "Turn On Cellular Shortcut",
            message: "Name of the shortcut in Apple Shortcuts app",
            placeholder: AppConstants.Shortcuts.defaultTurnOnDataShortcutName,
            keyboardType: .default,
            onSave: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = trimmed.isEmpty ? AppConstants.Shortcuts.defaultTurnOnDataShortcutName : trimmed
                let sanitized = CellularRefreshManager.sanitizeShortcutName(resolved, fallback: AppConstants.Shortcuts.defaultTurnOnDataShortcutName)
                turnOnDataShortcutName = sanitized
                CellularRefreshManager.shared.setTurnOnDataShortcutName(sanitized)
            }
        )
    }

    private func openTurnOffShortcutDialog() {
        editingValueText = turnOffDataShortcutName
        editDialog = EditDialogState(
            title: "Turn Off Cellular Shortcut",
            message: "Name of the shortcut in Apple Shortcuts app",
            placeholder: AppConstants.Shortcuts.defaultTurnOffDataShortcutName,
            keyboardType: .default,
            onSave: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = trimmed.isEmpty ? AppConstants.Shortcuts.defaultTurnOffDataShortcutName : trimmed
                let sanitized = CellularRefreshManager.sanitizeShortcutName(resolved, fallback: AppConstants.Shortcuts.defaultTurnOffDataShortcutName)
                turnOffDataShortcutName = sanitized
                CellularRefreshManager.shared.setTurnOffDataShortcutName(sanitized)
            }
        )
    }

    private func openTurnOnBaseDelayDialog() {
        editingValueText = turnOnBaseDelayText
        editDialog = EditDialogState(
            title: "Turn On Base Delay",
            message: "Base wait time after turning on data (seconds, ≥ 0)",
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
            title: "Turn Off Base Delay",
            message: "Base wait time after turning off data (seconds, ≥ 0)",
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
        turnOnDataShortcutName = AppConstants.Shortcuts.defaultTurnOnDataShortcutName
        turnOffDataShortcutName = AppConstants.Shortcuts.defaultTurnOffDataShortcutName
        turnOnBaseDelayText = String(AppConstants.Shortcuts.defaultTurnOnDataBaseDelay)
        turnOffBaseDelayText = String(AppConstants.Shortcuts.defaultTurnOffDataBaseDelay)
    }

    private var customizeAppExtensionsBinding: Binding<AppExtensionCustomization> {
        Binding<AppExtensionCustomization>(
            get: { customizeAppExtensions },
            set: { newValue in
                customizeAppExtensions = newValue
                UserDefaults.standard.customizeAppExtensions = newValue
            }
        )
    }

    private var appImportSourceModeBinding: Binding<AppImportSourceMode> {
        Binding<AppImportSourceMode>(
            get: { appImportSourceMode },
            set: { newValue in
                appImportSourceMode = newValue
                UserDefaults.standard.appImportSourceMode = newValue
            }
        )
    }

    @ViewBuilder
    private var generalSection: some View {
        Section {
            Toggle("Customize Info.plist", isOn: Binding(
                get: { customizeInfoPlist },
                set: { newValue in
                    customizeInfoPlist = newValue
                    UserDefaults.standard.customizeInfoPlist = newValue
                }
            ))

            Toggle("Customize AppID", isOn: Binding(
                get: { customizeInfoPlist ? true : customizeAppId },
                set: { newValue in
                    customizeAppId = newValue
                    UserDefaults.standard.customizeAppId = newValue
                }
            ))
            .disabled(customizeInfoPlist)
            .opacity(customizeInfoPlist ? 0.4 : 1.0)

            Picker("自定义应用扩展", selection: customizeAppExtensionsBinding) {
                ForEach(AppExtensionCustomization.allCases) { (option: AppExtensionCustomization) in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.menu)
            .tint(Color(uiColor: themeManager.primaryColor))

            Picker("默认导入模式", selection: appImportSourceModeBinding) {
                ForEach(AppImportSourceMode.allCases) { (option: AppImportSourceMode) in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.menu)
            .tint(Color(uiColor: themeManager.primaryColor))

            Toggle(isOn: Binding(
                get: { isInstallConfirmationEnabled },
                set: { newValue in
                    isInstallConfirmationEnabled = newValue
                    UserDefaults.standard.isInstallConfirmationEnabled = newValue
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Confirm App Installation")
                    Text("Prompt for confirmation before installing or importing an app")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { isClearCustomizationsOnUninstallEnabled },
                set: { newValue in
                    isClearCustomizationsOnUninstallEnabled = newValue
                    UserDefaults.standard.isClearCustomizationsOnUninstallEnabled = newValue
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Clear Customizations on Uninstall")
                    Text("Reset assigned profiles, custom certificates, and metadata when an app is deleted")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { isAutoLaunchAppAfterInstallEnabled },
                set: { newValue in
                    isAutoLaunchAppAfterInstallEnabled = newValue
                    UserDefaults.standard.isAutoLaunchAppAfterInstallEnabled = newValue
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Launch App After Install")
                    Text("Automatically open apps after installation completes")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            Toggle("Customize Entitlements", isOn: Binding(
                get: { customizeEntitlements },
                set: { newValue in
                    customizeEntitlements = newValue
                    UserDefaults.standard.customizeEntitlements = newValue
                }
            ))

            Toggle(isOn: Binding(
                get: { isFreeAccount ? true : autoFixAppGroupIDs },
                set: { newValue in
                    guard !isFreeAccount else { return }
                    autoFixAppGroupIDs = newValue
                    UserDefaults.standard.autoFixAppGroupIDs = newValue
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Fix AppGroup IDs")
                    Text(isFreeAccount ? "Required for free developer accounts" : "Automatically fix App Group casing mismatches")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            .disabled(isFreeAccount)

            Toggle(isOn: Binding(
                get: { customizeAppIcon },
                set: { newValue in
                    customizeAppIcon = newValue
                    UserDefaults.standard.customizeAppIcon = newValue
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Customize App Icon")
                    Text("Prompt to choose a custom icon before installing")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { customizeProvisioningProfile },
                set: { newValue in
                    customizeProvisioningProfile = newValue
                    UserDefaults.standard.customizeProvisioningProfile = newValue
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Customize Provisioning Profile")
                    Text("Prompt to select a provisioning profile before installing")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { preferResignedIPA },
                set: { newValue in
                    pendingPreferIPAOngoing = newValue
                    showPreferIPAToggleAlert = true
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prefer Resigned IPA")
                    Text("Prefer IPA (speed) vs App (storage) efficiency")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            Toggle("Export Resigned IPAs", isOn: Binding(
                get: { isExportResignedAppEnabled },
                set: { newValue in
                    isExportResignedAppEnabled = newValue
                    UserDefaults.standard.isExportResignedAppEnabled = newValue
                }
            ))

            Toggle("Skip Uncopyable Backup Files", isOn: Binding(
                get: { skipNonCopyableFiles },
                set: { newValue in
                    skipNonCopyableFiles = newValue
                    UserDefaults.standard.skipNonCopyableBackupFiles = newValue
                }
            ))

            Toggle(isOn: Binding(
                get: { preferSheetForInfoPlistCustomization },
                set: { newValue in
                    preferSheetForInfoPlistCustomization = newValue
                    UserDefaults.standard.preferSheetForInfoPlistCustomization = newValue
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prefer Sheet for Info.plist")
                    Text("Use sheet instead of dialog")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            .disabled(!customizeInfoPlist)
            .opacity(!customizeInfoPlist ? 0.4 : 1.0)

            Toggle(isOn: Binding(
                get: { preferSheetForEntitlementsCustomization },
                set: { newValue in
                    preferSheetForEntitlementsCustomization = newValue
                    UserDefaults.standard.preferSheetForEntitlementsCustomization = newValue
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prefer Sheet for Entitlements")
                    Text("Use sheet instead of dialog")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            .disabled(!customizeEntitlements)
            .opacity(!customizeEntitlements ? 0.4 : 1.0)
        } header: {
            Text("GENERAL")
        }
    }

    private func exportWireGuardConfig() {
        guard let url = Bundle.main.url(forResource: "SideStore", withExtension: "conf") else {
            if let top = UIApplication.shared.topViewController() {
                let toastView = ToastView(text: NSLocalizedString("SideStore.conf missing!", comment: ""), detailText: "Unable to locate SideStore.conf in bundle resources.")
                toastView.show(in: top)
            }
            return
        }
        wireGuardExportURL = url
    }

    private func presentResetAdiDialog() {
        guard let top = UIApplication.shared.topViewController() else { return }
        let alertController = UIAlertController(
            title: NSLocalizedString("Reset adi.pb", comment: ""),
            message: NSLocalizedString("This will sign you out of Apple ID in SideStore and clear the provisioned adi.pb data from your Keychain. Your active signing certificate will be preserved.", comment: ""),
            preferredStyle: .alert
        )
        let contentVC = ResetAdiAlertViewController()
        alertController.setValue(contentVC, forKey: "contentViewController")
        
        let cancelAction = UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel, handler: nil)
        let resetAction = UIAlertAction(title: NSLocalizedString("Reset & Sign Out", comment: ""), style: .destructive) { _ in
            let keepHeaders = contentVC.isKeepHeadersChecked
            Task {
                await AuthManager.shared.signOut(keepCertificate: true, keepAnisetteData: false, keepAnisetteHeaders: keepHeaders)
                debugLog("Reset adi.pb (keepAnisetteHeaders: \(keepHeaders)) and signed out")
                if let topVC = UIApplication.shared.topViewController() {
                    let detail = keepHeaders
                        ? NSLocalizedString("Signed out of Apple ID. You can now sign back in with fresh provisioning.", comment: "")
                        : NSLocalizedString("Signed out of Apple ID. Reset adi.pb and header configs to defaults.", comment: "")
                    ToastView(
                        text: NSLocalizedString("Cleared adi.pb!", comment: ""),
                        detailText: detail
                    ).show(in: topVC)
                }
            }
        }
        
        alertController.addAction(cancelAction)
        alertController.addAction(resetAction)
        top.present(alertController, animated: true, completion: nil)
    }

    private func applyBackendChange(_ newBackend: GatewayBackend, restartRequired: Bool) {
        selectedBackend = newBackend
        selectedGatewayBackendCache = newBackend
        UserDefaults.standard.minimuxerGatewayBackend = newBackend.rawValue
        UserDefaults.standard.synchronize()
        if restartRequired {
            exit(0)
        } else {
            syncMinimuxerBackendFromUserDefaults()
        }
    }
}
