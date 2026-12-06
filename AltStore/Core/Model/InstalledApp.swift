//
//  InstalledApp.swift
//  AltStore
//
//  Created by Riley Testut on 5/20/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import CoreData

import SideSign
@preconcurrency import UIKit
import SemanticVersion

public enum CertificateStatus: Equatable, Sendable {
    case valid(isCrossSigned: Bool)
    case revoked
    case expired
}

extension InstalledApp
{
    public static var freeAccountActiveAppsLimit: Int {
        if UserDefaults.standard.isAppLimitDisabled
        {
            // MacDirtyCow exploit allows users to remove 3-app limit, so return 10 to match App ID limit per-week.
            // Don't return nil because that implies there is no limit, which isn't quite true due to App ID limit.
            return 10
        }
        else
        {
            // Free developer accounts are limited to only 3 active sideloaded apps at a time as of iOS 13.3.1.
            return 3
        }
    }
}

public protocol InstalledAppProtocol: Fetchable
{
    var name: String { get }
    var bundleIdentifier: String { get }
    var resignedBundleIdentifier: String { get }
    var customBundleIdentifier: String? { get }
    var version: String { get }
    
    var refreshedDate: Date { get }
    var expirationDate: Date { get }
    var installedDate: Date { get }
    
    var appBundleFingerprint: String? { get }
    var signingCertificateURL: URL { get }
    var directoryURL: URL { get }
    var fileURL: URL { get }
    var refreshedIPAURL: URL { get }
    var alternateIconURL: URL { get }

    var customProvisioningProfileURL: URL? { get }
    var customInfoPlistURL: URL? { get }
    var customEntitlementsURL: URL? { get }
    var customProvisioningProfile: ALTProvisioningProfile? { get }
    var customEntitlements: [String: any Sendable]? { get }
}

public extension InstalledAppProtocol {
    var appBundleFingerprint: String? { nil }
    
    var directoryURL: URL {
        return InstalledApp.appsDirectoryURL.appendingPathComponent(self.resignedBundleIdentifier)
    }
    
    var fileURL: URL {
        return InstalledApp.resolvedFileURL(fingerprint: self.appBundleFingerprint, resignedBundleIdentifier: self.resignedBundleIdentifier)
    }
    
    var refreshedIPAURL: URL {
        return self.directoryURL.appendingPathComponent("Refreshed.ipa")
    }
    
    var alternateIconURL: URL {
        let bundleID = self.customBundleIdentifier ?? self.resignedBundleIdentifier
        let appSupport = FileManager.default.applicationSupportDirectory
        return appSupport.appendingPathComponent("AppIcons", isDirectory: true).appendingPathComponent("\(bundleID).png")
    }
    
    var signingCertificateURL: URL {
        return self.directoryURL.appendingPathComponent("signing_certificate.der")
    }

