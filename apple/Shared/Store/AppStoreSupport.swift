import Foundation

// MARK: - Bootstrap Failure

/// Why the configuration library could not be brought up at launch.
public enum BootstrapFailureKind: String, Sendable, Hashable {
    /// A legacy vault was found but could not be read, decrypted or converted.
    case legacyMigration
    /// The current library file exists but cannot be read, decrypted or decoded.
    case libraryUnreadable
    /// The keychain (library key or credential blob) could not be read. Often transient.
    case credentialsUnreadable
    /// Anything else (file lock, disk, unexpected errors). Treated as possibly transient.
    case other
}

public struct BootstrapFailure: Sendable, Hashable {
    public let kind: BootstrapFailureKind
    /// Original error text, unmodified.
    public let message: String

    public init(kind: BootstrapFailureKind, message: String) {
        self.kind = kind
        self.message = message
    }

    /// Short headline for the failure screen.
    public var title: String {
        switch kind {
        case .legacyMigration:
            return "旧版配置库迁移失败"
        case .libraryUnreadable:
            return "配置库无法读取"
        case .credentialsUnreadable:
            return "无法读取钥匙串中的凭据"
        case .other:
            return "配置库加载失败"
        }
    }

    /// `AppStore.retryBootstrap()` is always available.
    public var canRetry: Bool { true }

    /// `AppStore.skipLegacyMigrationAndStartFresh()` applies.
    public var canSkipLegacyMigration: Bool { kind == .legacyMigration }

    /// `AppStore.backupUnreadableLibraryAndReset()` applies.
    public var canBackupAndReset: Bool { kind == .libraryUnreadable }

    /// Failures that may clear up on their own (locked keychain, busy disk). Only these are retried
    /// automatically when the host becomes active; deterministic failures wait for the user.
    public var isPossiblyTransient: Bool {
        kind == .credentialsUnreadable || kind == .other
    }

    public var recoveryHint: String {
        switch kind {
        case .legacyMigration:
            return "可以重试，或跳过旧库迁移用全新的配置库开始（旧库文件不会被改动）。"
        case .libraryUnreadable:
            return "可以重试，或把无法读取的配置库备份后重置为全新配置库。"
        case .credentialsUnreadable:
            return "请确认钥匙串已解锁并允许访问后重试。为避免覆盖钥匙串中的现有凭据，不会用空凭据继续。"
        case .other:
            return "请稍后重试。"
        }
    }

    static func classify(_ error: Error, whileLoadingCredentials: Bool) -> BootstrapFailure {
        let message = error.localizedDescription
        if whileLoadingCredentials {
            return BootstrapFailure(kind: .credentialsUnreadable, message: message)
        }
        if let storeError = error as? LibraryStoreError {
            switch storeError {
            case .legacyKeyMissing, .legacyMigrationFailed:
                return BootstrapFailure(kind: .legacyMigration, message: message)
            case .corruptedVault, .missingEncryptionKey, .invalidKeyLength:
                return BootstrapFailure(kind: .libraryUnreadable, message: message)
            case .lockFailed, .externalModificationDetected:
                return BootstrapFailure(kind: .other, message: message)
            }
        }
        if error is SecretStoreError {
            return BootstrapFailure(kind: .credentialsUnreadable, message: message)
        }
        return BootstrapFailure(kind: .other, message: message)
    }
}

// MARK: - Store Errors

public enum AppStoreError: Error, LocalizedError, Sendable, Hashable {
    /// The library never finished loading, so there is nothing meaningful to connect with.
    case libraryNotLoaded(String?)
    /// A connect request (running or queued) was cancelled because `disconnect()` was called after it.
    case connectCancelledByDisconnect
    /// A "create" entry point was given an ID that already belongs to another object.
    case objectIDConflict(kind: XDialObjectKind, id: String, existing: String)
    /// The chosen Tailscale exit node cannot be expressed as an engine configuration value.
    case tailscaleExitNodeUnresolvable(String)
    /// A recovery action was requested that does not match the current bootstrap failure.
    case recoveryNotApplicable(String)
    /// A secret was handed in under a credential reference none of the line's `*_ref` fields uses.
    case lineCredentialNotReferenced(lineID: String, reference: String)
    /// A delete was rejected because other objects still reference what would go away. The impact
    /// says by whom, and `requiresForce` whether a forced delete is available.
    case deletionBlocked(DeletionImpact)
    /// Writing the credentials to the keychain failed after the library file had been written, and
    /// the file could not be rolled back either. The store now mirrors what is really persisted: the
    /// new library together with the previous credentials.
    case credentialSaveFailedLibraryNotRolledBack(credentialError: String, rollbackError: String)

