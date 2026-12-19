//
//  ResignAltStoreViewController.swift
//  AltStore
//
//  Created by Riley Testut on 10/26/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import SideSign

final class ResignAltStoreViewController: UIViewController
{
    var context: StandaloneOperationContext!
    var mismatchReason: CodeSignValidationReason?
    var isFreeTeam: Bool = false
    
    var completionHandler: ((Result<Void, Error>) -> Void)?

    // Only the latest attempt's queued download-
    // failure prompt may retry; an older prompt
    // answering after a newer refresh started
    // must not start another one.
    private var refreshGeneration = 0

    @IBOutlet private var placeholderView: PlaceholderView!
    @IBOutlet private var reinstallButton: PillButton!
    
    override func viewDidLoad()
    {
        super.viewDidLoad()
        
        self.placeholderView.textLabel.isHidden = true
        
        self.placeholderView.detailTextLabel.textAlignment = .left
        self.placeholderView.detailTextLabel.textColor = .secondaryLabel
        
        let isFreeTeam = self.isFreeTeam
        let reason = self.mismatchReason ?? (isFreeTeam ? .freeAccountLimitRevoked : .revoked)
        debugLog("[ResignAltStoreViewController] Displaying Resign SideStore Now screen (mismatchReason: \(reason)).")
        let reasonText: String
        
        switch reason {
            case .expired:
                reasonText = NSLocalizedString("The signing certificate used to install SideStore has expired.", comment: "")
            case .revoked:
                reasonText = NSLocalizedString("The signing certificate used to install SideStore was revoked on the Apple Developer portal.", comment: "")
            case .freeAccountLimitRevoked:
                reasonText = NSLocalizedString("Free developer accounts are limited to 1 active signing certificate. Since the private key for the active certificate was not found on this device, SideStore will create a new certificate. This will automatically revoke the active certificate, which may disable installations on other devices or made by Xcode.", comment: "")
            case .differentAccount:
                reasonText = NSLocalizedString("The logged-in Apple ID account has changed.", comment: "")
            case .differentTeam:
                reasonText = NSLocalizedString("The active developer team has changed.", comment: "")
            case .privateKeyLost:
                reasonText = NSLocalizedString("The private key for the active signing certificate is missing from this device's keychain.", comment: "")
            case .externalSigner:
                reasonText = NSLocalizedString("SideStore was installed by a different signing tool (like Xcode or AltStore).", comment: "")
            case .missingProfile:
                reasonText = NSLocalizedString("The provisioning profile for SideStore is missing or invalid.", comment: "")
            case .missingCertificate:
                reasonText = NSLocalizedString("The signing certificate could not be extracted from SideStore's binary.", comment: "")
        }
        
        let isRevocationExpected = (reason == .privateKeyLost || reason == .freeAccountLimitRevoked)
        let buttonTitle = isRevocationExpected ?
            NSLocalizedString("Revoke and Resign Now", comment: "") :
            NSLocalizedString("Resign Now", comment: "")
        self.reinstallButton.setTitle(buttonTitle, for: .normal)
        self.reinstallButton.fontSize = 15
        // The storyboard tints this button with the settings highlight color (a
        // pale gray). PillButton fills itself with its tint color and always
        // draws its title in white, so the title was nearly invisible — and so
        // was the progress fill, which uses the same tint. Use the app theme
        // color instead; both states stay readable and follow the user's theme.
        self.reinstallButton.tintColor = .altPrimary
        
        let header = NSLocalizedString("Signing certificate mismatch detected.", comment: "")
        let paragraph1 = NSLocalizedString("To ensure you can continue using SideStore, \nthe app must be reinstalled now using the new certificate. Otherwise, you will be unable to refresh or open SideStore once the old certificate expires.", comment: "")
        let paragraph2 = NSLocalizedString("This reinstallation registers the new signature with the OS and will terminate SideStore. You can reopen SideStore immediately once reinstallation is completed.", comment: "")
        
        let fullText = "\(header)\n\n\(paragraph1)\n\n\(paragraph2)"
        let attributedString = NSMutableAttributedString(string: fullText)
        
        if let headerRange = fullText.range(of: header) {
            let nsRange = NSRange(headerRange, in: fullText)
            attributedString.addAttribute(.foregroundColor, value: UIColor.label, range: nsRange)
        }
        
        self.placeholderView.detailTextLabel.attributedText = attributedString
        
        // Separator Line
        let separator = UIView()
        separator.backgroundColor = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        
        // Reason Bold Prefix
        let reasonLabel = UILabel()
        reasonLabel.text = NSLocalizedString("Reason:", comment: "")
        reasonLabel.textColor = .label
        reasonLabel.font = UIFont.boldSystemFont(ofSize: 14)
        reasonLabel.setContentHuggingPriority(.required, for: .horizontal)
        
        // Reason Description
        let reasonTextLabel = UILabel()
        reasonTextLabel.text = reasonText
        reasonTextLabel.textColor = .secondaryLabel
        reasonTextLabel.font = UIFont.systemFont(ofSize: 14)
        reasonTextLabel.numberOfLines = 0
        
        // Horizontal Container for key-value layout
        let reasonContainer = UIStackView(arrangedSubviews: [reasonLabel, reasonTextLabel])
        reasonContainer.axis = .horizontal
        reasonContainer.alignment = .top
        reasonContainer.spacing = 8
        
        // Add to standard Stack View hierarchy
        self.placeholderView.stackView.addArrangedSubview(separator)
        self.placeholderView.stackView.addArrangedSubview(reasonContainer)
        
        // Pin edges to match the width of the stack view
        separator.leadingAnchor.constraint(equalTo: self.placeholderView.stackView.leadingAnchor).isActive = true
        separator.trailingAnchor.constraint(equalTo: self.placeholderView.stackView.trailingAnchor).isActive = true
        
        reasonContainer.leadingAnchor.constraint(equalTo: self.placeholderView.stackView.leadingAnchor).isActive = true
        reasonContainer.trailingAnchor.constraint(equalTo: self.placeholderView.stackView.trailingAnchor).isActive = true
        
        self.placeholderView.stackView.setCustomSpacing(20, after: self.placeholderView.detailTextLabel)
        self.placeholderView.stackView.setCustomSpacing(15, after: separator)

        // PlaceholderView centers its stack vertically (a priority-750
        // centerY constraint) and the stack's distribution is .equalSpacing.
        // Simply pinning the stack's top (required) did NOT group the
        // content: the solver stretched the stack to satisfy both the top
        // pin and the centering, and .equalSpacing spread the extra height
        // as giant gaps between the text, the separator and the reason.
        // Switch off the centering constraint on this page's instance so
        // the stack hugs its content directly under the top pin.
        let stackView = self.placeholderView.stackView
        for constraint in self.placeholderView.constraints where
            (constraint.firstItem as? UIView) == stackView && constraint.firstAttribute == .centerY
        {
            constraint.isActive = false
        }
        stackView.topAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.topAnchor, constant: 20).isActive = true
    }
}