    var customProvisioningProfileURL: URL? {
        let fileURL = self.directoryURL.appendingPathComponent("ProvisioningProfiles").appendingPathComponent("\(self.resignedBundleIdentifier).mobileprovision")
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    var customInfoPlistURL: URL? {
        let fileURL = self.directoryURL.appendingPathComponent("Info.plist").appendingPathComponent("\(self.resignedBundleIdentifier).plist")
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    var customEntitlementsURL: URL? {
        let fileURL = self.directoryURL.appendingPathComponent("Entitlements").appendingPathComponent("\(self.resignedBundleIdentifier).plist")
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    var customProvisioningProfile: ALTProvisioningProfile? {
        guard let url = self.customProvisioningProfileURL else { return nil }
        return try? ALTProvisioningProfile(url: url)
    }

    var customEntitlements: [String: any Sendable]? {
        guard let url = self.customEntitlementsURL,
              let parser = try? InfoPlistParser(plistURL: url)
        else { return nil }
        return parser.rawDictionary
    }
}

@objc(InstalledApp)
public class InstalledApp: BaseEntity, InstalledAppProtocol
{
    /* Properties */
    @NSManaged public var name: String
    @NSManaged public var bundleIdentifier: String
    @NSManaged public var resignedBundleIdentifier: String
    @NSManaged public var customBundleIdentifier: String?
    @NSManaged public var version: String
    @NSManaged public var buildVersion: String
    
    @NSManaged public var refreshedDate: Date
    @NSManaged public var expirationDate: Date
    @NSManaged public var installedDate: Date
    
    @NSManaged public var isActive: Bool
    @NSManaged public var hasAlternateIcon: Bool
    
    @NSManaged public var useMainProfile: Bool
    
    @NSManaged public var certificateSerialNumber: String?
    @NSManaged public var storeBuildVersion: String?
    @NSManaged public var certificateStatusRaw: String?
    @NSManaged public var appBundleFingerprint: String?
    
    public var certificateStatus: CertificateStatus {
        get {
            guard let raw = self.certificateStatusRaw else { return .valid(isCrossSigned: false) }
            switch raw {
            case "valid":
                return .valid(isCrossSigned: false)
            case "validCrossSigned":
                return .valid(isCrossSigned: true)
            case "revoked":
                return .revoked
            case "expired":
                return .expired
            default:
                return .valid(isCrossSigned: false)
            }
        }
        set {
            switch newValue {
            case .valid(let isCrossSigned):
                self.certificateStatusRaw = isCrossSigned ? "validCrossSigned" : "valid"
            case .revoked:
                self.certificateStatusRaw = "revoked"
            case .expired:
                self.certificateStatusRaw = "expired"
            }
        }
    }

    
    /* Transient */
    @NSManaged public var isRefreshing: Bool
    
    /* Relationships */
    @NSManaged public var storeApp: StoreApp?
    @NSManaged public var team: Team?
    @NSManaged public var releaseTrack: ReleaseTrack?
    @NSManaged public var appExtensions: Set<InstalledExtension>
    
    @NSManaged public private(set) var loggedErrors: NSSet /* Set<LoggedError> */ // Use NSSet to avoid eagerly fetching values.
    
    public var isSideloaded: Bool {
        return self.storeApp == nil
    }
    
    @objc public var hasUpdate: Bool {
        // Basic validation
        guard isActive,
              let storeApp = self.storeApp,
              let latestVersion = storeApp.latestSupportedVersion else
        {
            return false
        }
        
        // Check pledge requirements
        guard !storeApp.isPledgeRequired || storeApp.isPledged else
        {
            return false
        }
        
        // Ann's fork: an update the user explicitly ignored is not
        // offered again for that exact version. Manual update checks
        // clear the ignore marks first (see MyAppsViewController),
        // so this only ever suppresses automatic offers.
        if Self.ignoredUpdateVersions[self.bundleIdentifier] == latestVersion.version
        {
            return false
        }
        
        // Get current semantic versions
        let currentSemVer = SemanticVersion(appVersion: self.version)
        let latestSemVer = SemanticVersion(appVersion: latestVersion.version)
        
        // If semantic versions can't be parsed, fall back to string comparison
        if currentSemVer == nil || latestSemVer == nil {
            return !matches(latestVersion)
        }
        let currentVer = SemanticVersion("\(currentSemVer!.major).\(currentSemVer!.minor).\(currentSemVer!.patch)")
        let latestVer  = SemanticVersion("\(latestSemVer!.major).\(latestSemVer!.minor).\(latestSemVer!.patch)")
        
        // Compare by major.minor.patch
        if latestVer! > currentVer! {
            return true
        }
        
        // Check beta updates if enabled
        if UserDefaults.standard.isBetaUpdatesEnabled,
           ReleaseTrackType.betaTracks.contains(latestVersion.channel),
           latestVer == currentVer,         // major.minor.patch are matching
           // now compare by preRelease and build to break the tie
           // TODO: since multiple tracks can be independent, when a different version is available on selected track than installed
           //       we accept it, now ex: if the setup is consistent for upstream merge lets say from alpha to nightly and alpha can never fall behind nightly,
           //       then the preRelease+build combo will always be incremental and our below not-equals check will still work.
           (latestSemVer!.build != currentSemVer!.build) || (latestSemVer!.preRelease != currentSemVer!.preRelease)
        {
            return true
        }
        
        // Same base version but a newer build: our release builds number
        // the fourth version component (e.g. 0.7.0.15 -> 0.7.0.17), which
        // parses as build metadata, and build metadata never affects
        // precedence — so the comparison below would miss a promoted
        // stable release that only changed its build number.
        if latestVer == currentVer,
           let latestBuild = Int(latestSemVer!.build),
           let currentBuild = Int(currentSemVer!.build),
           latestBuild > currentBuild
        {
            return true
        }
        
        // else include everything as-is when doing lexicographic comparison
        // NOTE: stable x.y.z is always > x.y.z-abcd+1234
        return latestSemVer! > currentSemVer!
    }

    
    public var appIDCount: Int {
        return 1 + self.appExtensions.count
    }
    
    public var requiredActiveSlots: Int {
        let requiredActiveSlots = UserDefaults.standard.activeAppLimitIncludesExtensions ? self.appIDCount : 1
        return requiredActiveSlots
    }
    
    private override init(entity: NSEntityDescription, insertInto context: NSManagedObjectContext?)
    {
        super.init(entity: entity, insertInto: context)
    }
    
    public init(resignedAppBundle: ALTApplication, originalBundleIdentifier: String, certificateSerialNumber: String?, storeBuildVersion: String?, context: NSManagedObjectContext) throws
    {
        super.init(entity: InstalledApp.entity(), insertInto: context)
        
        self.bundleIdentifier = originalBundleIdentifier
        
        debugLog("InstalledApp `self.bundleIdentifier`: \(self.bundleIdentifier)")
        
        self.refreshedDate = Date()
        self.installedDate = Date()
        
        #if targetEnvironment(simulator)
        self.expirationDate = self.refreshedDate.addingTimeInterval(60 * 60 * 24 * 7)
        #else
        guard let expirationDate = resignedAppBundle.provisioningProfile?.expirationDate else {
            throw ALTError.invalidApp(reason: "The app is missing a valid provisioning profile.")
        }
        self.expirationDate = expirationDate
        #endif
        
        // In practice this update() is redundant because we always call update() again after init from callers,
        // but better to have an init that is guaranteed to successfully initialize an object
        // than one that has a hidden assumption a second method will be called.
        self.update(resignedAppBundle: resignedAppBundle, certificateSerialNumber: certificateSerialNumber, storeBuildVersion: storeBuildVersion)
    }
}

public extension InstalledApp
{
    var localizedVersion: String {
        guard let storeBuildVersion else { return self.version }
        
        let localizedVersion = "\(self.version) (\(storeBuildVersion))"
        return localizedVersion
    }
    
    func update(resignedAppBundle: ALTApplication, certificateSerialNumber: String?, storeBuildVersion: String?)
    {
        self.name = resignedAppBundle.name
        
        self.resignedBundleIdentifier = resignedAppBundle.bundleIdentifier
        self.version = resignedAppBundle.version
        
        self.buildVersion = resignedAppBundle.buildVersion
        self.storeBuildVersion = storeBuildVersion
        
        self.certificateSerialNumber = certificateSerialNumber
        
        if let provisioningProfile = resignedAppBundle.provisioningProfile
        {
            self.update(provisioningProfile: provisioningProfile)
        }
    }
    
    func update(provisioningProfile: ALTProvisioningProfile)
    {
        self.refreshedDate = provisioningProfile.creationDate
        self.expirationDate = provisioningProfile.expirationDate
    }
    
    func loadIcon() async throws -> UIImage?
    {
        if self.bundleIdentifier == StoreApp.altstoreAppID,
           let iconName = UIApplication.alt_shared?.value(forKey: "alternateIconName") as? String
        {
            // Use alternate app icon for AltStore, if one was chosen.
            let imageName = iconName.replacingOccurrences(of: "Icon", with: "")
            let image = UIImage(named: imageName) ?? UIImage(named: iconName)
            return image
        }
        
        let hasAlternateIcon = self.hasAlternateIcon
        let alternateIconURL = self.alternateIconURL
        let fileURL = self.fileURL
        let fingerprint = self.appBundleFingerprint
        let bundleIdentifier = self.bundleIdentifier
        let resignedBundleIdentifier = self.resignedBundleIdentifier

        // TEMPORARY (2026-12-06): icon-delivery diagnosis -
        // one [IconTrace] line per step; removed once the
        // white-icon cause is located.
        print("[IconTrace] loadIcon start \(resignedBundleIdentifier) fileURL=\(fileURL.path) copyExpected=\(fingerprint != nil)")

        return try await Task.detached(priority: .userInitiated) {
            // Ann's fork (2026-12-07): the chain below runs
            // in passes. Normally one pass is all it takes;
            // the extra passes exist only for the
            // wait-for-the-copy window checked after the
            // sweep (see there). The address is re-resolved
            // every pass - the first pass's address is the
            // fallback whenever the copy is still missing.
            var currentFileURL = fileURL
            for pass in 0 ... 4 {
            if hasAlternateIcon,
               case let data = try Data(contentsOf: alternateIconURL),
               let icon = UIImage(data: data)
            {
                print("[IconTrace] \(resignedBundleIdentifier): hit alternate icon")
                return icon
            }

            if let app = ALTApplication(fileURL: currentFileURL)
            {
                if let icon = app.icon
                {
                    print("[IconTrace] \(resignedBundleIdentifier): hit standard reader")
                    return icon
                }
                print("[IconTrace] \(resignedBundleIdentifier): ALTApplication opened, icon nil")
            }
            else
            {
                print("[IconTrace] \(resignedBundleIdentifier): ALTApplication nil")
            }
            
            // Ann's fork (2026-12-06): the standard reader only
            // probes a few loose PNG names at the bundle root, so
            // apps whose icon is declared differently - or lives
            // only in the asset catalog - come back empty. Sweep
            // the bundle ourselves before giving up.
            if let icon = InstalledApp.sweepIconFromBundle(at: currentFileURL)
            {
                print("[IconTrace] \(resignedBundleIdentifier): hit sweep")
                return icon
            }
            print("[IconTrace] \(resignedBundleIdentifier): sweep missed")

            // Ann's fork (2026-12-07): if this record is
            // the app itself, read the icon from the app's
            // own live bundle instead of waiting for the
            // copy below. The copy of the self bundle is
            // the heaviest one there is - at launch the
            // bundle is copied to a temporary location,
            // its IDs rewritten, hashed, and only then
            // copied into place - while the live bundle
            // sits on disk from the first second, icons
            // and all. Device-traced 2026-12-07: the wait
            // ran two full rounds (about 6s) and the copy
            // still had not landed, while the widget
            // snapshot in the very same launch already
            // had this icon by reading the live bundle
            // (WidgetDataManager reads the self icon the
            // same way). Guests never match the self
            // check, so this step is theirs to skip.
            if bundleIdentifier == StoreApp.altstoreAppID,
               let liveApp = ALTApplication(fileURL: Bundle.Info.activeBundleURL)
            {
                if let icon = liveApp.icon
                {
                    print("[IconTrace] \(resignedBundleIdentifier): hit live bundle (self)")
                    return icon
                }
                print("[IconTrace] \(resignedBundleIdentifier): live bundle opened, icon nil")
                if let icon = InstalledApp.sweepIconFromBundle(at: Bundle.Info.activeBundleURL)
                {
                    print("[IconTrace] \(resignedBundleIdentifier): hit live bundle sweep (self)")
                    return icon
                }
                print("[IconTrace] \(resignedBundleIdentifier): live bundle sweep missed")
            }

            // Ann's fork (2026-12-07): the copy this record
            // points at has not landed yet. The file steps
            // above were reading the fallback directory,
            // which holds no readable bundle - this is the
            // first-launch-after-update window: the new
            // copy is still being written (caching starts
            // at launch) and the old one is already
            // deleted, so every file step misses and the
            // row used to stay white until the next launch
            // (device-traced 2026-12-07: the failing pass
            // read Apps/<id>/App.app, the post-restart
            // pass read Apps/Payloads/<signature>/App.app
            // and hit at once). Wait for the copy and read
            // again instead of settling for no icon.
            if pass < 4,
               let fingerprint,
               !FileManager.default.fileExists(atPath: InstalledApp.payloadURL(forSignature: fingerprint).path)
            {
                print("[IconTrace] \(resignedBundleIdentifier): copy not on disk yet, waiting (after pass \(pass + 1))")
                Thread.sleep(forTimeInterval: 0.75)
                currentFileURL = InstalledApp.resolvedFileURL(fingerprint: fingerprint, resignedBundleIdentifier: resignedBundleIdentifier)
                continue
            }

            // Ann's fork (2026-12-06): last resort, for the apps
            // that are really installed on the system - the
            // LiveContainer host in the combined build, SideStore
            // itself standalone. The bundle copy we hold of those
            // can arrive stripped of loose icon PNGs (the host's
            // copy passes through LiveContainer, which renders
            // icons itself and keeps no loose files), but the
            // system can always render its own icon for them.
            if let icon = InstalledApp.systemIcon(forBundleIdentifier: resignedBundleIdentifier)
            {
                print("[IconTrace] \(resignedBundleIdentifier): hit system (first ask)")
                return icon
            }
            print("[IconTrace] \(resignedBundleIdentifier): system first ask nil")

            // Ann's fork (2026-12-06): ask again a few times
            // before giving up. On the first launch after an
            // update, LaunchServices is still re-registering
            // the updated app and the first ask comes back
            // empty; the row then stayed white for the whole
            // session because nothing ever asked again (an
            // app restart "fixed" it by asking later). Guests
            // are unknown to LaunchServices, so only retry
            // when the system actually has the app.
            guard InstalledApp.isSystemInstalled(bundleIdentifier: resignedBundleIdentifier) else {
                print("[IconTrace] \(resignedBundleIdentifier): not system-installed, returning nil")
                return nil
            }

            for attempt in 0 ..< 3
            {
                Thread.sleep(forTimeInterval: 0.5)
                if let icon = InstalledApp.systemIcon(forBundleIdentifier: resignedBundleIdentifier)
                {
                    print("[IconTrace] \(resignedBundleIdentifier): hit system (retry \(attempt + 1))")
                    return icon
                }
            }
            print("[IconTrace] \(resignedBundleIdentifier): returning nil after retries")
            return nil
            }
            return nil
        }.value
    }

    /// Ann's fork (2026-12-06): whether LaunchServices has
    /// an app with this bundle identifier installed on the
    /// system (guests never are).
    private static func isSystemInstalled(bundleIdentifier: String) -> Bool
    {
        guard let proxyClass = NSClassFromString("LSApplicationProxy") as? NSObject.Type,
              let proxy = proxyClass.perform(NSSelectorFromString("applicationProxyForIdentifier:"), with: bundleIdentifier)?.takeUnretainedValue() as? NSObject
        else { return false }

        return proxy.value(forKey: "bundleURL") as? URL != nil
    }

    /// Ann's fork (2026-12-06): the icon the system itself has
    /// for an installed app, via UIImage's private entry point
    /// (looked up at runtime; nothing links against it).
    /// LaunchServices is asked first: for apps the system does
    /// not have installed - every guest - this returns nil and
    /// the file-based readers above stay the only source.
    private static func systemIcon(forBundleIdentifier bundleIdentifier: String) -> UIImage?
    {
        guard isSystemInstalled(bundleIdentifier: bundleIdentifier)
        else { return nil }

        let selector = NSSelectorFromString("_applicationIconImageForBundleIdentifier:format:scale:")
        guard let method = class_getClassMethod(UIImage.self, selector)
        else { return nil }

        typealias IconFunction = @convention(c) (AnyClass, Selector, NSString, Int32, CGFloat) -> UIImage?
        let function = unsafeBitCast(method_getImplementation(method), to: IconFunction.self)
        return function(UIImage.self, selector, bundleIdentifier as NSString, 2, UIScreen.main.scale)
    }
    
    /// Ann's fork (2026-12-06): fallback icon hunt for when the
    /// standard reader comes back empty. Collects every icon
    /// name the bundle declares (including CFBundleIconName,
    /// which the standard reader never looks at), probes the
    /// bundle root with the full suffix matrix, then asks UIKit
    /// to pull the name out of the bundle's asset catalog -
    /// where modern app icons actually live.
    private static func sweepIconFromBundle(at bundleURL: URL) -> UIImage?
    {
        let infoPlistURL = bundleURL.appendingPathComponent("Info.plist")
        guard let infoData = try? Data(contentsOf: infoPlistURL),
              let info = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any]
        else { return nil }
        
        var names: [String] = []
        func addName(_ name: String?)
        {
            guard let name, !name.isEmpty else { return }
            let base = (name as NSString).deletingPathExtension
            if !base.isEmpty, !names.contains(base)
            {
                names.append(base)
            }
        }
        func addFiles(_ files: Any?)
        {
            (files as? [String])?.forEach { addName($0) }
        }
        func addPrimaryIcon(_ icons: Any?)
        {
            guard let icons = icons as? [String: Any],
                  let primary = icons["CFBundlePrimaryIcon"]
            else { return }
            addName(primary as? String)
            if let dict = primary as? [String: Any]
            {
                addName(dict["CFBundleIconName"] as? String)
                addFiles(dict["CFBundleIconFiles"])
            }
        }
        
        addPrimaryIcon(info["CFBundleIcons"])
        addPrimaryIcon(info["CFBundleIcons~ipad"])
        addName(info["CFBundleIconName"] as? String)
        addFiles(info["CFBundleIconFiles"])
        addName(info["CFBundleIconFile"] as? String)
        // The asset catalog's icon set is almost always called
        // "AppIcon", even when the plist never mentions it.
        addName("AppIcon")
        
        // Loose files at the bundle root, full suffix matrix.
        let suffixes = ["@3x.png", "@2x.png", "@1x.png",
                        "~iphone@3x.png", "~iphone@2x.png",
                        "~ipad@2x.png", "~ipad@1x.png",
                        "~iphone.png", "~ipad.png", ".png", ""]
        let fileManager = FileManager.default
        for name in names
        {
            for suffix in suffixes
            {
                let candidate = bundleURL.appendingPathComponent(name + suffix)
                if fileManager.fileExists(atPath: candidate.path),
                   let image = UIImage(contentsOfFile: candidate.path)
                {
                    return image
                }
            }
        }
        
        // The bundle's asset catalog.
        if let bundle = Bundle(url: bundleURL)
        {
            for name in names
            {
                if let image = UIImage(named: name, in: bundle, compatibleWith: nil)
                {
                    return image
                }
            }
        }
        
        return nil
    }

    func matches(_ appVersion: AppVersion) -> Bool 
    {
        let matchesAppVersion = (self.version == appVersion.version && self.storeBuildVersion == appVersion.buildVersion)
        return matchesAppVersion
    }
}

public extension InstalledApp
{
    @nonobjc class func fetchRequest() -> NSFetchRequest<InstalledApp>
    {
        return NSFetchRequest<InstalledApp>(entityName: "InstalledApp")
    }
    
    class func supportedUpdatesFetchRequest() -> NSFetchRequest<InstalledApp> 
    {
        let fetchRequest = InstalledApp.fetchRequest() as NSFetchRequest<InstalledApp>
        
        fetchRequest.predicate = NSPredicate(format: "%K == YES", #keyPath(InstalledApp.hasUpdate))
        
        return fetchRequest
    }
    
    // Ann's fork: per-app ignored update versions (bundle ID -> the
    // exact version the user tapped "ignore" on). An ignored version
    // is not offered again; a newer version still is. Cleared by
    // manual update checks, never by automatic ones.
    private static let ignoredUpdateVersionsKey = "vaeann.ignoredUpdateVersions"
    
    static var ignoredUpdateVersions: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: Self.ignoredUpdateVersionsKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.ignoredUpdateVersionsKey) }
    }
    
