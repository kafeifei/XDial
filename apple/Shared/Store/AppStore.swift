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
    /// Tracks only lifecycle / tunnel / runtime failures (excluding synchronous Workspace CRUD validation rejections)
    /// so routine configuration validation checks never turn the Menu Bar icon into an active runtime failure badge.
    public private(set) var runtimeLastError: String?
    public private(set) var lastNotice: String?
    public private(set) var migrationSummary: MigrationSummary?
    public private(set) var lastCompiledPayload: CompiledScenarioPayload?
    public private(set) var lastExplainReport: ExplainReport?
    public private(set) var appliedRuntimeFingerprint: String?
    public private(set) var appliedScenarioID: String?
    public private(set) var hasPendingRuntimeChanges = false

    public let tunnelController: TunnelController
    public let commandStreams: CommandStreamManager
    public let recoveryCoordinator: NetworkRecoveryCoordinator
    public var preConnectHook: (@MainActor () async throws -> Void)?

    private let libraryStore: LibraryStore
    private let secretStore: any SecretStoring
    private let coreBridge: any CoreDriving
    private let urlSession: URLSession

    private var wasTunnelActive = false
    private var tunnelOpGeneration: UInt64 = 0
    private var busyDepth = 0
    private var libraryMutationVersion: UInt64 = 0
    private var isConnecting = false
    private var isDisconnecting = false
    private var queuedConnectScenarioID: String?
    private var streamReconnectAttempt = 0
    private var isStreamReconnecting = false
    private var streamReconnectGeneration: UInt64 = 0
    private var streamReconnectTask: Task<Void, Never>?
    private var wakeHealthCheckTask: Task<Void, Never>?
    private var envelopeRefreshTask: Task<Void, Never>?

    private var ruleSetCachePath: String {
        BuildIdentity.ruleSetCacheDirectoryURL.path
    }

    private var runtimeWorkingDirPath: String {
        #if os(macOS)
        return ""
        #else
        return BuildIdentity.workingDirectoryURL.path
        #endif
    }

    private var shouldMaterializeLocalRuleSets: Bool {
        #if os(macOS)
        return false
        #else
        return true
        #endif
    }

    public init(
        libraryStore: LibraryStore = LibraryStore(),
        secretStore: any SecretStoring = KeychainStore(),
        coreBridge: any CoreDriving = LibboxCoreBridge(),
        tunnelController: TunnelController? = nil,
        commandStreams: CommandStreamManager? = nil,
        recoveryCoordinator: NetworkRecoveryCoordinator? = nil,
        urlSession: URLSession = .shared
    ) {
        self.libraryStore = libraryStore
        self.secretStore = secretStore
        self.coreBridge = coreBridge
        self.tunnelController = tunnelController ?? TunnelController()
        self.commandStreams = commandStreams ?? CommandStreamManager()
        self.recoveryCoordinator = recoveryCoordinator ?? NetworkRecoveryCoordinator()
        self.urlSession = urlSession
        self.library = XDialLibrary.defaultLibrary()
        self.credentials = [:]

        bindLifecycleCallbacks()
    }

    private func bindLifecycleCallbacks() {
        self.tunnelController.onPhaseChanged = { [weak self] newPhase in
            guard let self else { return }
            let wasActive = self.wasTunnelActive
            switch newPhase {
            case .connecting, .reasserting:
                self.wasTunnelActive = true
            case .connected:
                self.wasTunnelActive = true
                self.lastError = nil
                self.runtimeLastError = nil
                self.streamReconnectAttempt = 0
                self.recoveryCoordinator.recordTunnelConnected()
                if !self.isConnecting && !self.isDisconnecting {
                    Task { @MainActor [weak self] in
                        await self?.attachCommandStreamsIfConnected()
                    }
                }
            case .disconnected:
                self.wasTunnelActive = false
                self.streamReconnectAttempt = 0
                let hadChallenge = self.activeOpenConnectChallenge != nil
                self.cancelStreamReconnect()
                self.commandStreams.disconnect()
                self.clearAppliedRuntimeState()
                if wasActive, !self.isConnecting, !self.isDisconnecting, !self.recoveryCoordinator.explicitDisconnect {
                    self.recoveryCoordinator.handleUnexpectedTunnelDrop(
                        lastError: self.lastError,
                        hasInteractiveChallenge: hadChallenge
                    )
                }
            case .failed(let message):
                self.wasTunnelActive = false
                self.streamReconnectAttempt = 0
                let hadChallenge = self.activeOpenConnectChallenge != nil
                self.cancelStreamReconnect()
                self.commandStreams.disconnect()
                self.clearAppliedRuntimeState()
                if !message.isEmpty {
                    self.lastError = message
                    self.runtimeLastError = message
                }
                if wasActive, !self.isConnecting, !self.isDisconnecting, !self.recoveryCoordinator.explicitDisconnect {
                    let dropMessage = message.isEmpty ? self.lastError : message
                    self.recoveryCoordinator.handleUnexpectedTunnelDrop(
                        lastError: dropMessage,
                        hasInteractiveChallenge: hadChallenge
                    )
                }
            case .disconnecting:
                break
            }
        }

        self.tunnelController.onExternalUserDisconnect = { [weak self] in
            self?.recoveryCoordinator.recordUserDisconnectIntent()
        }

        self.recoveryCoordinator.onReconnectRequested = { [weak self] in
            guard let self, !self.isConnecting, !self.isDisconnecting, !self.connectionPhase.isActive else { return }
            try? await self.performConnect(scenarioID: self.activeScenarioID, isAutomaticRetry: true)
        }

        self.recoveryCoordinator.onPhysicalIPv6Changed = { [weak self] _ in
            guard let self else { return }
            if self.connectionPhase.isConnected && !self.isBusy && !self.isConnecting && !self.isDisconnecting {
                Task { @MainActor [weak self] in
                    guard let self, self.connectionPhase.isConnected, !self.isConnecting, !self.isDisconnecting else { return }
                    try? await self.performConnect(scenarioID: self.activeScenarioID, isAutomaticRetry: false)
                }
            }
        }

        self.recoveryCoordinator.onSystemWake = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.handleWakeOrForegroundResume()
            }
        }

        self.recoveryCoordinator.onForegroundResume = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.handleWakeOrForegroundResume()
            }
        }

        self.commandStreams.onConnected = { [weak self] in
            self?.streamReconnectAttempt = 0
            self?.isStreamReconnecting = false
        }

        self.commandStreams.onUnexpectedDisconnect = { [weak self] in
            guard let self else { return }
            guard !self.isStreamReconnecting,
                  self.streamReconnectTask == nil,
                  self.connectionPhase.isConnected,
                  !self.isConnecting,
                  !self.isDisconnecting,
                  !self.tunnelController.usingSimulatedBackend,
                  !self.commandStreams.isConnected,
                  self.streamReconnectAttempt < 10 else {
                return
            }

            self.streamReconnectGeneration &+= 1
            let reconnectGen = self.streamReconnectGeneration
            self.isStreamReconnecting = true
            self.streamReconnectTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.streamReconnectGeneration == reconnectGen {
                        self.isStreamReconnecting = false
                        self.streamReconnectTask = nil
                    }
                }
                guard let self else { return }
                while !Task.isCancelled,
                      self.streamReconnectGeneration == reconnectGen,
                      self.streamReconnectAttempt < 10,
                      self.connectionPhase.isConnected,
                      !self.isConnecting,
                      !self.isDisconnecting,
                      !self.tunnelController.usingSimulatedBackend,
                      !self.commandStreams.isConnected {
                    let attempt = self.streamReconnectAttempt
                    self.streamReconnectAttempt += 1
                    let delaySeconds = min(1 << min(attempt, 4), 15)

                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
                    guard !Task.isCancelled,
                          self.streamReconnectGeneration == reconnectGen,
                          self.connectionPhase.isConnected,
                          !self.isConnecting,
                          !self.isDisconnecting,
                          !self.tunnelController.usingSimulatedBackend,
                          !self.commandStreams.isConnected else {
                        break
                    }

                    if let handshake = try? await self.tunnelController.requestHandshake() {
                        guard !Task.isCancelled,
                              self.streamReconnectGeneration == reconnectGen,
                              self.connectionPhase.isConnected,
                              !self.isConnecting,
                              !self.isDisconnecting,
                              !self.tunnelController.usingSimulatedBackend,
                              !self.commandStreams.isConnected else {
                            break
                        }
                        await self.commandStreams.connectAndAwaitReadiness(
                            handshake: handshake,
                            expectsGroups: !self.library.groups.isEmpty,
                            timeout: 0.8
                        )
                    }
                }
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

    /// Returns only the static `XDialLineGroup`s belonging to the currently running scenario (when connected)
    /// or the currently selected scenario (when disconnected), preventing unrelated groups from cluttering quick UIs.
    public var activeScenarioReferencedGroups: [XDialLineGroup] {
        let targetScenarioID: String
        if connectionPhase.isConnected, let applied = appliedScenarioID, !applied.isEmpty {
            targetScenarioID = applied
        } else {
            targetScenarioID = activeScenarioID
        }
        return library.referencedGroups(forScenarioID: targetScenarioID)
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
        runtimeLastError = nil
    }

    public func clearNotice() {
        lastNotice = nil
    }

    // MARK: - Lifecycle

    public func bootstrap() async {
        beginBusy()
        defer { endBusy() }
        do {
            let loadResult = try libraryStore.loadOrInitialize(using: coreBridge)
            let loadedCreds = try secretStore.loadCredentials()
            self.library = loadResult.library
            self.libraryMutationVersion &+= 1
            self.credentials = loadedCreds
            self.migrationSummary = loadResult.migrationSummary
            if let summary = loadResult.migrationSummary {
                self.lastNotice = "已从旧版配置库迁移 \(summary.importedProfiles) 个配置、\(summary.importedLines) 条线路"
            }
            self.isBootstrapped = true
            self.lastError = nil
            self.runtimeLastError = nil
        } catch {
            self.lastError = error.localizedDescription
            self.runtimeLastError = error.localizedDescription
        }

        await tunnelController.prepare()
        if tunnelController.phase.isConnected {
            wasTunnelActive = true
            if let handshake = tunnelController.lastHandshake {
                syncConnectedBaseline(from: handshake)
            } else {
                reconcileConnectedBaselineState()
            }
        } else {
            clearAppliedRuntimeState()
            scheduleDisconnectedStartEnvelopeRefreshIfNeeded()
        }
        await attachCommandStreamsIfConnected()
        if !tunnelController.usingSimulatedBackend {
            recoveryCoordinator.startMonitoring()
        }
        if isBootstrapped,
           !tunnelController.usingSimulatedBackend,
           tunnelController.hasConfiguredProfile,
           !tunnelController.phase.isActive,
           !recoveryCoordinator.explicitDisconnect {
            Task { @MainActor [weak self] in
                guard let self,
                      !self.isConnecting,
                      !self.isDisconnecting,
                      !self.connectionPhase.isActive,
                      !self.recoveryCoordinator.explicitDisconnect else {
                    return
                }
                try? await self.performConnect(scenarioID: self.activeScenarioID, isAutomaticRetry: true)
            }
        }
    }

    public func attachCommandStreamsIfConnected() async {
        guard tunnelController.phase.isConnected,
              !isConnecting,
              !isDisconnecting,
              !tunnelController.usingSimulatedBackend else {
            return
        }
        if commandStreams.isConnected {
            streamReconnectAttempt = 0
            if appliedScenarioID == nil || appliedRuntimeFingerprint == nil {
                if let handshake = try? await tunnelController.requestHandshake(),
                   connectionPhase.isConnected,
                   !isConnecting,
                   !isDisconnecting {
                    syncConnectedBaseline(from: handshake)
                }
            }
            return
        }
        if let handshake = try? await tunnelController.requestHandshake() {
            guard self.connectionPhase.isConnected,
                  !self.isConnecting,
                  !self.isDisconnecting else {
                return
            }
            syncConnectedBaseline(from: handshake)
            guard !self.commandStreams.isConnected else {
                return
            }
            await commandStreams.connectAndAwaitReadiness(
                handshake: handshake,
                expectsGroups: !library.groups.isEmpty
            )
        }
    }

    public func handleScenePhase(isActive: Bool) async {
        guard isBootstrapped else { return }
        if !isActive {
            cancelStreamReconnect()
            wakeHealthCheckTask?.cancel()
            wakeHealthCheckTask = nil
            commandStreams.disconnect()
            return
        }

        reloadIfExternallyModified()
        await tunnelController.prepare()
        if tunnelController.phase.isConnected {
            wasTunnelActive = true
            if let handshake = tunnelController.lastHandshake {
                syncConnectedBaseline(from: handshake)
            } else if appliedScenarioID == nil {
                reconcileConnectedBaselineState()
            }
            await attachCommandStreamsIfConnected()
        } else if !tunnelController.phase.isActive {
            wasTunnelActive = false
            clearAppliedRuntimeState()
        }
    }

    public func handleHostDidBecomeActive() async {
        guard isBootstrapped else { return }
        reloadIfExternallyModified()
        await tunnelController.prepare()
        if tunnelController.phase.isConnected {
            wasTunnelActive = true
            if let handshake = tunnelController.lastHandshake {
                syncConnectedBaseline(from: handshake)
            } else if appliedScenarioID == nil {
                reconcileConnectedBaselineState()
            }
            await attachCommandStreamsIfConnected()
        } else if !tunnelController.phase.isActive {
            wasTunnelActive = false
            clearAppliedRuntimeState()
        }
    }

    public func prepareForHostExit() {
        recoveryCoordinator.stopMonitoring()
        cancelStreamReconnect()
        wakeHealthCheckTask?.cancel()
        wakeHealthCheckTask = nil
        envelopeRefreshTask?.cancel()
        envelopeRefreshTask = nil
        commandStreams.disconnect()
    }

    // MARK: - Persistence & CRUD

    @discardableResult
    public func reloadIfExternallyModified() -> Bool {
        guard isBootstrapped, libraryStore.hasExternalModification() else {
            return false
        }
        do {
            try reloadFromDisk()
            return true
        } catch {
            return false
        }
    }

    public func reloadFromDisk() throws {
        let reloadedLibrary = try libraryStore.reload()
        let reloadedCredentials = try secretStore.loadCredentials()
        self.library = reloadedLibrary
        self.libraryMutationVersion &+= 1
        self.credentials = reloadedCredentials
        self.isBootstrapped = true
        self.lastError = nil
        self.runtimeLastError = nil
        if connectionPhase.isConnected {
            refreshPendingRuntimeChangesState()
        } else {
            hasPendingRuntimeChanges = false
            scheduleDisconnectedStartEnvelopeRefreshIfNeeded()
        }
    }

    public func saveLibrary(
        _ updated: XDialLibrary,
        credentials updatedCredentials: [String: String]? = nil
    ) throws {
        guard isBootstrapped else {
            throw LibraryStoreError.corruptedVault("配置库尚未成功加载，已拒绝写入以保护现有数据")
        }
        try coreBridge.validateLibrary(updated)
        do {
            try libraryStore.save(updated)
        } catch let storeError as LibraryStoreError {
            if case .externalModificationDetected = storeError {
                self.lastError = storeError.localizedDescription
            }
            throw storeError
        }
        let targetCredentials = updatedCredentials ?? self.credentials
        if updatedCredentials != nil {
            try secretStore.saveCredentials(targetCredentials)
        }
        self.library = updated
        self.libraryMutationVersion &+= 1
        self.credentials = targetCredentials
        self.lastError = nil
        if connectionPhase.isConnected {
            refreshPendingRuntimeChangesState()
        } else {
            hasPendingRuntimeChanges = false
            scheduleDisconnectedStartEnvelopeRefreshIfNeeded()
        }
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
        if connectionPhase.isConnected {
            refreshPendingRuntimeChangesState()
        } else {
            scheduleDisconnectedStartEnvelopeRefreshIfNeeded()
        }
    }

    public func upsertSource(_ source: XDialSource) throws {
        var nextLib = library
        if let index = nextLib.sources.firstIndex(where: { $0.id == source.id }) {
            nextLib.sources[index] = source
        } else {
            nextLib.sources.append(source)
        }
        try saveLibrary(nextLib)
    }

    public func deleteSource(id: String, forceCascade: Bool = false) throws {
        let ownedScenarioID = "\(id)-scenario"
        let ownedLineIDs = Set(library.lines.filter { $0.sourceID == id }.map(\.id))
        let ownedGroupIDs = Set(library.groups.filter { $0.followSourceID == id }.map(\.id))
        let ownedRuleSetIDs = Set(library.ruleSets.filter { $0.sourceID == id }.map(\.id))

        let remainingEnabledLineIDs = Set(
            library.lines
                .filter { $0.sourceID != id && $0.isEnabled }
                .map(\.id)
        )
        var emptiedGroupIDs: Set<String> = []
        for group in library.groups where group.followSourceID != id {
            let hadOwnedMember = (group.members ?? []).contains { ownedLineIDs.contains($0) }
            guard hadOwnedMember else { continue }
            var candidateGroup = group
            candidateGroup.members = (group.members ?? []).filter { !ownedLineIDs.contains($0) }
            var candidateLib = library
            candidateLib.lines.removeAll { $0.sourceID == id }
            let remainingEnabled = candidateLib.effectiveGroupMembers(candidateGroup).filter { memberID in
                memberID == XDialConstants.lineDirect
                    || memberID == XDialConstants.lineBlock
                    || remainingEnabledLineIDs.contains(memberID)
            }
            if remainingEnabled.isEmpty {
                emptiedGroupIDs.insert(group.id)
            }
        }

        let removedTargets = ownedLineIDs.union(ownedGroupIDs).union(emptiedGroupIDs)

        if !forceCascade {
            var blockingRefs: [String] = []
            for scenario in library.scenarios where scenario.id != ownedScenarioID {
                let referencesTarget = removedTargets.contains(scenario.finalLineID)
                    || scenario.rules.contains { rule in
                        removedTargets.contains(rule.lineID) || ownedRuleSetIDs.contains(rule.ruleSetID)
                    }
                if referencesTarget {
                    blockingRefs.append("场景「\(scenario.name)」")
                }
            }
            for ruleSet in library.ruleSets where ruleSet.sourceID != id {
                if let detour = ruleSet.downloadDetour, removedTargets.contains(detour) {
                    blockingRefs.append("规则集「\(ruleSet.name)」")
                }
            }
            for line in library.lines where line.sourceID != id {
                if let detour = line.detourTargetID, removedTargets.contains(detour) {
                    blockingRefs.append("线路「\(line.name)」")
                }
            }
            if !blockingRefs.isEmpty {
                let message = "无法删除来源：仍被 \(blockingRefs.joined(separator: "、")) 引用，请先调整对应配置或使用强制删除"
                self.lastError = message
                throw CoreBridgeError.coreFailure(message)
            }
        }

        var nextLib = library
        let removedSourceLines = nextLib.lines.filter { $0.sourceID == id }

        nextLib.sources.removeAll { $0.id == id }
        nextLib.lines.removeAll { $0.sourceID == id }
        nextLib.ruleSets.removeAll { $0.sourceID == id }

        nextLib.groups.removeAll { group in
            group.followSourceID == id || emptiedGroupIDs.contains(group.id)
        }
        for i in nextLib.groups.indices {
            nextLib.groups[i].members?.removeAll { ownedLineIDs.contains($0) }
            if let selected = nextLib.groups[i].selected, ownedLineIDs.contains(selected) {
                nextLib.groups[i].selected = nil
            }
        }

        nextLib.scenarios.removeAll { $0.id == ownedScenarioID }
        if forceCascade {
            for i in nextLib.lines.indices {
                if let detour = nextLib.lines[i].detourTargetID, removedTargets.contains(detour) {
                    nextLib.lines[i].extra?.removeValue(forKey: "detour")
                    if nextLib.lines[i].extra?.isEmpty == true {
                        nextLib.lines[i].extra = nil
                    }
                }
            }
            for i in nextLib.ruleSets.indices {
                if let detour = nextLib.ruleSets[i].downloadDetour, removedTargets.contains(detour) {
                    nextLib.ruleSets[i].downloadDetour = nil
                }
            }
            for i in nextLib.scenarios.indices {
                nextLib.scenarios[i].rules.removeAll { rule in
                    removedTargets.contains(rule.lineID) || ownedRuleSetIDs.contains(rule.ruleSetID)
                }
                if removedTargets.contains(nextLib.scenarios[i].finalLineID) {
                    nextLib.scenarios[i].finalLineID = XDialConstants.lineDirect
                }
            }
        }

        if nextLib.scenarios.isEmpty {
            nextLib.scenarios = XDialLibrary.defaultLibrary().scenarios
        }
        if nextLib.settings.activeScenarioID == nil
            || !nextLib.scenarios.contains(where: { $0.id == nextLib.settings.activeScenarioID }) {
            nextLib.settings.activeScenarioID = nextLib.scenarios.first?.id
        }

        var nextCreds = credentials
        pruneUnreferencedCredentials(removedLines: removedSourceLines, remainingLibrary: nextLib, from: &nextCreds)

        try saveLibrary(nextLib, credentials: nextCreds)
    }

    public func upsertLine(
        _ line: XDialLine,
        secret: String? = nil,
        totpSecret: String? = nil,
        obfsPassword: String? = nil,
        openConnectCookie: String? = nil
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
        if let openConnectCookie, !openConnectCookie.isEmpty {
            var oc = workingLine.openconnect ?? XDialOpenConnectOptions()
            let ref = oc.cookieRef?.isEmpty == false
                ? oc.cookieRef!
                : "line:\(workingLine.id):cookie"
            oc.cookieRef = ref
            workingLine.openconnect = oc
            nextCreds[ref] = openConnectCookie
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
        var blockingRefs: [String] = []
        let ruleSetNames = Dictionary(uniqueKeysWithValues: library.ruleSets.map { ($0.id, $0.name) })
        for scenario in library.scenarios {
            if scenario.finalLineID == id {
                blockingRefs.append("场景「\(scenario.name)」默认出口")
            }
            for rule in scenario.rules where rule.lineID == id {
                let rsName = ruleSetNames[rule.ruleSetID] ?? rule.ruleSetID
                blockingRefs.append("场景「\(scenario.name)」规则（\(rsName)）")
            }
        }
        for ruleSet in library.ruleSets where ruleSet.downloadDetour == id {
            blockingRefs.append("规则集「\(ruleSet.name)」下载经由")
        }
        for line in library.lines where line.id != id && line.detourTargetID == id {
            blockingRefs.append("线路「\(line.name)」前置代理")
        }
        if !blockingRefs.isEmpty {
            let message = "无法删除线路：仍被 \(blockingRefs.joined(separator: "、")) 引用，请先修改对应场景或规则集出口"
            self.lastError = message
            throw CoreBridgeError.coreFailure(message)
        }

        var nextLib = library
        let removedLine = nextLib.lines.first(where: { $0.id == id })
        nextLib.lines.removeAll { $0.id == id }
        var modifiedGroupIDs: Set<String> = []
        for i in nextLib.groups.indices {
            let hadExplicitMember = (nextLib.groups[i].members ?? []).contains(id)
            let followedSource = removedLine?.sourceID != nil && nextLib.groups[i].followSourceID == removedLine?.sourceID
            if hadExplicitMember {
                nextLib.groups[i].members?.removeAll { $0 == id }
            }
            if nextLib.groups[i].selected == id {
                nextLib.groups[i].selected = nil
            }
            if hadExplicitMember || followedSource {
                modifiedGroupIDs.insert(nextLib.groups[i].id)
            }
        }

        let enabledLineIDs = Set(nextLib.lines.filter(\.isEnabled).map(\.id))
        for group in nextLib.groups where modifiedGroupIDs.contains(group.id) {
            let isReferencedByScenario = nextLib.scenarios.contains { scenario in
                scenario.finalLineID == group.id || scenario.rules.contains { $0.lineID == group.id }
            }
            guard isReferencedByScenario else { continue }
            let remainingEnabled = nextLib.effectiveGroupMembers(group).filter { memberID in
                memberID == XDialConstants.lineDirect
                    || memberID == XDialConstants.lineBlock
                    || enabledLineIDs.contains(memberID)
            }
            if remainingEnabled.isEmpty {
                let message = "无法删除线路：移除后线路组「\(group.name)」将没有可用的有效成员"
                self.lastError = message
                throw CoreBridgeError.coreFailure(message)
            }
        }

        var nextCreds = credentials
        if let removedLine {
            pruneUnreferencedCredentials(removedLines: [removedLine], remainingLibrary: nextLib, from: &nextCreds)
        }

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
        let refs = library.referencesToTarget(id)
        if !refs.isEmpty {
            let message = "无法删除线路组：仍被 \(refs.joined(separator: "、")) 引用，请先修改对应配置"
            self.lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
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

    public func deleteRuleSet(id: String, removeReferencingRules: Bool = false) throws {
        let refs = library.referencesToRuleSet(id)
        if !refs.isEmpty && !removeReferencingRules {
            let message = "无法删除规则集：仍被 \(refs.joined(separator: "、")) 引用"
            self.lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        var nextLib = library
        nextLib.ruleSets.removeAll { $0.id == id }
        if removeReferencingRules {
            for i in nextLib.scenarios.indices {
                nextLib.scenarios[i].rules.removeAll { $0.ruleSetID == id }
            }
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
        guard library.scenarios.count > 1 else {
            let message = "至少需要保留一个分流场景"
            self.lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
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
        beginBusy()
        defer { endBusy() }

        let (data, _) = try await urlSession.data(from: url)
        let applied = try await computeImportSubscriptionWithLatestLibrary(
            content: data,
            sourceName: name,
            sourceURL: urlString,
            linesOnly: linesOnly
        )
        return try finalizeSubscriptionImport(applied)
    }

    @discardableResult
    public func importSubscriptionAsync(
        content: Data,
        name: String,
        sourceURL: String? = nil,
        linesOnly: Bool = false
    ) async throws -> XDialSource {
        beginBusy()
        defer { endBusy() }

        let resolvedURL = sourceURL ?? ""
        let applied = try await computeImportSubscriptionWithLatestLibrary(
            content: content,
            sourceName: name,
            sourceURL: resolvedURL,
            linesOnly: linesOnly
        )
        let result = try finalizeSubscriptionImport(applied)
        return result.source
    }

    private func computeImportSubscriptionWithLatestLibrary(
        content: Data,
        sourceName: String,
        sourceURL: String,
        linesOnly: Bool
    ) async throws -> SubscriptionImportApplyResult {
        let bridge = coreBridge
        while true {
            let baseVersion = libraryMutationVersion
            let libSnapshot = library
            let credsSnapshot = credentials
            let applied = try await Task.detached(priority: .userInitiated) {
                try bridge.importSubscriptionToLibrary(
                    library: libSnapshot,
                    credentials: credsSnapshot,
                    content: content,
                    sourceName: sourceName,
                    sourceURL: sourceURL,
                    linesOnly: linesOnly
                )
            }.value
            if libraryMutationVersion == baseVersion {
                return applied
            }
        }
    }

    @discardableResult
    public func importSubscription(
        content: Data,
        sourceName: String,
        sourceURL: String = "",
        linesOnly: Bool = false
    ) throws -> SubscriptionImportResult {
        let applied = try coreBridge.importSubscriptionToLibrary(
            library: library,
            credentials: credentials,
            content: content,
            sourceName: sourceName,
            sourceURL: sourceURL,
            linesOnly: linesOnly
        )
        return try finalizeSubscriptionImport(applied)
    }

    private func finalizeSubscriptionImport(_ applied: SubscriptionImportApplyResult) throws -> SubscriptionImportResult {
        try saveLibrary(applied.library, credentials: applied.credentials)
        if !applied.warnings.isEmpty {
            let summary = applied.warnings.prefix(2).joined(separator: "；")
            lastNotice = "已导入 \(applied.importedLines) 条线路（\(summary)）"
        } else {
            lastNotice = "已导入 \(applied.importedLines) 条线路"
        }

        let sourceID = applied.source.id
        let importedLines = applied.library.lines.filter { $0.sourceID == sourceID }
        let importedGroups = applied.library.groups.filter { $0.followSourceID == sourceID }
        let importedRuleSets = applied.library.ruleSets.filter { $0.sourceID == sourceID }
        let importedScenario = applied.scenarioID.flatMap { sid in
            applied.library.scenarios.first(where: { $0.id == sid })
        }
        return SubscriptionImportResult(
            source: applied.source,
            lines: importedLines,
            groups: importedGroups,
            ruleSets: importedRuleSets,
            scenario: importedScenario,
            credentials: applied.credentials,
            warnings: applied.warnings
        )
    }

    @discardableResult
    public func refreshSubscription(
        sourceID: String,
        content: Data? = nil
    ) async throws -> SubscriptionRefreshResult {
        guard let source = library.sources.first(where: { $0.id == sourceID }) else {
            throw CoreBridgeError.coreFailure("找不到来源 \(sourceID)")
        }
        beginBusy()
        defer { endBusy() }

        let payloadData: Data
        if let content {
            payloadData = content
        } else if let urlString = source.url, let url = URL(string: urlString) {
            let (downloaded, _) = try await urlSession.data(from: url)
            payloadData = downloaded
        } else {
            throw CoreBridgeError.coreFailure("来源 \(source.name) 没有可下载的订阅地址")
        }

        let bridge = coreBridge
        let refreshed: SubscriptionRefreshResult
        while true {
            let baseVersion = libraryMutationVersion
            let libSnapshot = library
            let credsSnapshot = credentials
            let candidate = try await Task.detached(priority: .userInitiated) {
                try bridge.refreshSubscription(
                    library: libSnapshot,
                    credentials: credsSnapshot,
                    sourceID: sourceID,
                    content: payloadData
                )
            }.value
            if libraryMutationVersion == baseVersion {
                refreshed = candidate
                break
            }
        }
        try saveLibrary(refreshed.library, credentials: refreshed.credentials)
        let sourceName = library.sources.first(where: { $0.id == sourceID })?.name ?? source.name
        if !refreshed.warnings.isEmpty {
            let summary = refreshed.warnings.prefix(2).joined(separator: "；")
            lastNotice = "已刷新订阅「\(sourceName)」（\(summary)）"
        } else {
            lastNotice = "已刷新订阅「\(sourceName)」"
        }
        return refreshed
    }

    // MARK: - Tunnel & Scenario Execution

    public func selectScenario(_ scenarioID: String) throws {
        guard library.scenarios.contains(where: { $0.id == scenarioID }) else {
            let message = "找不到场景 \(scenarioID)"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        if library.settings.activeScenarioID != scenarioID {
            try updateSettings { $0.activeScenarioID = scenarioID }
        }
    }

    public func connect(scenarioID: String? = nil) async throws {
        recoveryCoordinator.recordUserConnectIntent()
        try await performConnect(scenarioID: scenarioID, isAutomaticRetry: false)
    }

    public func applyPendingChanges() async throws {
        try await connect(scenarioID: activeScenarioID)
    }

    public func switchScenario(_ scenarioID: String) async throws {
        guard library.scenarios.contains(where: { $0.id == scenarioID }) else {
            let message = "找不到场景 \(scenarioID)"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        if tunnelController.phase.isActive {
            try await connect(scenarioID: scenarioID)
        } else {
            try selectScenario(scenarioID)
        }
    }

    public func disconnect() async {
        recoveryCoordinator.recordUserDisconnectIntent()
        let opGen = nextGeneration()
        queuedConnectScenarioID = nil
        isConnecting = false
        isDisconnecting = true
        streamReconnectAttempt = 0
        defer {
            if self.tunnelOpGeneration == opGen {
                self.isDisconnecting = false
            }
        }

        cancelStreamReconnect()
        wakeHealthCheckTask?.cancel()
        wakeHealthCheckTask = nil

        commandStreams.disconnect()
        await tunnelController.disconnect()
        guard self.tunnelOpGeneration == opGen else { return }
        wasTunnelActive = false
        clearAppliedRuntimeState()
    }

    public func toggleConnection() async throws {
        if tunnelController.phase.isActive {
            await disconnect()
        } else {
            try await connect()
        }
    }

    public func selectOutbound(groupTag: String, outboundTag: String) async throws {
        guard let index = library.groups.firstIndex(where: { $0.id == groupTag }) else {
            let message = "找不到线路组 \(groupTag)"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        let group = library.groups[index]
        guard group.mode == XDialConstants.groupModeSelector else {
            let message = "线路组「\(group.name)」不是手动选择 (selector) 模式，无法手动切换出口"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        let enabledLineIDs = Set(library.lines.filter(\.isEnabled).map(\.id))
        let groupIDs = Set(library.groups.map(\.id))
        let effectiveEnabledMembers = library.effectiveGroupMembers(group).filter { memberID in
            memberID == XDialConstants.lineDirect
                || memberID == XDialConstants.lineBlock
                || enabledLineIDs.contains(memberID)
                || groupIDs.contains(memberID)
        }
        guard effectiveEnabledMembers.contains(outboundTag) else {
            let message = "目标节点 \(outboundTag) 不在线路组「\(group.name)」的有效启用成员中"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }

        let wasConnected = tunnelController.phase.isConnected
        let hadPendingBefore = hasPendingRuntimeChanges
        if wasConnected && !tunnelController.usingSimulatedBackend {
            if runtimeGroups.isEmpty || runtimeGroups.contains(where: { $0.tag == groupTag }) {
                try await commandStreams.selectOutbound(groupTag: groupTag, outboundTag: outboundTag)
            }
        }
        var nextLib = library
        nextLib.groups[index].selected = outboundTag
        try saveLibrary(nextLib)
        if wasConnected && !hadPendingBefore && appliedScenarioID == activeScenarioID {
            syncAppliedRuntimeFingerprintIfCurrent()
        }
    }

    public func triggerURLTest(groupTag: String) async throws {
        try await commandStreams.urlTest(outboundTag: groupTag)
    }

    @discardableResult
    public func explain(target: String, scenarioID: String? = nil) throws -> ExplainReport {
        let rawReport = try coreBridge.explainTarget(
            library,
            scenarioID: scenarioID ?? activeScenarioID,
            target: target
        )
        let report = enrichExplainReport(rawReport, using: library)
        self.lastExplainReport = report
        return report
    }

    @discardableResult
    public func explainAsync(target: String, scenarioID: String? = nil) async throws -> ExplainReport {
        let libSnapshot = library
        let targetScenarioID = scenarioID ?? activeScenarioID
        let bridge = coreBridge
        let rawReport = try await Task.detached(priority: .userInitiated) {
            try bridge.explainTarget(
                libSnapshot,
                scenarioID: targetScenarioID,
                target: target
            )
        }.value
        let report = enrichExplainReport(rawReport, using: libSnapshot)
        self.lastExplainReport = report
        return report
    }

    private func enrichExplainReport(_ report: ExplainReport, using lib: XDialLibrary) -> ExplainReport {
        var enriched = report
        if enriched.routeTargetName.isEmpty || enriched.routeTargetName == enriched.routeTargetID {
            enriched.routeTargetName = lib.targetDisplayNameMap()[enriched.routeTargetID] ?? enriched.routeTargetID
        }
        if let rsID = enriched.matchedRuleSetID, !rsID.isEmpty, (enriched.matchedRuleSetName ?? "").isEmpty {
            enriched.matchedRuleSetName = lib.ruleSetNameMap()[rsID] ?? rsID
        }
        return enriched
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
        let wasConnected = tunnelController.phase.isConnected
        let hadPendingBefore = hasPendingRuntimeChanges
        if wasConnected && !tunnelController.usingSimulatedBackend {
            try await commandStreams.setTailscaleExitNode(endpointTag: endpointTag, stableID: stableID)
        }
        if let index = library.lines.firstIndex(where: {
            $0.id == endpointTag && $0.type == XDialConstants.lineTypeTailscale
        }) {
            var nextLib = library
            var ts = nextLib.lines[index].tailscale ?? XDialTailscaleOptions()
            ts.exitNode = stableID.isEmpty ? nil : stableID
            nextLib.lines[index].tailscale = ts
            try saveLibrary(nextLib)

            if wasConnected && !hadPendingBefore && appliedScenarioID == activeScenarioID {
                syncAppliedRuntimeFingerprintIfCurrent()
            }
        }
    }

    public func tailscaleLogout(endpointTag: String) async throws {
        try await commandStreams.tailscaleLogout(endpointTag: endpointTag)
    }

    // MARK: - Private Runtime & Recovery Helpers

    private func beginBusy() {
        busyDepth += 1
        isBusy = busyDepth > 0
    }

    private func endBusy() {
        busyDepth = max(0, busyDepth - 1)
        isBusy = busyDepth > 0
    }

    private func cancelStreamReconnect() {
        streamReconnectGeneration &+= 1
        streamReconnectTask?.cancel()
        streamReconnectTask = nil
        isStreamReconnecting = false
    }

    private func nextGeneration() -> UInt64 {
        tunnelOpGeneration &+= 1
        return tunnelOpGeneration
    }

    private func performConnect(scenarioID: String?, isAutomaticRetry: Bool) async throws {
        if isConnecting {
            queuedConnectScenarioID = scenarioID ?? activeScenarioID
            return
        }

        beginBusy()
        var currentOpGen: UInt64 = 0
        defer {
            if self.tunnelOpGeneration == currentOpGen {
                self.isConnecting = false
                self.queuedConnectScenarioID = nil
            }
            self.endBusy()
        }

        var nextScenarioID: String? = scenarioID
        var currentIsAutomaticRetry = isAutomaticRetry
        while true {
            let targetID = nextScenarioID ?? activeScenarioID
            let opGen = nextGeneration()
            currentOpGen = opGen
            isConnecting = true
            isDisconnecting = false
            streamReconnectAttempt = 0
            cancelStreamReconnect()

            do {
                if !tunnelController.usingSimulatedBackend, let preConnectHook {
                    try await preConnectHook()
                    guard self.tunnelOpGeneration == opGen else { return }
                }

                var candidateLib = library
                candidateLib.settings.activeScenarioID = targetID

                await prefetchRemoteRuleSets(for: targetID, in: candidateLib)
                guard self.tunnelOpGeneration == opGen else { return }

                let credsSnapshot = credentials
                let workDir = runtimeWorkingDirPath
                let cachePath = ruleSetCachePath
                let includeLocalPort = BuildIdentity.platform == .macOS
                let materializeLocal = shouldMaterializeLocalRuleSets
                let bridge = coreBridge
                let compiled = try await Task.detached(priority: .userInitiated) {
                    try bridge.compileScenarioWithOptions(
                        candidateLib,
                        credentials: credsSnapshot,
                        scenarioID: targetID,
                        workingDir: workDir,
                        ruleSetCacheDir: cachePath,
                        enableTUN: true,
                        includeLocalPort: includeLocalPort,
                        materializeLocalRuleSets: materializeLocal
                    )
                }.value
                guard self.tunnelOpGeneration == opGen else { return }

                self.lastCompiledPayload = compiled

                let handshake = try await tunnelController.connectOrReload(
                    singBoxJSON: compiled.singBoxJSON,
                    scenarioID: targetID,
                    runtimeFingerprint: compiled.runtimeFingerprint.isEmpty ? nil : compiled.runtimeFingerprint
                )
                guard self.tunnelOpGeneration == opGen else { return }

                if let handshake, !tunnelController.usingSimulatedBackend {
                    await commandStreams.connectAndAwaitReadiness(
                        handshake: handshake,
                        expectsGroups: !compiled.activeGroupIDs.isEmpty
                    )
                    guard self.tunnelOpGeneration == opGen else { return }
                }

                if library.settings.activeScenarioID != targetID {
                    var persistedLib = library
                    persistedLib.settings.activeScenarioID = targetID
                    try saveLibrary(persistedLib)
                }

                self.appliedScenarioID = targetID
                self.appliedRuntimeFingerprint = compiled.runtimeFingerprint.isEmpty ? nil : compiled.runtimeFingerprint
                self.refreshPendingRuntimeChangesState()
                self.wasTunnelActive = true
                self.lastError = nil
                self.runtimeLastError = nil
                self.recoveryCoordinator.recordTunnelConnected()
            } catch {
                guard self.tunnelOpGeneration == opGen else { return }
                self.lastError = error.localizedDescription
                self.runtimeLastError = error.localizedDescription
                if currentIsAutomaticRetry {
                    self.recoveryCoordinator.handleUnexpectedTunnelDrop(
                        lastError: error.localizedDescription,
                        hasInteractiveChallenge: activeOpenConnectChallenge != nil
                    )
                }
                if let queued = self.queuedConnectScenarioID {
                    self.queuedConnectScenarioID = nil
                    nextScenarioID = queued
                    currentIsAutomaticRetry = false
                    continue
                }
                self.isConnecting = false
                throw error
            }

            if let queued = queuedConnectScenarioID {
                queuedConnectScenarioID = nil
                nextScenarioID = queued
                currentIsAutomaticRetry = false
                continue
            }
            isConnecting = false
            break
        }
    }

    private func prefetchRemoteRuleSets(for scenarioID: String, in candidateLib: XDialLibrary) async {
        if tunnelController.usingSimulatedBackend && urlSession === URLSession.shared {
            return
        }
        guard let scenario = candidateLib.scenarios.first(where: { $0.id == scenarioID }) else {
            return
        }
        let activeRuleSetIDs = Set(scenario.rules.filter(\.isEnabled).map(\.ruleSetID))
        guard !activeRuleSetIDs.isEmpty else {
            return
        }

        var seenURLs: Set<String> = []
        var targets: [(url: URL, urlString: String, formatHint: String)] = []
        for rs in candidateLib.ruleSets where activeRuleSetIDs.contains(rs.id) {
            guard rs.kind == XDialConstants.ruleSetRemote else { continue }
            let detour = (rs.downloadDetour ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard detour.isEmpty || detour == XDialConstants.lineDirect else { continue }
            let urlString = (rs.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !urlString.isEmpty,
                  seenURLs.insert(urlString).inserted,
                  let url = URL(string: urlString),
                  url.scheme == "http" || url.scheme == "https" else {
                continue
            }
            targets.append((url: url, urlString: urlString, formatHint: rs.format ?? ""))
        }

        guard !targets.isEmpty else {
            return
        }

        #if os(macOS)
        let maxBytes = 8 * 1024 * 1024
        #else
        let maxBytes = 2 * 1024 * 1024
        #endif

        let cacheDir = ruleSetCachePath
        let session = urlSession
        let bridge = coreBridge

        await withTaskGroup(of: Void.self) { group in
            for target in targets {
                group.addTask {
                    var request = URLRequest(url: target.url, timeoutInterval: 4.0)
                    request.timeoutInterval = 4.0
                    guard let (data, response) = try? await session.data(for: request) else {
                        return
                    }
                    if let httpResponse = response as? HTTPURLResponse,
                       !(200..<300).contains(httpResponse.statusCode) {
                        return
                    }
                    guard !data.isEmpty, data.count <= maxBytes else {
                        return
                    }
                    _ = try? bridge.cacheRemoteRuleSet(
                        cacheDir: cacheDir,
                        url: target.urlString,
                        formatHint: target.formatHint,
                        content: data,
                        maxBytes: maxBytes
                    )
                }
            }
        }
    }

    private func syncConnectedBaseline(from handshake: TunnelHandshakeResponse) {
        let hsScenario = handshake.scenarioID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fp = handshake.runtimeFingerprint, !fp.isEmpty {
            if !hsScenario.isEmpty {
                self.appliedScenarioID = hsScenario
            } else if self.appliedScenarioID == nil {
                self.appliedScenarioID = self.activeScenarioID
            }
            self.appliedRuntimeFingerprint = fp
            self.refreshPendingRuntimeChangesState()
        } else {
            if !hsScenario.isEmpty {
                self.appliedScenarioID = hsScenario
            }
            self.reconcileConnectedBaselineState()
            self.refreshPendingRuntimeChangesState()
        }
    }

    private func scheduleDisconnectedStartEnvelopeRefreshIfNeeded() {
        guard isBootstrapped, !connectionPhase.isActive, !isConnecting else {
            return
        }
        #if os(macOS)
        guard !tunnelController.usingSimulatedBackend && tunnelController.hasConfiguredProfile else {
            return
        }
        #else
        guard !tunnelController.usingSimulatedBackend else {
            return
        }
        #endif

        envelopeRefreshTask?.cancel()
        let libSnapshot = library
        let credsSnapshot = credentials
        let targetID = activeScenarioID
        let workDir = runtimeWorkingDirPath
        let cachePath = ruleSetCachePath
        let includeLocalPort = BuildIdentity.platform == .macOS
        let materializeLocal = shouldMaterializeLocalRuleSets
        let bridge = coreBridge
        let hasProfile = tunnelController.hasConfiguredProfile

        envelopeRefreshTask = Task { @MainActor [weak self] in
            let compileTask = Task.detached(priority: .utility) {
                try bridge.compileScenarioWithOptions(
                    libSnapshot,
                    credentials: credsSnapshot,
                    scenarioID: targetID,
                    workingDir: workDir,
                    ruleSetCacheDir: cachePath,
                    enableTUN: true,
                    includeLocalPort: includeLocalPort,
                    materializeLocalRuleSets: materializeLocal
                )
            }
            guard let compiled = try? await compileTask.value else {
                return
            }
            guard let self, !Task.isCancelled, !self.connectionPhase.isActive, !self.isConnecting else {
                return
            }
            let fp = compiled.runtimeFingerprint.isEmpty ? nil : compiled.runtimeFingerprint
            if hasProfile || self.tunnelController.hasConfiguredProfile {
                await self.tunnelController.persistConfigurationSnapshot(
                    singBoxJSON: compiled.singBoxJSON,
                    scenarioID: targetID,
                    runtimeFingerprint: fp
                )
            } else {
                #if !os(macOS)
                try? TunnelEnvelopeStore.saveSharedEnvelope(
                    singBoxJSON: compiled.singBoxJSON,
                    scenarioID: targetID,
                    runtimeFingerprint: fp
                )
                #endif
            }
        }
    }

    private func reconcileConnectedBaselineState() {
        let runningScenarioID = [
            tunnelController.lastHandshake?.scenarioID,
            tunnelController.activeScenarioID
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }

        if let runningScenarioID,
           library.scenarios.contains(where: { $0.id == runningScenarioID }),
           library.settings.activeScenarioID != runningScenarioID {
            var nextLib = library
            nextLib.settings.activeScenarioID = runningScenarioID
            try? saveLibrary(nextLib)
        }

        let baselineID = runningScenarioID.flatMap { id in
            library.scenarios.contains(where: { $0.id == id }) ? id : nil
        } ?? activeScenarioID

        self.appliedScenarioID = baselineID
        if let hsFP = tunnelController.lastHandshake?.runtimeFingerprint, !hsFP.isEmpty {
            self.appliedRuntimeFingerprint = hsFP
        } else if let fp = try? coreBridge.computeRuntimeFingerprintWithOptions(
            library,
            credentials: credentials,
            scenarioID: baselineID,
            workingDir: runtimeWorkingDirPath,
            ruleSetCacheDir: ruleSetCachePath,
            enableTUN: true,
            includeLocalPort: BuildIdentity.platform == .macOS,
            materializeLocalRuleSets: shouldMaterializeLocalRuleSets
        ), !fp.isEmpty {
            self.appliedRuntimeFingerprint = fp
        } else {
            self.appliedRuntimeFingerprint = nil
        }
        self.hasPendingRuntimeChanges = false
    }

    private func clearAppliedRuntimeState() {
        hasPendingRuntimeChanges = false
        appliedRuntimeFingerprint = nil
        appliedScenarioID = nil
    }

    private func refreshPendingRuntimeChangesState() {
        guard connectionPhase.isConnected else {
            hasPendingRuntimeChanges = false
            return
        }
        let currentFP = try? coreBridge.computeRuntimeFingerprintWithOptions(
            library,
            credentials: credentials,
            scenarioID: activeScenarioID,
            workingDir: runtimeWorkingDirPath,
            ruleSetCacheDir: ruleSetCachePath,
            enableTUN: true,
            includeLocalPort: BuildIdentity.platform == .macOS,
            materializeLocalRuleSets: shouldMaterializeLocalRuleSets
        )
        hasPendingRuntimeChanges = (appliedScenarioID != nil && appliedScenarioID != activeScenarioID)
            || (currentFP != nil && appliedRuntimeFingerprint != nil && !(currentFP ?? "").isEmpty && currentFP != appliedRuntimeFingerprint)
    }

    private func syncAppliedRuntimeFingerprintIfCurrent() {
        guard connectionPhase.isConnected, appliedScenarioID == activeScenarioID else {
            return
        }
        if let fp = try? coreBridge.computeRuntimeFingerprintWithOptions(
            library,
            credentials: credentials,
            scenarioID: activeScenarioID,
            workingDir: runtimeWorkingDirPath,
            ruleSetCacheDir: ruleSetCachePath,
            enableTUN: true,
            includeLocalPort: BuildIdentity.platform == .macOS,
            materializeLocalRuleSets: shouldMaterializeLocalRuleSets
        ), !fp.isEmpty {
            appliedRuntimeFingerprint = fp
            hasPendingRuntimeChanges = false
        }
    }

    private func handleWakeOrForegroundResume() async {
        reloadIfExternallyModified()
        await tunnelController.notifyWake()

        if connectionPhase.isConnected && !isConnecting && !isDisconnecting && !tunnelController.usingSimulatedBackend && !commandStreams.isConnected {
            if let handshake = try? await tunnelController.requestHandshake() {
                if self.connectionPhase.isConnected,
                   !self.isConnecting,
                   !self.isDisconnecting {
                    syncConnectedBaseline(from: handshake)
                    if !self.commandStreams.isConnected {
                        await commandStreams.connectAndAwaitReadiness(
                            handshake: handshake,
                            expectsGroups: !library.groups.isEmpty
                        )
                    }
                }
            }
        }

        wakeHealthCheckTask?.cancel()
        wakeHealthCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled else { return }
            guard self.connectionPhase.isConnected,
                  !self.isConnecting,
                  !self.isDisconnecting,
                  !self.recoveryCoordinator.explicitDisconnect,
                  self.activeOpenConnectChallenge == nil else {
                return
            }
            let hasBrokenOpenConnect = self.openConnectEndpoints.contains { endpoint in
                if endpoint.error != nil {
                    return true
                }
                let lowerState = endpoint.state.lowercased()
                return lowerState.contains("fail") || lowerState.contains("error")
            }
            if hasBrokenOpenConnect {
                try? await self.performConnect(scenarioID: self.activeScenarioID, isAutomaticRetry: false)
            }
        }
    }

    private func pruneUnreferencedCredentials(
        removedLines: [XDialLine],
        remainingLibrary: XDialLibrary,
        from creds: inout [String: String]
    ) {
        let stillReferenced = remainingLibrary.lines.reduce(into: Set<String>()) { acc, line in
            acc.formUnion(line.credentialRefs)
        }
        for line in removedLines {
            for ref in line.credentialRefs where !stillReferenced.contains(ref) {
                creds.removeValue(forKey: ref)
            }
        }
    }
}
