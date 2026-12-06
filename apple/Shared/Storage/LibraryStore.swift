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

    public var errorDescription: String? {
        switch self {
        case .missingEncryptionKey:
            return "配置库文件已存在，但钥匙串中缺少加密密钥，已拒绝覆盖现有配置"
        case .invalidKeyLength:
            return "配置库密钥长度无效（需要 32 字节）"
        case .corruptedVault(let detail):
            return "配置库已损坏或无法解密：\(detail)"
        case .lockFailed(let code):
            return "无法获取配置库文件锁 (errno=\(code))"
        case .legacyKeyMissing:
            return "检测到旧版 profiles.enc，但钥匙串中未找到旧版密钥"
        case .legacyMigrationFailed(let detail):
            return "旧版配置库迁移失败：\(detail)"
        }
    }
}

public struct LibraryLoadResult: Sendable {
    public let library: XDialLibrary
    public let migrationSummary: MigrationSummary?
    public let createdDefault: Bool

    public init(library: XDialLibrary, migrationSummary: MigrationSummary? = nil, createdDefault: Bool = false) {
        self.library = library
        self.migrationSummary = migrationSummary
        self.createdDefault = createdDefault
    }
}

/// Encrypted local persistence for `XDialLibrary` using AES-256-GCM (AAD `"XDial Library v3"`),
/// advisory `flock` locking, atomic writes, and optional one-shot read-only legacy vault migration.
public final class LibraryStore: Sendable {
    public static let vaultAAD = Data("XDial Library v3".utf8)

    private let fileURL: URL
    private let legacyProfilesURL: URL?
    private let secretStore: any SecretStoring
    private let keychainAccessGroup: String?

    public init(
        fileURL: URL = BuildIdentity.libraryFileURL,
        legacyProfilesURL: URL? = BuildIdentity.legacyProfilesPath,
        secretStore: any SecretStoring = KeychainStore(),
        keychainAccessGroup: String? = KeychainStore.defaultAccessGroup
    ) {
        self.fileURL = fileURL
        self.legacyProfilesURL = legacyProfilesURL
        self.secretStore = secretStore
        self.keychainAccessGroup = keychainAccessGroup
    }

    public func load() throws -> XDialLibrary {
        let data = try withFileLock(shared: true) {
            try Data(contentsOf: fileURL)
        }
        return try decryptLibrary(from: data)
    }

    public func loadOrInitialize(using coreBridge: any CoreDriving) throws -> LibraryLoadResult {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let library = try load()
            return LibraryLoadResult(library: library)
        }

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

            let summary: MigrationSummary
            do {
                summary = try coreBridge.migrateLegacyVault(encryptedData: encryptedData, keyData: legacyKeyData)
            } catch {
                throw LibraryStoreError.legacyMigrationFailed(error.localizedDescription)
            }

            var mergedCredentials = try secretStore.loadCredentials()
            for (ref, value) in summary.credentials where !value.isEmpty {
                mergedCredentials[ref] = value
            }
            try secretStore.saveCredentials(mergedCredentials)
            try save(summary.library)
            return LibraryLoadResult(library: summary.library, migrationSummary: summary, createdDefault: false)
        }

        let defaultLibrary = XDialLibrary.defaultLibrary()
        try save(defaultLibrary)
        return LibraryLoadResult(library: defaultLibrary, migrationSummary: nil, createdDefault: true)
    }

    public func save(_ library: XDialLibrary) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let plaintext = try encoder.encode(library)

        try withFileLock(shared: false) {
            let key = try loadOrCreateSymmetricKey()
            let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: Self.vaultAAD)
            guard let combined = sealed.combined else {
                throw LibraryStoreError.corruptedVault("AES-GCM combined payload unavailable")
            }
            try writeAtomically(combined, to: fileURL)
        }
    }

    // MARK: - Encryption Helpers

    private func decryptLibrary(from combined: Data) throws -> XDialLibrary {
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
        do {
            sealedBox = try AES.GCM.SealedBox(combined: combined)
        } catch {
            throw LibraryStoreError.corruptedVault(error.localizedDescription)
        }
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(sealedBox, using: key, authenticating: Self.vaultAAD)
        } catch {
            throw LibraryStoreError.corruptedVault("认证标签校验失败 (\(error.localizedDescription))")
        }
        do {
            return try JSONDecoder().decode(XDialLibrary.self, from: plaintext)
        } catch {
            throw LibraryStoreError.corruptedVault("JSON 解析失败 (\(error.localizedDescription))")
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

        let tempURL = directory.appendingPathComponent(".\(destination.lastPathComponent).tmp.\(UUID().uuidString)")
        do {
            try data.write(to: tempURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: tempURL.path)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
