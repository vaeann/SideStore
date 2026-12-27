//
//  AuthenticationViewController.swift
//  AltStore
//
//  Created by Riley Testut on 9/5/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
#if !os(tvOS)
import SwiftUI
#endif

import SideSign

final class AuthenticationViewController: UIViewController
{
    var authenticationHandler: ((String, String, @escaping (Result<(ALTAccount, ALTAppleAPISession), Error>) -> Void) -> Void)?
    var completionHandler: (((ALTAccount, ALTAppleAPISession, String)?) -> Void)?
    
    private weak var toastView: ToastView?

    #if !os(tvOS)
    // Anisette settings entry under the sign-in button, so a
    // failed sign-in can be fixed without leaving this screen
    // (Ann 2026-12-27).
    private let anisetteSettingsButton = UIButton(type: .system)
    #endif

    @IBOutlet private var appleIDTextField: UITextField!
    @IBOutlet private var passwordTextField: UITextField!
    @IBOutlet private var signInButton: UIButton!
    
    @IBOutlet private var appleIDBackgroundView: UIView!
    @IBOutlet private var passwordBackgroundView: UIView!
    
    @IBOutlet private var scrollView: UIScrollView!
    @IBOutlet private var contentStackView: UIStackView!
    
    override func viewDidLoad()
    {
        super.viewDidLoad()
        
        // The Authentication storyboard pins this flow's tints to
        // the fixed brand purple; drive them from the user theme
        // instead. This flow is presented fresh every time, so
        // setting the tints here always picks up the current color.
        self.navigationController?.navigationBar.tintColor = .altPrimary
        self.navigationController?.view.tintColor = .altPrimary
        // The nav-level tints above don't reach the sign-in button:
        // the storyboard's tint pin sits closer to it, so the pill
        // (its background and the "Authenticated" checkmark both
        // render in the button's own tint) stayed brand purple.
        // Pin the scene's view and the button itself to the theme.
        self.view.tintColor = .altPrimary
        self.signInButton.tintColor = .altPrimary
        
        // fetch anisette servers asap when loading Auth Screen (if list is empty)
        Task {
            if await AnisetteServersManager.shared.getActiveServerURLs().isEmpty {
                let sourceURL = UserDefaults.standard.menuAnisetteList
                do {
                    _ = try await AnisetteServersManager.shared.syncWithRemote(sourceURLString: sourceURL, forceRemote: true)
                    debugLog("AuthenticationViewController: Server list refresh request completed for sourceURL: \(sourceURL)")
                } catch {
                    debugLog("AuthenticationViewController: Server list refresh request Failed for sourceURL: \(sourceURL) Error: \(error)")
                }
            }
        }
        
        self.signInButton.activityIndicatorView.style = .medium
        self.signInButton.activityIndicatorView.color = .label
        
        for view in [self.appleIDBackgroundView!, self.passwordBackgroundView!, self.signInButton!]
        {
            #if !os(tvOS)
            view.clipsToBounds = true
            #endif
            view.layer.cornerRadius = 16
        }

        self.appleIDTextField.autocapitalizationType = .none
        self.appleIDTextField.autocorrectionType = .no
        self.appleIDTextField.spellCheckingType = .no
        self.appleIDTextField.smartQuotesType = .no
        self.appleIDTextField.smartDashesType = .no
        self.appleIDTextField.smartInsertDeleteType = .no
        self.appleIDTextField.keyboardType = .emailAddress
        self.appleIDTextField.textContentType = .username

        self.passwordTextField.autocapitalizationType = .none
        self.passwordTextField.autocorrectionType = .no
        self.passwordTextField.spellCheckingType = .no
        self.passwordTextField.smartQuotesType = .no
        self.passwordTextField.smartDashesType = .no
        self.passwordTextField.smartInsertDeleteType = .no
        self.passwordTextField.textContentType = .password

        #if os(tvOS)
        self.appleIDBackgroundView.backgroundColor = .clear
        self.passwordBackgroundView.backgroundColor = .clear
        self.appleIDBackgroundView.isUserInteractionEnabled = true
        self.passwordBackgroundView.isUserInteractionEnabled = true
        self.appleIDTextField.borderStyle = .roundedRect
        self.passwordTextField.borderStyle = .roundedRect
        #endif

        if UIScreen.main.isExtraCompactHeight
        {
            self.contentStackView.spacing = 20
        }
        
        #if !os(tvOS)
        self.setUpAnisetteSettingsButton()
        #endif

        self.appleIDTextField.delegate = self
        self.passwordTextField.delegate = self

        NotificationCenter.default.addObserver(self, selector: #selector(AuthenticationViewController.textFieldDidChangeText(_:)), name: UITextField.textDidChangeNotification, object: self.appleIDTextField)
        NotificationCenter.default.addObserver(self, selector: #selector(AuthenticationViewController.textFieldDidChangeText(_:)), name: UITextField.textDidChangeNotification, object: self.passwordTextField)
        
        self.update()
    }
    
    override func viewWillAppear(_ animated: Bool)
    {
        super.viewWillAppear(animated)

        #if !os(tvOS)
        // Refresh the current-server menu item: it may have
        // changed on the server list pushed from here.
        self.refreshAnisetteSettingsMenu()
        #endif
    }

    override func viewDidDisappear(_ animated: Bool)
    {
        super.viewDidDisappear(animated)
        
        self.signInButton.isIndicatingActivity = false
        self.toastView?.dismiss()
    }

    override var keyCommands: [UIKeyCommand]? {
        return [
            UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(handleTabKey(_:))),
            UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(handleShiftTabKey(_:)))
        ]
    }