    static func ignoreUpdate(for bundleIdentifier: String, version: String)
    {
        var ignored = Self.ignoredUpdateVersions
        ignored[bundleIdentifier] = version
        Self.ignoredUpdateVersions = ignored
    }
    
    static func clearIgnoredUpdates()
    {
        Self.ignoredUpdateVersions = [:]
    }

    // Ann's fork: message text for the "new version available"
    // alert (Apps page pop-up and Settings › Check for Updates
    // share it): app name, new version — build number trimmed
    // for the host app itself, mirroring the old update card —
    // download size, and the first lines of the release notes.
    // Nil when there is no latest supported version to offer.
    func updateAlertMessage() -> String?
    {
        guard let storeApp = self.storeApp, let latestVersion = storeApp.latestSupportedVersion else { return nil }

        var versionText = latestVersion.localizedVersion
        if self.bundleIdentifier == Bundle.Info.appbundleIdentifier,
           let version = SemanticVersion(latestVersion.version)
        {
            versionText = SemanticVersion(version.major, version.minor, version.patch, version.preRelease).description
        }

        var versionLine = String(format: NSLocalizedString("Version %@", comment: ""), versionText)
        if latestVersion.size > 0
        {
            versionLine += " · " + ByteCountFormatter.string(fromByteCount: latestVersion.size, countStyle: .file)
        }

        var lines = [storeApp.name, versionLine]
        if let notes = latestVersion.localizedDescription, !notes.isEmpty
        {
            let excerpt = notes.components(separatedBy: .newlines).prefix(3).joined(separator: "\n")
            if !excerpt.isEmpty
            {
                lines.append("")
                lines.append(excerpt)
            }
        }
        return lines.joined(separator: "\n")
    }
    
