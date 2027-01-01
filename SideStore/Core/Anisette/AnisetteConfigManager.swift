//  AnisetteConfigManager.swift
//  SideStore
//
//  Created by Magesh K on 31/7/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import AnisetteKit
import SideSign

public struct AnisetteConfig: Codable, Equatable {
    public var clientInfo: String
    public var userAgent: String
    public var customDeviceID: String?
    public var customLocalUserID: String?
    public var customLocale: String?
    public var customTimeZone: String?
    public var customXcodeVersion: String?
    public var customSerialNumber: String?
    public var customRoutingInfo: String?
    
    public init(
        clientInfo: String,
        userAgent: String,
        customDeviceID: String? = nil,
        customLocalUserID: String? = nil,
        customLocale: String? = nil,
        customTimeZone: String? = nil,
        customXcodeVersion: String? = nil,
        customSerialNumber: String? = nil,
        customRoutingInfo: String? = nil
    ) {
        self.clientInfo = clientInfo
        self.userAgent = userAgent
        self.customDeviceID = customDeviceID
        self.customLocalUserID = customLocalUserID
        self.customLocale = customLocale
        self.customTimeZone = customTimeZone
        self.customXcodeVersion = customXcodeVersion
        self.customSerialNumber = customSerialNumber
        self.customRoutingInfo = customRoutingInfo
    }
}

/// identifier + adi blob + the serial the identity was made
/// with, read as one locked set, plus the identity generation.
public typealias AnisetteIdentitySnapshot =
    (identifier: String?, adiBlob: String?, serialNumber: String?, generation: Int)

