import Foundation
#if canImport(Libbox)
import Libbox
#endif

public enum CoreBridgeError: Error, LocalizedError, Sendable {
    case libboxUnavailable
    case encodingFailed(String)
    case decodingFailed(String)
    case coreFailure(String)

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
        }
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
            throw CoreBridgeError.coreFailure(nsError?.localizedDescription ?? "配置校验失败")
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
            throw CoreBridgeError.coreFailure(nsError.localizedDescription)
        }
        return try decodeJSONString(CompiledScenarioPayload.self, from: resultJSON)
        #else
        _ = (library, credentials, scenarioID, workingDir, includeLocalPort)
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
            throw CoreBridgeError.coreFailure(nsError.localizedDescription)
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
