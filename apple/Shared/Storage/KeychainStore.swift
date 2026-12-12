import Darwin
import Foundation
import Security
#if canImport(LocalAuthentication) && !os(tvOS)
import LocalAuthentication
#endif

public enum SecretStoreError: Error, LocalizedError, Sendable {
    case unexpectedStatus(OSStatus, operation: String)
    case encodingFailed
    case decodingFailed

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status, let operation):
            // For a status it has no words for, the system answers "OSStatus <n>": the code is enough.
            guard let message = SecCopyErrorMessageString(status, nil) as String?, !message.hasPrefix("OSStatus") else {
                return "钥匙串\(operation)失败（错误码 \(status)）"
            }
            return "钥匙串\(operation)失败：\(message) (\(status))"
        case .encodingFailed:
            return "凭据编码失败"
        case .decodingFailed:
            return "凭据解码失败"
        }
    }
}

public protocol SecretStoring: Sendable {
    func loadSecretData(service: String, account: String, accessGroup: String?) throws -> Data?
    func saveSecretData(_ data: Data, service: String, account: String, accessGroup: String?) throws
    func deleteSecret(service: String, account: String, accessGroup: String?) throws

    func loadCredentials() throws -> [String: String]
    func saveCredentials(_ credentials: [String: String]) throws
    func setCredential(_ secret: String?, forRef ref: String) throws
}

public extension SecretStoring {
    func loadCredentials() throws -> [String: String] {
        guard let data = try loadSecretData(
            service: BuildIdentity.credentialKeychainService,
            account: BuildIdentity.credentialKeychainAccount,
            accessGroup: KeychainStore.defaultAccessGroup
        ) else {
            return [:]
        }
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            throw SecretStoreError.decodingFailed
        }
    }

    func saveCredentials(_ credentials: [String: String]) throws {
        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            data = try encoder.encode(credentials)
        } catch {
            throw SecretStoreError.encodingFailed
        }
        try saveSecretData(
            data,
            service: BuildIdentity.credentialKeychainService,
            account: BuildIdentity.credentialKeychainAccount,
            accessGroup: KeychainStore.defaultAccessGroup
        )
    }

    func credential(forRef ref: String) throws -> String? {
        let all = try loadCredentials()
        return all[ref]
    }

    func setCredential(_ secret: String?, forRef ref: String) throws {
        var all = try loadCredentials()
        if let secret, !secret.isEmpty {
            all[ref] = secret
        } else {
            all.removeValue(forKey: ref)
        }
        try saveCredentials(all)
    }
}

/// Keychain-backed secret storage supporting macOS login keychain and iOS/tvOS shared keychain-access-groups.
public final class KeychainStore: SecretStoring, Sendable {
    /// Both host and tunnel targets place their shared keychain-access-group first in Entitlements,
    /// so nil automatically selects that shared group on signed iOS/tvOS devices without hardcoding TeamID.
    public static var defaultAccessGroup: String? {
        nil
    }

    private static let mutationLock = NSLock()

    private let accessGroup: String?

    public init(accessGroup: String? = KeychainStore.defaultAccessGroup) {
        self.accessGroup = accessGroup
    }

    public func loadSecretData(service: String, account: String, accessGroup: String? = nil) throws -> Data? {
        try loadSecretData(
            service: service,
            account: account,
            accessGroup: accessGroup,
            allowAuthenticationUI: true
        )
    }

    public func loadSecretDataNonInteractive(service: String, account: String, accessGroup: String? = nil) throws -> Data? {
        try loadSecretData(
            service: service,
            account: account,
            accessGroup: accessGroup,
            allowAuthenticationUI: false
        )
    }

    public func saveCredentials(_ credentials: [String: String]) throws {
        let data = try encodeCredentials(credentials)
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        try saveSecretDataUnlocked(
            data,
            service: BuildIdentity.credentialKeychainService,
            account: BuildIdentity.credentialKeychainAccount,
            accessGroup: KeychainStore.defaultAccessGroup
        )
    }

    public func setCredential(_ secret: String?, forRef ref: String) throws {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }

