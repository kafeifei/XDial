import CryptoKit
import Darwin
import Foundation

public enum LibraryStoreError: Error, LocalizedError, Sendable {
    case missingEncryptionKey
    case invalidKeyLength
    case corruptedVault(String)
    case lockFailed(Int32)
    case legacyKeyMissing
    case legacyMigrationFailed(String)
    case externalModificationDetected

    public var errorDescription: String? {
        switch self {
        case .missingEncryptionKey:
            return "配置库文件已存在，但钥匙串中缺少加密密钥，已拒绝覆盖现有配置"
        case .invalidKeyLength:
            return "配置库密钥长度无效（需要 32 字节）"
        case .corruptedVault(let detail):
            // The undecryptable file already is a whole sentence about the library.
            return detail == SystemErrorText.undecryptableLibrary ? detail : "配置库已损坏或无法解密：\(detail)"
        case .lockFailed(let code):
            return "无法获取配置库文件锁（错误码 \(code)）"
        case .legacyKeyMissing:
            return "检测到旧版 profiles.enc，但钥匙串中未找到旧版密钥"
        case .legacyMigrationFailed(let detail):
            return "旧版配置库迁移失败：\(detail)"
        case .externalModificationDetected:
            return "配置库已被其他进程或命令行修改，请刷新配置后再保存"
        }
    }
}

public struct LibraryLoadResult: Sendable {
    public let library: XDialLibrary
    public let migrationSummary: MigrationSummary?
    public let createdDefault: Bool
    /// The library file was gone (purged by the system) and was written back from the keychain copy.
    public let restoredFromKeychainMirror: Bool

    public init(
        library: XDialLibrary,
        migrationSummary: MigrationSummary? = nil,
        createdDefault: Bool = false,
        restoredFromKeychainMirror: Bool = false
    ) {
        self.library = library
        self.migrationSummary = migrationSummary
        self.createdDefault = createdDefault
        self.restoredFromKeychainMirror = restoredFromKeychainMirror
    }
}

/// State of the keychain copy of the library. Only platforms whose library file lives in purgeable
/// storage keep one (tvOS, where the app group container is only writable under `Library/Caches`).
public enum LibraryKeychainMirrorStatus: Sendable, Hashable {
    /// This store keeps no keychain copy: its library file lives in durable storage.
    case notApplicable
    /// A copy is kept, but nothing was written or checked yet in this process.
    case pending
    /// The keychain holds a copy of exactly what is on disk.
    case upToDate
    /// The last attempt to write the copy failed (reason attached). What is on disk right now only
    /// exists in storage the system may purge; an older copy may still be in the keychain.
    case failed(String)

    public var failureMessage: String? {
        if case .failed(let message) = self {
            return message
        }
        return nil
    }
}

/// Why a keychain copy of the library could not be produced.
enum LibraryKeychainMirrorError: Error, LocalizedError {
    case compressionFailed(String)
    case payloadTooLarge(bytes: Int, limit: Int)

    var errorDescription: String? {
        switch self {
        case .compressionFailed(let detail):
            return "配置库压缩失败：\(detail)"
        case .payloadTooLarge(let bytes, let limit):
            return "配置库过大，无法备份到钥匙串（压缩后 \(bytes) 字节，上限 \(limit) 字节）"
        }
    }
}

/// Counts and warnings of a completed legacy migration, persisted next to the library so the report
/// stays readable on later launches. Deliberately carries neither the library nor any secret.
public struct MigrationReportRecord: Codable, Sendable, Hashable {
    /// Number of migrated sources (see `MigrationSummary.importedProfiles` for the name).
    public var importedProfiles: Int
    public var importedLines: Int
    public var importedGroups: Int
    public var importedRuleSets: Int
    public var importedScenarios: Int
    /// Number of secrets that went to the keychain. A count only, never the secrets.
    public var importedSecrets: Int
    public var warnings: [String]
    /// Seconds since 1970.
    public var migratedAt: Int64

    public enum CodingKeys: String, CodingKey {
        case importedProfiles = "imported_profiles"
        case importedLines = "imported_lines"
        case importedGroups = "imported_groups"
        case importedRuleSets = "imported_rule_sets"
        case importedScenarios = "imported_scenarios"
        case importedSecrets = "imported_secrets"
        case warnings
        case migratedAt = "migrated_at"
    }

    public init(
        importedProfiles: Int = 0,
        importedLines: Int = 0,
        importedGroups: Int = 0,
        importedRuleSets: Int = 0,
        importedScenarios: Int = 0,
        importedSecrets: Int = 0,
        warnings: [String] = [],
        migratedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.importedProfiles = importedProfiles
        self.importedLines = importedLines
        self.importedGroups = importedGroups
        self.importedRuleSets = importedRuleSets
        self.importedScenarios = importedScenarios
        self.importedSecrets = importedSecrets
        self.warnings = warnings
        self.migratedAt = migratedAt
    }

