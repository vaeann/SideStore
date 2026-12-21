//
//  PipelineHandler.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import UIKit
import SwiftUI
import SideSign

final class PipelineHandler: PipelineExecutionHandler, 
                             PreflightChecksHandler, 
                             EntitlementsReviewHandler, 
                             ExtensionRemovalHandler, 
                             UnsupportedVersionHandler, 
                             InstallAppHandler, 
                             UserCustomizationHandler,
                             Sendable
{
    var preflightChecksHandler: PreflightChecksHandler { self }
    var entitlementsReviewHandler: EntitlementsReviewHandler { self }
    var extensionRemovalHandler: ExtensionRemovalHandler { self }
    var unsupportedVersionHandler: UnsupportedVersionHandler { self }
    var installAppHandler: InstallAppHandler { self }
    var userCustomizationHandler: UserCustomizationHandler { self }
    
    let isResignActive: Bool
    private let presenterProvider: PresenterProvider?
    
    init(
        isResignActive: Bool = false,
        presenterProvider: PresenterProvider? = nil
    ) {
        self.isResignActive = isResignActive
        self.presenterProvider = presenterProvider
    }

    @MainActor
    private var isPresenterAvailable: Bool {
        return self.activePresenter != nil
    }

    @MainActor
    private var activePresenter: UIViewController? {
        return self.presenterProvider?()
    }
    
    @MainActor
    func resolveBundleIDMismatch(targetID: String, activeEffectiveID: String) async -> Bool {
        guard let presenter = self.activePresenter else {
            return false
        }
        
        let title = NSLocalizedString("Bundle ID Mismatch", comment: "")
        let message = String(format: NSLocalizedString("The app you are installing has a bundle ID (%@) that does not match the active app (%@). Would you like to proceed?", comment: ""), targetID, activeEffectiveID)
        
        return await withCheckedContinuation { continuation in
            let alertController = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alertController.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: UIAlertAction.cancel.style) { _ in
                continuation.resume(returning: false)
            })
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Proceed", comment: ""), style: .default) { _ in
                continuation.resume(returning: true)
            })
            presenter.present(alertController, animated: true)
        }
    }
    
    @MainActor
    func reviewPermissions(_ permissions: [ALTEntitlement], for app: AppProtocol, mode: PermissionReviewMode) async throws {
        guard let presenter = self.activePresenter else {
            throw OperationError.invalidParameters("PipelineHandler: Cannot review permissions because presenting view controller is unavailable")
        }
        let reviewPermissionsViewController = ReviewPermissionsViewController(app: app, permissions: permissions, mode: mode)
        let navigationController = UINavigationController(rootViewController: reviewPermissionsViewController)
        
        defer {
            navigationController.dismiss(animated: true)
        }
        
        try await withCheckedThrowingContinuation { continuation in
            reviewPermissionsViewController.completionHandler = { result in
                continuation.resume(with: result)
            }
            
            presenter.present(navigationController, animated: true)
        }
    }
    
    @MainActor
    func selectAppExtensionsToRemove(
        appBundle: ALTApplication,
        localAppExtensions: [ALTApplication],
        excessExtensions: Set<ALTApplication>
    ) async throws -> ExtensionRemovalDecision {
        guard let presenter = self.activePresenter else {
            return .removeSelected(excessExtensions)
        }
        
        return try await withCheckedThrowingContinuation { continuation in
            let firstSentence: String
            if UserDefaults.standard.activeAppLimitIncludesExtensions {
                firstSentence = NSLocalizedString("Non-developer Apple IDs are limited to 3 active apps and app extensions.", comment: "")
            } else {
                firstSentence = NSLocalizedString("Non-developer Apple IDs are limited to creating 10 App IDs per week.", comment: "")
            }
            
            let message = firstSentence + " " + String(format: NSLocalizedString("Would you like to remove this app's extensions so they don't count towards your limit? There are %d Extensions", comment: ""), appBundle.appExtensions.count)
            
            let alertController = UIAlertController(title: NSLocalizedString("App Contains Extensions", comment: ""), message: message, preferredStyle: .alert)
            alertController.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: UIAlertAction.cancel.style, handler: { _ in
                continuation.resume(throwing: OperationError.cancelled)
            }))
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Keep App Extensions (Use Main Profile)", comment: ""), style: .default) { _ in
                continuation.resume(returning: .keepAll(useMainProfile: true))
            })
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Keep App Extensions (Register App ID for Each Extension)", comment: ""), style: .default) { _ in
                continuation.resume(returning: .keepAll(useMainProfile: false))
            })
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Remove App Extensions", comment: ""), style: .destructive) { _ in
                continuation.resume(returning: .removeAll)
            })
            
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Choose App Extensions", comment: ""), style: .default) { _ in
                let popoverContentController = AppExtensionViewHostingController(extensions: appBundle.appExtensions) { selection in
                    continuation.resume(returning: .removeSelected(Set(selection)))
                }
                
                let suiview = popoverContentController.view!
                suiview.translatesAutoresizingMaskIntoConstraints = false
                #if !os(tvOS)
                popoverContentController.modalPresentationStyle = .popover
                
                if let popoverPresentationController = popoverContentController.popoverPresentationController {
                    popoverPresentationController.sourceView = presenter.view
                    popoverPresentationController.sourceRect = CGRect(x: 50, y: 50, width: 4, height: 4)
                    popoverPresentationController.delegate = popoverContentController
                    presenter.present(popoverContentController, animated: true)
                } else {
                    continuation.resume(throwing: OperationError.invalidParameters("RemoveAppExtensionsOperation: popoverContentController.popoverPresentationController is nil"))
                }
                #else
                popoverContentController.modalPresentationStyle = .blurOverFullScreen
                presenter.present(popoverContentController, animated: true)
                #endif
            })
            
            presenter.present(alertController, animated: true) {
                if presenter.presentedViewController == nil && !alertController.isViewLoaded {
                    let errMsg = "RemoveAppExtensionsOperation: unable to present dialog, view context not available." +
                                 "\nDid you move to different screen or background after starting the operation?"
                    continuation.resume(throwing: OperationError.invalidParameters(errMsg))
                }
            }
        }
    }
    
    @MainActor
    func resolveUnsupportediOSVersion(errorDescription: String, appName: String, compatibleVersion: String) async throws -> Bool {
        guard let presenter = self.activePresenter else {
            return false
        }
        
        let title = NSLocalizedString("Unsupported iOS Version", comment: "")
        let message = errorDescription + "\n\n" + NSLocalizedString("Would you like to download the last version compatible with this device instead?", comment: "")
        
        return await withCheckedContinuation { continuation in
            let alertController = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alertController.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: UIAlertAction.cancel.style) { _ in
                continuation.resume(returning: false)
            })
            alertController.addAction(UIAlertAction(title: String(format: NSLocalizedString("Download %@ %@", comment: ""), appName, compatibleVersion), style: .default) { _ in
                continuation.resume(returning: true)
            })
            presenter.present(alertController, animated: true)
        }
    }
    
    func requestBackgroundSuspension() async {
        await withCheckedContinuation { continuation in
            Task { @MainActor in
                let alert = UIAlertController(
                    title: "Finish Refresh",
                    message: """
                    To finish refreshing, SideStore must be moved to the background. To do this, you can either go to the Home Screen manually or by hitting Continue. Please reopen SideStore after doing this.
                    """,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: NSLocalizedString("Continue", comment: ""), style: .default, handler: { _ in
                    continuation.resume()
                }))
                
                let presenter = self.activePresenter
                                ?? UIApplication.shared.connectedScenes
                                    .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                                    .first?.rootViewController
                                    
                if var topVC = presenter {
                    while let presented = topVC.presentedViewController {
                        topVC = presented
                    }
                    topVC.present(alert, animated: true)
                } else {
                    continuation.resume()
                }
            }
        }
    }
    
    func suspendToHomeScreen() async {
        await CellularRefreshManager.shared.turnOnDataIfNeeded()
        await MainActor.run {
            _ = UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
        }
    }
    
    func isAppInForeground() async -> Bool {
        await MainActor.run {
            UIApplication.shared.applicationState == .active
        }
    }
    
    @MainActor
    func resolveInfoPlistCustomization(
        targets: [InfoPlistTarget],
        initialBundleID: String,
        appendTeamID: Bool,
        installedAppIdentities: [String: String],
        teamID: String
    ) async throws -> (modifiedPlists: [String: [String: any Sendable]], appendTeamID: Bool)? {
        debugLog("[PipelineHandler] resolveInfoPlistCustomization (targets: \(targets.count)): initialBundleID='\(initialBundleID)', teamID='\(teamID)', appendTeamID=\(appendTeamID)")
        guard let presenter = self.activePresenter else {
            debugLog("[PipelineHandler] resolveInfoPlistCustomization: activePresenter is nil!")
            var fallback: [String: [String: any Sendable]] = [:]
            for t in targets {
                fallback[t.id] = t.initialPlist
            }
            return (fallback, appendTeamID)
        }

        let result: (modifiedPlists: [String: [String: any Sendable]], appendTeamID: Bool)?
        if UserDefaults.standard.preferSheetForInfoPlistCustomization {
            result = await InfoPlistCustomizationSheetView.present(
                from: presenter,
                targets: targets,
                initialBundleID: initialBundleID,
                appendTeamID: appendTeamID,
                installedAppIdentities: installedAppIdentities,
                teamID: teamID
            )
        } else {
            result = await InfoPlistCustomizationView.present(
                from: presenter,
                targets: targets,
                initialBundleID: initialBundleID,
                appendTeamID: appendTeamID,
                installedAppIdentities: installedAppIdentities,
                teamID: teamID
            )
        }
        debugLog("[PipelineHandler] resolveInfoPlistCustomization result: \(result?.modifiedPlists.count ?? 0) target(s) returned, appendTeamID=\(result?.appendTeamID ?? false)")
        return result
    }

    @MainActor
    func resolveInfoPlistCustomization(
        initialPlist: [String: any Sendable],
        initialBundleID: String,
        appendTeamID: Bool,
        installedAppIdentities: [String: String],
        teamID: String
    ) async throws -> (modifiedPlist: [String: any Sendable], appendTeamID: Bool)? {
        let target = InfoPlistTarget(
            id: initialBundleID,
            name: (initialPlist["CFBundleDisplayName"] as? String) ?? (initialPlist["CFBundleName"] as? String) ?? initialBundleID,
            isExtension: false,
            initialPlist: initialPlist
        )
        guard let result = try await resolveInfoPlistCustomization(
            targets: [target],
            initialBundleID: initialBundleID,
            appendTeamID: appendTeamID,
            installedAppIdentities: installedAppIdentities,
            teamID: teamID
        ) else { return nil }
        let plist = result.modifiedPlists[initialBundleID] ?? initialPlist
        return (plist, result.appendTeamID)
    }


    @MainActor
    func resolveEntitlementsCustomization(
        targets: [EntitlementsTarget],
        teamType: ALTTeamType
    ) async throws -> [String: [String: any Sendable]]? {
        debugLog("[PipelineHandler] resolveEntitlementsCustomization: targets=\(targets.count), teamType=\(teamType.displayName)")
        guard let presenter = self.activePresenter else {
            debugLog("[PipelineHandler] resolveEntitlementsCustomization: activePresenter is nil!")
            var fallback: [String: [String: any Sendable]] = [:]
            for t in targets {
                fallback[t.id] = t.initialEntitlements
            }
            return fallback
        }

        let result: [String: [String: any Sendable]]?
        if UserDefaults.standard.preferSheetForEntitlementsCustomization {
            result = await EntitlementsCustomizationSheetView.present(
                from: presenter,
                targets: targets,
                teamType: teamType
            )
        } else {
            result = await EntitlementsCustomizationView.present(
                from: presenter,
                targets: targets,
                teamType: teamType
            )
        }
        debugLog("[PipelineHandler] resolveEntitlementsCustomization result: \(result?.count) target(s) returned")
        return result
    }

    @MainActor
    func resolveEntitlementsCustomization(
        initialEntitlements: [String: any Sendable],
        bundleID: String,
        teamType: ALTTeamType
    ) async throws -> [String: any Sendable]? {
        let target = EntitlementsTarget(
            id: bundleID,
            name: bundleID,
            isExtension: false,
            initialEntitlements: initialEntitlements
        )
        let result = try await resolveEntitlementsCustomization(targets: [target], teamType: teamType)
        return result?[bundleID]
    }

    @MainActor
    func resolveBundleIDOverride(initialBundleID: String,
                                 appName: String,
                                 installedBundleIDs: Set<String>) async throws -> (customID: String, appendTeamID: Bool)?
    {
        guard let presenter = self.activePresenter else {
            return (initialBundleID, true)
        }

        let team = try await AuthManager.shared.getAuthenticatedTeam()
        let teamID = team.identifier
        guard !teamID.isEmpty else {
            throw OperationError.invalidParameters("Active developer team identifier is empty.")
        }

        let cleanInitialID: String = {
            let trimmed = initialBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = trimmed.hasSuffix(".\(teamID)")
                ? String(trimmed.dropLast(teamID.count + 1))
                : trimmed
            return InfoPlistParser.sanitizeBundleID(base)
        }()

        // Registered App IDs: orphans (app not on this
        // device) can be reused; the count gives the
        // free team's remaining quota. A fetch failure
        // just hides both, never blocks installing.
        let registered = (try? await DeveloperPortalProxy.shared.fetchAppIDs(for: team)) ?? []
        let ownFullID = "\(cleanInitialID).\(teamID)"
        let orphans = registered
            .filter { appID in
                // Installed apps and their extensions
                // (main ID + ".something") are not orphans.
                !installedBundleIDs.contains(appID.bundleIdentifier)
                    && !installedBundleIDs.contains { appID.bundleIdentifier.hasPrefix($0 + ".") }
                    && appID.bundleIdentifier != ownFullID
                    && !appID.bundleIdentifier.hasPrefix(ownFullID + ".")
            }
            .map { AppIDChoice(name: $0.name,
                               bundleIdentifier: $0.bundleIdentifier,
                               expirationDate: $0.expirationDate) }
            .sorted { ($0.expirationDate ?? .distantFuture) < ($1.expirationDate ?? .distantFuture) }
        let remaining = team.type == .free ? max(0, 10 - registered.count) : nil

        return await withCheckedContinuation { continuation in
            var resumed = false
            var hostingRef: UIHostingController<AppIDCustomizationView>?
            func finish(_ result: (customID: String, appendTeamID: Bool)?)
            {
                guard !resumed else { return }
                resumed = true
                hostingRef?.dismiss(animated: true) {
                    continuation.resume(returning: result)
                }
            }

            let view = AppIDCustomizationView(
                appName: appName,
                ownBaseID: cleanInitialID,
                teamID: teamID,
                orphans: orphans,
                remaining: remaining,
                onCancel: { finish(nil) },
                onConfirm: { baseID in
                    let customID = InfoPlistParser.sanitizeBundleID(baseID.isEmpty ? cleanInitialID : baseID)
                    finish((customID, true))
                }
            )
            let hosting = UIHostingController(rootView: view)
            hostingRef = hosting
            // Centered dialog (Ann 2026-12-21): the
            // half sheet jumped between detents when
            // the keyboard opened. Tapping outside
            // does not dismiss; only 取消/安装 exit.
            hosting.modalPresentationStyle = .overFullScreen
            hosting.modalTransitionStyle = .crossDissolve
            hosting.view.backgroundColor = .clear
            presenter.present(hosting, animated: true)
        }
    }


    @MainActor
    func resolveAppGroupMismatch(originalGroup: String, correctedGroup: String) async throws -> AppGroupResolution {
        guard let presenter = self.activePresenter else {
            return .correctAndProceed(correctedGroup)
        }
        
        let title = NSLocalizedString("App Group Discrepancy", comment: "")
        let message = String(format: NSLocalizedString("The app group '%@' does not match the app's bundle ID casing. Would you like to correct it to '%@'?", comment: ""), originalGroup, correctedGroup)
        
        return await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            
            alert.addAction(UIAlertAction(title: NSLocalizedString("Correct & Proceed", comment: ""), style: .default) { _ in
                continuation.resume(returning: .correctAndProceed(correctedGroup))
            })
            
            alert.addAction(UIAlertAction(title: NSLocalizedString("Keep Original", comment: ""), style: .destructive) { _ in
                continuation.resume(returning: .keepOriginal(originalGroup))
            })
            
            alert.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: .cancel) { _ in
                continuation.resume(returning: .keepOriginal(originalGroup))
            })
            
            presenter.present(alert, animated: true)
        }
    }

    @MainActor
    func resolveAppIconCustomization(appName: String) async throws -> URL? {
        guard let presenter = self.activePresenter else {
            return nil
        }

        return try await withCheckedThrowingContinuation { continuation in
            let title = NSLocalizedString("Customize App Icon", comment: "")
            let message = String(format: NSLocalizedString("Would you like to choose a custom icon for '%@' or keep the original icon?", comment: ""), appName)

            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)

            alert.addAction(UIAlertAction(title: NSLocalizedString("Choose from Photos", comment: ""), style: .default) { _ in
                #if !os(tvOS)
                let pickerDelegate = ImagePickerDelegateHandler { image in
                    guard let image = image,
                          let icon = image.resizing(toFill: CGSize(width: 256, height: 256)),
                          let iconData = icon.pngData() else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("CustomIcon_\(UUID().uuidString).png")
                    do {
                        try iconData.write(to: tempURL, options: .atomic)
                        continuation.resume(returning: tempURL)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } onCancel: {
                    continuation.resume(returning: nil)
                }

                let imagePicker = UIImagePickerController()
                imagePicker.allowsEditing = true
                imagePicker.delegate = pickerDelegate
                objc_setAssociatedObject(imagePicker, "pickerDelegate", pickerDelegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                presenter.present(imagePicker, animated: true)
                #else
                TVWebFileTransferManager.shared.startImport(
                    acceptedExtensions: ["png", "jpg", "jpeg"],
                    title: "Upload Custom App Icon",
                    presentingVC: presenter
                ) { fileURL in
                    guard let fileURL = fileURL,
                          let data = try? Data(contentsOf: fileURL),
                          let image = UIImage(data: data),
                          let icon = image.resizing(toFill: CGSize(width: 256, height: 256)),
                          let iconData = icon.pngData() else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("CustomIcon_\(UUID().uuidString).png")
                    do {
                        try iconData.write(to: tempURL, options: .atomic)
                        continuation.resume(returning: tempURL)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                #endif
            })

            alert.addAction(UIAlertAction(title: NSLocalizedString("Keep Original Icon", comment: ""), style: .default) { _ in
                continuation.resume(returning: nil)
            })

            alert.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: .cancel) { _ in
                continuation.resume(throwing: OperationError.cancelled)
            })

            presenter.present(alert, animated: true)
        }
    }

    @MainActor
    func resolveProvisioningProfileCustomization(appName: String, bundleID: String) async throws -> ProfileCustomizationChoice? {
        guard let presenter = self.activePresenter else {
            return .defaultProfile
        }

        let allProfiles = ProfileManager.shared.getAllLocalProfiles()
        guard !allProfiles.isEmpty else {
            return .defaultProfile
        }

        return try await withCheckedThrowingContinuation { continuation in
            let title = NSLocalizedString("Select Provisioning Profile", comment: "")
            let message = String(format: NSLocalizedString("Choose a provisioning profile for '%@' (%@), or use the default automatic profile.", comment: ""), appName, bundleID)

            let alert = UIAlertController(title: title, message: message, preferredStyle: .actionSheet)

            alert.addAction(UIAlertAction(title: NSLocalizedString("Default (Automatic Team Profile)", comment: ""), style: .default) { _ in
                continuation.resume(returning: .defaultProfile)
            })

            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .none

            for profile in allProfiles {
                let isReady = ProfileManager.shared.isProfileReadyToSign(profile)
                let certInfo = isReady ? "✓ Ready" : (profile.expirationDate < Date() ? "Expired" : "No Key")
                let profileTitle = "\(profile.name) (\(certInfo), exp: \(formatter.string(from: profile.expirationDate)))"

                alert.addAction(UIAlertAction(title: profileTitle, style: .default) { _ in
                    continuation.resume(returning: .profile(profile))
                })
            }

            alert.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: .cancel) { _ in
                continuation.resume(throwing: OperationError.cancelled)
            })

            #if !os(tvOS)
            if let popover = alert.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            #endif

            presenter.present(alert, animated: true)
        }
    }
}

