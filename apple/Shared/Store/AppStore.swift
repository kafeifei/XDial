import Foundation
import Observation

@MainActor
@Observable
public final class AppStore {
    public private(set) var library: XDialLibrary
    public private(set) var credentials: [String: String]
    public private(set) var isBootstrapped = false
    public private(set) var isBusy = false
    public private(set) var lastError: String?
    public private(set) var lastNotice: String?
    public private(set) var migrationSummary: MigrationSummary?
    public private(set) var lastCompiledPayload: CompiledScenarioPayload?
    public private(set) var lastExplainReport: ExplainReport?

    public let tunnelController: TunnelController
    public let commandStreams: CommandStreamManager
    public var preConnectHook: (@MainActor () async throws -> Void)?

    private let libraryStore: LibraryStore
    private let secretStore: any SecretStoring
    private let coreBridge: any CoreDriving
    private let urlSession: URLSession

    public init(
        libraryStore: LibraryStore = LibraryStore(),
        secretStore: any SecretStoring = KeychainStore(),
        coreBridge: any CoreDriving = LibboxCoreBridge(),
        tunnelController: TunnelController? = nil,
        commandStreams: CommandStreamManager? = nil,
        urlSession: URLSession = .shared
    ) {
        self.libraryStore = libraryStore
        self.secretStore = secretStore
        self.coreBridge = coreBridge
        self.tunnelController = tunnelController ?? TunnelController()
        self.commandStreams = commandStreams ?? CommandStreamManager()
        self.urlSession = urlSession
        self.library = XDialLibrary.defaultLibrary()
        self.credentials = [:]

        self.tunnelController.onPhaseChanged = { [weak self] newPhase in
            guard let self else { return }
            switch newPhase {
            case .connected:
                self.lastError = nil
                Task { @MainActor [weak self] in
                    await self?.attachCommandStreamsIfConnected()
                }
            case .disconnected, .failed:
                self.commandStreams.disconnect()
            default:
                break
            }
        }
    }

    // MARK: - Computed Runtime Accessors

    public var activeScenarioID: String {
        library.activeScenario()?.id ?? "default"
    }

    public var activeScenario: XDialScenario? {
        library.activeScenario()
    }

    public var connectionPhase: TunnelConnectionPhase {
        tunnelController.phase
    }

    public var traffic: RuntimeTrafficSnapshot {
        commandStreams.traffic
    }

    public var runtimeGroups: [RuntimeGroupSnapshot] {
        commandStreams.groups
    }

    public var logs: [RuntimeLogEntry] {
        commandStreams.logs
    }

    public var tailscaleEndpoints: [TailscaleRuntimeSnapshot] {
        commandStreams.tailscaleEndpoints
    }

    public var openConnectEndpoints: [OpenConnectRuntimeSnapshot] {
        commandStreams.openConnectEndpoints
    }

    public var activeOpenConnectChallenge: (endpointTag: String, challenge: OpenConnectAuthChallengeSnapshot)? {
        for endpoint in commandStreams.openConnectEndpoints {
            if let challenge = endpoint.authChallenge {
                return (endpoint.endpointTag, challenge)
            }
        }
        return nil
    }

    public var activeTailscaleAuthURL: (endpointTag: String, url: URL)? {
        for endpoint in commandStreams.tailscaleEndpoints {
            if let raw = endpoint.authURL, let url = URL(string: raw) {
                return (endpoint.endpointTag, url)
            }
        }
        return nil
    }

    public func clearError() {
        lastError = nil
    }

    public func clearNotice() {
        lastNotice = nil
    }

    // MARK: - Lifecycle

    public func bootstrap() async {
        isBusy = true
        defer { isBusy = false }
        do {
            let loadResult = try libraryStore.loadOrInitialize(using: coreBridge)
            let loadedCreds = try secretStore.loadCredentials()
            self.library = loadResult.library
            self.credentials = loadedCreds
            self.migrationSummary = loadResult.migrationSummary
            if let summary = loadResult.migrationSummary {
                self.lastNotice = "已从旧版配置库迁移 \(summary.importedProfiles) 个配置、\(summary.importedLines) 条线路"
            }
            self.isBootstrapped = true
            self.lastError = nil
        } catch {
            self.lastError = error.localizedDescription
        }

        await tunnelController.prepare()
        await attachCommandStreamsIfConnected()
    }

