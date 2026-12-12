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
    /// The error's own text, shown as the reason. A system error that only names its type and
    /// code is put in words (`SystemErrorText`); its original text is in the system log.
    public let message: String
    /// The credential blob exists in the keychain but its contents cannot be decoded. Unlike a
    /// keychain that cannot be read right now (locked, access not granted yet), this never clears
    /// up by itself.
    public let isCredentialDataCorrupt: Bool

    public init(kind: BootstrapFailureKind, message: String, isCredentialDataCorrupt: Bool = false) {
        self.kind = kind
        self.message = message
        self.isCredentialDataCorrupt = isCredentialDataCorrupt
    }

    /// Short headline for the failure screen.
    public var title: String {
        switch kind {
        case .legacyMigration:
            return "旧版配置库迁移失败"
        case .libraryUnreadable:
            return "配置库无法读取"
        case .credentialsUnreadable:
            return isCredentialDataCorrupt ? "钥匙串中的凭据数据已损坏" : "无法读取钥匙串中的凭据"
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

    /// `AppStore.resetUnreadableCredentials()` applies: the saved passwords and keys cannot be
    /// decoded and never will be. The library (lines, scenarios, rules) is not affected; resetting
    /// keeps a copy of the unreadable data and only means entering those secrets again.
    public var canResetCredentials: Bool { kind == .credentialsUnreadable && isCredentialDataCorrupt }

    /// Failures that may clear up on their own (locked keychain, busy disk). Only these are retried
    /// automatically when the host becomes active; deterministic failures wait for the user.
    public var isPossiblyTransient: Bool {
        (kind == .credentialsUnreadable && !isCredentialDataCorrupt) || kind == .other
    }

    public var recoveryHint: String {
        switch kind {
        case .legacyMigration:
            return "可以重试，或跳过旧库迁移用全新的配置库开始（旧库文件不会被改动）。"
        case .libraryUnreadable:
            return "可以重试，或把无法读取的配置库备份后重置为全新配置库。"
        case .credentialsUnreadable:
            if isCredentialDataCorrupt {
                return "保存的密码和密钥数据已损坏，重试也读不出来。可以重置凭据后继续使用："
                    + "线路、场景和规则都会保留，损坏的原始数据会另存一份，之后只需要给用到密码的线路重新填写。"
            }
            return Self.keychainUnavailableHint
        case .other:
            return "请稍后重试。"
        }
    }

    /// What to do about a keychain that cannot be read right now, in the terms of the platform.
    static var keychainUnavailableHint: String {
        let keepsExisting = "为避免覆盖钥匙串中的现有凭据，不会用空凭据继续。"
        #if os(macOS)
        return "请确认登录钥匙串已解锁，并在系统询问时允许 XDial 访问，然后重试。" + keepsExisting
        #elseif os(tvOS)
        return "Apple TV 刚启动时钥匙串可能还不可用，请稍等片刻后重试；仍然不行请重启 Apple TV。" + keepsExisting
        #else
        return "设备重启后要先解锁一次才能读取钥匙串，请解锁设备后重试。" + keepsExisting
        #endif
    }

    static func classify(_ error: Error, whileLoadingCredentials: Bool) -> BootstrapFailure {
        // A system error that only spells out its type and code ("CryptoKit.CryptoKitError 错误 2")
        // reads as a sentence; the original goes to the system log.
        let message = SystemErrorText.describe(error)
        if whileLoadingCredentials {
            // The keychain answered and handed over the blob; it is its content that cannot be
            // decoded. Everything else (locked, denied, I/O) may work on the next try.
            var isCorrupt = false
            if let secretError = error as? SecretStoreError, case .decodingFailed = secretError {
                isCorrupt = true
            }
            return BootstrapFailure(kind: .credentialsUnreadable, message: message, isCredentialDataCorrupt: isCorrupt)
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
        case .lineCredentialNotReferenced:
            // The line ID and the reference name stay out of the sentence (the case carries them).
            return "要保存的密码或密钥不属于这条线路，已拒绝保存"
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

/// Complete warning list of one source's subscription import / refresh (with the once-only warnings
/// of its earlier automatic updates not dismissed yet: `SubscriptionWarningBoard`), for a "show all"
/// view.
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

/// The subscription warnings not dismissed yet: one report per source, newest first
/// (`AppStore.subscriptionWarningReports`). In memory only.
///
/// Many warnings are said ONCE: what a merge cleaned up (a scenario's exit moved to direct, a rule's
/// exit changed, a front proxy taken off, a group's selection moved) is in that run's warnings and
/// nowhere else, unlike the source's import warnings (`XDialSource.importWarnings`: skipped nodes,
/// nodes the engine refused…), which every import / refresh of the source reports again while they
/// hold. So one source's run never replaces or clears another source's report, and an automatic
/// update keeps the once-only warnings of the source's earlier report until they are dismissed.
struct SubscriptionWarningBoard: Sendable, Hashable {
    private(set) var reports: [SubscriptionWarningReport] = []

    /// An import / refresh of `sourceID` reported `warnings` (the core's list, in its order):
    /// - by hand (`.imported`, `.refreshed`): the source's report becomes this run's, in front, or
    ///   goes when the run reported none; the user just did this, the banner shows its result;
    /// - automatic (`.autoUpdated`): the warnings of the source's earlier report that were once-only
    ///   (not among `importWarningsBefore`, the source's import warnings before this update, which
    ///   this run reports again where they still hold) and that this run does not repeat stay, ahead
    ///   of this run's. With new warnings the report moves to the front as an automatic update's;
    ///   without, the earlier report stays where it is, keeping only those once-only warnings.
    mutating func record(
        _ warnings: [String],
        sourceID: String,
        sourceName: String,
        operation: SubscriptionWarningReport.Operation,
        importWarningsBefore: [String]
    ) {
        let earlierIndex = reports.firstIndex { $0.sourceID == sourceID }
        var kept: [String] = []
        if operation == .autoUpdated, let earlierIndex {
            let stillReported = Set(warnings)
            let repeatedEveryRun = Set(importWarningsBefore)
            kept = reports[earlierIndex].warnings.filter { !stillReported.contains($0) && !repeatedEveryRun.contains($0) }
        }
        if operation == .autoUpdated, warnings.isEmpty, let earlierIndex {
            if kept.isEmpty {
                reports.remove(at: earlierIndex)
            } else {
                reports[earlierIndex].warnings = kept
            }
            return
        }
        if let earlierIndex {
            reports.remove(at: earlierIndex)
        }
        let combined = kept + warnings
        guard !combined.isEmpty else {
            return
        }
        reports.insert(
            SubscriptionWarningReport(sourceID: sourceID, sourceName: sourceName, operation: operation, warnings: combined),
            at: 0
        )
    }

    /// Dismisses the newest report (the one a single banner shows).
    mutating func dismissNewest() {
        if !reports.isEmpty {
            reports.removeFirst()
        }
    }

    /// Dismisses what `seen` showed: its warnings leave its source's report, which goes once nothing
    /// is left. Warnings an automatic update added meanwhile stay.
    mutating func dismiss(_ seen: SubscriptionWarningReport) {
        guard let index = reports.firstIndex(where: { $0.sourceID == seen.sourceID }) else {
            return
        }
        let seenWarnings = Set(seen.warnings)
        let left = reports[index].warnings.filter { !seenWarnings.contains($0) }
        if left.isEmpty {
            reports.remove(at: index)
        } else {
            reports[index].warnings = left
        }
    }

    mutating func dismiss(sourceID: String) {
        reports.removeAll { $0.sourceID == sourceID }
    }

    mutating func dismissAll() {
        reports.removeAll()
    }
}

/// What a subscription import / refresh did, for information only (`AppStore.lastSubscriptionNotes`).
/// Not warnings: nothing here needs the user's attention.
public struct SubscriptionNotesReport: Sendable, Hashable {
    public var sourceID: String
    public var sourceName: String
    public var operation: SubscriptionWarningReport.Operation
    public var notes: [String]

    public init(sourceID: String, sourceName: String, operation: SubscriptionWarningReport.Operation, notes: [String]) {
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.operation = operation
        self.notes = notes
    }
}

public enum WarningListFormatter {
    /// "；另有 M 条提示" for the notes of an import / refresh (never counted with the warnings). Empty
    /// when there are none. The store's own completion notices no longer use it (they tell the
    /// result only, the notes have a banner of their own); kept for hosts that word notes this way.
    public static func notesSuffix(_ notes: [String]) -> String {
        notes.isEmpty ? "" : "；另有 \(notes.count) 条提示"
    }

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

    /// Whether two compiled documents are identical once everything a live switch changes is ignored:
    /// the `default` member of the given selectors and the `exit_node` of the given Tailscale
    /// endpoints. Several live switches made one after the other are judged together this way.
    static func differOnlyInLiveSwitches(
        _ lhsJSON: String,
        _ rhsJSON: String,
        selectorTags: Set<String>,
        tailscaleEndpointTags: Set<String>
    ) -> Bool {
        func normalized(_ json: String) -> NSDictionary? {
            guard let data = json.data(using: .utf8),
                  var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return nil
            }
            if let outbounds = root["outbounds"] as? [[String: Any]] {
                root["outbounds"] = outbounds.map { outbound -> [String: Any] in
                    guard let tag = outbound["tag"] as? String, selectorTags.contains(tag) else {
                        return outbound
                    }
                    var stripped = outbound
                    stripped.removeValue(forKey: "default")
                    return stripped
                }
            }
            if let endpoints = root["endpoints"] as? [[String: Any]] {
                root["endpoints"] = endpoints.map { endpoint -> [String: Any] in
                    guard let tag = endpoint["tag"] as? String, tailscaleEndpointTags.contains(tag) else {
                        return endpoint
                    }
                    var stripped = endpoint
                    stripped.removeValue(forKey: "exit_node")
                    return stripped
                }
            }
            return root as NSDictionary
        }
        guard let lhs = normalized(lhsJSON), let rhs = normalized(rhsJSON) else {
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
    /// Only the untouched built-in scenario exists: `default`, still named as built in ("默认直连"),
    /// without rules, exiting direct. A default scenario the user touched in any of these (renamed it,
    /// gave it rules or another exit) is the user's own: imports never change it on their behalf.
    var hasOnlyPristineDefaultScenario: Bool {
        guard scenarios.count == 1, let scenario = scenarios.first else {
            return false
        }
        let builtIn = XDialLibrary.defaultLibrary().scenarios[0]
        return scenario.id == builtIn.id
            && scenario.name == builtIn.name
            && scenario.rules.isEmpty
            && scenario.finalLineID == XDialConstants.lineDirect
    }

    /// Makes a freshly imported subscription the configuration in use, but ONLY for a library that
    /// held nothing but the untouched default scenario before the import (`hadOnlyPristineDefaultScenario`,
    /// i.e. a first import). Then the import's own scenario becomes active when it created one:
    /// `importedScenarioID` (the `scenario_id` the bridge returned) when given, else the one found by
    /// `ownedScenario(forSourceID:)`. Otherwise (lines-only import) the default scenario's fallback
    /// exit is pointed at the source's selector group (else its first group, else its first enabled
    /// line), and the scenario takes the source's name: it now is the source's scenario, as a full
    /// import's own scenario would be, and keeping "默认直连" would say the opposite of what it does.
    ///
    /// In every other case nothing is touched and `nil` is returned: someone who already has
    /// scenarios of their own does not get the selection moved (and, while connected, a "switch
    /// pending" banner) just because another subscription was imported or the same one again.
    /// Returns the scenario that is active afterwards, or `nil` when nothing was changed.
    @discardableResult
    mutating func activateImportedSubscription(
        sourceID: String,
        hadOnlyPristineDefaultScenario: Bool,
        importedScenarioID: String? = nil
    ) -> String? {
        guard hadOnlyPristineDefaultScenario else {
            return nil
        }
        let reportedScenario = importedScenarioID.flatMap { id in scenarios.first(where: { $0.id == id }) }
        if let scenario = reportedScenario ?? ownedScenario(forSourceID: sourceID) {
            settings.activeScenarioID = scenario.id
            return scenario.id
        }

        let sourceGroups = groupsOwned(bySourceID: sourceID)
        let preferredTargetID = (
            sourceGroups.first(where: { $0.mode == XDialConstants.groupModeSelector }) ?? sourceGroups.first
        )?.id ?? lines.first(where: { $0.sourceID == sourceID && $0.isEnabled })?.id

        guard let targetID = preferredTargetID,
              let index = scenarios.firstIndex(where: { $0.id == "default" }) else {
            return nil
        }
        scenarios[index].finalLineID = targetID
        if let sourceName = sources.first(where: { $0.id == sourceID })?.name
            .trimmingCharacters(in: .whitespacesAndNewlines), !sourceName.isEmpty {
            scenarios[index].name = sourceName
        }
        settings.activeScenarioID = scenarios[index].id
        return scenarios[index].id
    }
}