    class func activeAppsFetchRequest() -> NSFetchRequest<InstalledApp>
    {
        let fetchRequest = InstalledApp.fetchRequest() as NSFetchRequest<InstalledApp>
        fetchRequest.predicate = NSPredicate(format: "%K == YES", #keyPath(InstalledApp.isActive))
        debugLog("Active Apps Fetch Request: \(String(describing: fetchRequest.predicate))")
        return fetchRequest
    }
    
    class func fetchAltStore(in context: NSManagedObjectContext) -> InstalledApp?
    {
        let predicate = NSPredicate(format: "%K == %@", #keyPath(InstalledApp.bundleIdentifier), StoreApp.altstoreAppID)
        debugLog("Fetch 'AltStore' Predicate: \(String(describing: predicate))")
        let altStore = InstalledApp.first(satisfying: predicate, in: context)
        return altStore
    }
    
    class func fetchActiveApps(in context: NSManagedObjectContext) -> [InstalledApp]
    {
        let activeApps = InstalledApp.fetch(InstalledApp.activeAppsFetchRequest(), in: context)
        return activeApps
    }
    
    class func fetchAppsForRefreshingAll(in context: NSManagedObjectContext) -> [InstalledApp]
    {
        let predicate = NSPredicate(format: "(%K == YES AND %K != %@) AND (%K == nil OR %K == NO OR %K == YES)",
                                    #keyPath(InstalledApp.isActive),
                                    #keyPath(InstalledApp.bundleIdentifier), StoreApp.altstoreAppID,
                                    #keyPath(InstalledApp.storeApp),
                                    #keyPath(InstalledApp.storeApp.isPledgeRequired),
                                    #keyPath(InstalledApp.storeApp.isPledged))
        
        var installedApps = InstalledApp.all(satisfying: predicate,
                                             sortedBy: [NSSortDescriptor(keyPath: \InstalledApp.expirationDate, ascending: true)],
                                             in: context)
        
        if let altStoreApp = InstalledApp.fetchAltStore(in: context)
        {
            // Refresh AltStore last since it causes app to quit.
            
            if let storeApp = altStoreApp.storeApp
            {
                if !storeApp.isPledgeRequired || storeApp.isPledged
                {
                    // Only add AltStore if it's the public version OR if it's the beta and we're pledged to it.
                    installedApps.append(altStoreApp)
                }
            }
            else
            {
                // No associated storeApp, so add it just to be safe.
                installedApps.append(altStoreApp)
            }
        }
        
        return installedApps
    }
    