    /// Records written before the group and secret counts existed have neither key.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.importedProfiles = try container.decodeIfPresent(Int.self, forKey: .importedProfiles) ?? 0
        self.importedLines = try container.decodeIfPresent(Int.self, forKey: .importedLines) ?? 0
        self.importedGroups = try container.decodeIfPresent(Int.self, forKey: .importedGroups) ?? 0
        self.importedRuleSets = try container.decodeIfPresent(Int.self, forKey: .importedRuleSets) ?? 0
        self.importedScenarios = try container.decodeIfPresent(Int.self, forKey: .importedScenarios) ?? 0
        self.importedSecrets = try container.decodeIfPresent(Int.self, forKey: .importedSecrets) ?? 0
        self.warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
        self.migratedAt = try container.decodeIfPresent(Int64.self, forKey: .migratedAt)
            ?? Int64(Date().timeIntervalSince1970)
    }

    public init(summary: MigrationSummary, migratedAt: Int64 = Int64(Date().timeIntervalSince1970)) {
        self.init(
            importedProfiles: summary.importedProfiles,
            importedLines: summary.importedLines,
            importedGroups: summary.importedGroups,
            importedRuleSets: summary.importedRuleSets,
            importedScenarios: summary.importedScenarios,
            importedSecrets: summary.importedSecrets,
            warnings: summary.warnings,
            migratedAt: migratedAt
        )
    }

    /// Rebuilds a display-only `MigrationSummary` (no credentials) around the given library.
    public func summary(library: XDialLibrary) -> MigrationSummary {
        MigrationSummary(
            library: library,
            credentials: [:],
            importedProfiles: importedProfiles,
            importedLines: importedLines,
            importedGroups: importedGroups,
            importedRuleSets: importedRuleSets,
            importedScenarios: importedScenarios,
            importedSecrets: importedSecrets,
            warnings: warnings
        )
    }
}

#if os(macOS)
/// v0.9.12 shared profiles.enc between builds but kept preferences in separate data
/// domains. Read only that persistent domain, without adding a suite to v3's search list.
struct LegacyMacOSPreferences {
    let domain: String
    let directory: URL
    private let values: [String: Any]

    init(
        isDevelopment: Bool = BuildIdentity.isDevelopmentIdentity,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        read: (String) -> [String: Any]? = { UserDefaults.standard.persistentDomain(forName: $0) }
    ) {
        domain = isDevelopment ? "com.kafeifei.xdial.debug" : "com.kafeifei.xdial"
        directory = home.appendingPathComponent(isDevelopment ? ".xdial-debug" : ".xdial", isDirectory: true)
        values = read(domain) ?? [:]
    }

    var singleProfile: Data? {
        let value = values["xdial.profile"]
        if let text = value as? String, !text.isEmpty { return Data(text.utf8) }
        return value as? Data
    }

    func apply(to summary: inout MigrationSummary, using core: any CoreDriving) {
        // Only an explicit "beta" opted in. Login items remain under system control.
        if values["xdial.update.channel"] as? String == "beta" {
            summary.library.settings.updateChannel = "beta"
        }
        // Mirror LocalSOCKSShareController.socksRequested and storedPort. A saved
        // port by itself is not an opt-in, and the old default was never persisted.
        let socksOnly = values["xdial.connectionIngress.mode"] as? String == "local-socks"
        guard socksOnly || values["xdial.localSOCKSShare.enabled"] as? Bool == true else { return }
        if socksOnly {
            summary.warnings.append("旧版仅使用 SOCKS5，当前版本连接后也会接管系统流量")
        }
        let saved = values["xdial.localSOCKSShare.port"] as? Int ?? 0
        let port = (1024...65535).contains(saved) ? UInt16(saved) : 5181
        var candidate = summary.library
        candidate.settings.localMixedPort = port
        do {
            // The Go migration already validated the library without this port. Recheck
            // the new listener so a loopback line cannot make the migrated library invalid.
            try core.validateLibrary(candidate)
            summary.library = candidate
        } catch {
            summary.warnings.append("本机代理端口 \(port) 与线路配置冲突，已跳过，请在设置中更换端口")
        }
    }
}
#endif

/// Encrypted local persistence for `XDialLibrary` using AES-256-GCM (AAD `"XDial Library v3"`),
/// advisory `flock` locking, atomic writes, and optional one-shot read-only legacy vault migration.
public final class LibraryStore: @unchecked Sendable {
    public static let vaultAAD = Data("XDial Library v3".utf8)
    /// Authenticates keychain copies, so a copy can never be mistaken for a library file or back.
    public static let keychainMirrorAAD = Data("XDial Library v3 keychain mirror".utf8)
    /// Upper bound for a keychain copy (compressed and encrypted). Keychain items are meant to be
    /// small; a library that compresses to more than this is not mirrored (the save still succeeds).
    public static let defaultMaximumKeychainMirrorBytes = 1 << 20

    /// Whether a store keeps a keychain copy of the library unless told otherwise. True on tvOS
    /// only: there the library file lives under `Library/Caches`, which the system purges when
    /// storage runs low, while the keychain survives.
    public static var mirrorsLibraryToKeychainByDefault: Bool {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }

    private let fileURL: URL
    private let legacyProfilesURL: URL?
    private let secretStore: any SecretStoring
    private let keychainAccessGroup: String?
    private let allowHostLegacyFallbacks: Bool
    private let mirrorsLibraryToKeychain: Bool
    private let maximumKeychainMirrorBytes: Int
    private let digestLock = NSLock()
    private var loadedDigest: Data?
    private var mirrorStatus: LibraryKeychainMirrorStatus

