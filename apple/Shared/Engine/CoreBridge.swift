import Foundation
#if canImport(Libbox)
@preconcurrency import Libbox
#endif

public enum CoreBridgeError: Error, LocalizedError, Sendable {
    case libboxUnavailable
    case encodingFailed(String)
    case decodingFailed(String)
    case coreFailure(String)
    /// The core rejected the library. `readable` is what to show (positions and IDs replaced by
    /// names, one problem per line, see `CoreErrorHumanizer`); `raw` is the core's own text,
    /// unchanged, for logs and bug reports.
    case validationFailed(readable: String, raw: String)

    public var errorDescription: String? {
        switch self {
        case .libboxUnavailable:
            return "当前构建未链接 Libbox.xcframework"
        case .encodingFailed(let detail):
            return "核心参数编码失败：\(detail)"
        case .decodingFailed(let detail):
            return "核心响应解析失败：\(detail)"
        case .coreFailure(let detail):
            return detail
        case .validationFailed(let readable, _):
            return readable
        }
    }

    /// The core's own error text where there is one, untouched by `CoreErrorHumanizer`.
    public var rawCoreMessage: String? {
        switch self {
        case .coreFailure(let detail):
            return detail
        case .validationFailed(_, let raw):
            return raw
        case .libboxUnavailable, .encodingFailed, .decodingFailed:
            return nil
        }
    }

    /// The error for a core message about `library`: readable when the core addressed things by
    /// position or by ID, the plain message otherwise.
    public static func describing(_ rawMessage: String, library: XDialLibrary) -> CoreBridgeError {
        if let readable = CoreErrorHumanizer.humanize(rawMessage, library: library) {
            return .validationFailed(readable: readable, raw: rawMessage)
        }
        return .coreFailure(rawMessage)
    }
}

/// Abstraction over Go `xdialbox` / `libbox` calls so Swift unit tests can inject mocks
/// without linking `Libbox.xcframework`.
public protocol CoreDriving: Sendable {
    func validateLibrary(_ library: XDialLibrary) throws
    func compileScenario(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        includeLocalPort: Bool
    ) throws -> CompiledScenarioPayload
    func explainTarget(
        _ library: XDialLibrary,
        scenarioID: String,
        target: String
    ) throws -> ExplainReport
    func parseSubscription(
        content: Data,
        sourceID: String,
        sourceName: String,
        sourceURL: String,
        linesOnly: Bool
    ) throws -> SubscriptionImportResult
    func refreshSubscription(
        library: XDialLibrary,
        credentials: [String: String],
        sourceID: String,
        content: Data
    ) throws -> SubscriptionRefreshResult
    func migrateLegacyVault(
        encryptedData: Data,
        keyData: Data
    ) throws -> MigrationSummary

    func migrateLegacySingleProfile(
        profileData: Data,
        vaultData: Data?
    ) throws -> MigrationSummary

    func compileScenarioWithCache(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        includeLocalPort: Bool
    ) throws -> CompiledScenarioPayload

    func compileScenarioWithOptions(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        enableTUN: Bool,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool
    ) throws -> CompiledScenarioPayload

    func computeRuntimeFingerprint(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        includeLocalPort: Bool
    ) throws -> String

    func computeRuntimeFingerprintWithOptions(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        enableTUN: Bool,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool
    ) throws -> String

    func cacheRemoteRuleSet(
        cacheDir: String,
        url: String,
        formatHint: String,
        content: Data,
        maxBytes: Int
    ) throws -> CachedRuleSetMeta

    func importSubscriptionToLibrary(
        library: XDialLibrary,
        credentials: [String: String],
        content: Data,
        sourceName: String,
        sourceURL: String,
        linesOnly: Bool
    ) throws -> SubscriptionImportApplyResult
}

public extension CoreDriving {
    func migrateLegacySingleProfile(
        profileData: Data,
        vaultData: Data?
    ) throws -> MigrationSummary {
        _ = (profileData, vaultData)
        throw CoreBridgeError.libboxUnavailable
    }