    class func fetchAppsForBackgroundRefresh(in context: NSManagedObjectContext) -> [InstalledApp]
    {
        // Date 6 hours before now.
        let date = Date().addingTimeInterval(-1 * 6 * 60 * 60)
        
        let predicate = NSPredicate(format: "(%K == YES) AND (%K < %@) AND (%K != %@) AND (%K == nil OR %K == NO OR %K == YES)",
                                    #keyPath(InstalledApp.isActive),
                                    #keyPath(InstalledApp.refreshedDate), date as NSDate,
                                    #keyPath(InstalledApp.bundleIdentifier), StoreApp.altstoreAppID,
                                    #keyPath(InstalledApp.storeApp),
                                    #keyPath(InstalledApp.storeApp.isPledgeRequired),
                                    #keyPath(InstalledApp.storeApp.isPledged)
        )
        
        var installedApps = InstalledApp.all(satisfying: predicate,
                                             sortedBy: [NSSortDescriptor(keyPath: \InstalledApp.expirationDate, ascending: true)],
                                             in: context)
        
        if let altStoreApp = InstalledApp.fetchAltStore(in: context), altStoreApp.refreshedDate < date
        {
            if let storeApp = altStoreApp.storeApp
            {
                if !storeApp.isPledgeRequired || storeApp.isPledged
                {
                    // Only add AltStore if it's the public version OR if it's the beta and we're pledged to it.
                    installedApps.append(altStoreApp)
                }
            }
            else
            {
                // No associated storeApp, so add it just to be safe.
                installedApps.append(altStoreApp)
            }
        }
        