    @objc private func handleTabKey(_ command: UIKeyCommand) {
        if self.appleIDTextField.isFirstResponder {
            self.passwordTextField.becomeFirstResponder()
        } else if self.passwordTextField.isFirstResponder {
            self.appleIDTextField.becomeFirstResponder()
        }
    }

    @objc private func handleShiftTabKey(_ command: UIKeyCommand) {
        if self.passwordTextField.isFirstResponder {
            self.appleIDTextField.becomeFirstResponder()
        } else if self.appleIDTextField.isFirstResponder {
            self.passwordTextField.becomeFirstResponder()
        }
    }
}

private extension AuthenticationViewController
{
    func update()
    {
        if let _ = self.validate()
        {
            self.signInButton.isEnabled = true
            self.signInButton.alpha = 1.0
        }
        else
        {
            self.signInButton.isEnabled = false
            self.signInButton.alpha = 0.6
        }
    }
    
    func validate() -> (String, String)?
    {
        guard
            let emailAddress = self.appleIDTextField.text?.trimmingCharacters(in: .whitespacesAndNewlines), !emailAddress.isEmpty,
            let password = self.passwordTextField.text?.trimmingCharacters(in: .whitespacesAndNewlines), !password.isEmpty
        else { return nil }
        
        return (emailAddress, password)
    }
}

private extension AuthenticationViewController
{
    @IBAction func authenticate()
    {
        guard let (emailAddress, password) = self.validate() else { return }
        
        self.appleIDTextField.resignFirstResponder()
        self.passwordTextField.resignFirstResponder()
        
        self.signInButton.isIndicatingActivity = true
        
        self.authenticationHandler?(emailAddress, password) { (result) in
            switch result
            {
            case .failure(DeveloperPortalError.userCancelled):
                debugLog("AuthenticationViewController: Two-factor authentication cancelled by user.")
                DispatchQueue.main.async {
                    self.signInButton.isIndicatingActivity = false
                }

            case .failure(DeveloperPortalError.accountRepairRequired):
                debugLog("AuthenticationViewController: Account repair cancelled by user.")
                DispatchQueue.main.async {
                    self.signInButton.isIndicatingActivity = false
                }

            case .failure(let error as NSError):
                debugLog("AuthenticationViewController: Authentication failed with error: \(error)")
                DispatchQueue.main.async {
                    let error = error.withLocalizedTitle(NSLocalizedString("Failed to Sign In", comment: ""))
                    let toastView = ToastView(error: error)
                    toastView.show(in: self)
                    self.toastView = toastView
                    
                    self.signInButton.isIndicatingActivity = false
                }
                
            case .success((let account, let session)):
                DispatchQueue.main.async {
                    UIView.performWithoutAnimation {
                        let title = NSLocalizedString("Authenticated", comment: "")
                        let image = UIImage(systemName: "checkmark.circle.fill")
                        self.signInButton.setTitle(title, for: .normal)
                        self.signInButton.setImage(image, for: .normal)
                        self.signInButton.isIndicatingActivity = false
                        self.signInButton.layoutIfNeeded()
                    }
                }
                self.completionHandler?((account, session, password))
            }
            
            DispatchQueue.main.async {
                self.scrollView.setContentOffset(CGPoint(x: 0, y: -self.view.safeAreaInsets.top), animated: true)
            }
        }
    }
    
