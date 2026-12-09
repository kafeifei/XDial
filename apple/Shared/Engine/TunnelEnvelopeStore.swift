import CryptoKit
import Darwin
import Foundation
import Security

public struct TunnelStartEnvelope: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var scenarioID: String
    public var singBoxJSON: String
    public var runtimeFingerprint: String?
    public var updatedAt: Int64

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case scenarioID = "scenario_id"
        case singBoxJSON = "sing_box_json"
        case runtimeFingerprint = "runtime_fingerprint"
        case updatedAt = "updated_at"
    }

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        scenarioID: String,
        singBoxJSON: String,
        runtimeFingerprint: String? = nil,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.schemaVersion = schemaVersion
        self.scenarioID = scenarioID
        self.singBoxJSON = singBoxJSON
        self.runtimeFingerprint = runtimeFingerprint
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.scenarioID = try container.decode(String.self, forKey: .scenarioID)
        self.singBoxJSON = try container.decode(String.self, forKey: .singBoxJSON)
        self.runtimeFingerprint = try container.decodeIfPresent(String.self, forKey: .runtimeFingerprint)
        self.updatedAt = try container.decode(Int64.self, forKey: .updatedAt)
    }

    public var isValid: Bool {
        schemaVersion == Self.currentSchemaVersion && !singBoxJSON.isEmpty
    }
}

public enum TunnelEnvelopeError: Error, LocalizedError, Sendable {
    case invalidKeyLength
    case missingKey
    case payloadTooLarge(Int)
    case keychainError(OSStatus, operation: String)
    case sealedPayloadUnavailable
    case invalidEnvelope(String)

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength:
            return "隧道启动信封密钥长度无效（需要 32 字节）"
        case .missingKey:
            return "缺少隧道启动信封加密密钥"
        case .payloadTooLarge(let size):
            return "隧道启动信封体积超限（\(size) 字节）"
        case .keychainError(let status, let operation):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "隧道信封钥匙串\(operation)失败：\(message) (\(status))"
        case .sealedPayloadUnavailable:
            return "无法生成 AES-GCM 密文载荷"
        case .invalidEnvelope(let detail):
            return "隧道启动信封无效：\(detail)"
        }
    }
}

/// Encrypted cold-start & extension-local snapshot persistence for `TunnelStartEnvelope`.
/// Compiled into both host apps and tunnel extensions (`Models/**` and `Storage/**` excluded).
public enum TunnelEnvelopeStore {
    public static let envelopeAAD = Data("XDial Tunnel Start Envelope v3".utf8)
    public static let maxEnvelopeBytes = 4 * 1024 * 1024

    private static let keychainLock = NSLock()
    private static let localLock = NSLock()

    private static let envelopeFileName = "last_envelope.enc"
    private static let localKeyFileName = ".tunnel-local.key"
    private static let legacyConfigFileName = "last_sing_box.json"
    private static let legacyScenarioFileName = "last_scenario_id.txt"

    // MARK: - Shared Envelope (App Group / Keychain)

    public static func saveSharedEnvelope(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String? = nil,
        fileURL: URL = BuildIdentity.sharedTunnelEnvelopeFileURL,
        keyProvider: (() throws -> SymmetricKey)? = nil
    ) throws {
        let envelope = TunnelStartEnvelope(
            scenarioID: scenarioID,
            singBoxJSON: singBoxJSON,
            runtimeFingerprint: runtimeFingerprint
        )
        let key = try (keyProvider?() ?? loadOrCreateSharedKeychainKey())
        let combined = try sealEnvelope(envelope, using: key)
        try writeAtomically(combined, to: fileURL)
    }