    func compileScenario(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool
    ) throws -> CompiledScenarioPayload {
        try compileScenarioWithOptions(
            library,
            credentials: credentials,
            scenarioID: scenarioID,
            workingDir: workingDir,
            ruleSetCacheDir: "",
            enableTUN: true,
            includeLocalPort: includeLocalPort,
            materializeLocalRuleSets: materializeLocalRuleSets
        )
    }

    func compileScenarioWithCache(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        includeLocalPort: Bool
    ) throws -> CompiledScenarioPayload {
        _ = ruleSetCacheDir
        return try compileScenario(
            library,
            credentials: credentials,
            scenarioID: scenarioID,
            workingDir: workingDir,
            includeLocalPort: includeLocalPort
        )
    }

    func compileScenarioWithCache(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool
    ) throws -> CompiledScenarioPayload {
        try compileScenarioWithOptions(
            library,
            credentials: credentials,
            scenarioID: scenarioID,
            workingDir: workingDir,
            ruleSetCacheDir: ruleSetCacheDir,
            enableTUN: true,
            includeLocalPort: includeLocalPort,
            materializeLocalRuleSets: materializeLocalRuleSets
        )
    }

    func compileScenarioWithOptions(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        enableTUN: Bool = true,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool = false
    ) throws -> CompiledScenarioPayload {
        _ = (enableTUN, materializeLocalRuleSets)
        return try compileScenarioWithCache(
            library,
            credentials: credentials,
            scenarioID: scenarioID,
            workingDir: workingDir,
            ruleSetCacheDir: ruleSetCacheDir,
            includeLocalPort: includeLocalPort
        )
    }

    func computeRuntimeFingerprint(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        includeLocalPort: Bool
    ) throws -> String {
        try compileScenarioWithCache(
            library,
            credentials: credentials,
            scenarioID: scenarioID,
            workingDir: workingDir,
            ruleSetCacheDir: ruleSetCacheDir,
            includeLocalPort: includeLocalPort
        ).runtimeFingerprint
    }

    func computeRuntimeFingerprint(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool
    ) throws -> String {
        try computeRuntimeFingerprintWithOptions(
            library,
            credentials: credentials,
            scenarioID: scenarioID,
            workingDir: workingDir,
            ruleSetCacheDir: ruleSetCacheDir,
            enableTUN: true,
            includeLocalPort: includeLocalPort,
            materializeLocalRuleSets: materializeLocalRuleSets
        )
    }

    func computeRuntimeFingerprintWithOptions(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        enableTUN: Bool = true,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool = false
    ) throws -> String {
        _ = (enableTUN, materializeLocalRuleSets)
        return try computeRuntimeFingerprint(
            library,
            credentials: credentials,
            scenarioID: scenarioID,
            workingDir: workingDir,
            ruleSetCacheDir: ruleSetCacheDir,
            includeLocalPort: includeLocalPort
        )
    }