    public init(
        fileURL: URL = BuildIdentity.libraryFileURL,
        legacyProfilesURL: URL? = BuildIdentity.legacyProfilesPath,
        secretStore: any SecretStoring = KeychainStore(),
        keychainAccessGroup: String? = KeychainStore.defaultAccessGroup,
        mirrorsLibraryToKeychain: Bool = LibraryStore.mirrorsLibraryToKeychainByDefault,
        maximumKeychainMirrorBytes: Int = LibraryStore.defaultMaximumKeychainMirrorBytes
    ) {
        self.fileURL = fileURL
        self.legacyProfilesURL = legacyProfilesURL
        self.secretStore = secretStore
        self.keychainAccessGroup = keychainAccessGroup
        self.mirrorsLibraryToKeychain = mirrorsLibraryToKeychain
        self.maximumKeychainMirrorBytes = max(0, maximumKeychainMirrorBytes)
        self.mirrorStatus = mirrorsLibraryToKeychain ? .pending : .notApplicable
        let customHome = ProcessInfo.processInfo.environment["XDIAL_HOME"] ?? ""
        self.allowHostLegacyFallbacks = customHome.isEmpty
            && fileURL.standardizedFileURL == BuildIdentity.libraryFileURL.standardizedFileURL
    }

    /// State of the keychain copy after the most recent load or save (see `LibraryKeychainMirrorStatus`).
    public var keychainMirrorStatus: LibraryKeychainMirrorStatus {
        digestLock.lock()
        defer { digestLock.unlock() }
        return mirrorStatus
    }

    public func hasExternalModification() -> Bool {
        guard let expectedDigest = currentLoadedDigest() else {
            return false
        }
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let diskData = try? Data(contentsOf: fileURL) else {
            return false
        }
        let diskDigest = Data(SHA256.hash(data: diskData))
        return diskDigest != expectedDigest
    }

    public func load() throws -> XDialLibrary {
        try withFileLock(shared: true) {
            try loadUnlocked()
        }
    }

    public func reload() throws -> XDialLibrary {
        try load()
    }

    public func loadOrInitialize(using coreBridge: any CoreDriving) throws -> LibraryLoadResult {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            if mirrorsLibraryToKeychain {
                // Also covers a library that predates the keychain copy, and a copy whose last
                // write failed: bring it in line with the file that was just read.
                return try withFileLock(shared: false) {
                    let loaded = try loadUnlockedWithPlaintext()
                    refreshKeychainMirrorIfStale(plaintext: loaded.plaintext)
                    return LibraryLoadResult(library: loaded.library)
                }
            }
            let library = try load()
            return LibraryLoadResult(library: library)
        }

        // The file is gone. Where it lives in purgeable storage that is an expected event, not a
        // first launch: bring it back from the keychain copy before considering anything else. A
        // copy that exists but cannot be read is an error (thrown as `corruptedVault`); it must
        // never be answered by silently creating an empty library.
        if mirrorsLibraryToKeychain, let restored = try restoreFromKeychainMirrorIfPresent() {
            return restored
        }

        // Anything that goes wrong while reading or converting a legacy vault is reported as a
        // migration failure, so callers can offer "skip the legacy migration" as a way out.
        let legacySummary: MigrationSummary?
        do {
            legacySummary = try resolveLegacyMigrationSummary(using: coreBridge)
        } catch let storeError as LibraryStoreError {
            throw storeError
        } catch {
            throw LibraryStoreError.legacyMigrationFailed(SystemErrorText.describe(error))
        }
        if let legacySummary {
            #if os(macOS)
            var legacySummary = legacySummary
            if allowHostLegacyFallbacks {
                LegacyMacOSPreferences().apply(to: &legacySummary, using: coreBridge)
            }
            #endif
            return try persistMigratedSummary(legacySummary)
        }