    public static func loadSharedEnvelope(
        fileURL: URL = BuildIdentity.sharedTunnelEnvelopeFileURL,
        keyProvider: (() throws -> SymmetricKey)? = nil
    ) throws -> TunnelStartEnvelope? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let combined = try readBoundedData(at: fileURL)
        let key: SymmetricKey
        if let keyProvider {
            key = try keyProvider()
        } else if let existing = try loadExistingSharedKeychainKey() {
            key = existing
        } else {
            throw TunnelEnvelopeError.missingKey
        }
        let envelope = try openEnvelope(from: combined, using: key)
        return envelope.isValid ? envelope : nil
    }

    public static func clearSharedEnvelope(
        fileURL: URL = BuildIdentity.sharedTunnelEnvelopeFileURL
    ) {
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Extension-Local Sealed Snapshot

    public static func saveExtensionLocalEnvelope(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String? = nil,
        in workingDir: URL
    ) throws {
        localLock.lock()
        defer { localLock.unlock() }
        try saveExtensionLocalEnvelopeUnlocked(
            singBoxJSON: singBoxJSON,
            scenarioID: scenarioID,
            runtimeFingerprint: runtimeFingerprint,
            in: workingDir
        )
    }

    public static func loadExtensionLocalEnvelope(in workingDir: URL) -> TunnelStartEnvelope? {
        localLock.lock()
        defer { localLock.unlock() }

        let legacyConfigURL = workingDir.appendingPathComponent(legacyConfigFileName, isDirectory: false)
        let legacyScenarioURL = workingDir.appendingPathComponent(legacyScenarioFileName, isDirectory: false)
        let envelopeURL = workingDir.appendingPathComponent(envelopeFileName, isDirectory: false)

        if FileManager.default.fileExists(atPath: legacyConfigURL.path) {
            if !FileManager.default.fileExists(atPath: envelopeURL.path),
               let legacyData = try? readBoundedData(at: legacyConfigURL),
               let legacyJSON = String(data: legacyData, encoding: .utf8),
               !legacyJSON.isEmpty {
                let legacyScenario = (try? Data(contentsOf: legacyScenarioURL))
                    .flatMap { String(data: $0, encoding: .utf8) }?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                try? saveExtensionLocalEnvelopeUnlocked(
                    singBoxJSON: legacyJSON,
                    scenarioID: legacyScenario,
                    in: workingDir
                )
            }
            try? FileManager.default.removeItem(at: legacyConfigURL)
            try? FileManager.default.removeItem(at: legacyScenarioURL)
        } else if FileManager.default.fileExists(atPath: legacyScenarioURL.path) {
            try? FileManager.default.removeItem(at: legacyScenarioURL)
        }

        guard FileManager.default.fileExists(atPath: envelopeURL.path) else {
            return nil
        }

        let keyURL = localKeyURL(for: workingDir)
        guard let keyData = try? Data(contentsOf: keyURL), keyData.count == 32 else {
            return nil
        }
        guard let combined = try? readBoundedData(at: envelopeURL) else {
            return nil
        }
        let key = SymmetricKey(data: keyData)
        guard let envelope = try? openEnvelope(from: combined, using: key), envelope.isValid else {
            return nil
        }
        return envelope
    }

    // MARK: - Internal Helpers

    private static func saveExtensionLocalEnvelopeUnlocked(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String? = nil,
        in workingDir: URL
    ) throws {
        try FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)
        let key = try loadOrCreateLocalKey(in: workingDir)
        let envelope = TunnelStartEnvelope(
            scenarioID: scenarioID,
            singBoxJSON: singBoxJSON,
            runtimeFingerprint: runtimeFingerprint
        )
        let combined = try sealEnvelope(envelope, using: key)
        let envelopeURL = workingDir.appendingPathComponent(envelopeFileName, isDirectory: false)
        try writeAtomically(combined, to: envelopeURL)

        let legacyConfigURL = workingDir.appendingPathComponent(legacyConfigFileName, isDirectory: false)
        let legacyScenarioURL = workingDir.appendingPathComponent(legacyScenarioFileName, isDirectory: false)
        try? FileManager.default.removeItem(at: legacyConfigURL)
        try? FileManager.default.removeItem(at: legacyScenarioURL)
    }

    private static func localKeyURL(for workingDir: URL) -> URL {
        workingDir
            .deletingLastPathComponent()
            .appendingPathComponent(localKeyFileName, isDirectory: false)
    }

    private static func loadOrCreateLocalKey(in workingDir: URL) throws -> SymmetricKey {
        let keyURL = localKeyURL(for: workingDir)
        if FileManager.default.fileExists(atPath: keyURL.path),
           let existing = try? Data(contentsOf: keyURL),
           existing.count == 32 {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: keyURL.path
            )
            return SymmetricKey(data: existing)
        }

        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        try writeAtomically(keyData, to: keyURL)
        return key
    }

    private static func sealEnvelope(_ envelope: TunnelStartEnvelope, using key: SymmetricKey) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(envelope)
        let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: envelopeAAD)
        guard let combined = sealed.combined else {
            throw TunnelEnvelopeError.sealedPayloadUnavailable
        }
        return combined
    }

    private static func openEnvelope(from combined: Data, using key: SymmetricKey) throws -> TunnelStartEnvelope {
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.SealedBox(combined: combined)
        } catch {
            throw TunnelEnvelopeError.invalidEnvelope(error.localizedDescription)
        }
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(sealedBox, using: key, authenticating: envelopeAAD)
        } catch {
            throw TunnelEnvelopeError.invalidEnvelope("认证标签校验失败 (\(error.localizedDescription))")
        }
        do {
            return try JSONDecoder().decode(TunnelStartEnvelope.self, from: plaintext)
        } catch {
            throw TunnelEnvelopeError.invalidEnvelope("JSON 解析失败 (\(error.localizedDescription))")
        }
    }

    private static func readBoundedData(at fileURL: URL) throws -> Data {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let fileSize = (attrs[.size] as? NSNumber)?.intValue,
           fileSize > maxEnvelopeBytes {
            throw TunnelEnvelopeError.payloadTooLarge(fileSize)
        }
        let data = try Data(contentsOf: fileURL)
        if data.count > maxEnvelopeBytes {
            throw TunnelEnvelopeError.payloadTooLarge(data.count)
        }
        return data
    }

    private static func writeAtomically(_ data: Data, to destination: URL) throws {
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

    private static func cleanupStaleTempFiles(in directory: URL, targetName: String) {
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

    // MARK: - Keychain Backing for Shared Envelope

    private static func loadOrCreateSharedKeychainKey() throws -> SymmetricKey {
        keychainLock.lock()
        defer { keychainLock.unlock() }

        if let existing = try loadExistingSharedKeychainKeyUnlocked() {
            return existing
        }

        let newKey = SymmetricKey(size: .bits256)
        let keyData = newKey.withUnsafeBytes { Data($0) }
        try saveSharedKeychainKeyDataUnlocked(keyData)
        return newKey
    }

    private static func loadExistingSharedKeychainKey() throws -> SymmetricKey? {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        return try loadExistingSharedKeychainKeyUnlocked()
    }

    private static func loadExistingSharedKeychainKeyUnlocked() throws -> SymmetricKey? {
        let service = BuildIdentity.tunnelEnvelopeKeychainService
        let account = BuildIdentity.tunnelEnvelopeKeychainAccount

        var query = keychainBaseQuery(service: service, account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        #if targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            guard let fallbackData = try simulatorFallbackLoadKey(service: service, account: account) else {
                return nil
            }
            guard fallbackData.count == 32 else {
                throw TunnelEnvelopeError.invalidKeyLength
            }
            return SymmetricKey(data: fallbackData)
        }
        #endif
        guard status == errSecSuccess else {
            throw TunnelEnvelopeError.keychainError(status, operation: "读取")
        }
        guard let data = result as? Data, data.count == 32 else {
            throw TunnelEnvelopeError.invalidKeyLength
        }
        return SymmetricKey(data: data)
    }

    private static func saveSharedKeychainKeyDataUnlocked(_ data: Data) throws {
        let service = BuildIdentity.tunnelEnvelopeKeychainService
        let account = BuildIdentity.tunnelEnvelopeKeychainAccount
        let query = keychainBaseQuery(service: service, account: account)

        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        #if targetEnvironment(simulator)
        if updateStatus == errSecMissingEntitlement {
            try simulatorFallbackSaveKey(data, service: service, account: account)
            return
        }
        #endif

        guard updateStatus == errSecItemNotFound else {
            throw TunnelEnvelopeError.keychainError(updateStatus, operation: "更新")
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        #if targetEnvironment(simulator)
        if addStatus == errSecMissingEntitlement {
            try simulatorFallbackSaveKey(data, service: service, account: account)
            return
        }
        #endif
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            if retryStatus == errSecSuccess {
                return
            }
            throw TunnelEnvelopeError.keychainError(retryStatus, operation: "更新")
        }
        throw TunnelEnvelopeError.keychainError(addStatus, operation: "写入")
    }

    private static func keychainBaseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    #if targetEnvironment(simulator)
    private static func simulatorFallbackKeyURL(service: String, account: String) -> URL {
        let safeName = "\(service)--\(account)".replacingOccurrences(of: "/", with: "_")
        return BuildIdentity.sharedRootDirectory
            .appendingPathComponent(".sim-keychain", isDirectory: true)
            .appendingPathComponent(safeName, isDirectory: false)
    }

    private static func simulatorFallbackLoadKey(service: String, account: String) throws -> Data? {
        let url = simulatorFallbackKeyURL(service: service, account: account)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    private static func simulatorFallbackSaveKey(_ data: Data, service: String, account: String) throws {
        let url = simulatorFallbackKeyURL(service: service, account: account)
        try writeAtomically(data, to: url)
    }
    #endif
}
