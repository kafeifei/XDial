import CryptoKit
import Foundation

/// Canonical bundle, extension, keychain, and directory identities shared across macOS, iOS, and tvOS.
public enum BuildIdentity: Sendable {
    public enum PlatformKind: String, Sendable {
        case macOS
        case iOS
        case tvOS
    }

    #if os(macOS) && XDIAL_DEVELOPMENT_IDENTITY
    public static let isDevelopmentIdentity = true
    #else
    public static let isDevelopmentIdentity = false
    #endif

    public static var platform: PlatformKind {
        #if os(macOS)
        return .macOS
        #elseif os(tvOS)
        return .tvOS
        #else
        return .iOS
        #endif
    }

    public static var appBundleID: String {
        #if os(macOS)
        return isDevelopmentIdentity ? "com.kafeifei.xdial.debug" : "com.kafeifei.xdial.app"
        #elseif os(tvOS)
        return "com.kafeifei.xdialtv"
        #else
        return "com.kafeifei.xdial.ios"
        #endif
    }

    public static var tunnelBundleID: String {
        #if os(macOS)
        // Reuse the provisioned macOS NetworkExtension App IDs which already hold
        // packet-tunnel-provider & packet-tunnel-provider-systemextension entitlements.
        return "\(appBundleID).transparent-proxy"
        #else
        return "\(appBundleID).tunnel"
        #endif
    }

    public static var appGroupID: String? {
        #if os(macOS)
        return nil
        #elseif os(tvOS)
        return "group.com.kafeifei.xdialtv"
        #else
        return "group.com.kafeifei.xdial.ios"
        #endif
    }

    public static var tunnelDisplayName: String {
        #if os(macOS)
        return isDevelopmentIdentity ? "XDial Debug" : "XDial"
        #else
        return "XDial"
        #endif
    }

    public static var settingsUIBundleID: String {
        "\(appBundleID).settings-ui"
    }

    public static var settingsDockActivationNotificationName: String {
        "\(appBundleID).settings-dock.activate"
    }

    public static var settingsDockDismissalNotificationName: String {
        "\(appBundleID).settings-dock.dismiss"
    }

    public static var appMarketingVersion: String {
        let raw = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw! : "3.0.0"
    }

    public static var appBuildNumber: String {
        let raw = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw! : "1"
    }

    public static var versionDisplayString: String {
        let ver = appMarketingVersion
        let build = appBuildNumber
        if build.isEmpty || build == ver {
            return "v\(ver)"
        }
        return "v\(ver) (\(build))"
    }