    func cacheRemoteRuleSet(
        cacheDir: String,
        url: String,
        formatHint: String,
        content: Data,
        maxBytes: Int
    ) throws -> CachedRuleSetMeta {
        _ = (cacheDir, maxBytes)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            throw CoreBridgeError.coreFailure("远程规则集 URL 不能为空")
        }
        guard !content.isEmpty else {
            throw CoreBridgeError.coreFailure("远程规则集内容为空")
        }
        let hint = formatHint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let format: String
        if !hint.isEmpty {
            format = hint
        } else if URL(string: trimmedURL)?.path.lowercased().hasSuffix(".json") == true ||
                    trimmedURL.lowercased().hasSuffix(".json") {
            format = "source"
        } else {
            format = "binary"
        }
        return CachedRuleSetMeta(
            url: trimmedURL,
            format: format,
            filePath: "",
            sizeBytes: content.count,
            hasDomain: true,
            hasIP: false,
            hasOther: false,
            updatedAt: Int64(Date().timeIntervalSince1970)
        )
    }

    func importSubscriptionToLibrary(
        library: XDialLibrary,
        credentials: [String: String],
        content: Data,
        sourceName: String,
        sourceURL: String,
        linesOnly: Bool
    ) throws -> SubscriptionImportApplyResult {
        let trimmedURL = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var targetSourceID = "sub-\(UUID().uuidString.prefix(8).lowercased())"
        var effectiveName = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty,
           let existing = library.sources.first(where: {
               ($0.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == trimmedURL
           }) {
            targetSourceID = existing.id
            if effectiveName.isEmpty {
                effectiveName = existing.name
            }
        }
        if effectiveName.isEmpty {
            effectiveName = "订阅导入"
        }

        let parsed = try parseSubscription(
            content: content,
            sourceID: targetSourceID,
            sourceName: effectiveName,
            sourceURL: trimmedURL,
            linesOnly: linesOnly
        )

        var nextLib = library
        var source = parsed.source
        if (source.updatedAt ?? 0) == 0 {
            source.updatedAt = Int64(Date().timeIntervalSince1970)
        }
        if let existingIdx = nextLib.sources.firstIndex(where: { $0.id == source.id }) {
            if let interval = nextLib.sources[existingIdx].autoUpdateIntervalMinutes,
               interval > 0,
               (source.autoUpdateIntervalMinutes ?? 0) == 0 {
                source.autoUpdateIntervalMinutes = interval
            }
            nextLib.sources[existingIdx] = source
        } else {
            nextLib.sources.append(source)
        }

        nextLib.lines.removeAll { $0.sourceID == source.id }
        nextLib.lines.append(contentsOf: parsed.lines)

        for group in parsed.groups {
            if let idx = nextLib.groups.firstIndex(where: { $0.id == group.id }) {
                nextLib.groups[idx] = group
            } else {
                nextLib.groups.append(group)
            }
        }

        nextLib.ruleSets.removeAll { $0.sourceID == source.id }
        nextLib.ruleSets.append(contentsOf: parsed.ruleSets)

        if let scenario = parsed.scenario {
            if let idx = nextLib.scenarios.firstIndex(where: { $0.id == scenario.id }) {
                nextLib.scenarios[idx] = scenario
            } else {
                nextLib.scenarios.append(scenario)
            }
            if (nextLib.settings.activeScenarioID ?? "").isEmpty {
                nextLib.settings.activeScenarioID = scenario.id
            }
        }

        var nextCreds = credentials
        for (key, value) in parsed.credentials {
            nextCreds[key] = value
        }

        let warnings = parsed.warnings.isEmpty ? (source.importWarnings ?? []) : parsed.warnings
        return SubscriptionImportApplyResult(
            library: nextLib,
            credentials: nextCreds,
            source: source,
            importedLines: parsed.lines.count,
            importedGroups: parsed.groups.count,
            importedRuleSets: parsed.ruleSets.count,
            scenarioID: parsed.scenario?.id,
            warnings: warnings
        )
    }
}

/// Production `CoreDriving` backed by Go `Xdialbox*` functions exported from `Libbox.xcframework`.
public final class LibboxCoreBridge: CoreDriving, Sendable {
    public init() {}

