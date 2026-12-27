//
//  PairingFileManagementView.swift
//  SideStore
//
//  Created by Magesh K on 19/09/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import UniformTypeIdentifiers
import MinimuxerCommon

struct PairingFileManagementView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @StateObject private var viewModel = PairingFileManagementViewModel()
    @State private var exportURL: URL?

    var body: some View {
        List {
            activeProtocolSection
            pairingFilesSection
            pairingMethodsSection
            managementSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Pairing File Management")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                SwiftUI.Button {
                    viewModel.toggleGlobalHide()
                } label: {
                    Image(systemName: viewModel.isGlobalHideActive ? "eye.slash" : "eye")
                }
                .accessibilityLabel("Toggle Sensitive Information")
            }
        }
        .sheet(item: $exportURL) { url in
            ActivityViewController(items: [url])
        }
        .onAppear {
            viewModel.refresh()
        }
        #if !os(tvOS)
        .fileImporter(
            isPresented: $viewModel.showFileImporter,
            allowedContentTypes: viewModel.allowedPairingTypes
        ) { result in
            viewModel.handleImportResult(result)
        }
        #endif
        .alert(item: $viewModel.activeAlert) { alert in
            switch alert {
            case .deleteConfirmation(let proto):
                return Alert(
                    title: Text("Delete Pairing File?"),
                    message: Text(LocalizedStringKey("Are you sure you want to delete this pairing file? This will remove the pairing credentials for **\(proto.rawValue)**.")),
                    primaryButton: .destructive(Text("Delete")) {
                        viewModel.deletePairingFile(for: proto)
                    },
                    secondaryButton: .cancel()
                )
            case .resetConfirmation:
                return Alert(
                    title: Text("Reset Pairing Files?"),
                    message: Text(LocalizedStringKey("This will delete all stored pairing files (both **Lockdown** and **Remote Pairing**). You will need to re-pair or re-import a pairing file and restart SideStore.")),
                    primaryButton: .destructive(Text("Delete and Reset")) {
                        viewModel.resetAllPairingFiles()
                    },
                    secondaryButton: .cancel()
                )
            case .resetCompleted:
                return Alert(
                    title: Text("Pairing Files Reset"),
                    message: Text("All pairing files have been reset. Please restart SideStore."),
                    dismissButton: .default(Text("OK"))
                )
            case .importError(let msg):
                return Alert(
                    title: Text("Import Error"),
                    message: Text(LocalizedStringKey(msg)),
                    dismissButton: .default(Text("OK"))
                )
            }
        }
    }

    private var activeProtocolSection: some View {
        Section {
            HStack {
                Text("Active Protocol")
                Spacer()
                protocolTag(color: ledColor(for: viewModel.activeProtocol), text: activeProtocolTagText(for: viewModel.activeProtocol))
            }

            HStack {
                Text("Preferred Protocol")
                Spacer()
                protocolTag(
                    color: viewModel.preferredProtocol != nil ? ledColor(for: viewModel.preferredProtocol!) : Color.gray,
                    text: viewModel.preferredProtocol != nil ? activeProtocolTagText(for: viewModel.preferredProtocol!) : "None"
                )
            }
            .contextMenu {
                if viewModel.preferredProtocol != nil {
                    SwiftUI.Button(role: .destructive) {
                        viewModel.clearPreferred()
                    } label: {
                        Label("Clear Preferred Protocol", systemImage: "star.slash")
                    }
                }
            }
        } header: {
            Text("ACTIVE PROTOCOL")
        }
    }

    private func protocolTag(color: Color, text: String) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .shadow(color: color.opacity(0.8), radius: 3)

            Text(text)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundColor(.primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color(UIColor { traits in traits.userInterfaceStyle == .dark ? UIColor.white.withAlphaComponent(0.12) : UIColor.black.withAlphaComponent(0.12) })))
    }

    private var pairingFilesSection: some View {
        Section {
            ForEach(viewModel.supportedProtocols, id: \.rawValue) { proto in
                pairingFileRows(for: proto)
            }
        } header: {
            Text("PAIRING FILES")
        }
    }

    @ViewBuilder
    private func pairingFileRows(for proto: PairingProtocol) -> some View {
        let fileURL = PairingFileManager.shared.pairingFileURL(for: proto)
        let metadata = PairingFileManager.shared.metadata(for: proto)
        let isInstalled = metadata.exists
        let content = isInstalled ? PairingFileManager.shared.fetchPairingFile(for: proto) : nil

        let parsed = content != nil ? (try? PairingFileManager.shared.parse(content: content!, preferred: proto)) : nil
        let remoteRP = parsed as? RPPairingFile
        let lockdown = parsed as? LockdownPairingFile
        let isValid = parsed != nil

        let fileSize = metadata.size
        let creationDate = metadata.creationDate
        let modDate = metadata.modificationDate

        Group {
            if isInstalled {
                NavigationLink(destination: PairingFileDetailView(mode: proto)) {
                    installedRowLabel(for: proto, isValid: isValid)
                }
                .contextMenu {
                    if isValid {
                        if UserDefaults.standard.isMinimuxerBackendHotswapEnabled && proto != viewModel.activeProtocol {
                            SwiftUI.Button {
                                Task {
                                    await viewModel.activate(proto: proto)
                                }
                            } label: {
                                Label("Activate", systemImage: "bolt.fill")
                            }
                        }

                        if proto != viewModel.preferredProtocol {
                            SwiftUI.Button {
                                viewModel.setPreferred(proto: proto)
                            } label: {
                                Label("Set as Preferred", systemImage: "star.fill")
                            }
                        } else {
                            SwiftUI.Button {
                                viewModel.clearPreferred()
                            } label: {
                                Label("Remove as Preferred", systemImage: "star.slash")
                            }
                        }

                        if proto == viewModel.activeProtocol {
                            SwiftUI.Button { } label: {
                                Label("Currently Active", systemImage: "checkmark.circle.fill")
                            }
                            .disabled(true)
                        }
                    }

                    SwiftUI.Button {
                        viewModel.promptImport(for: proto)
                    } label: {
                        Label("Import / Replace File", systemImage: "square.and.arrow.down")
                    }

                    SwiftUI.Button(role: .destructive) {
                        viewModel.confirmDelete(for: proto)
                    } label: {
                        Label("Delete Pairing File", systemImage: "trash")
                    }
                }

                infoRow(label: "File Name", value: fileURL.lastPathComponent, isMonospaced: true)
                if proto == viewModel.activeProtocol || proto == viewModel.preferredProtocol {
                    protocolStatusRow(for: proto)
                }
                if proto == .rppairing {
                    if let id = remoteRP?.identifier, !id.isEmpty {
                        identifierRow(label: "Identifier", value: id, fieldKey: "rp_identifier")
                    }
                    infoRow(label: "Key Material", value: (remoteRP?.publicKey != nil && remoteRP?.privateKey != nil) ? "Public & Private Keys OK" : "Incomplete Keys")
                } else {
                    if let sysBUID = lockdown?.systemBUID, !sysBUID.isEmpty {
                        identifierRow(label: "SystemBUID", value: sysBUID, fieldKey: "lockdown_sysbuid")
                    }
                    if let hostID = lockdown?.hostID, !hostID.isEmpty {
                        identifierRow(label: "HostID", value: hostID, fieldKey: "lockdown_hostid")
                    }
                    if let udid = lockdown?.udid, !udid.isEmpty {
                        identifierRow(label: "Hardware UDID", value: udid, fieldKey: "lockdown_udid")
                    }
                    if let wifi = lockdown?.wifiMACAddress, !wifi.isEmpty {
                        identifierRow(label: "WiFi MAC", value: wifi, fieldKey: "lockdown_wifi")
                    }
                }

                infoRow(label: "File Size", value: ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file))
                if let created = creationDate {
                    infoRow(label: "Date Created", value: formatDate(created))
                }
                if let mod = modDate {
                    infoRow(label: "Date Modified", value: formatDate(mod))
                }
            } else {
                SwiftUI.Button {
                    viewModel.promptImport(for: proto)
                } label: {
                    missingRowLabel(for: proto)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    SwiftUI.Button {
                        viewModel.promptImport(for: proto)
                    } label: {
                        Label("Import Pairing File", systemImage: "square.and.arrow.down")
                    }
                }

                infoRow(label: "File Name", value: fileURL.lastPathComponent, isMonospaced: true)
            }
        }
    }

    private func installedRowLabel(for proto: PairingProtocol, isValid: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: proto == .rppairing ? "bolt.horizontal.circle.fill" : "lock.shield.fill")
                .foregroundColor(proto == .rppairing ? .cyan : .green)

            Text(proto == .rppairing ? "RemotePairing 记录" : "Lockdown 记录")
                .foregroundColor(.primary)

            Spacer()

            if isValid {
                Text("Configured")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.15))
                    .cornerRadius(6)
            } else {
                Text("Invalid")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.15))
                    .cornerRadius(6)
            }
        }
    }

    private func missingRowLabel(for proto: PairingProtocol) -> some View {
        HStack(spacing: 12) {
            Image(systemName: proto == .rppairing ? "bolt.horizontal.circle" : "lock.shield")
                .foregroundColor(.secondary)

            Text(proto == .rppairing ? "RemotePairing 记录" : "Lockdown 记录")
                .foregroundColor(.secondary)

            Spacer()

            Text("Missing")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.red.opacity(0.15))
                .cornerRadius(6)

            Image(systemName: "square.and.arrow.down")
                .foregroundColor(Color(uiColor: themeManager.primaryColor))
        }
    }

    private func identifierRow(label: String, value: String, fieldKey: String) -> some View {
        let isRevealed = !viewModel.isGlobalHideActive || viewModel.revealedFieldKeys.contains(fieldKey)
        let displayValue = isRevealed ? value : "••••••••••••••••"

        return SwiftUI.Button {
            viewModel.toggleReveal(for: fieldKey)
        } label: {
            HStack {
                Text(label)
                    .foregroundColor(.secondary)
                Spacer()
                Text(displayValue)
                    .font(.system(.subheadline, design: isRevealed ? .monospaced : .default))
                    .foregroundColor(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func infoRow(label: String, value: String, isMonospaced: Bool = false) -> some View {
        HStack {
            Text(label)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(.subheadline, design: isMonospaced ? .monospaced : .default))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    @ViewBuilder
    private func protocolStatusRow(for proto: PairingProtocol) -> some View {
        HStack {
            Text("Status")
                .foregroundColor(.secondary)

            Spacer()

            HStack(spacing: 8) {
                if proto == viewModel.activeProtocol {
                    protocolTag(color: ledColor(for: proto), text: "Active")
                }

                if proto == viewModel.preferredProtocol {
                    protocolTag(color: Color.yellow, text: "Preferred")
                }
            }
        }
    }

    private var pairingMethodsSection: some View {
        Section {
            NavigationLink(destination: WirelessPairView()) {
                HStack(spacing: 12) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundColor(.primary)
                    Text("Wireless Pairing")
                        .foregroundColor(.primary)
                }
            }
        } header: {
            Text("PAIRING METHODS")
        }
    }

    private var managementSection: some View {
        Section {
            // Ann (2026-12-27): import/export live here,
            // above reset, not as a toolbar icon. Import
            // takes a merged file and fills both records;
            // export writes one merged file.
            SwiftUI.Button {
                viewModel.promptImportGeneral()
            } label: {
                Label("导入配对文件", systemImage: "square.and.arrow.down")
            }

            SwiftUI.Button {
                exportURL = PairingFileManager.shared.exportPairingFileURL()
            } label: {
                Label("导出配对文件", systemImage: "square.and.arrow.up")
            }
            .disabled(!viewModel.hasAnyPairingFile)

            SwiftUI.Button(role: .destructive, action: {
                viewModel.confirmReset()
            }) {
                Label("Reset Pairing Files", systemImage: "trash")
            }
        } header: {
            Text("MANAGEMENT")
        } footer: {
            Text("Resetting pairing files removes stored Lockdown and Remote Pairing credentials. You will need to re-pair or re-import a pairing file and restart SideStore.")
        }
    }

    private func ledColor(for proto: PairingProtocol) -> Color {
        switch proto {
        case .lockdown:
            return .green
        case .rppairing:
            return .cyan
        case .unknown:
            return .orange
        }
    }

    private func activeProtocolTagText(for proto: PairingProtocol) -> String {
        switch proto {
        case .lockdown:
            return "lockdown"
        case .rppairing:
            return "rppairing"
        case .unknown:
            return "unknown"
        }
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