        return installedApps
    }
}

public extension InstalledApp
{
    var openAppURL: URL {
        return InstalledApp.openAppURL(targetBundleIdentifier: self.resignedBundleIdentifier)
    }
    
    class func openAppURL(targetBundleIdentifier: String) -> URL
    {
        let openAppURL = URL(string: "sidestore-" + targetBundleIdentifier + "://")!
        return openAppURL
    }
}

public extension InstalledApp
{
    class var appsDirectoryURL: URL {
        let baseDirectory = FileManager.default.altstoreSharedDirectory ?? FileManager.default.applicationSupportDirectory
        let appsDirectoryURL = baseDirectory.appendingPathComponent("Apps")
        
        do { try FileManager.default.createDirectory(at: appsDirectoryURL, withIntermediateDirectories: true, attributes: nil) }
        catch { debugLog("Creating App Directory Error: \(error)") }
        return appsDirectoryURL
    }
    
    class func payloadDirectoryURL(forSignature signature: String) -> URL {
        return InstalledApp.appsDirectoryURL.appendingPathComponent("Payloads").appendingPathComponent(signature)
    }

    class func payloadURL(forSignature signature: String) -> URL {
        return self.payloadDirectoryURL(forSignature: signature).appendingPathComponent("App.app")
    }

    /// Ann's fork (2026-12-07): the fileURL resolution,
    /// shared by the protocol property and by loadIcon's
    /// wait-for-the-copy passes: the cached payload copy
    /// when the record has a fingerprint and the copy is
    /// on disk, the app directory's App.app otherwise
    /// (a fallback that holds no readable bundle for
    /// the host app).
    class func resolvedFileURL(fingerprint: String?, resignedBundleIdentifier: String) -> URL {
        if let fingerprint {
            let payloadURL = InstalledApp.payloadURL(forSignature: fingerprint)
            if FileManager.default.fileExists(atPath: payloadURL.path) {
                return payloadURL
            }
        }
        return InstalledApp.appsDirectoryURL.appendingPathComponent(resignedBundleIdentifier).appendingPathComponent("App.app")
    }

    class func installedAppUTI(forBundleIdentifier bundleIdentifier: String) -> String
    {
        let installedAppUTI = "io.sidestore.Installed." + bundleIdentifier
        return installedAppUTI
    }
    
    public var installedAppUTI: String {
        return InstalledApp.installedAppUTI(forBundleIdentifier: self.resignedBundleIdentifier)
    }
    
    public var installedBackupAppUTI: String {
        return self.installedAppUTI + ".backup"
    }

}