    public func validateLibrary(_ library: XDialLibrary) throws {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        var nsError: NSError?
        let ok = XdialboxValidateLibrary(libraryJSON, &nsError)
        if !ok || nsError != nil {
            throw CoreBridgeError.describing(nsError?.localizedDescription ?? "配置校验失败", library: library)
        }
        #else
        _ = library
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func compileScenario(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        includeLocalPort: Bool
    ) throws -> CompiledScenarioPayload {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        let credentialsJSON = try encodeJSONString(credentials)
        var nsError: NSError?
        let resultJSON = XdialboxCompileScenario(
            libraryJSON,
            credentialsJSON,
            scenarioID,
            workingDir,
            includeLocalPort,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.describing(nsError.localizedDescription, library: library)
        }
        return try decodeJSONString(CompiledScenarioPayload.self, from: resultJSON)
        #else
        _ = (library, credentials, scenarioID, workingDir, includeLocalPort)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func compileScenarioWithCache(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        includeLocalPort: Bool
    ) throws -> CompiledScenarioPayload {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        let credentialsJSON = try encodeJSONString(credentials)
        var nsError: NSError?
        let resultJSON = XdialboxCompileScenarioWithCache(
            libraryJSON,
            credentialsJSON,
            scenarioID,
            workingDir,
            ruleSetCacheDir,
            includeLocalPort,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.describing(nsError.localizedDescription, library: library)
        }
        return try decodeJSONString(CompiledScenarioPayload.self, from: resultJSON)
        #else
        _ = (library, credentials, scenarioID, workingDir, ruleSetCacheDir, includeLocalPort)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func compileScenarioWithOptions(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        enableTUN: Bool = true,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool = false
    ) throws -> CompiledScenarioPayload {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        let credentialsJSON = try encodeJSONString(credentials)
        var nsError: NSError?
        let resultJSON = XdialboxCompileScenarioWithOptions(
            libraryJSON,
            scenarioID,
            credentialsJSON,
            workingDir,
            ruleSetCacheDir,
            enableTUN,
            includeLocalPort,
            materializeLocalRuleSets,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.describing(nsError.localizedDescription, library: library)
        }
        return try decodeJSONString(CompiledScenarioPayload.self, from: resultJSON)
        #else
        _ = (library, credentials, scenarioID, workingDir, ruleSetCacheDir, enableTUN, includeLocalPort, materializeLocalRuleSets)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func computeRuntimeFingerprint(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        includeLocalPort: Bool
    ) throws -> String {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        let credentialsJSON = try encodeJSONString(credentials)
        var nsError: NSError?
        let fingerprint = XdialboxComputeRuntimeFingerprint(
            libraryJSON,
            credentialsJSON,
            scenarioID,
            workingDir,
            ruleSetCacheDir,
            includeLocalPort,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.describing(nsError.localizedDescription, library: library)
        }
        return fingerprint
        #else
        _ = (library, credentials, scenarioID, workingDir, ruleSetCacheDir, includeLocalPort)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func computeRuntimeFingerprintWithOptions(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        ruleSetCacheDir: String,
        enableTUN: Bool = true,
        includeLocalPort: Bool,
        materializeLocalRuleSets: Bool = false
    ) throws -> String {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        let credentialsJSON = try encodeJSONString(credentials)
        var nsError: NSError?
        let fingerprint = XdialboxComputeRuntimeFingerprintWithOptions(
            libraryJSON,
            scenarioID,
            credentialsJSON,
            workingDir,
            ruleSetCacheDir,
            enableTUN,
            includeLocalPort,
            materializeLocalRuleSets,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.describing(nsError.localizedDescription, library: library)
        }
        return fingerprint
        #else
        _ = (library, credentials, scenarioID, workingDir, ruleSetCacheDir, enableTUN, includeLocalPort, materializeLocalRuleSets)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func cacheRemoteRuleSet(
        cacheDir: String,
        url: String,
        formatHint: String,
        content: Data,
        maxBytes: Int
    ) throws -> CachedRuleSetMeta {
        #if canImport(Libbox)
        var nsError: NSError?
        let resultJSON = XdialboxCacheRemoteRuleSet(
            cacheDir,
            url,
            formatHint,
            content,
            maxBytes,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.coreFailure(nsError.localizedDescription)
        }
        return try decodeJSONString(CachedRuleSetMeta.self, from: resultJSON)
        #else
        _ = (cacheDir, url, formatHint, content, maxBytes)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func importSubscriptionToLibrary(
        library: XDialLibrary,
        credentials: [String: String],
        content: Data,
        sourceName: String,
        sourceURL: String,
        linesOnly: Bool
    ) throws -> SubscriptionImportApplyResult {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        let credentialsJSON = try encodeJSONString(credentials)
        var nsError: NSError?
        let resultJSON = XdialboxImportSubscriptionToLibrary(
            libraryJSON,
            credentialsJSON,
            content,
            sourceName,
            sourceURL,
            linesOnly,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.coreFailure(nsError.localizedDescription)
        }
        return try decodeJSONString(SubscriptionImportApplyResult.self, from: resultJSON)
        #else
        _ = (library, credentials, content, sourceName, sourceURL, linesOnly)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func explainTarget(
        _ library: XDialLibrary,
        scenarioID: String,
        target: String
    ) throws -> ExplainReport {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        var nsError: NSError?
        let resultJSON = XdialboxExplainTarget(libraryJSON, scenarioID, target, &nsError)
        if let nsError {
            throw CoreBridgeError.describing(nsError.localizedDescription, library: library)
        }
        return try decodeJSONString(ExplainReport.self, from: resultJSON)
        #else
        _ = (library, scenarioID, target)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func parseSubscription(
        content: Data,
        sourceID: String,
        sourceName: String,
        sourceURL: String,
        linesOnly: Bool
    ) throws -> SubscriptionImportResult {
        #if canImport(Libbox)
        var nsError: NSError?
        let resultJSON = XdialboxParseSubscription(
            content,
            sourceID,
            sourceName,
            sourceURL,
            linesOnly,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.coreFailure(nsError.localizedDescription)
        }
        return try decodeJSONString(SubscriptionImportResult.self, from: resultJSON)
        #else
        _ = (content, sourceID, sourceName, sourceURL, linesOnly)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func refreshSubscription(
        library: XDialLibrary,
        credentials: [String: String],
        sourceID: String,
        content: Data
    ) throws -> SubscriptionRefreshResult {
        #if canImport(Libbox)
        let libraryJSON = try encodeJSONString(library)
        let credentialsJSON = try encodeJSONString(credentials)
        var nsError: NSError?
        let resultJSON = XdialboxRefreshSubscription(
            libraryJSON,
            credentialsJSON,
            sourceID,
            content,
            &nsError
        )
        if let nsError {
            throw CoreBridgeError.coreFailure(nsError.localizedDescription)
        }
        return try decodeJSONString(SubscriptionRefreshResult.self, from: resultJSON)
        #else
        _ = (library, credentials, sourceID, content)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func migrateLegacyVault(
        encryptedData: Data,
        keyData: Data
    ) throws -> MigrationSummary {
        #if canImport(Libbox)
        var nsError: NSError?
        let resultJSON = XdialboxMigrateLegacyVault(encryptedData, keyData, &nsError)
        if let nsError {
            throw CoreBridgeError.coreFailure(nsError.localizedDescription)
        }
        return try decodeJSONString(MigrationSummary.self, from: resultJSON)
        #else
        _ = (encryptedData, keyData)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    public func migrateLegacySingleProfile(
        profileData: Data,
        vaultData: Data?
    ) throws -> MigrationSummary {
        #if canImport(Libbox)
        guard let profileJSON = String(data: profileData, encoding: .utf8) else {
            throw CoreBridgeError.encodingFailed("Legacy profile data is not valid UTF-8")
        }
        let vaultJSON: String
        if let vaultData, !vaultData.isEmpty {
            guard let decodedVault = String(data: vaultData, encoding: .utf8) else {
                throw CoreBridgeError.encodingFailed("Legacy vault data is not valid UTF-8")
            }
            vaultJSON = decodedVault
        } else {
            vaultJSON = ""
        }
        var nsError: NSError?
        let resultJSON = XdialboxMigrateLegacySingleProfile(profileJSON, vaultJSON, &nsError)
        if let nsError {
            throw CoreBridgeError.coreFailure(nsError.localizedDescription)
        }
        return try decodeJSONString(MigrationSummary.self, from: resultJSON)
        #else
        _ = (profileData, vaultData)
        throw CoreBridgeError.libboxUnavailable
        #endif
    }

    // MARK: - JSON Helpers

    private func encodeJSONString<T: Encodable>(_ value: T) throws -> String {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(value)
            guard let string = String(data: data, encoding: .utf8) else {
                throw CoreBridgeError.encodingFailed("UTF-8 conversion failed")
            }
            return string
        } catch let bridgeError as CoreBridgeError {
            throw bridgeError
        } catch {
            throw CoreBridgeError.encodingFailed(error.localizedDescription)
        }
    }

    private func decodeJSONString<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        guard let data = json.data(using: .utf8) else {
            throw CoreBridgeError.decodingFailed("Invalid UTF-8 string")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw CoreBridgeError.decodingFailed(error.localizedDescription)
        }
    }
}