private extension ResignAltStoreViewController
{
    @IBAction func resignAltStore(_ sender: PillButton)
    {
        guard let altStore = InstalledApp.fetchAltStore(in: DatabaseManager.shared.viewContext) else { return }
                
        func refresh()
        {
            self.refreshGeneration += 1
            let generation = self.refreshGeneration
            sender.isIndicatingActivity = true
            
            if let progress = AppManager.shared.installationProgress(for: altStore)
            {
                // Cancel pending AltStore installation so we can start a new one.
                progress.cancel()
            }
                        
            // Install, _not_ refresh, to ensure we are installing with a non-revoked certificate.
            var group: RefreshGroup!
            group = AppManager.shared.install(.app(altStore), presentingViewController: self, context: self.context) { (result) in
                switch result
                {
                case .success: self.completionHandler?(.success(()))
                case .failure(let error as NSError):
                    DispatchQueue.main.async {
                        sender.progress = nil
                        sender.isIndicatingActivity = false
                        
                        if error is CancellationError || (error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError) {
                            debugLog("[ResignAltStoreViewController] Operation cancelled. Auto-dismissing Resign SideStore Now screen.")
                            self.context?.error = OperationError.cancelled
                            self.completionHandler?(.failure(OperationError.cancelled))
                            self.dismiss(animated: true, completion: nil)
                            return
                        }
                        
                        // Download/unpack failure: the
                        // unified retry prompt, with
                        // this screen's own retry so its
                        // completion still finishes the
                        // flow. No detailed alert on top
                        // (Ann 2026-12-20).
                        if group.isDownloadOrUnpackFailure
                        {
                            DownloadFailurePromptCenter.enqueue(
                                identity: group.sharedContext.downloadFailurePromptID?.uuidString ?? UUID().uuidString,
                                resumeEntries: group.sharedContext.downloadResumeEntries,
                                temporaryURLs: [group.sharedContext.downloadTemporaryDirectory].compactMap { $0 },
                                onRetry: {
                                    guard generation == self.refreshGeneration else { return }
                                    refresh()
                                }
                            )
                            return
                        }

                        let alertController = UIAlertController(title: NSLocalizedString("Failed to Resign SideStore", comment: ""), message: error.localizedFailureReason ?? error.localizedDescription, preferredStyle: .alert)
                        alertController.addAction(UIAlertAction(title: NSLocalizedString("Try Again", comment: ""), style: .default, handler: { (action) in
                            refresh()
                        }))
                        alertController.addAction(UIAlertAction(title: NSLocalizedString("Resign Later", comment: ""), style: .cancel, handler: { (action) in
                            self.completionHandler?(.failure(error))
                        }))
                        
                        self.present(alertController, animated: true, completion: nil)
                    }
                }
            }
            
            // This screen enqueues the download-
            // failure prompt itself (see above); the
            // Apps page must not queue a second.
            group.sharedContext.downloadFailurePromptHandledExternally = true
            sender.progress = group.progress
        }
        
        refresh()
    }
    
    @IBAction func cancel(_ sender: UIButton)
    {
        self.completionHandler?(.failure(OperationError.cancelled))
    }
}