    public func attachCommandStreamsIfConnected() async {
        guard tunnelController.phase.isConnected, !tunnelController.usingSimulatedBackend else {
            return
        }
        if commandStreams.isConnected {
            return
        }
        if let handshake = try? await tunnelController.requestHandshake() {
            commandStreams.connect(handshake: handshake)
        }
    }

    // MARK: - Persistence & CRUD

    public func saveLibrary(
        _ updated: XDialLibrary,
        credentials updatedCredentials: [String: String]? = nil
    ) throws {
        guard isBootstrapped else {
            throw LibraryStoreError.corruptedVault("配置库尚未成功加载，已拒绝写入以保护现有数据")
        }
        try coreBridge.validateLibrary(updated)
        try libraryStore.save(updated)
        let targetCredentials = updatedCredentials ?? self.credentials
        if updatedCredentials != nil {
            try secretStore.saveCredentials(targetCredentials)
        }
        self.library = updated
        self.credentials = targetCredentials
        self.lastError = nil
    }

    public func setCredential(_ secret: String?, forRef ref: String) throws {
        var next = credentials
        if let secret, !secret.isEmpty {
            next[ref] = secret
        } else {
            next.removeValue(forKey: ref)
        }
        try secretStore.saveCredentials(next)
        self.credentials = next
    }

    public func upsertLine(
        _ line: XDialLine,
        secret: String? = nil,
        totpSecret: String? = nil,
        obfsPassword: String? = nil
    ) throws {
        var nextLib = library
        var nextCreds = credentials
        var workingLine = line

        if let secret, !secret.isEmpty {
            let ref = workingLine.credentialRef?.isEmpty == false
                ? workingLine.credentialRef!
                : "line:\(workingLine.id):secret"
            workingLine.credentialRef = ref
            nextCreds[ref] = secret
        }
        if let totpSecret, !totpSecret.isEmpty {
            var oc = workingLine.openconnect ?? XDialOpenConnectOptions()
            let ref = oc.totpCredentialRef?.isEmpty == false
                ? oc.totpCredentialRef!
                : "line:\(workingLine.id):totp"
            oc.totpCredentialRef = ref
            workingLine.openconnect = oc
            nextCreds[ref] = totpSecret
        }
        if let obfsPassword, !obfsPassword.isEmpty {
            let ref = workingLine.obfsPasswordRef?.isEmpty == false
                ? workingLine.obfsPasswordRef!
                : "line:\(workingLine.id):obfs"
            workingLine.obfsPasswordRef = ref
            nextCreds[ref] = obfsPassword
        }

        if let index = nextLib.lines.firstIndex(where: { $0.id == workingLine.id }) {
            nextLib.lines[index] = workingLine
        } else {
            nextLib.lines.append(workingLine)
        }
        try saveLibrary(nextLib, credentials: nextCreds)
    }

    public func deleteLine(id: String) throws {
        var nextLib = library
        let removedLine = nextLib.lines.first(where: { $0.id == id })
        nextLib.lines.removeAll { $0.id == id }
        for i in nextLib.groups.indices {
            nextLib.groups[i].members?.removeAll { $0 == id }
            if nextLib.groups[i].selected == id {
                nextLib.groups[i].selected = nil
            }
        }

        var nextCreds = credentials
        if let ref = removedLine?.credentialRef { nextCreds.removeValue(forKey: ref) }
        if let ref = removedLine?.obfsPasswordRef { nextCreds.removeValue(forKey: ref) }
        if let ref = removedLine?.openconnect?.totpCredentialRef { nextCreds.removeValue(forKey: ref) }
        if let ref = removedLine?.openconnect?.cookieRef { nextCreds.removeValue(forKey: ref) }
        if let ref = removedLine?.tailscale?.authKeyRef { nextCreds.removeValue(forKey: ref) }
        if let ref = removedLine?.wireguard?.privateKeyRef { nextCreds.removeValue(forKey: ref) }

        try saveLibrary(nextLib, credentials: nextCreds)
    }