    private static var customHomeTag: String? {
        guard let customHome = ProcessInfo.processInfo.environment["XDIAL_HOME"], !customHome.isEmpty else {
            return nil
        }
        let digest = SHA256.hash(data: Data(customHome.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    public static var credentialKeychainService: String {
        if let tag = customHomeTag {
            return "com.kafeifei.xdial.v3.credentials.\(tag)"
        }
        return "com.kafeifei.xdial.v3.credentials"
    }

    public static var credentialKeychainAccount: String {
        isDevelopmentIdentity ? "credentials-v3-debug" : "credentials-v3"
    }

    public static var libraryKeychainService: String {
        "com.kafeifei.xdial.v3.library"
    }

    public static var libraryKeychainAccount: String {
        let base = isDevelopmentIdentity ? "library-key-v3-debug" : "library-key-v3"
        if let tag = customHomeTag {
            return "\(base)-\(tag)"
        }
        return base
    }

    /// Keychain copy of the (encrypted) library, written where the library file itself lives in
    /// storage the system may purge (tvOS: `Library/Caches`). Separate from the library key item.
    public static var libraryMirrorKeychainService: String {
        "com.kafeifei.xdial.v3.library-mirror"
    }

    public static var libraryMirrorKeychainAccount: String {
        let base = isDevelopmentIdentity ? "library-mirror-v3-debug" : "library-mirror-v3"
        if let tag = customHomeTag {
            return "\(base)-\(tag)"
        }
        return base
    }

    public static var legacyProfilesPath: URL? {
        if let customHome = ProcessInfo.processInfo.environment["XDIAL_HOME"], !customHome.isEmpty {
            return URL(fileURLWithPath: customHome, isDirectory: true)
                .appendingPathComponent("configuration/profiles.enc", isDirectory: false)
        }
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdial", isDirectory: true)
            .appendingPathComponent("configuration", isDirectory: true)
            .appendingPathComponent("profiles.enc", isDirectory: false)
        #else
        return nil
        #endif
    }

    public static let legacyKeychainService = "com.kafeifei.xdial.configuration"
    public static let legacyKeychainAccount = "profile-library-key-v1"

    public static var sharedRootDirectory: URL {
        if let customHome = ProcessInfo.processInfo.environment["XDIAL_HOME"], !customHome.isEmpty {
            return URL(fileURLWithPath: customHome, isDirectory: true)
        }
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdial", isDirectory: true)
            .appendingPathComponent("v3", isDirectory: true)
        #else
        if let groupID = appGroupID,
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
            #if os(tvOS)
            // tvOS only allows writes under Library/Caches of the group container (the root is
            // read-only on a real Apple TV); upstream sing-box-for-apple uses the same layout.
            // The system may purge this directory when storage runs low.
            return container
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Caches", isDirectory: true)
            #else
            return container
            #endif
        }
        #if os(tvOS)
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #endif
        #endif
    }

    public static var libraryFileURL: URL {
        let fileName = (platform == .macOS && isDevelopmentIdentity && customHomeTag == nil)
            ? "library-debug.enc"
            : "library.enc"
        return sharedRootDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    public static var ruleSetCacheDirectoryURL: URL {
        sharedRootDirectory.appendingPathComponent("rule-sets", isDirectory: true)
    }

    public static var tunnelEnvelopeKeychainService: String {
        "com.kafeifei.xdial.v3.tunnel-envelope"
    }

    public static var tunnelEnvelopeKeychainAccount: String {
        isDevelopmentIdentity ? "start-envelope-key-v3-debug" : "start-envelope-key-v3"
    }

    public static var sharedTunnelEnvelopeFileURL: URL {
        sharedRootDirectory.appendingPathComponent(
            isDevelopmentIdentity ? "tunnel-envelope-debug.enc" : "tunnel-envelope.enc",
            isDirectory: false
        )
    }

    public static var hostLockFileURL: URL {
        #if os(macOS)
        return sharedRootDirectory
            .appendingPathComponent("run", isDirectory: true)
            .appendingPathComponent(runtimeSubdirectoryName, isDirectory: true)
            .appendingPathComponent("host.lock", isDirectory: false)
        #else
        return sharedRootDirectory.appendingPathComponent("host.lock", isDirectory: false)
        #endif
    }

    public static var runtimeSubdirectoryName: String {
        isDevelopmentIdentity ? "debug" : "release"
    }

    public static var controlSocketURL: URL {
        #if os(macOS)
        return sharedRootDirectory
            .appendingPathComponent("run", isDirectory: true)
            .appendingPathComponent(runtimeSubdirectoryName, isDirectory: true)
            .appendingPathComponent("control.sock", isDirectory: false)
        #else
        return sharedRootDirectory.appendingPathComponent("control.sock", isDirectory: false)
        #endif
    }

    public static var workingDirectoryURL: URL {
        #if os(macOS)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? sharedRootDirectory
        return appSupport
            .appendingPathComponent(appBundleID, isDirectory: true)
            .appendingPathComponent("working", isDirectory: true)
        #else
        return sharedRootDirectory.appendingPathComponent("working", isDirectory: true)
        #endif
    }

    public static var tempDirectoryURL: URL {
        #if os(macOS)
        return FileManager.default.temporaryDirectory
            .appendingPathComponent(appBundleID, isDirectory: true)
        #else
        return sharedRootDirectory.appendingPathComponent("tmp", isDirectory: true)
        #endif
    }
}