private final class ImagePickerDelegateHandler: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    let onSelect: (UIImage?) -> Void
    let onCancel: () -> Void

    init(onSelect: @escaping (UIImage?) -> Void, onCancel: @escaping () -> Void) {
        self.onSelect = onSelect
        self.onCancel = onCancel
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
        let image = (info[.editedImage] as? UIImage) ?? (info[.originalImage] as? UIImage)
        picker.dismiss(animated: true) {
            self.onSelect(image)
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true) {
            self.onCancel()
        }
    }
}

// MARK: - App ID customization dialog (Ann 2026-12-20)
//
// Centered card, three choices: the app's own
// App ID (default), reuse an orphan App ID, or a
// custom ID with a random button. Height follows
// content; tapping outside does not dismiss.

struct AppIDChoice: Identifiable
{
    var name: String
    var bundleIdentifier: String
    var expirationDate: Date?
    var id: String { bundleIdentifier }
}

struct AppIDCustomizationView: View
{
    var appName: String
    var ownBaseID: String
    var teamID: String
    var orphans: [AppIDChoice]
    var remaining: Int?
    var onCancel: () -> Void
    var onConfirm: (String) -> Void

    private enum Choice { case own, reuse, custom }
    @State private var choice: Choice = .own
    @State private var reused: AppIDChoice?
    @State private var customText: String = ""
    @State private var showingReuse = false