    public var errorDescription: String? {
        switch self {
        case .libraryNotLoaded(let detail):
            if let detail, !detail.isEmpty {
                return "配置库尚未加载成功，无法连接：\(detail)"
            }
            return "配置库尚未加载成功，无法连接"
        case .connectCancelledByDisconnect:
            return "连接请求已被随后的断开操作取消"
        case .objectIDConflict(let kind, let id, let existing):
            return "\(kind.displayName) ID「\(id)」已被\(existing)占用，请换一个 ID"
        case .tailscaleExitNodeUnresolvable(let detail):
            return detail
        case .recoveryNotApplicable(let detail):
            return detail
        case .lineCredentialNotReferenced(let lineID, let reference):
            return "线路「\(lineID)」没有引用凭据「\(reference)」，已拒绝保存"
        case .deletionBlocked(let impact):
            return impact.blockedMessage ?? "无法删除：仍被其它配置引用"
        case .credentialSaveFailedLibraryNotRolledBack(let credentialError, let rollbackError):
            return "凭据写入钥匙串失败（\(credentialError)），且配置库未能回滚（\(rollbackError)）；"
                + "配置库已保存，但本次修改的凭据没有保存，请重新填写相关密码后再保存"
        }
    }

    /// The impact of a delete that was rejected because the object is still referenced; `nil` for any
    /// other error. Host UIs use it to offer "force delete" (when `requiresForce`) or to list what
    /// has to be detached first, without matching on message text.
    public static func blockedDeletionImpact(from error: Error) -> DeletionImpact? {
        if let storeError = error as? AppStoreError, case .deletionBlocked(let impact) = storeError {
            return impact
        }
        return nil
    }

    /// True when `error` is a delete rejected for references that a forced delete would resolve.
    public static func isDeletionRequiringForce(_ error: Error) -> Bool {
        blockedDeletionImpact(from: error)?.requiresForce ?? false
    }

    /// True for outcomes the user caused on purpose (a later disconnect, task cancellation). Host UIs
    /// can use this to avoid showing such an outcome as an error.
    public static func isUserCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let storeError = error as? AppStoreError, case .connectCancelledByDisconnect = storeError {
            return true
        }
        return false
    }
}

// MARK: - Warnings

/// Complete warning list of one subscription import / refresh, for a "show all" view.
public struct SubscriptionWarningReport: Sendable, Hashable {
    public enum Operation: String, Sendable, Hashable {
        case imported
        case refreshed
        case autoUpdated
    }

    public var sourceID: String
    public var sourceName: String
    public var operation: Operation
    public var warnings: [String]

    public init(sourceID: String, sourceName: String, operation: Operation, warnings: [String]) {
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.operation = operation
        self.warnings = warnings
    }

    /// Short form used in notices: the first two warnings plus the total when there are more.
    public var summary: String? {
        WarningListFormatter.summary(warnings)
    }
}

public enum WarningListFormatter {
    /// First two warnings, plus "等共 N 条警告" when more were produced. `nil` when there are none.
    public static func summary(_ warnings: [String], previewCount: Int = 2) -> String? {
        guard !warnings.isEmpty else {
            return nil
        }
        let preview = warnings.prefix(max(1, previewCount)).joined(separator: "；")
        if warnings.count > previewCount {
            return "\(preview) 等共 \(warnings.count) 条警告"
        }
        return preview
    }
}

// MARK: - Compiled Configuration Comparison

