//  AnisetteDataView.swift
//  SideStore
//
//  Created by Magesh K on 31/7/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import UniformTypeIdentifiers

@MainActor
class AnisetteDataViewModel: ObservableObject {
    @Published var clientInfo: String = ""
    @Published var userAgent: String = ""
    @Published var customDeviceID: String = ""
    @Published var customLocalUserID: String = ""
    @Published var customLocale: String = ""
    @Published var customTimeZone: String = ""
    @Published var customSerialNumber: String = ""
    @Published var customRoutingInfo: String = ""
    @Published var customXcodeVersion: String = ""
    
    @Published var isOfflineMode: Bool = false
    @Published var isSerialAutoSwitchEnabled: Bool = false
    @Published var isLoading: Bool = false
    
    @Published var viewMode: Int = 0 // 0 = Interactive, 1 = Raw JSON
    @Published var rawEditableJSON: String = ""
    @Published var serverReturnedHeadersJSON: String = "{}"
    
    init() {
        Task {
            await loadData()
        }
    }
    
    func loadData() async {
        isOfflineMode = AnisetteConfigManager.shared.isOfflineMode
        isSerialAutoSwitchEnabled = AnisetteConfigManager.shared.isSerialAutoSwitchEnabled
        let config = await AnisetteConfigManager.shared.loadConfig()
        clientInfo = config.clientInfo
        userAgent = config.userAgent
        customDeviceID = config.customDeviceID ?? ""
        customLocalUserID = config.customLocalUserID ?? ""
        customLocale = config.customLocale ?? ""
        customTimeZone = config.customTimeZone ?? ""
        customSerialNumber = config.customSerialNumber ?? ""
        customRoutingInfo = config.customRoutingInfo ?? ""
        customXcodeVersion = config.customXcodeVersion ?? ""
        
        updateRawEditableJSON()
        
        let serverHeaders = await AnisetteConfigManager.shared.loadServerHeaders()
        if let data = try? JSONSerialization.data(withJSONObject: serverHeaders, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let str = String(data: data, encoding: .utf8) {
            serverReturnedHeadersJSON = str
        }
    }
    
    func updateRawEditableJSON() {
        var dict: [String: String] = [
            "clientInfo": clientInfo,
            "userAgent": userAgent
        ]
        if !customDeviceID.isEmpty { dict["customDeviceID"] = customDeviceID }
        if !customLocalUserID.isEmpty { dict["customLocalUserID"] = customLocalUserID }
        if !customLocale.isEmpty { dict["customLocale"] = customLocale }
        if !customTimeZone.isEmpty { dict["customTimeZone"] = customTimeZone }
        if !customSerialNumber.isEmpty { dict["customSerialNumber"] = customSerialNumber }
        if !customRoutingInfo.isEmpty { dict["customRoutingInfo"] = customRoutingInfo }
        if !customXcodeVersion.isEmpty { dict["customXcodeVersion"] = customXcodeVersion }
        
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let str = String(data: data, encoding: .utf8) {
            rawEditableJSON = str
        }
    }
    
    func save() async {
        AnisetteConfigManager.shared.isOfflineMode = isOfflineMode
        let config = AnisetteConfig(
            clientInfo: clientInfo,
            userAgent: userAgent,
            customDeviceID: customDeviceID.isEmpty ? nil : customDeviceID,
            customLocalUserID: customLocalUserID.isEmpty ? nil : customLocalUserID,
            customLocale: customLocale.isEmpty ? nil : customLocale,
            customTimeZone: customTimeZone.isEmpty ? nil : customTimeZone,
            customXcodeVersion: customXcodeVersion.isEmpty ? nil : customXcodeVersion,
            customSerialNumber: customSerialNumber.isEmpty ? nil : customSerialNumber,
            customRoutingInfo: customRoutingInfo.isEmpty ? nil : customRoutingInfo
        )
        await AnisetteConfigManager.shared.saveConfig(config)
        updateRawEditableJSON()
        showToast(text: "Saved configuration successfully.")
    }
    
    func saveRawJSON() async {
        guard let data = rawEditableJSON.data(using: .utf8) else {
            showToast(text: "Encoding Failed", detailText: "Unable to encode JSON as UTF-8.")
            return
        }
        
        do {
            let config = try Foundation.JSONDecoder().decode(AnisetteConfig.self, from: data)
            
            clientInfo = config.clientInfo
            userAgent = config.userAgent
            customDeviceID = config.customDeviceID ?? ""
            customLocalUserID = config.customLocalUserID ?? ""
            customLocale = config.customLocale ?? ""
            customTimeZone = config.customTimeZone ?? ""
            customSerialNumber = config.customSerialNumber ?? ""
            customRoutingInfo = config.customRoutingInfo ?? ""
            customXcodeVersion = config.customXcodeVersion ?? ""
            
            await AnisetteConfigManager.shared.saveConfig(config)
            showToast(text: "JSON configuration saved successfully!")
        } catch {
            showToast(text: "Invalid JSON Structure", error: error)
        }
    }
    
    func reset() async {
        isSerialAutoSwitchEnabled = false
        AnisetteConfigManager.shared.isSerialAutoSwitchEnabled = false
        let config = await AnisetteConfigManager.shared.resetToDefaults()
        clientInfo = config.clientInfo
        userAgent = config.userAgent
        customDeviceID = ""
        customLocalUserID = ""
        customLocale = ""
        customTimeZone = ""
        customSerialNumber = ""
        customRoutingInfo = ""
        customXcodeVersion = ""
        updateRawEditableJSON()
        await save()
        showToast(text: "Reset to default configuration.")
    }
    
    func importJSON(url: URL) async {
        isLoading = true
        defer { isLoading = false }
        
        do {
            let gotAccess = url.startAccessingSecurityScopedResource()
            defer {
                if gotAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            
            let config = try await AnisetteConfigManager.shared.importFromFile(url: url)
            clientInfo = config.clientInfo
            userAgent = config.userAgent
            customDeviceID = config.customDeviceID ?? ""
            customLocalUserID = config.customLocalUserID ?? ""
            customLocale = config.customLocale ?? ""
            customTimeZone = config.customTimeZone ?? ""
            customSerialNumber = config.customSerialNumber ?? ""
            customRoutingInfo = config.customRoutingInfo ?? ""
            customXcodeVersion = config.customXcodeVersion ?? ""
            updateRawEditableJSON()
            showToast(text: "Imported successfully", detailText: url.lastPathComponent)
        } catch {
            showToast(text: "Import Failed", error: error)
        }
    }
    
    func exportJSON() async -> URL? {
        guard let data = await AnisetteConfigManager.shared.exportConfigData() else { return nil }
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("anisette-config.json")
        do {
            try data.write(to: tempURL, options: .atomic)
            return tempURL
        } catch {
            showToast(text: "Export Failed", error: error)
            return nil
        }
    }
    
    func fetchFreshFromServer() async {
        isLoading = true
        defer { isLoading = false }
        
        do {
            let activeServer = UserDefaults.standard.menuAnisetteURL
            guard !activeServer.isEmpty, let url = URL(string: activeServer) else {
                throw NSError(domain: "AnisetteDataViewModel", code: -1, userInfo: [NSLocalizedDescriptionKey: "No active anisette server URL configured."])
            }
            
            let clientInfoURL = url.appendingPathComponent("v3").appendingPathComponent("client_info")
            var request = URLRequest(url: clientInfoURL)
            request.timeoutInterval = 10
            
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
                throw NSError(domain: "AnisetteDataViewModel", code: -2, userInfo: [NSLocalizedDescriptionKey: "Server response is not a valid JSON."])
            }
            
            await AnisetteConfigManager.shared.saveServerHeaders(json)
            
            let serverHeaders = await AnisetteConfigManager.shared.loadServerHeaders()
            if let data = try? JSONSerialization.data(withJSONObject: serverHeaders, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
               let str = String(data: data, encoding: .utf8) {
                serverReturnedHeadersJSON = str
            }
            
            showToast(text: "Fetched server config!", detailText: url.host)
        } catch {
            showToast(text: "Fetch Failed", error: error)
        }
    }
    
    func loadServerHeadersIntoOverrides() async {
        let serverHeaders = await AnisetteConfigManager.shared.loadServerHeaders()
        guard !serverHeaders.isEmpty else {
            showToast(text: "No fetched headers found", detailText: "Fetch from server first.")
            return
        }
        
        func getValue(forKeys keys: [String]) -> String? {
            for key in keys {
                if let val = serverHeaders[key] {
                    return val
                }
            }
            return nil
        }
        
        if let val = getValue(forKeys: ["client_info", "clientInfo", "X-Mme-Client-Info"]) {
            clientInfo = val
        }
        if let val = getValue(forKeys: ["user_agent", "userAgent", "User-Agent"]) {
            userAgent = val
        }
        if let val = getValue(forKeys: ["custom_device_id", "customDeviceID", "X-Mme-Device-Id", "deviceUniqueIdentifier"]) {
            customDeviceID = val
        }
        if let val = getValue(forKeys: ["custom_local_user_id", "customLocalUserID", "X-Apple-I-MD-LU", "localUserID"]) {
            customLocalUserID = val
        }
        if let val = getValue(forKeys: ["custom_locale", "customLocale", "X-Apple-Locale", "locale"]) {
            customLocale = val
        }
        if let val = getValue(forKeys: ["custom_time_zone", "customTimeZone", "X-Apple-I-TimeZone", "timeZone"]) {
            customTimeZone = val
        }
        if let val = getValue(forKeys: ["custom_serial_number", "customSerialNumber", "X-Apple-I-SRL-NO", "serialNumber"]) {
            customSerialNumber = val
        }
        if let val = getValue(forKeys: ["custom_routing_info", "customRoutingInfo", "X-Apple-I-MD-RINFO", "routingInfo"]) {
            customRoutingInfo = val
        }
        if let val = getValue(forKeys: ["custom_xcode_version", "customXcodeVersion", "X-Xcode-Version", "xcodeVersion"]) {
            customXcodeVersion = val
        }
        
        await save()
        showToast(text: "Loaded fetched data into overrides!")
    }
    
    func showToast(text: String, detailText: String? = nil, error: Error? = nil) {
        let toast: ToastView
        if let error = error {
            toast = ToastView(error: error, opensLog: true)
        } else {
            toast = ToastView(text: text, detailText: detailText)
        }
        
        let keyWindow = UIApplication.shared.alt_keyWindow
        if let rootVC = keyWindow?.rootViewController {
            let presentingVC = rootVC.presentedViewController ?? rootVC
            toast.show(in: presentingVC)
        }
    }
}

struct AnisetteDataView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @StateObject private var viewModel = AnisetteDataViewModel()
    @State private var showingResetAlert = false
    @State private var showingFileImporter = false
    @State private var showingServerHeaders = false
    @State private var isCopiedServer = false
    @State private var exportURL: URL? = nil

    var body: some View {
        List {
            Section {
                Picker("View Mode", selection: $viewModel.viewMode) {
                    Text("Interactive").tag(0)
                    Text("Raw JSON").tag(1)
                }
                .pickerStyle(.segmented)
            }

            if viewModel.viewMode == 0 {
                // SECTION 0: SERIAL NUMBER (Ann 2027-01-01)
                // Empty means the default serial for new
                // identities; a value here is hand-set and
                // wins. Random fills the field; Save
                // Overrides below persists it, like every
                // other field on this page. The auto-switch
                // toggle applies immediately.
                Section {
                    HStack(spacing: 8) {
                        TextField(AnisetteConfigManager.defaultSerialNumber, text: $viewModel.customSerialNumber)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.primary)
                            .autocapitalization(.allCharacters)
                            .disableAutocorrection(true)
                        SwiftUI.Button {
                            viewModel.customSerialNumber = AnisetteConfigManager.randomSerialNumber(
                                excluding: viewModel.customSerialNumber.isEmpty ? AnisetteConfigManager.defaultSerialNumber : viewModel.customSerialNumber
                            )
                        } label: {
                            Text("Random")
                        }
                        .buttonStyle(.borderless)
                    }

                    Toggle("Auto Switch", isOn: $viewModel.isSerialAutoSwitchEnabled)
                        .onChange(of: viewModel.isSerialAutoSwitchEnabled) { enabled in
                            AnisetteConfigManager.shared.isSerialAutoSwitchEnabled = enabled
                        }
                } header: {
                    Text("Serial Number")
                } footer: {
                    Text("Leave empty to use the default serial number. When Auto Switch is on, a sign-in refused with -20970 silently retries once with a random serial number.")
                }

                // SECTION 1: PRIMARY CLIENT HEADERS
                Section {
                    headerFieldRow(
                        title: "Client Info",
                        headerKey: "X-Mme-Client-Info",
                        text: $viewModel.clientInfo,
                        placeholder: AppConstants.Anisette.defaultClientInfo,
                        isMultiline: true
                    )

                    headerFieldRow(
                        title: "User Agent",
                        headerKey: "User-Agent",
                        text: $viewModel.userAgent,
                        placeholder: AppConstants.Anisette.defaultUserAgent,
                        isMultiline: true
                    )
                } header: {
                    Text("PRIMARY CLIENT HEADERS")
                }

                // SECTION 2: DEVICE & IDENTITY
                Section {
                    headerFieldRow(
                        title: "Device Identifier",
                        headerKey: "X-Mme-Device-Id",
                        text: $viewModel.customDeviceID,
                        placeholder: "System Generated Device UUID"
                    )

                    headerFieldRow(
                        title: "Local User ID",
                        headerKey: "X-Apple-I-MD-LU",
                        text: $viewModel.customLocalUserID,
                        placeholder: "0"
                    )

                    headerFieldRow(
                        title: "Routing Info",
                        headerKey: "X-Apple-I-MD-RINFO",
                        text: $viewModel.customRoutingInfo,
                        placeholder: "17106176"
                    )
                } header: {
                    Text("DEVICE & IDENTITY")
                }

                // SECTION 3: ENVIRONMENT & LOCALIZATION
                Section {
                    headerFieldRow(
                        title: "Locale",
                        headerKey: "X-Apple-Locale",
                        text: $viewModel.customLocale,
                        placeholder: "en_US"
                    )

                    headerFieldRow(
                        title: "Time Zone",
                        headerKey: "X-Apple-I-TimeZone",
                        text: $viewModel.customTimeZone,
                        placeholder: "e.g. UTC, EDT",
                        autocapitalization: .allCharacters
                    )

                    headerFieldRow(
                        title: "Xcode Version",
                        headerKey: "X-Xcode-Version",
                        text: $viewModel.customXcodeVersion,
                        placeholder: "26.0 (26A242)"
                    )
                } header: {
                    Text("ENVIRONMENT & LOCALIZATION")
                }

                // SECTION 4: DYNAMIC TOKENS (INFORMATIONAL)
                Section {
                    infoTokenRow(
                        title: "One-Time Password (OTP)",
                        headerKey: "X-Apple-I-MD",
                        subtitle: "Signed HMAC token dynamically calculated by ADI engine per request"
                    )

                    infoTokenRow(
                        title: "Machine ID",
                        headerKey: "X-Apple-I-MD-M",
                        subtitle: "Hardware identifier computed from adi.pb and device identity"
                    )

                    infoTokenRow(
                        title: "Client Time",
                        headerKey: "X-Apple-I-Client-Time",
                        subtitle: "ISO8601 UTC timestamp locked to OTP generation time"
                    )
                } header: {
                    Text("DYNAMIC CRYPTOGRAPHIC TOKENS")
                }

                // SAVE OVERRIDES BUTTON
                Section {
                    SwiftUI.Button {
                        Task {
                            await viewModel.save()
                        }
                    } label: {
                        Text("Save Overrides")
                    }
                    .disabled(viewModel.clientInfo.isEmpty || viewModel.userAgent.isEmpty)
                }
            } else {
                // RAW JSON VIEW
                Section {
                    TextEditor(text: $viewModel.rawEditableJSON)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.primary)
                        .frame(minHeight: 320)
                } header: {
                    Text("RAW CONFIGURATION JSON")
                }

                Section {
                    SwiftUI.Button {
                        Task {
                            await viewModel.saveRawJSON()
                        }
                    } label: {
                        Text("Save Raw JSON")
                    }
                    .disabled(viewModel.rawEditableJSON.isEmpty)
                }
            }

            // SECTION: REMOTE SERVER SYNC (ONLY IN REMOTE MODE)
            if !UserDefaults.standard.useOnDeviceAnisette {
                Section {
                    DisclosureGroup(isExpanded: $showingServerHeaders) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Server: \(URL(string: UserDefaults.standard.menuAnisetteURL)?.host ?? "Active Server")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                SwiftUI.Button {
                                    #if !os(tvOS)
                                    UIPasteboard.general.string = viewModel.serverReturnedHeadersJSON
                                    #endif
                                    withAnimation { isCopiedServer = true }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                        withAnimation { isCopiedServer = false }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: isCopiedServer ? "checkmark" : "doc.on.doc")
                                        Text(isCopiedServer ? "Copied" : "Copy")
                                    }
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(isCopiedServer ? .green : Color(uiColor: themeManager.primaryColor))
                                }
                            }