    // Theme color for checkmarks and button text
    // (Ann 2026-12-21).
    private var theme: Color { Color(uiColor: ThemeManager.shared.primaryColor) }

    var body: some View
    {
        ZStack {
            Color.black.opacity(0.4)
                .ignoresSafeArea()
            card
                .padding(.horizontal, 28)
        }
    }

    private var card: some View
    {
        VStack(spacing: 0) {
            if showingReuse {
                reusePage
            } else {
                mainPage
            }
        }
        .padding(.top, 20)
        .background(Color(uiColor: .systemBackground))
        // Match the native sheet corner radius.
        .clipShape(RoundedRectangle(cornerRadius: 38, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
        .animation(.easeInOut(duration: 0.2), value: showingReuse)
        .animation(.easeInOut(duration: 0.2), value: choice)
    }

    private var mainPage: some View
    {
        VStack(spacing: 0) {
            Text("自定义应用 ID")
                .font(.headline)
            Text(headerLine)
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 4)
                .padding(.bottom, 6)

            row(title: "默认 App ID",
                subtitle: "\(ownBaseID).\(teamID)",
                selected: choice == .own) {
                choice = .own
            }
            divider
            row(title: "复用 App ID",
                subtitle: reused.map { "已选 \($0.bundleIdentifier)" }
                    ?? "\(orphans.count) 个可用，不占新名额",
                chevron: true,
                selected: choice == .reuse) {
                choice = .reuse
                showingReuse = true
            }
            .disabled(orphans.isEmpty)
            .opacity(orphans.isEmpty ? 0.4 : 1)
            divider
            row(title: "自定 App ID",
                subtitle: "自己输入或随机生成",
                selected: choice == .custom) {
                choice = .custom
                if customText.isEmpty { customText = ownBaseID }
            }

            if choice == .custom {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField(ownBaseID, text: $customText)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .font(.system(.body, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color(uiColor: .secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        SwiftUI.Button("随机") { customText = Self.randomBaseID() }
                            .foregroundColor(theme)
                    }
                    Text("ID相同会覆盖安装，不同会同时安装")
                        .font(.caption)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 12)
            }

            actionButtons
        }
    }

    // Liquid Glass capsules on iOS 26+, plain
    // split bar below that (Ann 2026-12-21).
    @ViewBuilder
    private var actionButtons: some View
    {
        if #available(iOS 26.0, *) {
            HStack(spacing: 12) {
                SwiftUI.Button("取消") { onCancel() }
                    .foregroundColor(theme)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .buttonStyle(.glass)
                SwiftUI.Button("安装") { onConfirm(selectedBaseID) }
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .buttonStyle(.glassProminent)
                    .tint(theme)
                    .disabled(choice == .reuse && reused == nil)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 16)
        } else {
            divider
            HStack(spacing: 0) {
                SwiftUI.Button("取消") { onCancel() }
                    .foregroundColor(theme)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                SwiftUI.Divider().frame(height: 24)
                SwiftUI.Button("安装") { onConfirm(selectedBaseID) }
                    .font(.body.weight(.semibold))
                    .foregroundColor(theme)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .disabled(choice == .reuse && reused == nil)
                    .opacity(choice == .reuse && reused == nil ? 0.4 : 1)
            }
        }
    }

    private var reusePage: some View
    {
        VStack(spacing: 0) {
            ZStack {
                Text("复用 App ID")
                    .font(.headline)
                HStack {
                    SwiftUI.Button {
                        showingReuse = false
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.left")
                            Text("返回")
                        }
                        .foregroundColor(theme)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)

            Text("不在这台设备上的 App 的 App ID")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.bottom, 4)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(orphans) { orphan in
                        SwiftUI.Button {
                            reused = orphan
                            choice = .reuse
                            showingReuse = false
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(orphan.name).foregroundColor(.primary)
                                    Text(orphan.bundleIdentifier)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if let date = orphan.expirationDate {
                                    Text("至 \(date, formatter: Self.dateFormatter)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Image(systemName: "checkmark")
                                    .foregroundColor(theme)
                                    .opacity(reused?.id == orphan.id ? 1 : 0)
                                    .frame(width: 20)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        divider
                    }
                }
            }
            .frame(maxHeight: 320)

            Text("已占用未安装的App ID名额可以重复使用")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
        }
    }

    private var headerLine: String
    {
        if let remaining {
            return "APP ID · \(appName) · 剩余 \(remaining)/10"
        }
        return "APP ID · \(appName)"
    }

    private var divider: some View
    {
        SwiftUI.Divider().padding(.horizontal, 18)
    }

    private var selectedBaseID: String
    {
        switch choice {
        case .own:
            return ownBaseID
        case .reuse:
            guard let reused else { return ownBaseID }
            let suffix = ".\(teamID)"
            return reused.bundleIdentifier.hasSuffix(suffix)
                ? String(reused.bundleIdentifier.dropLast(suffix.count))
                : reused.bundleIdentifier
        case .custom:
            return customText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func randomBaseID() -> String
    {
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        func word() -> String { String((0..<6).map { _ in letters.randomElement()! }) }
        return "com.\(word()).\(word())"
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日"
        return formatter
    }()

    @ViewBuilder
    private func row(title: String, subtitle: String,
                     chevron: Bool = false,
                     selected: Bool, action: @escaping () -> Void) -> some View
    {
        SwiftUI.Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundColor(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if chevron {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                // Fixed checkmark slot so rows never shift.
                Image(systemName: "checkmark")
                    .foregroundColor(theme)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 20)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
    }
}
