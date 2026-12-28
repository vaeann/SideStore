//
//  StandaloneExecutionHandler.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

protocol AnisetteServerHandler: AnyObject {
    func warnOutdatedAnisetteServer() async throws -> Bool
}

enum ProvisioningErrorDecision {
    case retry
    case cancel
    case skip
}

enum RevokeDecision {
    case keepExisting
    case revokeSelected([ALTX509Certificate])
}

protocol SignInHandler: AnyObject, CertificateProvisioningHandler, DeviceProvisioningHandler, CodeSignValidationHandler {
    func credentials() async throws -> (String, String)
    func verificationCode(for request: TwoFactorRequest) async throws -> TwoFactorResponse
    func accountRepair(url: URL, message: String) async -> AccountRepairDecision
    func handleSignInResult(_ result: Result<(ALTAccount, ALTAppleAPISession), Error>) async

    /// Apple rejected the anisette identity (-29004). Ask the
    /// user whether to retry with fresh identities; returns the
    /// chosen attempt count, or nil when the user cancels.
    /// `attempted` is how many fresh identities already failed
    /// in earlier rounds (0 on the first prompt).
    func resolveIdentityRetry(attempted: Int) async -> Int?
    func updateIdentityRetryProgress(current: Int, total: Int, cancel: @escaping @Sendable () -> Void) async
    func finishIdentityRetry() async

    func resolveTeam(_ teams: [ALTTeam]) async throws -> ALTTeam
    func resolveProvisioningError(_ error: Error) async -> ProvisioningErrorDecision
    func resolvePostAuth() async
    
    func resolveRevocation(certificates: [ALTX509Certificate], teamType: ALTTeamType) async throws -> RevokeDecision
    
    func showCertificateSkipAcknowledgment() async
    func showDeviceRegistrationSkipAcknowledgment() async
    
    func complete() async
}


extension SignInHandler {
    func resolveIdentityRetry(attempted: Int) async -> Int? { nil }
    func updateIdentityRetryProgress(current: Int, total: Int, cancel: @escaping @Sendable () -> Void) async {}
    func finishIdentityRetry() async {}
}