    public func upsertGroup(_ group: XDialLineGroup) throws {
        var nextLib = library
        if let index = nextLib.groups.firstIndex(where: { $0.id == group.id }) {
            nextLib.groups[index] = group
        } else {
            nextLib.groups.append(group)
        }
        try saveLibrary(nextLib)
    }

    public func deleteGroup(id: String) throws {
        var nextLib = library
        nextLib.groups.removeAll { $0.id == id }
        try saveLibrary(nextLib)
    }

    public func upsertRuleSet(_ ruleSet: XDialRuleSet) throws {
        var nextLib = library
        if let index = nextLib.ruleSets.firstIndex(where: { $0.id == ruleSet.id }) {
            nextLib.ruleSets[index] = ruleSet
        } else {
            nextLib.ruleSets.append(ruleSet)
        }
        try saveLibrary(nextLib)
    }

    public func deleteRuleSet(id: String) throws {
        var nextLib = library
        nextLib.ruleSets.removeAll { $0.id == id }
        for i in nextLib.scenarios.indices {
            nextLib.scenarios[i].rules.removeAll { $0.ruleSetID == id }
        }
        try saveLibrary(nextLib)
    }

    public func upsertScenario(_ scenario: XDialScenario) throws {
        var nextLib = library
        if let index = nextLib.scenarios.firstIndex(where: { $0.id == scenario.id }) {
            nextLib.scenarios[index] = scenario
        } else {
            nextLib.scenarios.append(scenario)
        }
        if nextLib.settings.activeScenarioID == nil {
            nextLib.settings.activeScenarioID = scenario.id
        }
        try saveLibrary(nextLib)
    }

    public func deleteScenario(id: String) throws {
        var nextLib = library
        nextLib.scenarios.removeAll { $0.id == id }
        if nextLib.settings.activeScenarioID == id {
            nextLib.settings.activeScenarioID = nextLib.scenarios.first?.id
        }
        try saveLibrary(nextLib)
    }

    public func updateSettings(_ transform: (inout XDialSettings) -> Void) throws {
        var nextLib = library
        transform(&nextLib.settings)
        try saveLibrary(nextLib)
    }

    // MARK: - Subscriptions

    @discardableResult
    public func importSubscription(
        fromURL urlString: String,
        name: String,
        linesOnly: Bool = false
    ) async throws -> SubscriptionImportResult {
        guard let url = URL(string: urlString), url.scheme == "http" || url.scheme == "https" else {
            throw CoreBridgeError.coreFailure("无效的订阅地址：\(urlString)")
        }
        isBusy = true
        defer { isBusy = false }

        let (data, _) = try await urlSession.data(from: url)
        return try importSubscription(content: data, sourceName: name, sourceURL: urlString, linesOnly: linesOnly)
    }

    @discardableResult
    public func importSubscription(
        content: Data,
        sourceName: String,
        sourceURL: String = "",
        linesOnly: Bool = false
    ) throws -> SubscriptionImportResult {
        let sourceID = "sub-\(UUID().uuidString.prefix(8).lowercased())"
        let imported = try coreBridge.parseSubscription(
            content: content,
            sourceID: sourceID,
            sourceName: sourceName,
            sourceURL: sourceURL,
            linesOnly: linesOnly
        )

        var nextLib = library
        nextLib.sources.append(imported.source)
        nextLib.lines.append(contentsOf: imported.lines)
        nextLib.groups.append(contentsOf: imported.groups)
        nextLib.ruleSets.append(contentsOf: imported.ruleSets)

        var nextCreds = credentials
        for (k, v) in imported.credentials {
            nextCreds[k] = v
        }

        try saveLibrary(nextLib, credentials: nextCreds)
        lastNotice = "已导入 \(imported.lines.count) 条线路"
        return imported
    }

    @discardableResult
    public func refreshSubscription(
        sourceID: String,
        content: Data? = nil
    ) async throws -> SubscriptionRefreshResult {
        guard let source = library.sources.first(where: { $0.id == sourceID }) else {
            throw CoreBridgeError.coreFailure("找不到来源 \(sourceID)")
        }
        isBusy = true
        defer { isBusy = false }

        let payloadData: Data
        if let content {
            payloadData = content
        } else if let urlString = source.url, let url = URL(string: urlString) {
            let (downloaded, _) = try await urlSession.data(from: url)
            payloadData = downloaded
        } else {
            throw CoreBridgeError.coreFailure("来源 \(source.name) 没有可下载的订阅地址")
        }

        let refreshed = try coreBridge.refreshSubscription(
            library: library,
            credentials: credentials,
            sourceID: sourceID,
            content: payloadData
        )
        try saveLibrary(refreshed.library, credentials: refreshed.credentials)
        lastNotice = "已刷新订阅「\(source.name)」"
        return refreshed
    }