                            ScrollView(.horizontal, showsIndicators: true) {
                                Text(viewModel.serverReturnedHeadersJSON)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .padding(10)
                            }
                            .background(Color(uiColor: .secondarySystemBackground))
                            .cornerRadius(8)

                            SwiftUI.Button {
                                Task {
                                    await viewModel.loadServerHeadersIntoOverrides()
                                }
                            } label: {
                                Text("Save as Overrides")
                            }
                            .disabled(viewModel.serverReturnedHeadersJSON == "{}" || viewModel.serverReturnedHeadersJSON.isEmpty)
                        }
                        .padding(.vertical, 8)
                    } label: {
                        HStack {
                            Label("Remote Server Sync", systemImage: "network")
                            Spacer()
                            SwiftUI.Button {
                                Task {
                                    await viewModel.fetchFreshFromServer()
                                    withAnimation { showingServerHeaders = true }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                    Text("Fetch")
                                }
                                .font(.footnote.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("REMOTE SERVER SYNC")
                }
            }

            // SECTION: ACTIONS
            Section {
                SwiftUI.Button {
                    #if !os(tvOS)
                    showingFileImporter = true
                    #else
                    if let topVC = UIApplication.shared.topViewController() {
                        TVWebFileTransferManager.shared.startImport(
                            acceptedExtensions: ["json"],
                            title: "Import Anisette Client Config JSON",
                            presentingVC: topVC
                        ) { fileURL in
                            guard let fileURL = fileURL else { return }
                            Task {
                                await viewModel.importJSON(url: fileURL)
                            }
                        }
                    }
                    #endif
                } label: {
                    Text("Import Config JSON")
                }

                SwiftUI.Button {
                    Task {
                        if let url = await viewModel.exportJSON() {
                            exportURL = url
                        }
                    }
                } label: {
                    Text("Export Config JSON")
                }

                SwiftUI.Button(role: .destructive) {
                    showingResetAlert = true
                } label: {
                    Text("Reset to Defaults")
                }
                .alert("Reset to Defaults?", isPresented: $showingResetAlert) {
                    SwiftUI.Button("Reset", role: .destructive) {
                        Task {
                            await viewModel.reset()
                        }
                    }
                    SwiftUI.Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This will restore the client headers to the default recommended values.")
                }
            } header: {
                Text("ACTIONS")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Client Config")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .overlay(
            Group {
                if viewModel.isLoading {
                    ProgressView()
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground)))
                        .shadow(radius: 10)
                }
            }
        )
        #if !os(tvOS)
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    Task {
                        await viewModel.importJSON(url: url)
                    }
                }
            case .failure(let error):
                viewModel.showToast(text: "File Selection Failed", error: error)
            }
        }
        #endif
        .sheet(isPresented: Binding<Bool>(
            get: { exportURL != nil },
            set: { if !$0 { exportURL = nil } }
        )) {
            if let url = exportURL {
                ActivityViewController(activityItems: [url])
            }
        }
    }

    private func headerFieldRow(
        title: String,
        headerKey: String,
        text: Binding<String>,
        placeholder: String,
        isMultiline: Bool = false,
        autocapitalization: UITextAutocapitalizationType = .none
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(headerKey)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            if isMultiline {
                #if !os(tvOS)
                TextEditor(text: text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.primary)
                    .frame(minHeight: 64)
                #else
                TextField(placeholder, text: text)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(.primary)
                #endif
            } else {
                TextField(placeholder, text: text)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(.primary)
                    .autocapitalization(autocapitalization)
                    .disableAutocorrection(true)
            }
        }
    }

    private func infoTokenRow(title: String, headerKey: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text(headerKey)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Text(subtitle)
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }
}