public actor AnisetteConfigManager {
    public static let shared = AnisetteConfigManager()
    
    public nonisolated var anisetteIdentifier: String? {
        get { Keychain.shared.identifier }
        set { Keychain.shared.identifier = newValue }
    }
    
    public nonisolated var anisetteAdiBlob: String? {
        get { Keychain.shared.adiPb }
        set { Keychain.shared.adiPb = newValue }
    }

    // Identity rotation (-29004 retry) swaps identifier, adi
    // blob and serial number as one locked step and bumps the
    // generation, so a concurrent anisette fetch (e.g.
    // background refresh) can neither read a mismatched set
    // nor write its stale blob back over the fresh identity.
    private static let identityLock = NSLock()
    private nonisolated(unsafe) static var identityGeneration = 0

    // Since about 2026-12-20 Apple refuses most new anisette
    // identities made without a serial number at sign-in
    // (-29004) and never takes one it has refused; identities
    // made with this serial number are taken (FrizzleM siboot
    // 2.6.1, 55/55 with vs 6/116 without on 2026-12-28). The
    // serial goes out as X-Apple-I-SRL-NO in both provisioning
    // requests and at sign-in, and an identity must sign in
    // with the serial it was made with, so it is stored with
    // the identity: nil means made without one (AnisetteKit's
    // default "0" goes out instead, as before), and existing
    // identities are never given one after the fact.
    // Ann (2027-01-01): C02000000000 was blacklisted
    // (-20970); new identities use the next value.
    // Identities already made keep their stored serial.
    public nonisolated static let defaultSerialNumber = "C02000010000"
    private static let newIdentitySerialNumber = defaultSerialNumber

    public nonisolated var isSerialAutoSwitchEnabled: Bool {
        get { UserDefaults.standard.isAnisetteSerialAutoSwitchEnabled }
        set { UserDefaults.standard.isAnisetteSerialAutoSwitchEnabled = newValue }
    }

    /// A random serial in the same shape as the default
    /// (C02 + 9 digits), never the blacklisted value and
    /// never `excluding` (the one just refused).
    public nonisolated static func randomSerialNumber(excluding: String? = nil) -> String {
        while true {
            let digits = (0..<9).map { _ in String(Int.random(in: 0...9)) }.joined()
            let candidate = "C02" + digits
            if candidate != "C02000000000" && candidate != excluding {
                return candidate
            }
        }
    }

    /// Switches the hand-set serial to a fresh random one
    /// and persists it (UserDefaults + config file, via
    /// saveConfig), so the input in Client Config shows it
    /// and later sign-ins keep using it. Only called for
    /// the opt-in -20970 auto-switch retry.
    public func switchToRandomSerialNumber() -> String {
        var config = loadConfig()
        let current = config.customSerialNumber.flatMap { $0.isEmpty ? nil : $0 }
            ?? identitySnapshot().serialNumber
            ?? Self.defaultSerialNumber
        let random = Self.randomSerialNumber(excluding: current)
        config.customSerialNumber = random
        saveConfig(config)
        return random
    }
    // How many identities with the serial Apple may refuse in
    // one sign-in before the next are made without: every
    // sideloader sends the same one, so Apple can stop taking
    // it, and the old odds are better then. Counted per
    // sign-in (reset by SignInOperation), not persisted.
    private static let serialRefusalLimit = 2
    private nonisolated(unsafe) static var serialRefusals = 0

    public nonisolated func rotateIdentity() {
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        Keychain.shared.identifier = UUID().uuidString
        Keychain.shared.adiPb = nil
        Keychain.shared.anisetteSerialNumber =
            Self.serialRefusals < Self.serialRefusalLimit ? Self.newIdentitySerialNumber : nil
        Self.identityGeneration += 1
    }

    /// Replaces the whole identity at once (account import).
    /// The imported identity's serial is unknown, so it is
    /// treated as made without one rather than inheriting the
    /// previous identity's.
    public nonisolated func replaceIdentity(identifier: String, adiBlob: String) {
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        Keychain.shared.identifier = identifier
        Keychain.shared.adiPb = adiBlob
        Keychain.shared.anisetteSerialNumber = nil
        Self.identityGeneration += 1
    }

    /// Counts one -29004 refusal of the current identity
    /// against the serial budget, if it was made with the
    /// serial. Call only for a confirmed -29004.
    public nonisolated func noteSerialIdentityRejected() {
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        if Keychain.shared.anisetteSerialNumber == Self.newIdentitySerialNumber {
            Self.serialRefusals += 1
        }
    }

    public nonisolated func resetSerialRefusalCount() {
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        Self.serialRefusals = 0
    }

    public nonisolated func identitySnapshot() -> AnisetteIdentitySnapshot {
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        return (Keychain.shared.identifier, Keychain.shared.adiPb,
                Keychain.shared.anisetteSerialNumber, Self.identityGeneration)
    }

    /// Stores a freshly provisioned adi blob only if the
    /// identity has not rotated since `generation` was read.
    public nonisolated func storeAdiBlob(_ blob: String, generation: Int) {
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        guard Self.identityGeneration == generation else { return }
        Keychain.shared.adiPb = blob
    }

    public nonisolated func parsedIdentifier(_ storedId: String?) -> UUID? {
        guard let storedId, !storedId.isEmpty else { return nil }
        if let parsed = UUID(uuidString: storedId) {
            return parsed
        }
        if let data = Data(base64Encoded: storedId), data.count == 16 {
            return data.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
        }
        return nil
    }

    public func resolveDeviceIdentifier() -> UUID {
        if let storedId = anisetteIdentifier, !storedId.isEmpty {
            if let parsed = UUID(uuidString: storedId) {
                return parsed
            }
            if let data = Data(base64Encoded: storedId), data.count == 16 {
                let uuid = data.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
                return uuid
            }
        }
        let generated = UUID()
        anisetteIdentifier = generated.uuidString
        return generated
    }
    
    private nonisolated var configFileURL: URL {
        let libraryDirectory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        return libraryDirectory.appendingPathComponent("anisette-config.json")
    }
    
    private nonisolated var serverHeadersFileURL: URL {
        let libraryDirectory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        return libraryDirectory.appendingPathComponent("anisette-server-headers.json")
    }
    
    public func saveServerHeaders(_ headers: [String: String]) {
        var existing = loadServerHeaders()
        for (key, val) in headers {
            existing[key] = val
        }
        let encoder = Foundation.JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        if let data = try? encoder.encode(existing) {
            try? data.write(to: serverHeadersFileURL, options: .atomic)
        }
    }
    
    public func loadServerHeaders() -> [String: String] {
        if let data = try? Data(contentsOf: serverHeadersFileURL),
           let headers = try? Foundation.JSONDecoder().decode([String: String].self, from: data) {
            return headers
        }
        return [:]
    }
    
    public nonisolated var isOfflineMode: Bool {
        get {
            UserDefaults.standard.isAnisetteOfflineMode
        }
        set {
            UserDefaults.standard.isAnisetteOfflineMode = newValue
        }
    }
    
    public func loadConfig() -> AnisetteConfig {
        let ud = UserDefaults.standard
        let udClientInfo   = ud.customAnisetteClientInfo
        let udUserAgent    = ud.customAnisetteUserAgent
        let udDeviceID     = ud.customAnisetteDeviceID
        let udLocalUserID  = ud.customAnisetteLocalUserID
        let udLocale       = ud.customAnisetteLocale
        let udTimeZone     = ud.customAnisetteTimeZone
        let udXcodeVersion = ud.customAnisetteXcodeVersion
        let udSerialNumber = ud.customAnisetteSerialNumber
        let udRoutingInfo  = ud.customAnisetteRoutingInfo

        let fileConfig: AnisetteConfig? = {
            guard let data = try? Data(contentsOf: configFileURL),
                  let config = try? Foundation.JSONDecoder().decode(AnisetteConfig.self, from: data) else {
                return nil
            }
            return config
        }()

        let resolvedClientInfo   = (udClientInfo?.isEmpty == false ? udClientInfo : fileConfig?.clientInfo) ?? AppConstants.Anisette.defaultClientInfo
        let resolvedUserAgent    = (udUserAgent?.isEmpty == false ? udUserAgent : fileConfig?.userAgent) ?? AppConstants.Anisette.defaultUserAgent
        let resolvedDeviceID     = (udDeviceID?.isEmpty == false ? udDeviceID : fileConfig?.customDeviceID)
        let resolvedLocalUserID  = (udLocalUserID?.isEmpty == false ? udLocalUserID : fileConfig?.customLocalUserID)
        let resolvedLocale       = (udLocale?.isEmpty == false ? udLocale : fileConfig?.customLocale)
        let resolvedTimeZone     = (udTimeZone?.isEmpty == false ? udTimeZone : fileConfig?.customTimeZone)
        let resolvedXcode        = (udXcodeVersion?.isEmpty == false ? udXcodeVersion : fileConfig?.customXcodeVersion)
        let resolvedSerialNumber = (udSerialNumber?.isEmpty == false ? udSerialNumber : fileConfig?.customSerialNumber)
        let resolvedRoutingInfo  = (udRoutingInfo?.isEmpty == false ? udRoutingInfo : fileConfig?.customRoutingInfo)

        return AnisetteConfig(
            clientInfo: resolvedClientInfo,
            userAgent: resolvedUserAgent,
            customDeviceID: resolvedDeviceID,
            customLocalUserID: resolvedLocalUserID,
            customLocale: resolvedLocale,
            customTimeZone: resolvedTimeZone,
            customXcodeVersion: resolvedXcode,
            customSerialNumber: resolvedSerialNumber,
            customRoutingInfo: resolvedRoutingInfo
        )
    }

    /// The serial to send for the snapshotted identity, or nil
    /// for AnisetteKit's default. A serial is only ever
    /// assigned here to an identity that has not been
    /// provisioned yet (no adi blob: first sign-in, or after
    /// resetting adi.pb); an existing identity keeps
    /// whatever it was made with. A serial set by hand in the
    /// client config wins and blocks assignment, as upstream.
    private nonisolated func identitySerialNumber(for snapshot: AnisetteIdentitySnapshot) -> String? {
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        // Rotated since the snapshot: keep the serial paired
        // with the snapshotted identifier/adi blob.
        guard Self.identityGeneration == snapshot.generation else {
            return snapshot.serialNumber
        }
        if let stored = Keychain.shared.anisetteSerialNumber, !stored.isEmpty {
            return stored
        }
        if let adiBlob = snapshot.adiBlob, !adiBlob.isEmpty {
            return nil
        }
        guard Self.serialRefusals < Self.serialRefusalLimit else { return nil }
        Keychain.shared.anisetteSerialNumber = Self.newIdentitySerialNumber
        return Self.newIdentitySerialNumber
    }

    public func makeRequestHeaders(for snapshot: AnisetteIdentitySnapshot) -> AnisetteRequestHeaders {
        let config = loadConfig()
        let handSetSerial: String? = config.customSerialNumber.flatMap { $0.isEmpty ? nil : $0 }
        let identitySerial = handSetSerial == nil ? identitySerialNumber(for: snapshot) : nil
        return AnisetteRequestHeaders().with {
            $0.clientInfo = config.clientInfo.isEmpty ? AppConstants.Anisette.defaultClientInfo : config.clientInfo
            $0.userAgent  = config.userAgent.isEmpty ? AppConstants.Anisette.defaultUserAgent : config.userAgent
            if let customLU = config.customLocalUserID, !customLU.isEmpty { $0.localUserID = customLU }
            if let customDev = config.customDeviceID, !customDev.isEmpty { $0.deviceID = customDev }
            if let loc = config.customLocale, !loc.isEmpty { $0.locale = loc }
            if let tz = config.customTimeZone, !tz.isEmpty { $0.timeZone = tz }
            if let serial = handSetSerial ?? identitySerial { $0.serialNumber = serial }
            if let routing = config.customRoutingInfo, !routing.isEmpty { $0.routingInfo = routing }
        }
    }

    public func resolvedXcodeVersion() async -> String {
        return loadConfig().customXcodeVersion ?? "26.0 (26A242)"
    }
    
    public func saveConfig(_ config: AnisetteConfig) {
        let encoder = Foundation.JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        if let data = try? encoder.encode(config) {
            try? data.write(to: configFileURL, options: .atomic)
        }
        let ud = UserDefaults.standard
        ud.customAnisetteClientInfo   = config.clientInfo
        ud.customAnisetteUserAgent    = config.userAgent
        ud.customAnisetteDeviceID     = config.customDeviceID
        ud.customAnisetteLocalUserID  = config.customLocalUserID
        ud.customAnisetteLocale       = config.customLocale
        ud.customAnisetteTimeZone     = config.customTimeZone
        ud.customAnisetteXcodeVersion = config.customXcodeVersion
        ud.customAnisetteSerialNumber = config.customSerialNumber
        ud.customAnisetteRoutingInfo  = config.customRoutingInfo
    }
    
    public func importFromFile(url: URL) throws -> AnisetteConfig {
        let data = try Data(contentsOf: url)
        
        // Flexible decoding supporting both camelCase and snake_case
        let config: AnisetteConfig
        if let direct = try? Foundation.JSONDecoder().decode(AnisetteConfig.self, from: data) {
            config = direct
        } else {
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let json = json else {
                throw NSError(domain: "AnisetteConfigManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON format."])
            }
            
            let clientInfo = (json["clientInfo"] as? String) ?? (json["client_info"] as? String)
            let userAgent = (json["userAgent"] as? String) ?? (json["user_agent"] as? String)
            
            let customDeviceID = (json["customDeviceID"] as? String) ?? (json["custom_device_id"] as? String) ?? (json["deviceUniqueIdentifier"] as? String)
            let customLocalUserID = (json["customLocalUserID"] as? String) ?? (json["custom_local_user_id"] as? String) ?? (json["localUserID"] as? String)
            let customLocale = (json["customLocale"] as? String) ?? (json["custom_locale"] as? String) ?? (json["locale"] as? String)
            let customTimeZone = (json["customTimeZone"] as? String) ?? (json["custom_time_zone"] as? String) ?? (json["timeZone"] as? String)
            
            let customSerialNumber = (json["customSerialNumber"] as? String) ?? (json["custom_serial_number"] as? String) ?? (json["serialNumber"] as? String)
            let customRoutingInfo = (json["customRoutingInfo"] as? String) ?? (json["custom_routing_info"] as? String) ?? (json["routingInfo"] as? String)
            let customXcodeVersion = (json["customXcodeVersion"] as? String) ?? (json["custom_xcode_version"] as? String) ?? (json["xcodeVersion"] as? String)
            
            guard let finalClientInfo = clientInfo, !finalClientInfo.isEmpty,
                  let finalUserAgent = userAgent, !finalUserAgent.isEmpty else {
                throw NSError(domain: "AnisetteConfigManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "Missing or empty required keys (clientInfo, userAgent)."])
            }
            
            config = AnisetteConfig(
                clientInfo: finalClientInfo,
                userAgent: finalUserAgent,
                customDeviceID: customDeviceID,
                customLocalUserID: customLocalUserID,
                customLocale: customLocale,
                customTimeZone: customTimeZone,
                customXcodeVersion: customXcodeVersion,
                customSerialNumber: customSerialNumber,
                customRoutingInfo: customRoutingInfo
            )
        }
        
        saveConfig(config)
        return config
    }
    
    public func exportConfigData() -> Data? {
        let config = loadConfig()
        let encoder = Foundation.JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        return try? encoder.encode(config)
    }
    
    @discardableResult
    public nonisolated func resetToDefaults() -> AnisetteConfig {
        let ud = UserDefaults.standard
        ud.customAnisetteClientInfo   = nil
        ud.customAnisetteUserAgent    = nil
        ud.customAnisetteDeviceID     = nil
        ud.customAnisetteLocalUserID  = nil
        ud.customAnisetteLocale       = nil
        ud.customAnisetteTimeZone     = nil
        ud.customAnisetteXcodeVersion = nil
        ud.customAnisetteSerialNumber = nil
        ud.customAnisetteRoutingInfo  = nil
        deleteConfigFile()

        let config = AnisetteConfig(
            clientInfo: AppConstants.Anisette.defaultClientInfo,
            userAgent: AppConstants.Anisette.defaultUserAgent
        )
        return config
    }
    
    public nonisolated func deleteConfigFile() {
        try? FileManager.default.removeItem(at: configFileURL)
    }
    
    public nonisolated func hasConfigFile() -> Bool {
        return FileManager.default.fileExists(atPath: configFileURL.path)
    }
}
