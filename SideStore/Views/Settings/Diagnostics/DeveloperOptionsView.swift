//
//  DeveloperOptionsView.swift
//  SideStore
//
//  Created by Magesh K on 8/2/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import CoreData
import UniformTypeIdentifiers
#if !os(tvOS)
import WidgetKit
#else
import TVServices
#endif
import SideSign
import MinimuxerCommon

struct DeveloperOptionsView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var responseCachingDisabled: Bool = UserDefaults.standard.responseCachingDisabled
    @State private var isVerboseOperationsLoggingEnabled: Bool = UserDefaults.standard.isVerboseOperationsLoggingEnabled
    @State private var isSideStoreVerboseLoggingEnabled: Bool = UserDefaults.standard.isSideStoreVerboseLoggingEnabled
    @State private var isAltWidgetVerboseLoggingEnabled: Bool = WidgetDataManager.shared.isVerboseLoggingEnabled
    @State private var isSideSignVerboseLoggingEnabled: Bool = UserDefaults.standard.isAltSignVerboseLoggingEnabled
    @State private var isMinimuxerVerboseLoggingEnabled: Bool = UserDefaults.standard.isMinimuxerVerboseLoggingEnabled
    @State private var isRotateLogsOnStartupEnabled: Bool = UserDefaults.standard.isRotateLogsOnStartupEnabled
    @State private var recreateDatabaseOnNextStart: Bool = UserDefaults.standard.recreateDatabaseOnNextStart
    @State private var alwaysShowWireGuardConfig: Bool = UserDefaults.standard.alwaysShowWireGuardConfig
    @State private var acceptIPv6ConnectionConfig: Bool = UserDefaults.standard.acceptIPv6ConnectionConfig
    @State private var isAutoRetryRemotePairingPortEnabled: Bool = UserDefaults.standard.isAutoRetryRemotePairingPortEnabled
    @State private var tcpProbeTimeoutText: String = ""
    
    @State private var isExportingDB: Bool = false
    @State private var showDeleteConfirmation: Bool = false
    @State private var showClearRefreshAttemptsConfirmation: Bool = false
    @State private var showClearKeychainConfirmation: Bool = false
    @State private var showExportPasswordPrompt: Bool = false
    @State private var exportCertPassword: String = ""
    @State private var showOnboardingSheet: Bool = false
    @State private var isDumpingProfiles: Bool = false
    @State private var showDumpProfilesAlert: Bool = false
    @State private var dumpProfilesAlertMessage: String = ""
    
    var body: some View {
        List {
            Section {
                Toggle("Disable URL Response Caching", isOn: Binding(
                    get: { responseCachingDisabled },
                    set: { newValue in
                        responseCachingDisabled = newValue
                        UserDefaults.standard.responseCachingDisabled = newValue
                    }
                ))

                Toggle("Rotate Logs on Startup", isOn: Binding(
                    get: { isRotateLogsOnStartupEnabled },
                    set: { newValue in
                        isRotateLogsOnStartupEnabled = newValue
                        UserDefaults.standard.isRotateLogsOnStartupEnabled = newValue
                        let suffixFormat: SuffixFormat = newValue ? .timestamp : .none
                        if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
                            appDelegate.consoleLog.updateConfiguration(baseName: "console", suffixFormat: suffixFormat, policy: .immediate)
                        }
                    }
                ))

                Toggle("SideStore Verbose Logging", isOn: Binding(
                    get: { isSideStoreVerboseLoggingEnabled },
                    set: { newValue in
                        isSideStoreVerboseLoggingEnabled = newValue
                        UserDefaults.standard.isSideStoreVerboseLoggingEnabled = newValue
                        SideStoreLogging.setLogging(newValue)
                    }
                ))

                #if !os(tvOS)
                let title = "Widget Verbose Logging"
                #else
                let title = "Top Shelf Verbose Logging"
                #endif
                Toggle(isOn: Binding(
                    get: { isAltWidgetVerboseLoggingEnabled },
                    set: { newValue in
                        isAltWidgetVerboseLoggingEnabled = newValue
                        WidgetDataManager.shared.isVerboseLoggingEnabled = newValue
                    }
                )) {
                    Text(title)
                }

                Toggle("SideSign Verbose Logging", isOn: Binding(
                    get: { isSideSignVerboseLoggingEnabled },
                    set: { newValue in
                        isSideSignVerboseLoggingEnabled = newValue
                        UserDefaults.standard.isAltSignVerboseLoggingEnabled = newValue
                        SideSignLogging.setLogging(newValue)
                    }
                ))

                Toggle("Minimuxer Verbose Logging", isOn: Binding(
                    get: { isMinimuxerVerboseLoggingEnabled },
                    set: { newValue in
                        isMinimuxerVerboseLoggingEnabled = newValue
                        UserDefaults.standard.isMinimuxerVerboseLoggingEnabled = newValue
                        minimuxerSetLogging(newValue)
                    }
                ))

                Toggle("Operations Verbose Logging", isOn: Binding(
                    get: { isVerboseOperationsLoggingEnabled },
                    set: { newValue in
                        isVerboseOperationsLoggingEnabled = newValue
                        UserDefaults.standard.isVerboseOperationsLoggingEnabled = newValue
                    }
                ))

                NavigationLink(destination: OperationsLoggingControlView()) {
                    Text("Operations Logging Control")
                }
            } header: {
                Text("LOGGING & DIAGNOSTICS")
            }

            Section {
                SwiftUI.Button(action: { triggerReloadAllWidgets() }) {
                    #if !os(tvOS)
                    Text("Reload All Widgets")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                    #else
                    Text("Reload Top Shelf")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                    #endif
                }

                SwiftUI.Button(action: { triggerRotateWidgetLog() }) {
                    #if !os(tvOS)
                    Text("Rotate Widget Log")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                    #else
                    Text("Rotate Top Shelf Log")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                    #endif
                }
            } header: {
                #if !os(tvOS)
                Text("WIDGET OPTIONS")
                #else
                Text("TOP SHELF OPTIONS")
                #endif
            }

            Section {
                SwiftUI.Button(action: { exportDatabase() }) {
                    HStack {
                        Text("Export Database")
                            .foregroundColor(Color(uiColor: themeManager.primaryColor))
                        Spacer()
                        if isExportingDB {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: Color(uiColor: .secondaryLabel)))
                        }
                    }
                }
                .disabled(isExportingDB)

                SwiftUI.Button(action: { showClearRefreshAttemptsConfirmation = true }) {
                    Text("Clear Refresh Attempts")
                        .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.27))
                }

                SwiftUI.Button(action: { showDeleteConfirmation = true }) {
                    Text("Delete Database")
                        .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.27))
                }

                SwiftUI.Button(action: { showClearKeychainConfirmation = true }) {
                    Text("Clear Keychain Items")
                        .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.27))
                }

                Toggle("Wipe Database on Next Start", isOn: Binding(
                    get: { recreateDatabaseOnNextStart },
                    set: { newValue in
                        recreateDatabaseOnNextStart = newValue
                        UserDefaults.standard.recreateDatabaseOnNextStart = newValue
                    }
                ))
            } header: {
                Text("DATABASE OPTIONS")
            }

            Section {
                SwiftUI.Button(action: { triggerStartEMProxy() }) {
                    Text("Start EMProxy")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }

                SwiftUI.Button(action: { triggerStopEMProxy() }) {
                    Text("Stop EMProxy")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }

                Toggle("Show WireGuard Settings", isOn: Binding(
                    get: { alwaysShowWireGuardConfig },
                    set: { newValue in
                        alwaysShowWireGuardConfig = newValue
                        UserDefaults.standard.alwaysShowWireGuardConfig = newValue
                    }
                ))
            } header: {
                Text("WIREGUARD CONFIGURATION")
            }

            Section {
                SwiftUI.Button(action: { triggerStartBackgroundService() }) {
                    Text("Start Background Service")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }

                SwiftUI.Button(action: { triggerStopBackgroundService() }) {
                    Text("Stop Background Service")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }
            } header: {
                Text("BACKGROUND SERVICE")
            }

            Section {
                HStack {
                    Text("Timeout (ms)")
                    Spacer()
                    TextField("ms", text: $tcpProbeTimeoutText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                        .onChange(of: tcpProbeTimeoutText) { newValue in
                            let filtered = newValue.filter { "0123456789".contains($0) }
                            if filtered != newValue {
                                tcpProbeTimeoutText = filtered
                            }
                            if let timeout = Int(filtered), timeout > 0 {
                                minimuxerSetDeviceProbeTimeout(timeout)
                            }
                        }
                }

                SwiftUI.Button(action: {
                    let defaultTimeout = AppConstants.Minimuxer.defaultTCPProbeTimeoutMs
                    tcpProbeTimeoutText = String(defaultTimeout)
                    minimuxerSetDeviceProbeTimeout(defaultTimeout)
                }) {
                    // Ann's fork (2026-12-06): the interpolated
                    // literal never looked up the existing
                    // "Use Default (%d ms)" localized string,
                    // so this button always rendered in
                    // English. Format through the existing
                    // entry instead; no new string needed.
                    Text(String(format: NSLocalizedString("Use Default (%d ms)", comment: ""), AppConstants.Minimuxer.defaultTCPProbeTimeoutMs))
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }
            } header: {
                Text("DEVICE (TCP) PROBE TIMEOUT")
            }

            Section {
                Toggle("Accept IPv6 Config", isOn: Binding(
                    get: { acceptIPv6ConnectionConfig },
                    set: { newValue in
                        acceptIPv6ConnectionConfig = newValue
                        UserDefaults.standard.acceptIPv6ConnectionConfig = newValue
                    }
                ))

                Toggle("Auto Retry RemotePairing Port", isOn: Binding(
                    get: { isAutoRetryRemotePairingPortEnabled },
                    set: { newValue in
                        isAutoRetryRemotePairingPortEnabled = newValue
                        UserDefaults.standard.isAutoRetryRemotePairingPortEnabled = newValue
                    }
                ))
            } header: {
                Text("CONNECTION CONFIG")
            }

            #if DEBUG
            Section {
                SwiftUI.Button(action: { showImportAccountPicker() }) {
                    Text("Import Account JSON")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }

                SwiftUI.Button(action: {
                    if AuthManager.shared.currentAppleID == nil ||
                       AuthManager.shared.password == nil ||
                       CertificateManager.shared.activeCertificate == nil {
                        if let top = UIApplication.shared.topViewController() {
                            let toastView = ToastView(text: NSLocalizedString("Failed to export account!", comment: ""), detailText: "Account not found or missing credentials.")
                            toastView.show(in: top)
                        }
                    } else {
                        exportCertPassword = ""
                        showExportPasswordPrompt = true
                    }
                }) {
                    Text("Export Account JSON")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }
            } header: {
                Text("ACCOUNT MANAGEMENT")
            }
            #endif

            Section {
                SwiftUI.Button(action: {
                    Task {
                        await dumpProvisioningProfiles()
                    }
                }) {
                    HStack {
                        Text("Dump Provisioning Profiles")
                            .foregroundColor(Color(uiColor: themeManager.primaryColor))
                        Spacer()
                        if isDumpingProfiles {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: Color(uiColor: .secondaryLabel)))
                        }
                    }
                }
                .disabled(isDumpingProfiles)
            } header: {
                Text("PROVISIONING PROFILES")
            }

            Section {
                SwiftUI.Button(action: { showOnboardingSheet = true }) {
                    Text("Replay Onboarding")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }
                .sheet(isPresented: $showOnboardingSheet) {
                    OnboardingView(onFinish: {
                        showOnboardingSheet = false
                    })
                }

                SwiftUI.Button(action: {
                    UserDefaults.standard.hasCompletedOnboarding = false
                    UserDefaults.standard.synchronize()
                    if let top = UIApplication.shared.topViewController() {
                        let toastView = ToastView(text: NSLocalizedString("Onboarding reset for next launch", comment: ""), detailText: nil)
                        toastView.show(in: top)
                    }
                }) {
                    Text("Reset Onboarding State")
                        .foregroundColor(Color(uiColor: themeManager.primaryColor))
                }
            } header: {
                Text("ONBOARDING")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Developer Options")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .alert("Delete Database", isPresented: $showDeleteConfirmation) {
            SwiftUI.Button("Delete & Exit", role: .destructive) {
                _ = DatabaseManager.deleteDatabase()
                exit(0)
            }
            SwiftUI.Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deleting the database will remove all app entries and sources from SideStore.")
        }
        .alert("Clear Refresh Attempts", isPresented: $showClearRefreshAttemptsConfirmation) {
            SwiftUI.Button("Clear", role: .destructive) {
                clearRefreshAttempts()
            }
            SwiftUI.Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to clear all existing refresh attempt entries?")
        }
        #if DEBUG
        .alert("Export Account", isPresented: $showExportPasswordPrompt) {
            SecureField("Certificate Password", text: $exportCertPassword)
            SwiftUI.Button("Export") {
                exportAccountJSON(password: exportCertPassword)
            }
            SwiftUI.Button("Cancel", role: .cancel) {}
        } message: {
            Text("Please enter a password for the certificate.")
        }
        #endif
        .alert("Clear Keychain Items", isPresented: $showClearKeychainConfirmation) {
            SwiftUI.Button("Clear All", role: .destructive) {
                Keychain.shared.clearAll()
            }
            SwiftUI.Button("Cancel", role: .cancel) {}
        } message: {
            Text("Do you want to clear all keychain items related to this SideStore instance?")
        }
        .alert("Dump Profiles", isPresented: $showDumpProfilesAlert) {
            SwiftUI.Button("OK", role: .cancel) {}
        } message: {
            Text(dumpProfilesAlertMessage)
        }
        .onAppear {
            tcpProbeTimeoutText = String(minimuxerGetDeviceProbeTimeout())
        }
    }

    private func dumpProvisioningProfiles() async {
        guard let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        isDumpingProfiles = true
        defer { isDumpingProfiles = false }
        do {
            let zipPath = try await safeDumpProfiles(docsURL.path)
            let fileName = URL(fileURLWithPath: zipPath).lastPathComponent
            dumpProfilesAlertMessage = "Profiles saved to:\n\(fileName)"
            showDumpProfilesAlert = true
        } catch {
            dumpProfilesAlertMessage = "Failed to dump profiles:\n\(error.localizedDescription)"
            showDumpProfilesAlert = true
        }
    }
    
    #if DEBUG
    private func showImportAccountPicker() {
        guard let top = UIApplication.shared.topViewController() else { return }
        #if !os(tvOS)
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType(filenameExtension: "sideconf")!, .json], asCopy: false)
        ImportExport.documentPickerHandler = DocumentPickerHandler { selectedURL in
            guard let url = selectedURL else { return }
            Task { @MainActor in
                do {
                    try await ImportExport.importAccountJSON(from: url)
                    let email = AuthManager.shared.currentAppleID ?? ""
                    let toastView = ToastView(text: String(format: NSLocalizedString("Successfully imported '%@'!", comment: ""), email), detailText: NSLocalizedString("SideStore should be fully operational!", comment: ""))
                    toastView.show(in: top)
                } catch {
                    let toastView = ToastView(text: NSLocalizedString("Failed to import account JSON!", comment: ""), detailText: error.localizedDescription)
                    toastView.show(in: top)
                }
            }
        }
        picker.delegate = ImportExport.documentPickerHandler
        top.present(picker, animated: true)
        #else
        TVWebFileTransferManager.shared.startImport(
            acceptedExtensions: ["sideconf", "json"],
            title: "Import Account",
            presentingVC: top
        ) { selectedURL in
            guard let url = selectedURL else { return }
            Task { @MainActor in
                do {
                    try await ImportExport.importAccountJSON(from: url)
                    let email = AuthManager.shared.currentAppleID ?? ""
                    let toastView = ToastView(text: String(format: NSLocalizedString("Successfully imported '%@'!", comment: ""), email), detailText: NSLocalizedString("SideStore should be fully operational!", comment: ""))
                    toastView.show(in: top)
                } catch {
                    let toastView = ToastView(text: NSLocalizedString("Failed to import account JSON!", comment: ""), detailText: error.localizedDescription)
                    toastView.show(in: top)
                }
            }
        }
        #endif
    }
    
    private func exportAccountJSON(password: String) {
        guard let top = UIApplication.shared.topViewController() else { return }
        guard let account = ImportExport.exportAccountJSON(password: password) else {
            let toastView = ToastView(text: NSLocalizedString("Failed to export account!", comment: ""), detailText: "Account not found or missing credentials.")
            toastView.show(in: top)
            return
        }
        
        guard let accountData = try? Foundation.JSONEncoder().encode(account) else {
            let toastView = ToastView(text: NSLocalizedString("Failed to export account data!", comment: ""), detailText: "Account malformed.")
            toastView.show(in: top)
            return
        }
        
        let tmpPath = FileManager.default.temporaryDirectory.appendingPathComponent("\(account.email).sideconf")
        do {
            try accountData.write(to: tmpPath)
            #if !os(tvOS)
            let exportVC = UIDocumentPickerViewController(forExporting: [tmpPath], asCopy: false)
            top.present(exportVC, animated: true)
            #else
            TVWebFileTransferManager.shared.startExport(fileURL: tmpPath, title: "Export Account", presentingVC: top)
            #endif
        } catch {
            let toastView = ToastView(text: NSLocalizedString("Failed to export account!", comment: ""), detailText: error.localizedDescription)
            toastView.show(in: top)
        }
    }
    #endif
    
    private func clearRefreshAttempts() {
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        context.perform {
            let fetchRequest: NSFetchRequest<NSFetchRequestResult> = RefreshAttempt.fetchRequest()
            let deleteRequest = NSBatchDeleteRequest(fetchRequest: fetchRequest)
            _ = try? context.execute(deleteRequest)
            try? context.save()
        }
    }
    
    private func exportDatabase() {
        guard !isExportingDB else { return }
        isExportingDB = true
        
        Task {
            do {
                let exportedURL = try await CoreDataHelper.exportCoreDataStore()
                debugLog("[DeveloperOptionsView] ExportedURL: \(exportedURL)")
                await MainActor.run {
                    isExportingDB = false
                }
            } catch {
                debugLog("[DeveloperOptionsView] Export error: \(error)")
                await MainActor.run {
                    isExportingDB = false
                }
            }
        }
    }

    
    private func triggerStartEMProxy() {
        guard let top = UIApplication.shared.topViewController() else { return }
        Task {
            do {
                try await startEMProxy()
                await MainActor.run {
                    let toastView = ToastView(text: NSLocalizedString("Started EMProxy", comment: ""), detailText: "EMProxy loopback server is running.")
                    toastView.show(in: top)
                }
            } catch {
                await MainActor.run {
                    let toastView = ToastView(text: NSLocalizedString("Failed to start EMProxy!", comment: ""), detailText: error.localizedDescription)
                    toastView.show(in: top)
                }
            }
        }
    }
    
    private func triggerStopEMProxy() {
        guard let top = UIApplication.shared.topViewController() else { return }
        Task {
            do {
                try await stopEMProxy()
                await MainActor.run {
                    let toastView = ToastView(text: NSLocalizedString("Stopped EMProxy", comment: ""), detailText: "EMProxy loopback server stopped.")
                    toastView.show(in: top)
                }
            } catch {
                await MainActor.run {
                    let toastView = ToastView(text: NSLocalizedString("Failed to stop EMProxy!", comment: ""), detailText: error.localizedDescription)
                    toastView.show(in: top)
                }
            }
        }
    }

    private func triggerStartBackgroundService() {
        guard let top = UIApplication.shared.topViewController() else { return }
        let started = BackgroundServiceManager.ensureBackgroundServicesStarted()
        let modeName = UserDefaults.standard.backgroundServiceMode.displayName
        if started {
            let toastView = ToastView(text: NSLocalizedString("Started Background Service", comment: ""), detailText: "\(modeName) keepalive is running.")
            toastView.show(in: top)
        } else {
            let toastView = ToastView(text: NSLocalizedString("Background Service Disabled", comment: ""), detailText: "Enable background service in User Customizations.")
            toastView.show(in: top)
        }
    }

    private func triggerStopBackgroundService() {
        guard let top = UIApplication.shared.topViewController() else { return }
        BackgroundServiceManager.stop()
        let toastView = ToastView(text: NSLocalizedString("Stopped Background Service", comment: ""), detailText: "Background keepalive service stopped.")
        toastView.show(in: top)
    }
    
    private func triggerReloadAllWidgets() {
        #if !os(tvOS)
        WidgetCenter.shared.reloadAllTimelines()
        let title = NSLocalizedString("Reloaded All Widgets", comment: "")
        let detail = "Triggered timeline refresh for all widgets."
        #else
        NotificationCenter.default.post(name: .TVTopShelfItemsDidChange, object: nil)
        let title = NSLocalizedString("Reloaded Top Shelf", comment: "")
        let detail = "Triggered Top Shelf refresh."
        #endif
        if let top = UIApplication.shared.topViewController() {
            let toastView = ToastView(text: title, detailText: detail)
            toastView.show(in: top)
        }
    }
    
    private func triggerRotateWidgetLog() {
        guard let top = UIApplication.shared.topViewController() else { return }
        #if !os(tvOS)
        let logName = "Widget"
        #else
        let logName = "Top Shelf"
        #endif
        do {
            if let rotatedURL = try WidgetLogManager.rotateLog() {
                let toastView = ToastView(text: String(format: NSLocalizedString("Rotated %@ Log", comment: ""), logName), detailText: String(format: NSLocalizedString("Saved to WidgetLogs/%@", comment: ""), rotatedURL.lastPathComponent))
                toastView.show(in: top)
            } else {
                let toastView = ToastView(text: String(format: NSLocalizedString("%@ Log Empty", comment: ""), logName), detailText: NSLocalizedString("Nothing to rotate.", comment: ""))
                toastView.show(in: top)
            }
        } catch {
            let toastView = ToastView(text: NSLocalizedString("Failed to Rotate Log", comment: ""), detailText: error.localizedDescription)
            toastView.show(in: top)
        }
    }
}