    @IBAction func cancel(_ sender: UIBarButtonItem)
    {
        self.dismiss(animated: true) { [weak self] in
            self?.completionHandler?(nil)
        }
    }
}

#if !os(tvOS)
private extension AuthenticationViewController
{
    func setUpAnisetteSettingsButton()
    {
        // Plain text button, centered: the storyboard stack
        // stretches arranged views full width, so the title
        // centers itself. No pill background, unlike the
        // sign-in button above it.
        self.anisetteSettingsButton.setTitle(NSLocalizedString("Anisette 服务器设置", comment: ""), for: .normal)
        self.anisetteSettingsButton.titleLabel?.font = .systemFont(ofSize: 15)
        self.anisetteSettingsButton.tintColor = .altPrimary
        self.anisetteSettingsButton.showsMenuAsPrimaryAction = true

        guard let stackView = self.signInButton.superview as? UIStackView,
              let index = stackView.arrangedSubviews.firstIndex(of: self.signInButton)
        else { return }

        stackView.insertArrangedSubview(self.anisetteSettingsButton, at: index + 1)
        stackView.setCustomSpacing(16, after: self.signInButton)
    }

    func refreshAnisetteSettingsMenu()
    {
        Task { @MainActor [weak self] in
            guard let self else { return }

            // Same current server the My Apps header shows:
            // on-device mode names itself, otherwise the
            // selected server's name from the local list.
            let serverName: String
            if UserDefaults.standard.useOnDeviceAnisette
            {
                serverName = NSLocalizedString("本机 Anisette", comment: "")
            }
            else
            {
                let address = UserDefaults.standard.menuAnisetteURL
                let servers = await AnisetteServersManager.shared.loadLocalServers()
                serverName = servers.first(where: { $0.address == address })?.name
                    ?? URL(string: address)?.host
                    ?? address
            }

            let serverAction = UIAction(
                title: serverName,
                subtitle: NSLocalizedString("当前服务器，点按更换", comment: ""),
                image: UIImage(systemName: "server.rack")
            ) { [weak self] _ in
                guard let self else { return }
                let hosting = UIHostingController(rootView: AnisetteServersView(selected: UserDefaults.standard.menuAnisetteURL))
                self.navigationController?.pushViewController(hosting, animated: true)
            }

            let clientConfigAction = UIAction(
                title: NSLocalizedString("Anisette 客户端设置", comment: ""),
                image: UIImage(systemName: "slider.horizontal.3")
            ) { [weak self] _ in
                guard let self else { return }
                let hosting = UIHostingController(rootView: AnisetteDataView())
                self.navigationController?.pushViewController(hosting, animated: true)
            }

            let resetAction = UIAction(
                title: NSLocalizedString("重置 adi.pb", comment: ""),
                image: UIImage(systemName: "arrow.counterclockwise"),
                attributes: .destructive
            ) { _ in
                UserCustomizationsView.presentResetAdiDialog()
            }

            self.anisetteSettingsButton.menu = UIMenu(children: [serverAction, clientConfigAction, resetAction])
        }
    }
}
#endif

extension AuthenticationViewController: UITextFieldDelegate
{
    func textFieldShouldReturn(_ textField: UITextField) -> Bool
    {
        switch textField
        {
        case self.appleIDTextField: self.passwordTextField.becomeFirstResponder()
        case self.passwordTextField: self.authenticate()
        default: break
        }
        
        self.update()
        
        return false
    }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool
    {
        if string == "\t"
        {
            switch textField
            {
            case self.appleIDTextField: self.passwordTextField.becomeFirstResponder()
            case self.passwordTextField: self.appleIDTextField.becomeFirstResponder()
            default: break
            }
            return false
        }
        return true
    }
    
    func textFieldDidBeginEditing(_ textField: UITextField)
    {
        guard UIScreen.main.isExtraCompactHeight else { return }
        
        // Position all the controls within visible frame.
        var contentOffset = self.scrollView.contentOffset
        contentOffset.y = 44
        self.scrollView.setContentOffset(contentOffset, animated: true)
    }
}

extension AuthenticationViewController
{
    @objc func textFieldDidChangeText(_ notification: Notification)
    {
        self.update()
    }

    #if os(tvOS)
    @objc private func focusAppleID()
    {
        self.appleIDTextField.becomeFirstResponder()
    }
    
    @objc private func focusPassword()
    {
        self.passwordTextField.becomeFirstResponder()
    }
    #endif
}