enum CompiledConfigComparator {
    /// Whether two compiled sing-box documents are identical once the `exit_node` of the given
    /// Tailscale endpoint is ignored. A runtime exit-node switch is only equivalent to a reload when
    /// nothing else (DNS resolver acceptance, LAN bypass routes, ...) changed with it.
    static func differOnlyInTailscaleExitNode(
        _ lhsJSON: String,
        _ rhsJSON: String,
        endpointTag: String
    ) -> Bool {
        guard let lhs = normalized(lhsJSON, endpointTag: endpointTag),
              let rhs = normalized(rhsJSON, endpointTag: endpointTag) else {
            return false
        }
        return lhs.isEqual(rhs)
    }

    /// Whether two compiled documents are identical once the `default` member of the given selector
    /// outbound is ignored, i.e. whether picking another member at runtime equals a reload.
    static func differOnlyInSelectorDefault(
        _ lhsJSON: String,
        _ rhsJSON: String,
        selectorTag: String
    ) -> Bool {
        guard let lhs = normalized(lhsJSON, selectorTag: selectorTag),
              let rhs = normalized(rhsJSON, selectorTag: selectorTag) else {
            return false
        }
        return lhs.isEqual(rhs)
    }

    private static func normalized(_ json: String, selectorTag: String) -> NSDictionary? {
        guard let data = json.data(using: .utf8),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let outbounds = root["outbounds"] as? [[String: Any]] {
            root["outbounds"] = outbounds.map { outbound -> [String: Any] in
                guard (outbound["tag"] as? String) == selectorTag else {
                    return outbound
                }
                var stripped = outbound
                stripped.removeValue(forKey: "default")
                return stripped
            }
        }
        return root as NSDictionary
    }

    private static func normalized(_ json: String, endpointTag: String) -> NSDictionary? {
        guard let data = json.data(using: .utf8),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let endpoints = root["endpoints"] as? [[String: Any]] {
            root["endpoints"] = endpoints.map { endpoint -> [String: Any] in
                guard (endpoint["tag"] as? String) == endpointTag else {
                    return endpoint
                }
                var stripped = endpoint
                stripped.removeValue(forKey: "exit_node")
                return stripped
            }
        }
        return root as NSDictionary
    }
}

// MARK: - Post-import activation

public extension XDialLibrary {
    /// Only the untouched built-in scenario exists: `default`, without rules, exiting direct.
    var hasOnlyPristineDefaultScenario: Bool {
        guard scenarios.count == 1, let scenario = scenarios.first else {
            return false
        }
        return scenario.id == "default"
            && scenario.rules.isEmpty
            && scenario.finalLineID == XDialConstants.lineDirect
    }

    /// Makes a freshly imported subscription the configuration in use, but ONLY for a library that
    /// held nothing but the untouched default scenario before the import (`hadOnlyPristineDefaultScenario`,
    /// i.e. a first import). Then the import's own scenario (`<sourceID>-scenario`) becomes active
    /// when it created one; otherwise (lines-only import) the default scenario's exit is pointed at
    /// the source's selector group (else its first group, else its first enabled line).
    ///
    /// In every other case nothing is touched and `nil` is returned: someone who already has
    /// scenarios of their own does not get the selection moved (and, while connected, a "switch
    /// pending" banner) just because another subscription was imported or the same one again.
    /// Returns the scenario that is active afterwards, or `nil` when nothing was changed.
    @discardableResult
    mutating func activateImportedSubscription(
        sourceID: String,
        hadOnlyPristineDefaultScenario: Bool
    ) -> String? {
        guard hadOnlyPristineDefaultScenario else {
            return nil
        }
        let importedScenarioID = Self.ownedScenarioID(forSourceID: sourceID)
        if scenarios.contains(where: { $0.id == importedScenarioID }) {
            settings.activeScenarioID = importedScenarioID
            return importedScenarioID
        }

        let sourceGroups = groups.filter { $0.followSourceID == sourceID }
        let preferredTargetID = (
            sourceGroups.first(where: { $0.mode == XDialConstants.groupModeSelector }) ?? sourceGroups.first
        )?.id ?? lines.first(where: { $0.sourceID == sourceID && $0.isEnabled })?.id

        guard let targetID = preferredTargetID,
              let index = scenarios.firstIndex(where: { $0.id == "default" }) else {
            return nil
        }
        scenarios[index].finalLineID = targetID
        settings.activeScenarioID = scenarios[index].id
        return scenarios[index].id
    }
}