        return try initializeFreshLibrarySkippingLegacyMigration()
    }

    /// Creates a brand-new default library without consulting any legacy vault. Legacy files and
    /// keychain items are left untouched (read-only principle); once the new library file exists,
    /// `loadOrInitialize` never attempts the migration again.
    @discardableResult
    public func initializeFreshLibrarySkippingLegacyMigration() throws -> LibraryLoadResult {
        try withFileLock(shared: false) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let library = try loadUnlocked()
                return LibraryLoadResult(library: library)
            }
            let defaultLibrary = XDialLibrary.defaultLibrary()
            try saveUnlocked(defaultLibrary)
            return LibraryLoadResult(library: defaultLibrary, migrationSummary: nil, createdDefault: true)
        }
    }

    /// Moves a library file that can no longer be decrypted or decoded aside to a timestamped backup
    /// in the same directory, so the next `loadOrInitialize` starts from a clean slate. Returns the
    /// backup location, or `nil` when there was nothing to move (missing file, or the file turned out
    /// to be readable after all). Failures that are not about the file itself (for example the
    /// keychain being unavailable) are rethrown without touching anything.
    ///
    /// Where a keychain copy is kept (tvOS), the copy is set aside too: written to a file next to
    /// the library and removed from the keychain, so a copy that cannot be read is not what the
    /// next launch tries to restore again. With the library file missing and an unreadable copy,
    /// that file is what is returned.
    @discardableResult
    public func backupUnreadableLibraryFile(now: Date = Date()) throws -> URL? {
        try withFileLock(shared: false) {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                guard mirrorsLibraryToKeychain, !isKeychainMirrorReadable() else {
                    return nil
                }
                let mirrorBackupURL = try setAsideKeychainMirror(now: now)
                // Same as below: a key of the wrong length can never be used again.
                if let keyData = try? secretStore.loadSecretData(
                    service: BuildIdentity.libraryKeychainService,
                    account: BuildIdentity.libraryKeychainAccount,
                    accessGroup: keychainAccessGroup
                ), keyData.count != 32 {
                    try? secretStore.deleteSecret(
                        service: BuildIdentity.libraryKeychainService,
                        account: BuildIdentity.libraryKeychainAccount,
                        accessGroup: keychainAccessGroup
                    )
                }
                return mirrorBackupURL
            }
            var hasUnusableKey = false
            do {
                _ = try loadUnlocked()
                return nil
            } catch let storeError as LibraryStoreError {
                switch storeError {
                case .corruptedVault, .missingEncryptionKey:
                    break
                case .invalidKeyLength:
                    hasUnusableKey = true
                default:
                    throw storeError
                }
            }

            let backupURL = backupDestination(suffix: "corrupt", now: now)
            try FileManager.default.moveItem(at: fileURL, to: backupURL)
            clearLoadedDigest()
            // The reset that follows replaces the keychain copy as well: keep what it held next to
            // the file backup instead of dropping it.
            _ = try? setAsideKeychainMirror(now: now)

            if hasUnusableKey {
                // A key that is not 32 bytes can never decrypt anything; drop it so a fresh one is minted.
                try? secretStore.deleteSecret(
                    service: BuildIdentity.libraryKeychainService,
                    account: BuildIdentity.libraryKeychainAccount,
                    accessGroup: keychainAccessGroup
                )
            }
            return backupURL
        }
    }

    private func backupDestination(suffix: String, now: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        let directory = fileURL.deletingLastPathComponent()
        let baseName = "\(fileURL.lastPathComponent).\(suffix)-\(stamp)"
        var backupURL = directory.appendingPathComponent(baseName, isDirectory: false)
        var counter = 1
        while FileManager.default.fileExists(atPath: backupURL.path) {
            counter += 1
            backupURL = directory.appendingPathComponent("\(baseName)-\(counter)", isDirectory: false)
        }
        return backupURL
    }

    // MARK: - Keychain Mirror

    private static let keychainMirrorMagic = Data("XDLM".utf8)
    private static let keychainMirrorVersion: UInt8 = 1
    private static let keychainMirrorAlgorithmZlib: UInt8 = 1
    /// magic (4) + version (1) + compression algorithm (1) + SHA-256 of the plaintext (32).
    private static let keychainMirrorHeaderLength = 4 + 1 + 1 + 32

    /// Builds a keychain copy of the library: the plaintext JSON is compressed FIRST and then sealed
    /// with the library key (ciphertext does not compress, so the encrypted file itself cannot be
    /// shrunk). The header carries the plaintext digest and is authenticated with the payload.
    static func makeKeychainMirrorPayload(plaintext: Data, key: SymmetricKey) throws -> Data {
        let compressed: Data
        do {
            compressed = try (plaintext as NSData).compressed(using: .zlib) as Data
        } catch {
            throw LibraryKeychainMirrorError.compressionFailed(SystemErrorText.describe(error))
        }
        var header = keychainMirrorMagic
        header.append(keychainMirrorVersion)
        header.append(keychainMirrorAlgorithmZlib)
        header.append(Data(SHA256.hash(data: plaintext)))
        let sealed = try AES.GCM.seal(compressed, using: key, authenticating: keychainMirrorAAD + header)
        guard let combined = sealed.combined else {
            throw LibraryStoreError.corruptedVault("AES-GCM combined payload unavailable")
        }
        return header + combined
    }

    /// The plaintext digest a keychain copy claims to hold, without decrypting it.
    static func keychainMirrorPlaintextDigest(of payload: Data) -> Data? {
        guard payload.count > keychainMirrorHeaderLength,
              payload.prefix(4) == keychainMirrorMagic,
              payload[payload.startIndex + 4] == keychainMirrorVersion,
              payload[payload.startIndex + 5] == keychainMirrorAlgorithmZlib else {
            return nil
        }
        return Data(payload[(payload.startIndex + 6)..<(payload.startIndex + keychainMirrorHeaderLength)])
    }

    /// Opens a keychain copy and returns the library plaintext. Every way this can fail (unknown
    /// format, wrong key, tampering, truncated data) is reported as `corruptedVault`.
    static func openKeychainMirrorPayload(_ payload: Data, key: SymmetricKey) throws -> Data {
        guard let expectedDigest = keychainMirrorPlaintextDigest(of: payload) else {
            throw LibraryStoreError.corruptedVault("钥匙串中的配置库备份格式无法识别")
        }
        let header = Data(payload.prefix(keychainMirrorHeaderLength))
        let body = Data(payload.dropFirst(keychainMirrorHeaderLength))
        let compressed: Data
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: body)
            compressed = try AES.GCM.open(sealedBox, using: key, authenticating: keychainMirrorAAD + header)
        } catch {
            SystemErrorText.log(error)
            throw LibraryStoreError.corruptedVault("钥匙串中的配置库备份已损坏，或者和本机保存的密钥对不上")
        }
        let plaintext: Data
        do {
            plaintext = try (compressed as NSData).decompressed(using: .zlib) as Data
        } catch {
            throw LibraryStoreError.corruptedVault("钥匙串中的配置库备份无法解压 (\(SystemErrorText.describe(error)))")
        }
        guard Data(SHA256.hash(data: plaintext)) == expectedDigest else {
            throw LibraryStoreError.corruptedVault("钥匙串中的配置库备份校验不一致")
        }
        return plaintext
    }

    private func loadKeychainMirrorPayload() throws -> Data? {
        try secretStore.loadSecretData(
            service: BuildIdentity.libraryMirrorKeychainService,
            account: BuildIdentity.libraryMirrorKeychainAccount,
            accessGroup: keychainAccessGroup
        )
    }

    /// Writes the keychain copy for what was just written to (or read from) disk. Never throws: a
    /// library that cannot be mirrored still is a saved library. The outcome is `keychainMirrorStatus`.
    private func updateKeychainMirror(plaintext: Data, key: SymmetricKey) {
        guard mirrorsLibraryToKeychain else {
            return
        }
        do {
            let payload = try Self.makeKeychainMirrorPayload(plaintext: plaintext, key: key)
            guard payload.count <= maximumKeychainMirrorBytes else {
                throw LibraryKeychainMirrorError.payloadTooLarge(
                    bytes: payload.count,
                    limit: maximumKeychainMirrorBytes
                )
            }
            try secretStore.saveSecretData(
                payload,
                service: BuildIdentity.libraryMirrorKeychainService,
                account: BuildIdentity.libraryMirrorKeychainAccount,
                accessGroup: keychainAccessGroup
            )
            setMirrorStatus(.upToDate)
        } catch {
            // An older copy, if any, is left in place: restoring a slightly dated library after a
            // purge beats restoring nothing.
            setMirrorStatus(.failed(SystemErrorText.describe(error)))
        }
    }

    /// After a successful load: rewrite the copy unless it already holds exactly this plaintext.
    private func refreshKeychainMirrorIfStale(plaintext: Data) {
        guard mirrorsLibraryToKeychain else {
            return
        }
        let digest = Data(SHA256.hash(data: plaintext))
        if let payload = try? loadKeychainMirrorPayload(),
           Self.keychainMirrorPlaintextDigest(of: payload) == digest {
            setMirrorStatus(.upToDate)
            return
        }
        do {
            updateKeychainMirror(plaintext: plaintext, key: try loadOrCreateSymmetricKey())
        } catch {
            setMirrorStatus(.failed(SystemErrorText.describe(error)))
        }
    }

    /// The library file is missing: write it back from the keychain copy. Returns `nil` when there
    /// is no copy (a real first launch). Throws when the copy exists but cannot be used.
    private func restoreFromKeychainMirrorIfPresent() throws -> LibraryLoadResult? {
        try withFileLock(shared: false) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                // Another process wrote the file in the meantime.
                return LibraryLoadResult(library: try loadUnlocked())
            }
            guard let payload = try loadKeychainMirrorPayload() else {
                return nil
            }
            guard let keyData = try secretStore.loadSecretData(
                service: BuildIdentity.libraryKeychainService,
                account: BuildIdentity.libraryKeychainAccount,
                accessGroup: keychainAccessGroup
            ) else {
                throw LibraryStoreError.corruptedVault("钥匙串中有配置库备份，但缺少解密它的密钥")
            }
            guard keyData.count == 32 else {
                throw LibraryStoreError.invalidKeyLength
            }
            let plaintext = try Self.openKeychainMirrorPayload(payload, key: SymmetricKey(data: keyData))
            let library: XDialLibrary
            do {
                library = try JSONDecoder().decode(XDialLibrary.self, from: plaintext)
            } catch {
                throw LibraryStoreError.corruptedVault("钥匙串中的配置库备份 JSON 解析失败 (\(SystemErrorText.describe(error)))")
            }
            // The copy already holds exactly this content: only the file needs writing.
            try saveUnlocked(plaintext: plaintext, updatesKeychainMirror: false)
            setMirrorStatus(.upToDate)
            return LibraryLoadResult(library: library, restoredFromKeychainMirror: true)
        }
    }

    private func isKeychainMirrorReadable() -> Bool {
        guard let payload = try? loadKeychainMirrorPayload() else {
            // No copy at all (or the keychain cannot be read right now): nothing to set aside.
            return true
        }
        guard let keyData = try? secretStore.loadSecretData(
            service: BuildIdentity.libraryKeychainService,
            account: BuildIdentity.libraryKeychainAccount,
            accessGroup: keychainAccessGroup
        ), keyData.count == 32,
            let plaintext = try? Self.openKeychainMirrorPayload(payload, key: SymmetricKey(data: keyData)) else {
            return false
        }
        return (try? JSONDecoder().decode(XDialLibrary.self, from: plaintext)) != nil
    }

    /// Moves the keychain copy out of the way: its raw payload goes to a file next to the library
    /// and the keychain item is removed. Returns the file, or `nil` when there was no copy.
    private func setAsideKeychainMirror(now: Date) throws -> URL? {
        guard mirrorsLibraryToKeychain, let payload = try loadKeychainMirrorPayload() else {
            return nil
        }
        let destination = backupDestination(suffix: "keychain-mirror", now: now)
        try writeAtomically(payload, to: destination)
        try secretStore.deleteSecret(
            service: BuildIdentity.libraryMirrorKeychainService,
            account: BuildIdentity.libraryMirrorKeychainAccount,
            accessGroup: keychainAccessGroup
        )
        setMirrorStatus(.pending)
        return destination
    }

    private func setMirrorStatus(_ status: LibraryKeychainMirrorStatus) {
        digestLock.lock()
        mirrorStatus = status
        digestLock.unlock()
    }

    // MARK: - Migration Report

    public var migrationReportFileURL: URL {
        fileURL.deletingLastPathComponent()
            .appendingPathComponent("\(fileURL.lastPathComponent).migration-report.json", isDirectory: false)
    }

    public func loadMigrationReport() -> MigrationReportRecord? {
        guard let data = try? Data(contentsOf: migrationReportFileURL) else {
            return nil
        }
        return try? JSONDecoder().decode(MigrationReportRecord.self, from: data)
    }

    public func saveMigrationReport(_ record: MigrationReportRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeAtomically(try encoder.encode(record), to: migrationReportFileURL)
    }

    public func clearMigrationReport() {
        try? FileManager.default.removeItem(at: migrationReportFileURL)
    }

    private func resolveLegacyMigrationSummary(using coreBridge: any CoreDriving) throws -> MigrationSummary? {
        if let legacyURL = legacyProfilesURL,
           FileManager.default.fileExists(atPath: legacyURL.path) {
            let encryptedData = try Data(contentsOf: legacyURL)
            guard let legacyKeyData = try secretStore.loadSecretData(
                service: BuildIdentity.legacyKeychainService,
                account: BuildIdentity.legacyKeychainAccount,
                accessGroup: nil
            ) else {
                throw LibraryStoreError.legacyKeyMissing
            }

            do {
                return try coreBridge.migrateLegacyVault(encryptedData: encryptedData, keyData: legacyKeyData)
            } catch {
                throw LibraryStoreError.legacyMigrationFailed(SystemErrorText.describe(error))
            }
        }

        if allowHostLegacyFallbacks {
            #if os(macOS)
            if let fallbackSummary = try attemptMacOSFallbackVaultMigration(using: coreBridge) {
                return fallbackSummary
            }
            #endif

            if let singleProfileSummary = try attemptSingleProfileFallbackMigration(using: coreBridge) {
                return singleProfileSummary
            }
        }
        return nil
    }

    public func save(_ library: XDialLibrary) throws {
        let plaintext = try encodeLibrary(library)
        try withFileLock(shared: false) {
            try saveUnlocked(plaintext: plaintext)
        }
    }

    // MARK: - Legacy Migration Helpers

    private func persistMigratedSummary(_ summary: MigrationSummary) throws -> LibraryLoadResult {
        try withFileLock(shared: false) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let library = try loadUnlocked()
                return LibraryLoadResult(library: library)
            }
            var mergedCredentials = try secretStore.loadCredentials()
            for (ref, value) in summary.credentials where !value.isEmpty {
                mergedCredentials[ref] = value
            }
            try secretStore.saveCredentials(mergedCredentials)
            try saveUnlocked(summary.library)
            // Best effort: losing the report must never fail a migration that already succeeded.
            try? saveMigrationReport(MigrationReportRecord(summary: summary))
            return LibraryLoadResult(library: summary.library, migrationSummary: summary, createdDefault: false)
        }
    }

    #if os(macOS)
    private func attemptMacOSFallbackVaultMigration(using coreBridge: any CoreDriving) throws -> MigrationSummary? {
        let legacy = LegacyMacOSPreferences()
        let url = legacy.directory.appendingPathComponent("profiles.enc")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let encryptedData = try Data(contentsOf: url)
        let keyData = try secretStore.loadSecretData(
            service: legacy.domain,
            account: BuildIdentity.legacyKeychainAccount,
            accessGroup: nil
        ) ?? secretStore.loadSecretData(
            service: BuildIdentity.legacyKeychainService,
            account: BuildIdentity.legacyKeychainAccount,
            accessGroup: nil
        )
        guard let keyData else { throw LibraryStoreError.legacyKeyMissing }
        do {
            return try coreBridge.migrateLegacyVault(encryptedData: encryptedData, keyData: keyData)
        } catch {
            throw LibraryStoreError.legacyMigrationFailed(SystemErrorText.describe(error))
        }
    }
    #endif

    private func attemptSingleProfileFallbackMigration(using coreBridge: any CoreDriving) throws -> MigrationSummary? {
        var profileData = UserDefaults.standard.data(forKey: "xdial.profile")
        if profileData == nil,
           let profileStr = UserDefaults.standard.string(forKey: "xdial.profile"),
           !profileStr.isEmpty {
            profileData = Data(profileStr.utf8)
        }
        #if os(macOS)
        let legacy = LegacyMacOSPreferences()
        profileData = legacy.singleProfile ?? profileData
        #else
        if profileData == nil,
           let groupID = BuildIdentity.appGroupID,
           let groupDefaults = UserDefaults(suiteName: groupID) {
            profileData = groupDefaults.data(forKey: "xdial.profile")
                ?? groupDefaults.string(forKey: "xdial.profile").flatMap { $0.isEmpty ? nil : Data($0.utf8) }
        }
        #endif

        guard let profileData, !profileData.isEmpty else {
            return nil
        }

        #if os(macOS)
        // As in the old ExistingXDialProfileReader, the file supersedes its
        // keychain predecessor. Don't use a stale credential if the file can't be read.
        let vaultURL = legacy.directory.appendingPathComponent("vault.json")
        var vaultData = FileManager.default.fileExists(atPath: vaultURL.path)
            ? try Data(contentsOf: vaultURL)
            : try secretStore.loadSecretData(service: legacy.domain, account: "xdial-vault", accessGroup: nil)
        #else
        var vaultData = try? secretStore.loadSecretData(
            service: "com.kafeifei.xdial",
            account: "xdial-vault",
            accessGroup: nil
        )
        #endif
        if (vaultData == nil || vaultData?.isEmpty == true), !BuildIdentity.isDevelopmentIdentity {
            var fallbackVaultURLs: [URL] = []
            if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                fallbackVaultURLs.append(appSupport.appendingPathComponent("xdial/vault.json", isDirectory: false))
            }
            #if !os(macOS)
            fallbackVaultURLs.append(BuildIdentity.sharedRootDirectory.appendingPathComponent("xdial/vault.json", isDirectory: false))
            fallbackVaultURLs.append(BuildIdentity.sharedRootDirectory.appendingPathComponent("vault.json", isDirectory: false))
            #endif
            for url in fallbackVaultURLs where FileManager.default.fileExists(atPath: url.path) {
                if let fileData = try? Data(contentsOf: url), !fileData.isEmpty {
                    vaultData = fileData
                    break
                }
            }
        }

        let summary: MigrationSummary
        do {
            summary = try coreBridge.migrateLegacySingleProfile(profileData: profileData, vaultData: vaultData)
        } catch {
            throw LibraryStoreError.legacyMigrationFailed(SystemErrorText.describe(error))
        }

        preserveLegacyIOSTailscaleStateIfApplicable(for: summary.library)
        return summary
    }

    private func preserveLegacyIOSTailscaleStateIfApplicable(for migratedLibrary: XDialLibrary) {
        #if os(iOS)
        let tailscaleLines = migratedLibrary.lines.filter { $0.type == XDialConstants.lineTypeTailscale }
        guard tailscaleLines.count == 1, let tsLine = tailscaleLines.first else {
            return
        }
        let legacyTailscaleDir = BuildIdentity.sharedRootDirectory
            .appendingPathComponent("tailscale", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: legacyTailscaleDir.path, isDirectory: &isDir),
              isDir.boolValue else {
            return
        }
        let workingTailscaleRoot = BuildIdentity.workingDirectoryURL
            .appendingPathComponent("tailscale", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: workingTailscaleRoot.path) else {
            return
        }
        let targetLineStateDir = workingTailscaleRoot
            .appendingPathComponent(tsLine.id, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workingTailscaleRoot, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: legacyTailscaleDir, to: targetLineStateDir)
        } catch {
            // Non-fatal best-effort state preservation.
        }
        #else
        _ = migratedLibrary
        #endif
    }

    // MARK: - Unlocked Core & CAS Helpers

    private func loadUnlocked() throws -> XDialLibrary {
        try loadUnlockedWithPlaintext().library
    }

    private func loadUnlockedWithPlaintext() throws -> (library: XDialLibrary, plaintext: Data) {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw LibraryStoreError.corruptedVault("无法读取配置库文件 (\(SystemErrorText.describe(error)))")
        }
        let plaintext = try decryptPlaintext(from: data)
        let library = try decodeLibrary(fromPlaintext: plaintext)
        setLoadedDigest(Data(SHA256.hash(data: data)))
        return (library, plaintext)
    }

    private func saveUnlocked(_ library: XDialLibrary) throws {
        let plaintext = try encodeLibrary(library)
        try saveUnlocked(plaintext: plaintext)
    }

    private func saveUnlocked(plaintext: Data, updatesKeychainMirror: Bool = true) throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard let expectedDigest = currentLoadedDigest() else {
                throw LibraryStoreError.externalModificationDetected
            }
            let diskData = try Data(contentsOf: fileURL)
            let diskDigest = Data(SHA256.hash(data: diskData))
            if diskDigest != expectedDigest {
                throw LibraryStoreError.externalModificationDetected
            }
        }

        let key = try loadOrCreateSymmetricKey()
        let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: Self.vaultAAD)
        guard let combined = sealed.combined else {
            throw LibraryStoreError.corruptedVault("AES-GCM combined payload unavailable")
        }
        try writeAtomically(combined, to: fileURL)
        setLoadedDigest(Data(SHA256.hash(data: combined)))
        if updatesKeychainMirror {
            // After the file, never instead of it, and never able to fail the save.
            updateKeychainMirror(plaintext: plaintext, key: key)
        }
    }

    private func encodeLibrary(_ library: XDialLibrary) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(library)
    }

    private func currentLoadedDigest() -> Data? {
        digestLock.lock()
        defer { digestLock.unlock() }
        return loadedDigest
    }

    private func setLoadedDigest(_ digest: Data) {
        digestLock.lock()
        loadedDigest = digest
        digestLock.unlock()
    }

    private func clearLoadedDigest() {
        digestLock.lock()
        loadedDigest = nil
        digestLock.unlock()
    }

    // MARK: - Encryption Helpers

    private func decryptPlaintext(from combined: Data) throws -> Data {
        guard let keyData = try secretStore.loadSecretData(
            service: BuildIdentity.libraryKeychainService,
            account: BuildIdentity.libraryKeychainAccount,
            accessGroup: keychainAccessGroup
        ) else {
            throw LibraryStoreError.missingEncryptionKey
        }
        guard keyData.count == 32 else {
            throw LibraryStoreError.invalidKeyLength
        }
        let key = SymmetricKey(data: keyData)
        let sealedBox: AES.GCM.SealedBox
        // Too short for a sealed box (CryptoKitError.incorrectParameterSize) or failing
        // authentication (.authenticationFailure): cut short, altered, or sealed with another key.
        do {
            sealedBox = try AES.GCM.SealedBox(combined: combined)
        } catch {
            SystemErrorText.log(error)
            throw LibraryStoreError.corruptedVault(SystemErrorText.undecryptableLibrary)
        }
        do {
            return try AES.GCM.open(sealedBox, using: key, authenticating: Self.vaultAAD)
        } catch {
            SystemErrorText.log(error)
            throw LibraryStoreError.corruptedVault(SystemErrorText.undecryptableLibrary)
        }
    }

    private func decodeLibrary(fromPlaintext plaintext: Data) throws -> XDialLibrary {
        do {
            return try JSONDecoder().decode(XDialLibrary.self, from: plaintext)
        } catch {
            throw LibraryStoreError.corruptedVault("JSON 解析失败 (\(SystemErrorText.describe(error)))")
        }
    }

    private func loadOrCreateSymmetricKey() throws -> SymmetricKey {
        if let existing = try secretStore.loadSecretData(
            service: BuildIdentity.libraryKeychainService,
            account: BuildIdentity.libraryKeychainAccount,
            accessGroup: keychainAccessGroup
        ) {
            guard existing.count == 32 else {
                throw LibraryStoreError.invalidKeyLength
            }
            return SymmetricKey(data: existing)
        }

        // Refuse to invent a fresh key if the vault file already exists on disk.
        if FileManager.default.fileExists(atPath: fileURL.path) {
            throw LibraryStoreError.missingEncryptionKey
        }

        let newKey = SymmetricKey(size: .bits256)
        let keyData = newKey.withUnsafeBytes { Data($0) }
        try secretStore.saveSecretData(
            keyData,
            service: BuildIdentity.libraryKeychainService,
            account: BuildIdentity.libraryKeychainAccount,
            accessGroup: keychainAccessGroup
        )
        return newKey
    }

    // MARK: - File Locking & Atomic Persistence

    private func withFileLock<T>(shared: Bool, _ body: () throws -> T) throws -> T {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let lockURL = directory.appendingPathComponent(fileURL.lastPathComponent + ".lock", isDirectory: false)
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw LibraryStoreError.lockFailed(errno)
        }
        defer { close(fd) }

        let op = shared ? LOCK_SH : LOCK_EX
        while flock(fd, op) != 0 {
            if errno == EINTR {
                continue
            }
            throw LibraryStoreError.lockFailed(errno)
        }
        defer { flock(fd, LOCK_UN) }

        return try body()
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanupStaleTempFiles(in: directory, targetName: destination.lastPathComponent)

        let tempURL = directory.appendingPathComponent(".\(destination.lastPathComponent).tmp.\(UUID().uuidString)")
        var movedIntoPlace = false
        defer {
            if !movedIntoPlace {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var fdClosed = false
        defer {
            if !fdClosed {
                Darwin.close(fd)
            }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress, !rawBuffer.isEmpty else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(fd, basePtr.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written > 0 {
                    totalWritten += written
                } else if written == -1 && errno == EINTR {
                    continue
                } else {
                    let code = written == 0 ? EIO : errno
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
            }
        }

        if Darwin.fsync(fd) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if Darwin.close(fd) != 0 {
            fdClosed = true
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        fdClosed = true

        if Darwin.rename(tempURL.path, destination.path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        movedIntoPlace = true
    }

    private func cleanupStaleTempFiles(in directory: URL, targetName: String) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return
        }
        let prefix = ".\(targetName).tmp."
        let cutoff = Date().addingTimeInterval(-60)
        for entry in entries where entry.lastPathComponent.hasPrefix(prefix) {
            if let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let modified = values.contentModificationDate,
               modified < cutoff {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }
}
