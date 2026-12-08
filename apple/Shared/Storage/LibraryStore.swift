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
            return "配置库已损坏或无法解密：\(detail)"
        case .lockFailed(let code):
            return "无法获取配置库文件锁 (errno=\(code))"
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

    public init(library: XDialLibrary, migrationSummary: MigrationSummary? = nil, createdDefault: Bool = false) {
        self.library = library
        self.migrationSummary = migrationSummary
        self.createdDefault = createdDefault
    }
}

/// Encrypted local persistence for `XDialLibrary` using AES-256-GCM (AAD `"XDial Library v3"`),
/// advisory `flock` locking, atomic writes, and optional one-shot read-only legacy vault migration.
public final class LibraryStore: @unchecked Sendable {
    public static let vaultAAD = Data("XDial Library v3".utf8)

    private let fileURL: URL
    private let legacyProfilesURL: URL?
    private let secretStore: any SecretStoring
    private let keychainAccessGroup: String?
    private let digestLock = NSLock()
    private var loadedDigest: Data?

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
        try withFileLock(shared: true) {
            try loadUnlocked()
        }
    }

    public func reload() throws -> XDialLibrary {
        try load()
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

            return try withFileLock(shared: false) {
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
                return LibraryLoadResult(library: summary.library, migrationSummary: summary, createdDefault: false)
            }
        }

        return try withFileLock(shared: false) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let library = try loadUnlocked()
                return LibraryLoadResult(library: library)
            }
            let defaultLibrary = XDialLibrary.defaultLibrary()
            try saveUnlocked(defaultLibrary)
            return LibraryLoadResult(library: defaultLibrary, migrationSummary: nil, createdDefault: true)
        }
    }

    public func save(_ library: XDialLibrary) throws {
        let plaintext = try encodeLibrary(library)
        try withFileLock(shared: false) {
            try saveUnlocked(plaintext: plaintext)
        }
    }

    // MARK: - Unlocked Core & CAS Helpers

    private func loadUnlocked() throws -> XDialLibrary {
        let data = try Data(contentsOf: fileURL)
        let library = try decryptLibrary(from: data)
        setLoadedDigest(Data(SHA256.hash(data: data)))
        return library
    }

    private func saveUnlocked(_ library: XDialLibrary) throws {
        let plaintext = try encodeLibrary(library)
        try saveUnlocked(plaintext: plaintext)
    }

    private func saveUnlocked(plaintext: Data) throws {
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