    // MARK: - Tunnel & Scenario Execution

    public func connect(scenarioID: String? = nil) async throws {
        let targetID = scenarioID ?? activeScenarioID
        if library.settings.activeScenarioID != targetID {
            try updateSettings { $0.activeScenarioID = targetID }
        }

        isBusy = true
        defer { isBusy = false }

        do {
            if !tunnelController.usingSimulatedBackend, let preConnectHook {
                try await preConnectHook()
            }
            let compiled = try coreBridge.compileScenario(
                library,
                credentials: credentials,
                scenarioID: targetID,
                workingDir: "",
                includeLocalPort: BuildIdentity.platform == .macOS
            )
            self.lastCompiledPayload = compiled
            let handshake = try await tunnelController.connectOrReload(
                singBoxJSON: compiled.singBoxJSON,
                scenarioID: targetID
            )
            if let handshake, !tunnelController.usingSimulatedBackend {
                commandStreams.connect(handshake: handshake)
            }
            self.lastError = nil
        } catch {
            self.lastError = error.localizedDescription
            throw error
        }
    }

    public func switchScenario(_ scenarioID: String) async throws {
        if library.settings.activeScenarioID != scenarioID {
            try updateSettings { $0.activeScenarioID = scenarioID }
        }
        if tunnelController.phase.isActive {
            try await connect(scenarioID: scenarioID)
        }
    }

    public func disconnect() async {
        commandStreams.disconnect()
        await tunnelController.disconnect()
    }

    public func toggleConnection() async throws {
        if tunnelController.phase.isActive {
            await disconnect()
        } else {
            try await connect()
        }
    }

    public func selectOutbound(groupTag: String, outboundTag: String) async throws {
        if tunnelController.phase.isConnected && !tunnelController.usingSimulatedBackend {
            try await commandStreams.selectOutbound(groupTag: groupTag, outboundTag: outboundTag)
        }
        if let index = library.groups.firstIndex(where: { $0.id == groupTag }) {
            var nextLib = library
            nextLib.groups[index].selected = outboundTag
            try saveLibrary(nextLib)
        }
    }

    public func triggerURLTest(groupTag: String) async throws {
        try await commandStreams.urlTest(outboundTag: groupTag)
    }

    @discardableResult
    public func explain(target: String, scenarioID: String? = nil) throws -> ExplainReport {
        let report = try coreBridge.explainTarget(
            library,
            scenarioID: scenarioID ?? activeScenarioID,
            target: target
        )
        self.lastExplainReport = report
        return report
    }

    // MARK: - Endpoint Interactive Actions

    public func submitOpenConnectForm(
        endpointTag: String,
        challengeID: String,
        values: [String: String]
    ) async throws {
        try await commandStreams.submitOpenConnectAuth(
            endpointTag: endpointTag,
            challengeID: challengeID,
            formValues: values
        )
    }

    public func submitOpenConnectBrowserResult(
        endpointTag: String,
        challengeID: String,
        finalURL: String,
        cookies: [(String, String)] = [],
        headers: [(String, String)] = []
    ) async throws {
        try await commandStreams.submitOpenConnectBrowserAuth(
            endpointTag: endpointTag,
            challengeID: challengeID,
            finalURL: finalURL,
            cookies: cookies,
            headers: headers
        )
    }

    public func cancelOpenConnectAuth(endpointTag: String, challengeID: String) async throws {
        try await commandStreams.cancelOpenConnectAuth(endpointTag: endpointTag, challengeID: challengeID)
    }

    public func setTailscaleExitNode(endpointTag: String, stableID: String) async throws {
        try await commandStreams.setTailscaleExitNode(endpointTag: endpointTag, stableID: stableID)
    }

    public func tailscaleLogout(endpointTag: String) async throws {
        try await commandStreams.tailscaleLogout(endpointTag: endpointTag)
    }
}