        var all = try loadCredentials()
        if let secret, !secret.isEmpty {
            all[ref] = secret
        } else {
            all.removeValue(forKey: ref)
        }
        let data = try encodeCredentials(all)
        try saveSecretDataUnlocked(
            data,
            service: BuildIdentity.credentialKeychainService,
            account: BuildIdentity.credentialKeychainAccount,
            accessGroup: KeychainStore.defaultAccessGroup
        )
    }

    public func saveSecretData(_ data: Data, service: String, account: String, accessGroup: String? = nil) throws {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        try saveSecretDataUnlocked(data, service: service, account: account, accessGroup: accessGroup)
    }

    public func deleteSecret(service: String, account: String, accessGroup: String? = nil) throws {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        try deleteSecretUnlocked(service: service, account: account, accessGroup: accessGroup)
    }

    private func loadSecretData(
        service: String,
        account: String,
        accessGroup: String?,
        allowAuthenticationUI: Bool
    ) throws -> Data? {
        var query = baseQuery(service: service, account: account, accessGroup: accessGroup ?? self.accessGroup)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if !allowAuthenticationUI {
            #if canImport(LocalAuthentication) && !os(tvOS)
            let authContext = LAContext()
            authContext.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = authContext
            #endif
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        #if targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            return try simulatorFallbackLoad(service: service, account: account)
        }
        #endif
        guard status == errSecSuccess else {
            throw SecretStoreError.unexpectedStatus(status, operation: "读取")
        }
        guard let data = result as? Data else {
            throw SecretStoreError.decodingFailed
        }
        return data
    }

    private func saveSecretDataUnlocked(_ data: Data, service: String, account: String, accessGroup: String?) throws {
        let effectiveGroup = accessGroup ?? self.accessGroup
        let query = baseQuery(service: service, account: account, accessGroup: effectiveGroup)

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
            try simulatorFallbackSave(data, service: service, account: account)
            return
        }
        #endif

        guard updateStatus == errSecItemNotFound else {
            throw SecretStoreError.unexpectedStatus(updateStatus, operation: "更新")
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
            try simulatorFallbackSave(data, service: service, account: account)
            return
        }
        #endif
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            if retryStatus == errSecSuccess {
                return
            }
            throw SecretStoreError.unexpectedStatus(retryStatus, operation: "更新")
        }
        throw SecretStoreError.unexpectedStatus(addStatus, operation: "写入")
    }

    private func deleteSecretUnlocked(service: String, account: String, accessGroup: String?) throws {
        let query = baseQuery(service: service, account: account, accessGroup: accessGroup ?? self.accessGroup)
        let status = SecItemDelete(query as CFDictionary)
        #if targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            simulatorFallbackDelete(service: service, account: account)
            return
        }
        #endif
        if status == errSecItemNotFound || status == errSecSuccess {
            return
        }
        throw SecretStoreError.unexpectedStatus(status, operation: "删除")
    }

    private func encodeCredentials(_ credentials: [String: String]) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(credentials)
        } catch {
            throw SecretStoreError.encodingFailed
        }
    }

    #if targetEnvironment(simulator)
    private func simulatorFallbackFileURL(service: String, account: String) -> URL {
        let safeName = "\(service)--\(account)".replacingOccurrences(of: "/", with: "_")
        return BuildIdentity.sharedRootDirectory
            .appendingPathComponent(".sim-keychain", isDirectory: true)
            .appendingPathComponent(safeName, isDirectory: false)
    }

    private func simulatorFallbackLoad(service: String, account: String) throws -> Data? {
        let url = simulatorFallbackFileURL(service: service, account: account)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    private func simulatorFallbackSave(_ data: Data, service: String, account: String) throws {
        let destination = simulatorFallbackFileURL(service: service, account: account)
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.cleanupStaleTempFiles(in: directory, targetName: destination.lastPathComponent)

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

    private func simulatorFallbackDelete(service: String, account: String) {
        let url = simulatorFallbackFileURL(service: service, account: account)
        try? FileManager.default.removeItem(at: url)
    }
    #endif

    private func baseQuery(service: String, account: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}

/// Thread-safe in-memory secret store for unit testing without touching the host Keychain.
public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
        let accessGroup: String
    }

    private let lock = NSLock()
    private var storage: [Key: Data] = [:]

    public init(initialCredentials: [String: String] = [:], rawEntries: [(service: String, account: String, accessGroup: String?, data: Data)] = []) {
        for entry in rawEntries {
            let key = Key(service: entry.service, account: entry.account, accessGroup: entry.accessGroup ?? "")
            storage[key] = entry.data
        }
        if !initialCredentials.isEmpty {
            try? saveCredentials(initialCredentials)
        }
    }

    public func loadSecretData(service: String, account: String, accessGroup: String?) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return loadSecretDataUnlocked(service: service, account: account, accessGroup: accessGroup)
    }

    public func saveSecretData(_ data: Data, service: String, account: String, accessGroup: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[Key(service: service, account: account, accessGroup: accessGroup ?? "")] = data
    }

    public func deleteSecret(service: String, account: String, accessGroup: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: Key(service: service, account: account, accessGroup: accessGroup ?? ""))
    }

    public func setCredential(_ secret: String?, forRef ref: String) throws {
        lock.lock()
        defer { lock.unlock() }

        var all: [String: String] = [:]
        if let data = loadSecretDataUnlocked(
            service: BuildIdentity.credentialKeychainService,
            account: BuildIdentity.credentialKeychainAccount,
            accessGroup: KeychainStore.defaultAccessGroup
        ) {
            do {
                all = try JSONDecoder().decode([String: String].self, from: data)
            } catch {
                throw SecretStoreError.decodingFailed
            }
        }
        if let secret, !secret.isEmpty {
            all[ref] = secret
        } else {
            all.removeValue(forKey: ref)
        }
        let encoded: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoded = try encoder.encode(all)
        } catch {
            throw SecretStoreError.encodingFailed
        }
        storage[Key(
            service: BuildIdentity.credentialKeychainService,
            account: BuildIdentity.credentialKeychainAccount,
            accessGroup: KeychainStore.defaultAccessGroup ?? ""
        )] = encoded
    }

    private func loadSecretDataUnlocked(service: String, account: String, accessGroup: String?) -> Data? {
        if let exact = storage[Key(service: service, account: account, accessGroup: accessGroup ?? "")] {
            return exact
        }
        // Match fallback when caller does not specify accessGroup
        if accessGroup == nil {
            return storage.first(where: { $0.key.service == service && $0.key.account == account })?.value
        }
        return nil
    }
}
