import Foundation
import Observation
import os

@MainActor
@Observable
public final class AppStore {
    public private(set) var library: XDialLibrary
    public private(set) var credentials: [String: String]
    public private(set) var isBootstrapped = false
    /// Why the most recent `bootstrap()` failed. `nil` while loading and once the library is loaded.
    /// While this is set the store holds a placeholder library: nothing can be saved or connected.
    public private(set) var bootstrapFailure: BootstrapFailure?
    /// State of the keychain copy of the library (tvOS, where the library file lives in a cache
    /// directory the system may purge). `.failed` means what is saved right now has no backup; see
    /// `libraryStorageWarning` for a ready-made message. `.notApplicable` on macOS and iOS.
    public private(set) var libraryKeychainMirrorStatus: LibraryKeychainMirrorStatus = .notApplicable
    public private(set) var isBusy = false
    public private(set) var lastError: String?
    /// Tracks only lifecycle / tunnel / runtime failures (excluding synchronous Workspace CRUD validation rejections)
    /// so routine configuration validation checks never turn the Menu Bar icon into an active runtime failure badge.
    public private(set) var runtimeLastError: String?
    public private(set) var lastNotice: String?
    /// Report of the legacy-vault migration (counts and warnings; credentials are never kept here).
    /// Restored on every launch until `dismissMigrationSummary()` is called.
    public private(set) var migrationSummary: MigrationSummary?
    /// When the migration behind `migrationSummary` ran.
    public private(set) var migrationSummaryDate: Date?
    public private(set) var lastCompiledPayload: CompiledScenarioPayload?
    public private(set) var lastExplainReport: ExplainReport?
    public private(set) var appliedRuntimeFingerprint: String?
    public private(set) var appliedScenarioID: String?
    public private(set) var hasPendingRuntimeChanges = false
    /// OpenConnect endpoints whose authentication the user put off (cancelled it, or dismissed the
    /// sheet). No challenge of such an endpoint is presented automatically, whatever its ID: after a
    /// cancel the gateway asks again every 1-60 s with a NEW challenge each time. Host UIs show
    /// "authentication postponed, continue" for these and call
    /// `clearOpenConnectAuthPresentation(endpointTag:)` when the user wants to go on.
    public private(set) var deferredOpenConnectAuthEndpointTags: Set<String> = []
    /// Set while connected when the saved configuration can no longer be compiled, so the store cannot
    /// tell what "applying" would do. `hasPendingRuntimeChanges` is true in that case and applying
    /// fails with this reason.
    public private(set) var pendingRuntimeChangesError: String?
    /// Warnings of the most recent successful compile of the scenario being connected / prepared.
    public private(set) var lastCompileWarnings: [String] = []
    /// The subscription warnings not dismissed yet, ONE REPORT PER SOURCE, newest first. Warnings
    /// only: what an import / refresh merely reports (`notes`) is in `lastSubscriptionNotes`.
    /// - An import or a manual refresh of a source replaces that source's report (or removes it when
    ///   it reported nothing); other sources' reports stay.
    /// - An automatic update keeps the once-only warnings of the source's earlier report (what a merge
    ///   cleaned up is said only once) in front of its own; without new warnings it only drops what
    ///   no longer holds (`SubscriptionWarningBoard`).
    /// In memory only, like before. Show the newest (`lastSubscriptionWarningReport`) and, when there
    /// are more, how many sources have warnings.
    public var subscriptionWarningReports: [SubscriptionWarningReport] {
        subscriptionWarningBoard.reports
    }

    /// The newest report of `subscriptionWarningReports` (what a single banner shows), `nil` for none.
    /// Dismissing it (`clearSubscriptionWarningReport()` / `clearSubscriptionWarningReport(report)`)
    /// shows the next source's, if any.
    public var lastSubscriptionWarningReport: SubscriptionWarningReport? {
        subscriptionWarningBoard.reports.first
    }

    private var subscriptionWarningBoard = SubscriptionWarningBoard()
    /// What the most recent subscription import / refresh that reported anything did, for
    /// information only (the source already existed and the user's changes were kept, new nodes
    /// joined a group, migrated nodes were matched...). Kept apart from the warnings, and unlike
    /// them a single report (the most recent run's): an import or a manual refresh without notes
    /// clears it, an automatic update without notes leaves it. Show it as "提示" (e.g. behind "另有 M 条提示"), never as
    /// warnings. `clearSubscriptionNotes()` once shown.
    public private(set) var lastSubscriptionNotes: SubscriptionNotesReport?
    /// Why the last automatic update of a source failed, by source ID: the reason alone ("服务器返回
    /// 404"), for a row that already shows the source; `subscriptionAutoUpdateFailure(sourceID:)` names
    /// it. Cleared when that source updates successfully.
    public private(set) var subscriptionAutoUpdateErrors: [String: String] = [:]
    /// True while the tunnel is up but the command stream (traffic, groups, endpoint status) has
    /// failed to reconnect several times in a row. The store keeps retrying in the background.
    public private(set) var isCommandStreamUnavailable = false
    /// Set when automatic reconnection gave up (terminal failure or retries exhausted). Cleared by the
    /// next connect, disconnect or successful connection.
    public private(set) var automaticReconnectStoppedReason: String?

    public let tunnelController: TunnelController
    public let commandStreams: CommandStreamManager
    public let recoveryCoordinator: NetworkRecoveryCoordinator
    public var preConnectHook: (@MainActor () async throws -> Void)?

    /// The library and credentials the configuration that is RUNNING was compiled from.
    ///
    /// Kept in memory only, so an automatic reload (underlay IPv6 changed, OpenConnect broken after
    /// wake) can re-apply exactly what runs instead of the current library, whose saved but not yet
    /// applied edits must wait for the user. It is valid only while it matches the applied baseline
    /// (`appliedScenarioID` + `appliedRuntimeFingerprint`); whenever the extension turns out to run
    /// something else the baseline moves and the snapshot is ignored.
    private struct AppliedConfigurationSnapshot {
        var library: XDialLibrary
        var credentials: [String: String]
        var scenarioID: String
        var runtimeFingerprint: String?
    }

    private var appliedConfiguration: AppliedConfigurationSnapshot?

    private enum ConnectOrigin {
        case user
        case automaticRetry
        case automaticReload
    }

    private struct ConnectRequest {
        var scenarioID: String?
        var origin: ConnectOrigin
        /// Reload even when the requested scenario and fingerprint are already applied.
        var forcesReload = false

        var isAutomaticRetry: Bool { origin == .automaticRetry }
        /// An automatic reload re-applies what is running; it must not move the user's selection.
        var persistsScenarioSelection: Bool { origin != .automaticReload }
    }

    private let libraryStore: LibraryStore
    private let secretStore: any SecretStoring
    private let coreBridge: any CoreDriving
    /// Downloads subscriptions and remote rule sets. Never the session handed to `init`, but a
    /// private one built from its configuration (`privateDownloadConfiguration(basedOn:)`): a
    /// subscription body carries node passwords and must not end up in a cache on disk, and a manual
    /// refresh must reach the server.
    private let urlSession: URLSession
    /// The session handed to `init` was the system's shared one (the default).
    private let usesSystemDefaultSession: Bool
    private let now: @Sendable () -> Date

    private var wasTunnelActive = false
    private var tunnelOpGeneration: UInt64 = 0
    private var busyDepth = 0
    private var libraryMutationVersion: UInt64 = 0
    private var isConnecting = false
    /// A `disconnect()` is in progress: the stop was issued and the tunnel has not settled yet.
    /// A `connect()` issued meanwhile waits for it instead of racing the teardown, so hosts can show
    /// "disconnecting" and still accept the tap.
    ///
    /// Bounded: the backend polls the system for at most 5 s (`NetworkExtensionTunnelBackend`
    /// `stopPollTicks`). When the system still reports "disconnecting" after that, this flag clears
    /// anyway and `connectionPhase` falls back to `.disconnected`, so `connect()` is available again
    /// (a start then waits up to another 8 s for the old session to finish tearing down before it
    /// starts the new one). No host can be left on "正在断开…" for good.
    public private(set) var isDisconnecting = false
    /// User connects that are waiting for a disconnect to settle before they start.
    private var connectsWaitingForDisconnect = 0
    @ObservationIgnored private var disconnectSettleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Counts `disconnect()` calls: a connect requested before the latest one is cancelled by it.
    @ObservationIgnored private var userDisconnectEpoch: UInt64 = 0
    /// Counts explicit user intents (connect, reconnect, disconnect). What was inferred about the
    /// user's wishes across an `await` is dropped when this moved meanwhile.
    @ObservationIgnored private var userIntentEpoch: UInt64 = 0
    @ObservationIgnored private var queuedConnectRequest: ConnectRequest?
    @ObservationIgnored private var connectWaiters: [CheckedContinuation<Void, Error>] = []
    @ObservationIgnored private(set) var streamReconnectAttempt = 0
    /// Number of `connect()` callers currently waiting for a connect that is already in flight.
    /// Internal so tests can wait for a request to be queued without sleeping.
    var queuedConnectWaiterCount: Int { connectWaiters.count }
    private var isStreamReconnecting = false
    private var streamReconnectGeneration: UInt64 = 0
    private var streamReconnectTask: Task<Void, Never>?
    private var wakeHealthCheckTask: Task<Void, Never>?
    private var envelopeRefreshTask: Task<Void, Never>?

    @ObservationIgnored private var bootstrapTask: Task<Void, Never>?
    /// What follows loading the library (tunnel state, monitoring, launch auto-connect, timers) runs
    /// exactly once per process, whoever loaded the library first: `bootstrap()` or a reload.
    @ObservationIgnored private var didStartBootstrapTail = false
    @ObservationIgnored private var bootstrapTailTask: Task<Void, Never>?
    /// The engine carries out a live switch that could neither be saved nor undone: what runs and
    /// what is saved differ although their fingerprints agree. Cleared by the next engine restart.
    @ObservationIgnored private var hasUnsavedLiveSwitch = false
    /// Live switches (selector member, Tailscale exit node) made since the applied configuration was
    /// applied and not yet adopted as the applied baseline. See `syncRuntimeAfterLiveSwitches()`.
    @ObservationIgnored private var liveSwitchSync: LiveSwitchSyncState?
    @ObservationIgnored private var liveSwitchSyncTask: Task<Void, Never>?
    @ObservationIgnored private var hasDeferredAutomaticReload = false
    @ObservationIgnored private var deferredAutomaticReloadIsForced = false
    @ObservationIgnored private var autoPresentedOpenConnectChallenges: Set<String> = []
    @ObservationIgnored private var reloadedOpenConnectErrorSignatures: [String: String] = [:]
    @ObservationIgnored private var lastNotifiedCompileWarnings: [String] = []
    @ObservationIgnored private var autoUpdateTimerTask: Task<Void, Never>?
    @ObservationIgnored private var isAutoUpdatePassRunning = false
    /// Observed: `subscriptionAutoUpdateRetryDate(forSourceID:)` is shown by the hosts.
    private var autoUpdateRetryNotBefore: [String: Date] = [:]
    @ObservationIgnored private var autoUpdateFailureCounts: [String: Int] = [:]

    /// Base / cap of the command-stream reconnect backoff. Internal so tests can shorten them.
    @ObservationIgnored var commandStreamReconnectBaseDelay: TimeInterval = 1.0
    @ObservationIgnored var commandStreamReconnectMaxDelay: TimeInterval = 30.0
    /// Consecutive failed reconnects after which `isCommandStreamUnavailable` turns true.
    static let commandStreamUnavailableThreshold = 3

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

    /// - Parameter now: wall clock used for subscription auto-update scheduling; injectable for tests.
    public init(
        libraryStore: LibraryStore = LibraryStore(),
        secretStore: any SecretStoring = KeychainStore(),
        coreBridge: any CoreDriving = LibboxCoreBridge(),
        tunnelController: TunnelController? = nil,
        commandStreams: CommandStreamManager? = nil,
        recoveryCoordinator: NetworkRecoveryCoordinator? = nil,
        urlSession: URLSession = .shared,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.libraryStore = libraryStore
        self.secretStore = secretStore
        self.coreBridge = coreBridge
        self.tunnelController = tunnelController ?? TunnelController()
        self.commandStreams = commandStreams ?? CommandStreamManager()
        self.recoveryCoordinator = recoveryCoordinator ?? NetworkRecoveryCoordinator()
        self.urlSession = URLSession(configuration: Self.privateDownloadConfiguration(basedOn: urlSession.configuration))
        self.usesSystemDefaultSession = urlSession === URLSession.shared
        self.now = now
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
                if self.bootstrapFailure == nil {
                    self.lastError = nil
                    self.runtimeLastError = nil
                }
                self.automaticReconnectStoppedReason = nil
                self.streamReconnectAttempt = 0
                self.recoveryCoordinator.recordTunnelConnected()
                self.recoveryCoordinator.recordObservedTunnelState(online: true)
                if !self.isConnecting && !self.isDisconnecting {
                    Task { @MainActor [weak self] in
                        await self?.attachCommandStreamsIfConnected()
                    }
                }
            case .disconnected:
                self.wasTunnelActive = false
                let hadChallenge = self.activeOpenConnectChallenge != nil
                self.resetRuntimeSessionState()
                self.recoveryCoordinator.recordObservedTunnelState(online: false)
                if wasActive,
                   self.isBootstrapped,
                   !self.isConnecting,
                   !self.isDisconnecting,
                   !self.recoveryCoordinator.explicitDisconnect {
                    self.recoveryCoordinator.handleUnexpectedTunnelDrop(
                        lastError: self.recoveryText(forShown: self.lastError),
                        hasInteractiveChallenge: hadChallenge
                    )
                }
            case .failed(let message):
                self.wasTunnelActive = false
                let hadChallenge = self.activeOpenConnectChallenge != nil
                self.resetRuntimeSessionState()
                self.recoveryCoordinator.recordObservedTunnelState(online: false)
                if !message.isEmpty {
                    self.showRuntimeFailure(original: message)
                }
                if wasActive,
                   self.isBootstrapped,
                   !self.isConnecting,
                   !self.isDisconnecting,
                   !self.recoveryCoordinator.explicitDisconnect {
                    let dropMessage = message.isEmpty ? self.recoveryText(forShown: self.lastError) : message
                    self.recoveryCoordinator.handleUnexpectedTunnelDrop(
                        lastError: dropMessage,
                        systemError: Self.systemError(
                            behind: nil,
                            message: message,
                            lastDisconnectError: self.tunnelController.lastDisconnectError
                        ),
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
            guard let self,
                  self.isBootstrapped,
                  !self.isConnecting,
                  !self.isDisconnecting,
                  !self.connectionPhase.isActive else { return }
            try? await self.performConnect(ConnectRequest(scenarioID: self.activeScenarioID, origin: .automaticRetry))
        }

        self.recoveryCoordinator.onPhysicalIPv6Changed = { [weak self] _ in
            // The compiled configuration depends on whether the underlay has global IPv6. Never drop
            // the event: when the store is busy it is remembered and replayed once idle.
            self?.requestAutomaticReload(forced: false)
        }

        self.recoveryCoordinator.onParked = { [weak self] reason in
            guard let self else { return }
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            // The reason is the original text (see `recoveryText`); show what was shown for it.
            let detail: String
            if trimmed.isEmpty {
                detail = "隧道连接意外断开"
            } else if let failure = self.lastRuntimeFailure, failure.original == trimmed {
                detail = failure.shown
            } else {
                detail = self.readableRuntimeMessage(trimmed)
            }
            self.automaticReconnectStoppedReason = detail
            // Skip the banner text when the tunnel is somehow back already.
            guard !self.connectionPhase.isConnected else { return }
            let message = "已停止自动重连：\(detail)"
            self.lastError = message
            self.runtimeLastError = message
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
            self?.isCommandStreamUnavailable = false
        }

        self.commandStreams.onUnexpectedDisconnect = { [weak self] in
            self?.startCommandStreamReconnectLoopIfNeeded()
        }

        self.commandStreams.onOpenConnectEndpointsChanged = { [weak self] snapshots in
            self?.liftOpenConnectAuthDeferralForConnectedEndpoints(snapshots)
        }
    }

    /// Delay before command-stream reconnect attempt number `attempt` (0-based): 1, 2, 4, 8, 16 s and
    /// then the cap. There is no attempt limit: the loop only ends once the stream is back or the
    /// tunnel is gone.
    public nonisolated static func commandStreamReconnectDelay(
        attempt: Int,
        baseDelay: TimeInterval = 1.0,
        maxDelay: TimeInterval = 30.0
    ) -> TimeInterval {
        let exponent = min(max(attempt, 0), 20)
        return min(max(0, baseDelay) * Double(1 << exponent), max(0, maxDelay))
    }

    private func shouldKeepReconnectingCommandStream(generation: UInt64) -> Bool {
        !Task.isCancelled
            && streamReconnectGeneration == generation
            && connectionPhase.isConnected
            && !isConnecting
            && !isDisconnecting
            && !tunnelController.usingSimulatedBackend
            && !commandStreams.isConnected
    }

    private func startCommandStreamReconnectLoopIfNeeded() {
        guard !isStreamReconnecting,
              streamReconnectTask == nil,
              connectionPhase.isConnected,
              !isConnecting,
              !isDisconnecting,
              !tunnelController.usingSimulatedBackend,
              !commandStreams.isConnected else {
            return
        }

        streamReconnectGeneration &+= 1
        let reconnectGen = streamReconnectGeneration
        isStreamReconnecting = true
        streamReconnectTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.streamReconnectGeneration == reconnectGen {
                    self.isStreamReconnecting = false
                    self.streamReconnectTask = nil
                }
            }
            guard let self else { return }
            while self.shouldKeepReconnectingCommandStream(generation: reconnectGen) {
                let attempt = self.streamReconnectAttempt
                self.streamReconnectAttempt += 1
                if attempt >= Self.commandStreamUnavailableThreshold {
                    self.isCommandStreamUnavailable = true
                }
                let delay = Self.commandStreamReconnectDelay(
                    attempt: attempt,
                    baseDelay: self.commandStreamReconnectBaseDelay,
                    maxDelay: self.commandStreamReconnectMaxDelay
                )
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                } catch {
                    break
                }
                guard self.shouldKeepReconnectingCommandStream(generation: reconnectGen) else {
                    break
                }

                if let handshake = try? await self.tunnelController.requestHandshake() {
                    guard self.shouldKeepReconnectingCommandStream(generation: reconnectGen) else {
                        break
                    }
                    await self.commandStreams.connectAndAwaitReadiness(
                        handshake: handshake,
                        expectsGroups: !self.library.groups.isEmpty,
                        timeout: 0.8,
                        preservingPendingAuthentication: self.handshakeMatchesAppliedBaseline(handshake)
                    )
                }
            }
        }
    }

    /// Everything that only makes sense while one tunnel session is up.
    private func resetRuntimeSessionState() {
        streamReconnectAttempt = 0
        cancelStreamReconnect()
        commandStreams.disconnect()
        clearAppliedRuntimeState()
        isCommandStreamUnavailable = false
        hasDeferredAutomaticReload = false
        deferredAutomaticReloadIsForced = false
        autoPresentedOpenConnectChallenges.removeAll()
        reloadedOpenConnectErrorSignatures.removeAll()
        liftOpenConnectAuthDeferral(endpointTag: nil)
    }

    /// The command stream is being re-attached to the very service the store believes is running, so
    /// a pending interactive challenge is still valid and will be re-delivered by upstream.
    private func handshakeMatchesAppliedBaseline(_ handshake: TunnelHandshakeResponse) -> Bool {
        guard let appliedScenarioID, let appliedRuntimeFingerprint, !appliedRuntimeFingerprint.isEmpty else {
            return false
        }
        return TunnelController.handshake(
            handshake,
            confirmsScenarioID: appliedScenarioID,
            runtimeFingerprint: appliedRuntimeFingerprint
        )
    }

    /// A challenge kept across a stream suspension is only valid for the service it came from. When
    /// the extension reports something else than the applied baseline (it was restarted meanwhile),
    /// drop what was retained before the baseline is rewritten from that handshake.
    private func discardRetainedChallengesIfServiceChanged(_ handshake: TunnelHandshakeResponse) {
        guard !commandStreams.isConnected,
              commandStreams.hasPendingOpenConnectChallenge,
              !handshakeMatchesAppliedBaseline(handshake) else {
            return
        }
        commandStreams.disconnect()
        autoPresentedOpenConnectChallenges.removeAll()
        liftOpenConnectAuthDeferral(endpointTag: nil)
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

    /// Live Tailscale endpoint states, each with the name of its line (`lineName`) so no surface has
    /// to show the internal endpoint tag.
    public var tailscaleEndpoints: [TailscaleRuntimeSnapshot] {
        commandStreams.tailscaleEndpoints.map { snapshot in
            var named = snapshot
            named.lineName = lineName(forEndpointTag: snapshot.endpointTag)
            return named
        }
    }

    /// Live OpenConnect endpoint states, each with the name of its line (`lineName`).
    public var openConnectEndpoints: [OpenConnectRuntimeSnapshot] {
        commandStreams.openConnectEndpoints.map { snapshot in
            var named = snapshot
            named.lineName = lineName(forEndpointTag: snapshot.endpointTag)
            return named
        }
    }

    private func lineName(forEndpointTag tag: String) -> String? {
        guard let name = library.lines.first(where: { $0.id == tag })?.name
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        return name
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

    /// A connect or reload is being carried out right now: rule-set prefetch, compile, waiting for
    /// the system extension, tunnel start. Covers user requests, queued requests, automatic reconnect
    /// attempts and automatic reloads. `disconnect()` cancels it reliably.
    public var isConnectInFlight: Bool {
        isConnecting || connectsWaitingForDisconnect > 0
    }

    /// Automatic reconnection is armed: a retry is waiting for its delay, for the network or for
    /// wake. `disconnect()` cancels it.
    public var isAutomaticReconnectScheduled: Bool {
        recoveryCoordinator.hasScheduledReconnect
    }

    /// The name of the scenario the tunnel is running, for titles and banners: `nil` while not
    /// connected. Never an internal ID: the name in the library; for a scenario deleted (by itself or
    /// with its source) while it runs, the name it had in the configuration that runs, marked
    /// "（已删除）"; "已删除的场景" when even that is not known.
    ///
    /// Usage: a title showing what runs, else what is selected:
    /// `store.runningScenarioDisplayName ?? store.activeScenario?.name ?? "未选择场景"`.
    public var runningScenarioDisplayName: String? {
        guard connectionPhase.isConnected, let appliedScenarioID, !appliedScenarioID.isEmpty else {
            return nil
        }
        return scenarioDisplayName(forID: appliedScenarioID)
    }

    /// The name people see for a scenario ID (see `runningScenarioDisplayName`).
    func scenarioDisplayName(forID scenarioID: String) -> String {
        if let scenario = library.scenarios.first(where: { $0.id == scenarioID }) {
            return scenario.name
        }
        if let applied = appliedConfiguration?.library.scenarios.first(where: { $0.id == scenarioID }),
           !applied.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(applied.name)（已删除）"
        }
        return Self.deletedScenarioName
    }

    /// What stands for a scenario that is gone and whose name is not known any more.
    public nonisolated static let deletedScenarioName = "已删除的场景"

    /// Non-nil while connected with a different scenario selected than the one running: the names to
    /// show as "running A, applying switches to B" (never internal IDs, see
    /// `runningScenarioDisplayName`).
    public var pendingScenarioSwitch: (running: String, target: String)? {
        guard connectionPhase.isConnected,
              let appliedScenarioID,
              appliedScenarioID != activeScenarioID else {
            return nil
        }
        let runningName = scenarioDisplayName(forID: appliedScenarioID)
        let targetName = activeScenario?.name ?? Self.deletedScenarioName
        return (runningName, targetName)
    }

    public func clearError() {
        lastError = nil
        runtimeLastError = nil
    }

    public func clearNotice() {
        lastNotice = nil
    }

    /// Shows `message` where every other notice of the store appears (`lastNotice`). For events a
    /// host UI notices itself (the macOS control socket could not start, a file was exported, ...),
    /// so they reach the user through the same banner instead of a private one. Blank text is ignored.
    public func postNotice(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        lastNotice = trimmed
    }

    /// What to show for a runtime failure: an engine error (sing-box refusing the configuration at
    /// check or start time, in English) becomes one Chinese sentence naming the line or group, with
    /// the engine's words kept as the detail (`CoreErrorHumanizer.humanizeEngineError`); anything
    /// else is shown as it is. Only for display: recovery decisions keep using the original text.
    private func readableRuntimeMessage(_ message: String) -> String {
        // The engine's tags are the IDs of the configuration it runs; the saved library names
        // them just as well unless the object was deleted since.
        for candidate in [appliedConfiguration?.library, library].compactMap({ $0 })
        where CoreErrorHumanizer.engineSubject(in: message, library: candidate) != nil {
            return CoreErrorHumanizer.humanizeEngineError(message, library: candidate) ?? message
        }
        return CoreErrorHumanizer.humanizeEngineError(message, library: library) ?? message
    }

    /// The last runtime failure put into `lastError` in readable form, with the original text it was
    /// made from. Recovery decisions (`NetworkRecoveryCoordinator.classifyFailure`) look for the
    /// core's own words, which the readable form may no longer contain.
    @ObservationIgnored private var lastRuntimeFailure: (shown: String, original: String)?

    /// Shows a runtime failure (`lastError`, `runtimeLastError`) readably and remembers its original.
    private func showRuntimeFailure(original: String, readableFrom displayText: String? = nil) {
        let readable = readableRuntimeMessage(displayText ?? original)
        lastError = readable
        runtimeLastError = readable
        lastRuntimeFailure = (readable, original.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The text to judge a failure by when all there is to go on is `lastError`: the original of a
    /// runtime failure this store showed, `lastError` itself otherwise (it changed since).
    private func recoveryText(forShown shown: String?) -> String? {
        if let failure = lastRuntimeFailure, failure.shown == shown {
            return failure.original
        }
        return shown
    }

    /// The system error behind a failure, to judge it by domain and code
    /// (`NetworkRecoveryCoordinator.isTerminalSystemError`) instead of its localized text:
    /// - `error` itself when it is one: a preferences error that `mappingPreferencesSaveError`
    ///   passed through unchanged (saving the VPN configuration before the start);
    /// - else `lastDisconnectError` (the backend's, see `TunnelBackendControlling.lastDisconnectError`)
    ///   when this failure reports it: the failure's text is its description (a session that went
    ///   down), or `error` is the start that failed with it (`TunnelControllerError.startFailed`
    ///   carrying that description: the session went down while starting, or the system refused to
    ///   start it, `NetworkExtensionTunnelBackend.requestSessionStart`). The backend forgets the
    ///   error when the next start begins, and the text must match: an earlier error is never
    ///   taken for another failure.
    /// `nil` otherwise: the failure is judged by its words (the core's text).
    nonisolated static func systemError(behind error: Error?, message: String, lastDisconnectError: NSError?) -> Error? {
        if let error, NetworkRecoveryCoordinator.isTerminalSystemError(error) != nil {
            return error
        }
        guard let lastDisconnectError else {
            return nil
        }
        let text = lastDisconnectError.localizedDescription
        if message.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) {
            return lastDisconnectError
        }
        if case TunnelControllerError.startFailed(let started)? = error, started == text {
            return lastDisconnectError
        }
        return nil
    }

    /// The text to judge `error` by: the core's original message where there is one (a humanized
    /// core error may have lost the words `classifyFailure` looks for, e.g. "校验"), its description
    /// otherwise.
    nonisolated static func recoveryText(for error: Error) -> String {
        if let coreError = error as? CoreBridgeError, let raw = coreError.rawCoreMessage {
            return raw
        }
        return error.localizedDescription
    }

    /// Shows `message` as the current error (`lastError`). With `affectsRuntime` it also counts as a
    /// runtime failure (`runtimeLastError`, which e.g. turns the macOS menu bar icon into its
    /// failure state); leave it off for problems that do not concern the tunnel. Blank text is ignored.
    public func postError(_ message: String, affectsRuntime: Bool = false) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        lastError = trimmed
        if affectsRuntime {
            runtimeLastError = trimmed
        }
    }

    // MARK: - Lifecycle

    /// Loads the library and credentials and brings the runtime up. Idempotent: a no-op once the
    /// library is loaded, and concurrent callers share a single run. After a failure
    /// (`bootstrapFailure`) calling it again retries.
    public func bootstrap() async {
        Self.purgeLegacyDownloadCacheIfNeeded()
        if isBootstrapped {
            // A reload may have loaded the library before bootstrap got to it; what follows loading
            // is still part of bootstrapping.
            await bootstrapTailTask?.value
            return
        }
        if let bootstrapTask {
            await bootstrapTask.value
            await bootstrapTailTask?.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runBootstrap()
            self.bootstrapTask = nil
        }
        bootstrapTask = task
        await task.value
        await bootstrapTailTask?.value
    }

    private func runBootstrap() async {
        guard !isBootstrapped else {
            // `reloadFromDisk()` loaded the library while this run was waiting for its turn, and it
            // started the tail itself.
            return
        }
        beginBusy()
        defer { endBusy() }

        bootstrapFailure = nil

        let loadResult: LibraryLoadResult
        do {
            loadResult = try libraryStore.loadOrInitialize(using: coreBridge)
        } catch {
            await finishBootstrap(failure: BootstrapFailure.classify(error, whileLoadingCredentials: false))
            return
        }
        let loadedCredentials: [String: String]
        do {
            loadedCredentials = try secretStore.loadCredentials()
        } catch {
            // Never continue with an empty credential map: the next save would overwrite the keychain.
            await finishBootstrap(failure: BootstrapFailure.classify(error, whileLoadingCredentials: true))
            return
        }

        adoptLoadedLibrary(loadResult, credentials: loadedCredentials)
        await runBootstrapTailOnce()
    }

    /// The library and its credentials were read: make them the store's state. Shared by
    /// `bootstrap()` and a `reloadFromDisk()` that gets there first.
    private func adoptLoadedLibrary(_ loadResult: LibraryLoadResult, credentials loadedCredentials: [String: String]) {
        self.library = loadResult.library
        self.libraryMutationVersion &+= 1
        self.credentials = loadedCredentials
        let persistedReport = libraryStore.loadMigrationReport()
        if let summary = loadResult.migrationSummary {
            // The summary carries the migrated plaintext secrets; keep only the report part around.
            var sanitized = summary
            sanitized.credentials = [:]
            self.migrationSummary = sanitized
            self.migrationSummaryDate = persistedReport
                .map { Date(timeIntervalSince1970: TimeInterval($0.migratedAt)) } ?? now()
            self.lastNotice = summary.migrationNotice
        } else if let persistedReport {
            self.migrationSummary = persistedReport.summary(library: loadResult.library)
            self.migrationSummaryDate = Date(timeIntervalSince1970: TimeInterval(persistedReport.migratedAt))
        }
        if loadResult.restoredFromKeychainMirror {
            // The library file lives in purgeable storage (tvOS) and was gone at launch.
            self.lastNotice = "配置库文件被系统清理，已从备份恢复"
        }
        syncLibraryKeychainMirrorStatus()
        self.isBootstrapped = true
        self.bootstrapFailure = nil
        self.lastError = nil
        self.runtimeLastError = nil
    }

    private func runBootstrapTailOnce() async {
        guard !didStartBootstrapTail else {
            return
        }
        didStartBootstrapTail = true
        await runBootstrapTail()
    }

    /// Everything bootstrapping does once the library is loaded: mirror the tunnel state, attach
    /// the command stream, start network monitoring, arm the subscription timer and auto-connect.
    private func runBootstrapTail() async {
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
        await inferUserDisconnectAtLaunchIfNeeded()
        recoveryCoordinator.recordObservedTunnelState(online: tunnelController.phase.isConnected)
        if !tunnelController.usingSimulatedBackend {
            recoveryCoordinator.startMonitoring()
        }
        scheduleSubscriptionAutoUpdateTimer()
        if !tunnelController.usingSimulatedBackend,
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
                try? await self.performConnect(
                    ConnectRequest(scenarioID: self.activeScenarioID, origin: .automaticRetry)
                )
            }
        }
    }

    private func finishBootstrap(failure: BootstrapFailure) async {
        bootstrapFailure = failure
        lastError = failure.message
        runtimeLastError = failure.message
        // Mirror the tunnel state so a session that is already running stays visible and can be
        // stopped, but start neither network monitoring nor automatic reconnection: the store only
        // holds a placeholder library and must not connect (or write an envelope) with it.
        await tunnelController.prepare()
        wasTunnelActive = tunnelController.phase.isActive
    }

    /// The tunnel was up when the previous host process last looked, in this very boot and login
    /// session, and is down now with a clean stop: the user switched it off (System Settings,
    /// Control Center) while the app was not running. Honour that instead of reconnecting behind
    /// their back. After logging out and in again (macOS) the stop proves nothing and is ignored.
    private func inferUserDisconnectAtLaunchIfNeeded() async {
        guard !tunnelController.phase.isActive,
              !recoveryCoordinator.explicitDisconnect,
              recoveryCoordinator.previousProcessSawTunnelOnlineThisBoot,
              recoveryCoordinator.previousProcessSharedThisLoginSession else {
            return
        }
        let intentEpoch = userIntentEpoch
        let probe = await tunnelController.probeLastDisconnect()
        // The probe is an IPC round trip. A connect (or disconnect) the user asked for meanwhile is
        // what they want NOW; a guess about what they did before launch must not overwrite it.
        guard userIntentEpoch == intentEpoch, !isConnecting, !recoveryCoordinator.explicitDisconnect else {
            return
        }
        if recoveryCoordinator.shouldTreatLaunchStateAsUserDisconnect(
            isTunnelActiveNow: tunnelController.phase.isActive,
            lastDisconnect: probe
        ) {
            recoveryCoordinator.recordUserDisconnectIntent()
        }
    }

    // MARK: - Bootstrap Recovery

    /// Runs `bootstrap()` again after a failure. No-op once the library is loaded.
    public func retryBootstrap() async {
        guard !isBootstrapped else { return }
        await bootstrap()
    }

    /// Recovery for `BootstrapFailureKind.legacyMigration`: creates a brand-new default library
    /// without consulting the legacy vault (which is left untouched) and loads it.
    public func skipLegacyMigrationAndStartFresh() async throws {
        guard !isBootstrapped, let failure = bootstrapFailure, failure.canSkipLegacyMigration else {
            throw AppStoreError.recoveryNotApplicable("当前没有可以跳过的旧库迁移失败")
        }
        try libraryStore.initializeFreshLibrarySkippingLegacyMigration()
        await bootstrap()
        if isBootstrapped {
            lastNotice = "已跳过旧版配置库迁移并创建全新配置库，旧库文件未被改动"
        }
    }

    /// Recovery for `BootstrapFailureKind.libraryUnreadable`: moves the unreadable library file to a
    /// timestamped backup next to it, creates a brand-new default library and loads it.
    /// Returns the backup location (`nil` when the file turned out to be readable after all).
    @discardableResult
    public func backupUnreadableLibraryAndReset() async throws -> URL? {
        guard !isBootstrapped, let failure = bootstrapFailure, failure.canBackupAndReset else {
            throw AppStoreError.recoveryNotApplicable("当前没有需要备份并重置的配置库")
        }
        let backupURL = try libraryStore.backupUnreadableLibraryFile(now: now())
        try libraryStore.initializeFreshLibrarySkippingLegacyMigration()
        await bootstrap()
        if isBootstrapped, let backupURL {
            lastNotice = "无法读取的配置库已备份为 \(backupURL.lastPathComponent)，并已重置为全新配置库"
        }
        return backupURL
    }

    /// The keychain account the unreadable credentials are set aside under: "<account>.unreadable-" and
    /// the time in `timeZone` (this Mac's / device's by default, as Keychain Access and the system log
    /// show times), e.g. "credentials-v3.unreadable-20261211-093515". Names made earlier in UTC stay
    /// as they are. Never shown in the app: see `unreadableCredentialsBackupNote`.
    nonisolated static func unreadableCredentialsBackupAccount(_ account: String, at date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(account).unreadable-\(formatter.string(from: date))"
    }

    #if os(macOS)
    nonisolated public static let unreadableCredentialsBackupShowsKeychainAccessHint = true
    #else
    nonisolated public static let unreadableCredentialsBackupShowsKeychainAccessHint = false
    #endif

    /// The one sentence any text about `resetUnreadableCredentials()` uses for the backup, without
    /// final punctuation: 「原数据已另存一份备份」, and on macOS where to find it. Searching "xdial" in
    /// Keychain Access lists it (its name there is the keychain service,
    /// `com.kafeifei.xdial.v3.credentials`; checked on macOS 26). iOS and tvOS have no keychain app,
    /// so no hint there. The item's account name is not for users: it goes to the system log.
    nonisolated public static func unreadableCredentialsBackupNote(
        keychainAccessHint: Bool = unreadableCredentialsBackupShowsKeychainAccessHint
    ) -> String {
        keychainAccessHint ? "原数据已另存一份备份，可在「钥匙串访问」中搜索 xdial 找到" : "原数据已另存一份备份"
    }

    private static let credentialsLog = Logger(subsystem: BuildIdentity.appBundleID, category: "credentials")

    /// Recovery for a credential blob that exists in the keychain but cannot be decoded
    /// (`BootstrapFailure.canResetCredentials`): retrying can never succeed, and without a way out
    /// the app would be stuck on the failure screen for good.
    ///
    /// The unreadable data is first copied, byte for byte, to another keychain item (same service,
    /// account `<credential account>.unreadable-<timestamp>`; it never leaves the keychain), then
    /// the credentials are reset to empty and loading continues. The library itself is untouched:
    /// lines, groups, scenarios and rules are all still there, only the secrets have to be entered
    /// again. `lastNotice` names the lines concerned; `linesMissingCredentials` lists them.
    ///
    /// Returns the account name of the backup item (empty when nothing was reset); it is logged, not
    /// for display: texts say `unreadableCredentialsBackupNote()` instead. Throws
    /// `AppStoreError.recoveryNotApplicable` for any other failure, in particular for a keychain
    /// that merely cannot be read right now (locked): that one is retried, never reset.
    @discardableResult
    public func resetUnreadableCredentials() async throws -> String {
        guard !isBootstrapped, let failure = bootstrapFailure, failure.canResetCredentials else {
            throw AppStoreError.recoveryNotApplicable("当前没有需要重置的损坏凭据")
        }
        let service = BuildIdentity.credentialKeychainService
        let account = BuildIdentity.credentialKeychainAccount
        let accessGroup = KeychainStore.defaultAccessGroup
        // Read it again: only what really is undecodable right now may be replaced.
        guard let rawData = try secretStore.loadSecretData(service: service, account: account, accessGroup: accessGroup) else {
            // Gone meanwhile: nothing to reset, plain loading will do.
            await bootstrap()
            return ""
        }
        guard (try? JSONDecoder().decode([String: String].self, from: rawData)) == nil else {
            // Readable after all.
            await bootstrap()
            return ""
        }
        let backupAccount = Self.unreadableCredentialsBackupAccount(account, at: now())
        // The backup comes first: if it cannot be written, nothing is reset.
        try secretStore.saveSecretData(rawData, service: service, account: backupAccount, accessGroup: accessGroup)
        try secretStore.saveCredentials([:])
        Self.credentialsLog.notice(
            "Unreadable credentials reset; original data kept in keychain item service=\(service, privacy: .public) account=\(backupAccount, privacy: .public)"
        )

        await bootstrap()
        if isBootstrapped {
            let affected = linesMissingCredentials.map(\.name)
            var notice = "钥匙串里的凭据数据已损坏，已重置（\(Self.unreadableCredentialsBackupNote())）。"
            if affected.isEmpty {
                notice += "当前没有线路需要重新填写密码。"
            } else {
                let preview = affected.prefix(8).map { "「\($0)」" }.joined(separator: "、")
                let tail = affected.count > 8 ? " 等 \(affected.count) 条线路" : ""
                notice += "请为这些线路重新填写密码或密钥：\(preview)\(tail)。"
            }
            lastNotice = notice
        }
        return backupAccount
    }

    /// Lines that reference a credential (password, key, token, cookie) the keychain does not hold:
    /// they cannot connect until it is entered again. Empty in normal operation; non-empty after
    /// `resetUnreadableCredentials()` or when a secret was removed behind the app's back.
    ///
    /// Same judgement as the compiler and the editor rules: a reference the line's protocol reads
    /// (`XDialLine.credentialRefsInUse`) with no non-empty stored value, also for protocols whose
    /// password is optional (SOCKS, HTTP, SSH, Hysteria2, OpenConnect…): the compiler refuses such a
    /// line ("缺少凭据") until the secret is typed again or the field is cleared on purpose. An
    /// editor save that leaves the field untouched keeps the reference (`XDialEditorMerge.lineUpdate`),
    /// so the line stays in this list.
    public var linesMissingCredentials: [XDialLine] {
        library.lines.filter { line in
            line.credentialRefsInUse.contains { (credentials[$0] ?? "").isEmpty }
        }
    }

    /// Hides the migration report for good (also removes the persisted copy).
    public func dismissMigrationSummary() {
        migrationSummary = nil
        migrationSummaryDate = nil
        libraryStore.clearMigrationReport()
    }

    private func retryBootstrapIfPossiblyTransient() async {
        guard !isBootstrapped,
              bootstrapTask == nil,
              bootstrapFailure?.isPossiblyTransient == true else {
            return
        }
        await bootstrap()
    }

    public func attachCommandStreamsIfConnected() async {
        guard isBootstrapped,
              tunnelController.phase.isConnected,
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
            // Decide before the baseline is rewritten from this very handshake.
            let keepsPendingAuthentication = handshakeMatchesAppliedBaseline(handshake)
            syncConnectedBaseline(from: handshake)
            guard !self.commandStreams.isConnected else {
                return
            }
            await commandStreams.connectAndAwaitReadiness(
                handshake: handshake,
                expectsGroups: !library.groups.isEmpty,
                preservingPendingAuthentication: keepsPendingAuthentication
            )
        }
    }

    public func handleScenePhase(isActive: Bool) async {
        guard isBootstrapped else {
            if isActive {
                await retryBootstrapIfPossiblyTransient()
            }
            return
        }
        if !isActive {
            cancelStreamReconnect()
            wakeHealthCheckTask?.cancel()
            wakeHealthCheckTask = nil
            // The tunnel keeps running. Keep a pending interactive challenge (and with it the auth
            // sheet and whatever the user typed) across a trip to an authenticator app.
            commandStreams.suspendPreservingPendingAuthentication()
            return
        }
        await resumeHostActivity()
    }

    public func handleHostDidBecomeActive() async {
        guard isBootstrapped else {
            await retryBootstrapIfPossiblyTransient()
            return
        }
        await resumeHostActivity()
    }

    private func resumeHostActivity() async {
        reloadIfExternallyModified()
        await tunnelController.prepare()
        if tunnelController.phase.isConnected {
            wasTunnelActive = true
            if let handshake = tunnelController.lastHandshake {
                // Must be judged against the baseline as it was BEFORE this handshake replaces it.
                discardRetainedChallengesIfServiceChanged(handshake)
                syncConnectedBaseline(from: handshake)
            } else if appliedScenarioID == nil {
                reconcileConnectedBaselineState()
            }
            await attachCommandStreamsIfConnected()
        } else if !tunnelController.phase.isActive {
            wasTunnelActive = false
            clearAppliedRuntimeState()
        }
        // Task timers do not advance while the machine sleeps; re-arm against the wall clock.
        scheduleSubscriptionAutoUpdateTimer()
    }

    public func prepareForHostExit() {
        recoveryCoordinator.stopMonitoring()
        cancelStreamReconnect()
        wakeHealthCheckTask?.cancel()
        wakeHealthCheckTask = nil
        envelopeRefreshTask?.cancel()
        envelopeRefreshTask = nil
        autoUpdateTimerTask?.cancel()
        autoUpdateTimerTask = nil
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

    /// Reads the library and credentials again (the CLI or another process wrote them).
    ///
    /// When the library never finished loading in this process (`bootstrap()` failed, or has not run
    /// yet) this IS the load: it goes through the same steps as `bootstrap()`, and everything
    /// bootstrap does after loading (tunnel state, network monitoring, launch auto-connect, the
    /// subscription timer) is started as well, so the store is never "loaded" with half of its
    /// lifecycle missing. `bootstrap()` awaits that part when called afterwards.
    public func reloadFromDisk() throws {
        guard isBootstrapped else {
            let loadResult = try libraryStore.loadOrInitialize(using: coreBridge)
            let loadedCredentials = try secretStore.loadCredentials()
            adoptLoadedLibrary(loadResult, credentials: loadedCredentials)
            startBootstrapTailAfterReload()
            return
        }
        // Credentials first. Reading the library commits its digest ("this is what is on disk and in
        // memory"): if the keychain read failed after that, the store would keep the previous library
        // while believing it had seen the new file, never reload it, and overwrite it on the next save.
        let reloadedCredentials = try secretStore.loadCredentials()
        let reloadedLibrary = try libraryStore.reload()
        self.library = reloadedLibrary
        self.libraryMutationVersion &+= 1
        self.credentials = reloadedCredentials
        self.lastError = nil
        self.runtimeLastError = nil
        libraryDidChange()
    }

    private func startBootstrapTailAfterReload() {
        guard !didStartBootstrapTail, bootstrapTailTask == nil else {
            return
        }
        bootstrapTailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // A failed `bootstrap()` may still be mirroring the tunnel state.
            await self.bootstrapTask?.value
            self.beginBusy()
            await self.runBootstrapTailOnce()
            self.bootstrapTailTask = nil
            self.endBusy()
        }
    }

    /// Validates and persists the library (and, when given, the complete credential map) as one
    /// unit. On any failure the file on disk, the keychain and the in-memory state all keep
    /// describing the same configuration: if the keychain write fails after the library file was
    /// written, the file is rolled back to the previous library before the error is rethrown.
    public func saveLibrary(
        _ updated: XDialLibrary,
        credentials updatedCredentials: [String: String]? = nil
    ) throws {
        try persistLibrary(updated, credentials: updatedCredentials, updatesLastError: true)
    }

    private func persistLibrary(
        _ updated: XDialLibrary,
        credentials updatedCredentials: [String: String]?,
        updatesLastError: Bool
    ) throws {
        guard isBootstrapped else {
            throw LibraryStoreError.corruptedVault("配置库尚未成功加载，已拒绝写入以保护现有数据")
        }
        try coreBridge.validateLibrary(updated)
        let previousLibrary = library
        // Credentials only this save's removed references pointed at go with them: a line that was
        // deleted, replaced by an import or a refresh, or edited so that a field no longer has a
        // secret, must not leave that secret behind in the keychain. Only references that existed
        // before and are gone now are touched; a credential that was never referenced (set ahead of
        // the line that will use it) stays.
        let droppedRefs = Self.credentialRefs(in: previousLibrary).subtracting(Self.credentialRefs(in: updated))
        var updatedCredentials = updatedCredentials
        if var explicit = updatedCredentials {
            for ref in droppedRefs {
                explicit.removeValue(forKey: ref)
            }
            updatedCredentials = explicit
        }
        // Whatever happens below, report what the keychain copy looks like afterwards.
        defer { syncLibraryKeychainMirrorStatus() }
        do {
            try libraryStore.save(updated)
        } catch let storeError as LibraryStoreError {
            if updatesLastError, case .externalModificationDetected = storeError {
                self.lastError = storeError.localizedDescription
            }
            throw storeError
        }

        var committedCredentials = self.credentials
        if let updatedCredentials {
            do {
                try secretStore.saveCredentials(updatedCredentials)
                committedCredentials = updatedCredentials
            } catch let credentialError {
                // The library file is already on disk but its credentials are not in the keychain.
                // Put the previous library back so no reader (this process, the CLI, the next launch)
                // sees a library whose secrets were never stored.
                do {
                    try libraryStore.save(previousLibrary)
                } catch let rollbackError {
                    // The file could not be restored. Follow what is really persisted (new library,
                    // old credentials) rather than leaving memory describing a state that is nowhere.
                    self.library = updated
                    self.libraryMutationVersion &+= 1
                    libraryDidChange()
                    let failure = AppStoreError.credentialSaveFailedLibraryNotRolledBack(
                        credentialError: credentialError.localizedDescription,
                        rollbackError: rollbackError.localizedDescription
                    )
                    if updatesLastError {
                        self.lastError = failure.localizedDescription
                    }
                    throw failure
                }
                throw credentialError
            }
        } else if droppedRefs.contains(where: { committedCredentials[$0] != nil }) {
            // The caller only saved the library. Dropping the orphans is housekeeping: when the
            // keychain cannot be written now they simply stay (unused) and the save still stands.
            var pruned = committedCredentials
            for ref in droppedRefs {
                pruned.removeValue(forKey: ref)
            }
            if (try? secretStore.saveCredentials(pruned)) != nil {
                committedCredentials = pruned
            }
        }

        self.library = updated
        self.libraryMutationVersion &+= 1
        self.credentials = committedCredentials
        if updatesLastError {
            self.lastError = nil
        }
        libraryDidChange()
    }

    private func syncLibraryKeychainMirrorStatus() {
        let status = libraryStore.keychainMirrorStatus
        if libraryKeychainMirrorStatus != status {
            libraryKeychainMirrorStatus = status
        }
    }

    /// Non-nil while the saved library only exists in storage the system may purge (tvOS: its
    /// keychain copy could not be written, for example because the library is too large). Meant to
    /// be shown as a standing warning; it clears itself once a save manages to write the copy.
    public var libraryStorageWarning: String? {
        guard let reason = libraryKeychainMirrorStatus.failureMessage else {
            return nil
        }
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            ? "配置仅保存在可能被系统清理的缓存目录，目前没有备份"
            : "配置仅保存在可能被系统清理的缓存目录，目前没有备份（\(trimmed)）"
    }

    /// Follow-up work after the in-memory library (or credentials) changed.
    private func libraryDidChange() {
        if connectionPhase.isConnected {
            refreshPendingRuntimeChangesState()
        } else {
            hasPendingRuntimeChanges = false
            pendingRuntimeChangesError = nil
            scheduleDisconnectedStartEnvelopeRefreshIfNeeded()
        }
        pruneSubscriptionAutoUpdateState()
        scheduleSubscriptionAutoUpdateTimer()
    }

    public func setCredential(_ secret: String?, forRef ref: String) throws {
        guard isBootstrapped else {
            // The in-memory credential map is a placeholder until the keychain was really read:
            // writing it back would wipe every stored secret.
            throw LibraryStoreError.corruptedVault("配置库尚未成功加载，已拒绝写入以保护现有数据")
        }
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

    // MARK: Object IDs & explicit creation

    /// Whether `id` is free for a new object of `kind` (lines and groups share one namespace).
    public func isObjectIDAvailable(_ id: String, kind: XDialObjectKind) -> Bool {
        !library.containsObject(id: id, kind: kind)
    }

    /// The ID to create a new object of `kind` named `name` with; users never type IDs. Readable
    /// where the name allows (`line-hk-01`), `line-3fa2c1` for an all-CJK name, the same for the
    /// same name, never one already in the library or reserved (`XDialLibrary.uniqueID`). Take it
    /// right before checking and saving the new object, from its final name.
    public func suggestedObjectID(basedOn name: String, kind: XDialObjectKind) -> String {
        library.uniqueID(basedOn: name, kind: kind)
    }

    private func ensureObjectIDAvailable(_ id: String, kind: XDialObjectKind) throws {
        guard let existing = library.conflictDescription(forID: id, kind: kind) else {
            return
        }
        let error = AppStoreError.objectIDConflict(kind: kind, id: id, existing: existing)
        self.lastError = error.localizedDescription
        throw error
    }

    /// Adds a NEW source. Unlike `upsertSource`, an ID that is already taken is rejected with
    /// `AppStoreError.objectIDConflict` instead of silently replacing the existing object.
    public func createSource(_ source: XDialSource) throws {
        try ensureObjectIDAvailable(source.id, kind: .source)
        try upsertSource(source)
    }

    /// Adds a NEW line; rejects an ID already used by a line, a group or the engine.
    public func createLine(
        _ line: XDialLine,
        secret: String? = nil,
        totpSecret: String? = nil,
        obfsPassword: String? = nil,
        openConnectCookie: String? = nil
    ) throws {
        let prepared = Self.lineWithSecrets(
            line,
            secret: secret,
            totpSecret: totpSecret,
            obfsPassword: obfsPassword,
            openConnectCookie: openConnectCookie
        )
        try createLine(prepared.line, credentials: prepared.credentials)
    }

    /// Adds a NEW line together with its secrets in one atomic save; rejects an ID already used by a
    /// line, a group or the engine before anything is written. See `upsertLine(_:credentials:)` for
    /// how `lineCredentials` is keyed.
    ///
    /// A secret the new line writes under a reference another line already holds (an old or
    /// hand-edited library may hold `line:<id>:secret` for another line) never overwrites that
    /// line's secret: the new line gets the reference with a counter (`line:<id>:secret:2`) instead.
    /// Pointing at another line's reference without writing a value shares it, as before.
    public func createLine(_ line: XDialLine, credentials lineCredentials: [String: String]) throws {
        try ensureObjectIDAvailable(line.id, kind: .line)
        let taken = library.lines.reduce(into: Set<String>()) { $0.formUnion($1.credentialRefs) }
        let separated = XDialEditorMerge.separatingWrittenSecrets(of: line, credentials: lineCredentials, from: taken)
        try upsertLine(separated.line, credentials: separated.credentials)
    }

    /// Adds a NEW group; rejects an ID already used by a line, a group or the engine.
    public func createGroup(_ group: XDialLineGroup) throws {
        try ensureObjectIDAvailable(group.id, kind: .group)
        try upsertGroup(group)
    }

    /// Adds a NEW rule set; rejects an ID that is already taken.
    public func createRuleSet(_ ruleSet: XDialRuleSet) throws {
        try ensureObjectIDAvailable(ruleSet.id, kind: .ruleSet)
        try upsertRuleSet(ruleSet)
    }

    /// Adds a NEW scenario; rejects an ID that is already taken.
    public func createScenario(_ scenario: XDialScenario) throws {
        try ensureObjectIDAvailable(scenario.id, kind: .scenario)
        try upsertScenario(scenario)
    }

    // MARK: Deletion impact previews

    /// What `deleteSource(id:forceCascade:)` would remove and rewrite. `requiresForce` tells whether
    /// a plain delete would be rejected.
    public func sourceDeletionImpact(sourceID: String) -> DeletionImpact {
        markingRunningScenario(library.sourceDeletionImpact(sourceID: sourceID))
    }

    /// What `deleteScenario(id:)` takes along (its rules), and whether the connection runs it.
    public func scenarioDeletionImpact(scenarioID: String) -> DeletionImpact {
        markingRunningScenario(library.scenarioDeletionImpact(scenarioID: scenarioID))
    }

    /// Sets `removesRunningScenario`: deleting a scenario neither stops nor switches the connection,
    /// it keeps running that scenario until "立即应用" (or the next connect).
    private func markingRunningScenario(_ impact: DeletionImpact) -> DeletionImpact {
        var impact = impact
        if connectionPhase.isConnected, let running = appliedScenarioID {
            impact.removesRunningScenario = impact.removedScenarios.contains { $0.id == running }
        }
        return impact
    }

    /// What `deleteLine(id:)` would do and which scenarios / rule sets / lines / groups stand in the way.
    public func lineDeletionImpact(lineID: String) -> DeletionImpact {
        library.lineDeletionImpact(lineID: lineID)
    }

    /// What references `deleteGroup(id:)` would be rejected for.
    public func groupDeletionImpact(groupID: String) -> DeletionImpact {
        library.groupDeletionImpact(groupID: groupID)
    }

    /// Which scenario rules `deleteRuleSet(id:removeReferencingRules:)` would remove.
    public func ruleSetDeletionImpact(ruleSetID: String) -> DeletionImpact {
        library.ruleSetDeletionImpact(ruleSetID: ruleSetID)
    }

    private func rejectDeletion(_ impact: DeletionImpact) -> AppStoreError {
        let error = AppStoreError.deletionBlocked(impact)
        self.lastError = error.localizedDescription
        return error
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

    /// Deletes a source together with its lines, groups, rule sets and import scenario. Memberships of
    /// the removed lines AND groups are dropped from the remaining groups; groups of the user's own
    /// that end up without any usable member are removed as well. When surviving scenarios, lines
    /// (front proxy) or rule sets (download detour) still reference something that goes away, a plain
    /// delete throws `AppStoreError.deletionBlocked`; `forceCascade` rewrites those references.
    public func deleteSource(id: String, forceCascade: Bool = false) throws {
        let plan = library.sourceDeletionPlan(sourceID: id)
        if !forceCascade, plan.impact.isBlocked {
            throw rejectDeletion(plan.impact)
        }

        let nextLib = library.applying(plan)
        var nextCreds = credentials
        pruneUnreferencedCredentials(removedLines: plan.removedLines, remainingLibrary: nextLib, from: &nextCreds)

        try saveLibrary(nextLib, credentials: nextCreds)
    }

    public func upsertLine(
        _ line: XDialLine,
        secret: String? = nil,
        totpSecret: String? = nil,
        obfsPassword: String? = nil,
        openConnectCookie: String? = nil
    ) throws {
        let prepared = Self.lineWithSecrets(
            line,
            secret: secret,
            totpSecret: totpSecret,
            obfsPassword: obfsPassword,
            openConnectCookie: openConnectCookie
        )
        try upsertLine(prepared.line, credentials: prepared.credentials)
    }

    /// `line` pointing at a reference for each secret given (its own, or `line:<id>:<kind>`), and
    /// the secrets keyed by those references.
    private static func lineWithSecrets(
        _ line: XDialLine,
        secret: String?,
        totpSecret: String?,
        obfsPassword: String?,
        openConnectCookie: String?
    ) -> (line: XDialLine, credentials: [String: String]) {
        var workingLine = line
        var lineCredentials: [String: String] = [:]

        if let secret, !secret.isEmpty {
            let ref = workingLine.credentialRef?.isEmpty == false
                ? workingLine.credentialRef!
                : "line:\(workingLine.id):secret"
            workingLine.credentialRef = ref
            lineCredentials[ref] = secret
        }
        if let totpSecret, !totpSecret.isEmpty {
            var oc = workingLine.openconnect ?? XDialOpenConnectOptions()
            let ref = oc.totpCredentialRef?.isEmpty == false
                ? oc.totpCredentialRef!
                : "line:\(workingLine.id):totp"
            oc.totpCredentialRef = ref
            workingLine.openconnect = oc
            lineCredentials[ref] = totpSecret
        }
        if let openConnectCookie, !openConnectCookie.isEmpty {
            var oc = workingLine.openconnect ?? XDialOpenConnectOptions()
            let ref = oc.cookieRef?.isEmpty == false
                ? oc.cookieRef!
                : "line:\(workingLine.id):cookie"
            oc.cookieRef = ref
            workingLine.openconnect = oc
            lineCredentials[ref] = openConnectCookie
        }
        if let obfsPassword, !obfsPassword.isEmpty {
            let ref = workingLine.obfsPasswordRef?.isEmpty == false
                ? workingLine.obfsPasswordRef!
                : "line:\(workingLine.id):obfs"
            workingLine.obfsPasswordRef = ref
            lineCredentials[ref] = obfsPassword
        }
        return (workingLine, lineCredentials)
    }

    /// Adds or replaces a line together with any number of its secrets in ONE save: the library and
    /// the credentials are written as a unit (`saveLibrary(_:credentials:)`), so a failure leaves
    /// neither a line without its secrets nor secrets without their line.
    ///
    /// - Parameter lineCredentials: secrets keyed by credential reference, i.e. by the value of one
    ///   of the line's `*_ref` fields (`credentialRef`, `obfsPasswordRef`, OpenConnect
    ///   `totpCredentialRef` / `cookieRef`, Tailscale `authKeyRef`, WireGuard `privateKeyRef` and
    ///   each peer's `preSharedKeyRef`). The caller sets those fields on `line`; nothing is
    ///   generated here. A non-empty value stores that secret; an empty value clears it (below).
    ///
    /// A key the line does not reference is rejected with
    /// `AppStoreError.lineCredentialNotReferenced` and nothing is saved: a secret stored under a
    /// name no field points at would be silently unused. For a clear, a reference the PREVIOUS
    /// version of the line had is accepted too (the usual "field cleared, secret removed" edit).
    ///
    /// Clearing (empty value):
    /// - a reference only this line uses: the secret is deleted;
    /// - a reference another line shares: the secret STAYS (the other line still needs it) and this
    ///   line lets go of it instead (`XDialLine.removeCredentialReference`, so its field is emptied).
    ///
    /// Credentials not mentioned are NOT simply left alone. What happens to them is decided by the
    /// save itself (`persistLibrary`): a reference the previous version of the line had and the new
    /// one no longer has (the type changed, obfuscation was switched off, a field was emptied, ...)
    /// takes its credential with it unless another line still uses it; references kept by the new
    /// version keep their stored secret.
    public func upsertLine(_ line: XDialLine, credentials lineCredentials: [String: String]) throws {
        var line = line
        let currentRefs = line.credentialRefs
        let previousRefs = library.lines.first(where: { $0.id == line.id })?.credentialRefs ?? []
        let refsOfOtherLines = library.lines.reduce(into: Set<String>()) { refs, other in
            if other.id != line.id {
                refs.formUnion(other.credentialRefs)
            }
        }

        var nextCreds = credentials
        for (rawRef, value) in lineCredentials {
            let ref = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
            let isDelete = value.isEmpty
            let isReferenced = currentRefs.contains(ref) || (isDelete && previousRefs.contains(ref))
            guard !ref.isEmpty, isReferenced else {
                let error = AppStoreError.lineCredentialNotReferenced(lineID: line.id, reference: rawRef)
                self.lastError = error.localizedDescription
                throw error
            }
            if !isDelete {
                nextCreds[ref] = value
            } else if refsOfOtherLines.contains(ref) {
                // Shared: only this line stops using it.
                line.removeCredentialReference(ref)
            } else {
                nextCreds.removeValue(forKey: ref)
            }
        }

        var nextLib = library
        if let index = nextLib.lines.firstIndex(where: { $0.id == line.id }) {
            nextLib.lines[index] = line
        } else {
            nextLib.lines.append(line)
        }
        try saveLibrary(nextLib, credentials: nextCreds)
    }

    /// Deletes a line. Its memberships in groups are dropped (a `selected` pointing at it falls back
    /// to the first remaining usable member). Throws `AppStoreError.deletionBlocked` while a scenario,
    /// a rule set's download detour or another line's front proxy still references it, or when a group
    /// still used by a scenario would be left without any usable member. There is no forced variant.
    public func deleteLine(id: String) throws {
        let impact = library.lineDeletionImpact(lineID: id)
        if impact.isBlocked {
            throw rejectDeletion(impact)
        }

        var nextLib = library
        let removedLine = nextLib.lines.first(where: { $0.id == id })
        nextLib.lines.removeAll { $0.id == id }
        nextLib.pruneGroupReferences(toRemovedLineIDs: [id], removedGroupIDs: [])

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

    /// Deletes a group. Throws `AppStoreError.deletionBlocked` while anything still references it:
    /// a scenario, another group nesting it, a line's front proxy or a rule set's download detour.
    /// There is no forced variant.
    public func deleteGroup(id: String) throws {
        let impact = library.groupDeletionImpact(groupID: id)
        if impact.isBlocked {
            throw rejectDeletion(impact)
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

    /// Deletes a rule set. Throws `AppStoreError.deletionBlocked` while scenario rules reference it,
    /// unless `removeReferencingRules` is set (those rules are then removed with it).
    public func deleteRuleSet(id: String, removeReferencingRules: Bool = false) throws {
        let impact = library.ruleSetDeletionImpact(ruleSetID: id)
        if impact.isBlocked && !removeReferencingRules {
            throw rejectDeletion(impact)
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

    /// - Parameter activateAfterImport: on a FIRST import (the library held nothing but the untouched
    ///   default scenario), also make the import the configuration in use, in the same save: its own
    ///   scenario becomes active, or (lines-only import) the default scenario's exit is pointed at the
    ///   imported group / line. A library that already has scenarios of its own never gets its
    ///   selection moved; the notice then only says which scenario was created.
    @discardableResult
    public func importSubscription(
        fromURL urlString: String,
        name: String,
        linesOnly: Bool = false,
        activateAfterImport: Bool = false
    ) async throws -> SubscriptionImportResult {
        guard let url = URL(string: urlString), url.scheme == "http" || url.scheme == "https" else {
            throw CoreBridgeError.coreFailure("无效的订阅地址：\(urlString)")
        }
        beginBusy()
        defer { endBusy() }

        let data = try await downloadSubscription(from: url)
        let applied = try await computeImportSubscriptionWithLatestLibrary(
            content: data,
            sourceName: name,
            sourceURL: urlString,
            linesOnly: linesOnly
        )
        return try finalizeSubscriptionImport(applied, activateAfterImport: activateAfterImport)
    }

    @discardableResult
    public func importSubscriptionAsync(
        content: Data,
        name: String,
        sourceURL: String? = nil,
        linesOnly: Bool = false,
        activateAfterImport: Bool = false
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
        let result = try finalizeSubscriptionImport(applied, activateAfterImport: activateAfterImport)
        return result.source
    }

    /// Downloads a subscription body. A non-2xx answer is an error: an HTML error page must never be
    /// handed to the parser (it would wipe the source's lines on refresh).
    private func downloadSubscription(from url: URL) async throws -> Data {
        // The session keeps no cache already; asked per request as well, so a cached copy can never
        // stand in for the server (a refresh that reports "已刷新" must have fetched).
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        let started = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            // Two timeouts end as `.timedOut`: 60 s without any data (the request's), and the whole
            // download taking longer than the session allows (`subscriptionDownloadTimeLimit`).
            let limit = urlSession.configuration.timeoutIntervalForResource
            guard Date().timeIntervalSince(started) >= limit * 0.9 else {
                throw error
            }
            throw CoreBridgeError.coreFailure(Self.downloadTimeLimitMessage(limit))
        }
        if let httpResponse = response as? HTTPURLResponse,
           !(200..<300).contains(httpResponse.statusCode) {
            throw CoreBridgeError.coreFailure("服务器返回 \(httpResponse.statusCode)")
        }
        return data
    }

    /// The longest a subscription download may take in all (the download session's resource
    /// timeout). The system default is 7 days: a server that keeps the connection open, trickling
    /// data, would hold an import, whose sheet cannot be cancelled meanwhile, for that long. Rule-set
    /// prefetches keep their own 4 s request timeout.
    nonisolated static let subscriptionDownloadTimeLimit: TimeInterval = 120

    /// "订阅下载超过 2 分钟仍未完成，已停止" for a download stopped at `limit`.
    nonisolated static func downloadTimeLimitMessage(_ limit: TimeInterval) -> String {
        let duration: String
        if limit >= 60, limit.truncatingRemainder(dividingBy: 60) == 0 {
            duration = "\(Int(limit / 60)) 分钟"
        } else {
            duration = "\(String(format: "%g", limit)) 秒"
        }
        return "订阅下载超过 \(duration)仍未完成，已停止"
    }

    /// The configuration of the store's download session: `base` (its protocol classes, timeouts,
    /// headers and proxy settings, so tests and hosts keep theirs) as an ephemeral session that
    /// keeps nothing: no URL cache in memory or on disk, cached data never used, no cookies, no
    /// stored credentials. A download takes at most `subscriptionDownloadTimeLimit` in all (or the
    /// shorter limit `base` has).
    nonisolated static func privateDownloadConfiguration(basedOn base: URLSessionConfiguration) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = base.protocolClasses
        configuration.timeoutIntervalForRequest = base.timeoutIntervalForRequest
        configuration.timeoutIntervalForResource = min(base.timeoutIntervalForResource, subscriptionDownloadTimeLimit)
        configuration.httpAdditionalHeaders = base.httpAdditionalHeaders
        configuration.connectionProxyDictionary = base.connectionProxyDictionary
        configuration.waitsForConnectivity = base.waitsForConnectivity
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        return configuration
    }

    /// Set once the responses older builds left in the shared URL cache are gone.
    nonisolated static let legacyDownloadCachePurgedKey = "xdial.privacy.legacyDownloadCachePurged"

    /// Builds before this one downloaded subscriptions through the shared session, whose cache keeps
    /// response bodies (node passwords included) in `Library/Caches/<bundle>/Cache.db`, also after
    /// the source is deleted. Empties that cache once, the first time a build with private downloads
    /// starts. Returns whether it did.
    @discardableResult
    nonisolated static func purgeLegacyDownloadCacheIfNeeded(
        userDefaults: UserDefaults = .standard,
        cache: URLCache = .shared
    ) -> Bool {
        guard !userDefaults.bool(forKey: legacyDownloadCachePurgedKey) else {
            return false
        }
        cache.removeAllCachedResponses()
        userDefaults.set(true, forKey: legacyDownloadCachePurgedKey)
        return true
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
        linesOnly: Bool = false,
        activateAfterImport: Bool = false
    ) throws -> SubscriptionImportResult {
        let applied = try coreBridge.importSubscriptionToLibrary(
            library: library,
            credentials: credentials,
            content: content,
            sourceName: sourceName,
            sourceURL: sourceURL,
            linesOnly: linesOnly
        )
        return try finalizeSubscriptionImport(applied, activateAfterImport: activateAfterImport)
    }

    private func finalizeSubscriptionImport(
        _ applied: SubscriptionImportApplyResult,
        activateAfterImport: Bool = false
    ) throws -> SubscriptionImportResult {
        let sourceID = applied.source.id
        var targetLibrary = applied.library
        // `library` still is the pre-import state the result was computed against.
        let previousScenarioIDs = Set(library.scenarios.map(\.id))
        var activatedScenarioID: String?
        // Re-importing a source the library already has is never a first import. In particular,
        // when the user deleted the scenario the source came with, the importer does not recreate it
        // and returns no `scenario_id`: nothing is then activated, and the default scenario is not
        // re-pointed at the source's group on the user's behalf either.
        let isNewSource = !library.sources.contains { $0.id == sourceID }
        if activateAfterImport, isNewSource {
            activatedScenarioID = targetLibrary.activateImportedSubscription(
                sourceID: sourceID,
                hadOnlyPristineDefaultScenario: library.hasOnlyPristineDefaultScenario,
                importedScenarioID: applied.scenarioID
            )
        }

        try saveLibrary(targetLibrary, credentials: applied.credentials)

        recordSubscriptionWarnings(
            applied.warnings,
            notes: applied.notes,
            sourceID: sourceID,
            sourceName: applied.source.name,
            operation: .imported,
            importWarningsBefore: [],
            clearsWhenEmpty: true
        )
        var notice = "已导入 \(applied.importedLines) 条线路"
        if let activatedScenarioID,
           let scenario = targetLibrary.scenarios.first(where: { $0.id == activatedScenarioID }) {
            notice += "，已选用场景「\(scenario.name)」"
        } else if let scenario = applied.scenarioID.flatMap({ id in targetLibrary.scenarios.first(where: { $0.id == id }) })
            ?? targetLibrary.ownedScenario(forSourceID: sourceID),
            !previousScenarioIDs.contains(scenario.id) {
            // Not switched to on the user's behalf: say that it exists and where to pick it.
            notice += "，已创建场景「\(scenario.name)」，可在场景列表中切换"
        } else if activateAfterImport, isNewSource,
                  let group = Self.preferredGroup(ofSourceID: sourceID, in: targetLibrary) {
            // Asked to put the import to use, but it brought no scenario and the user's scenarios
            // are their own (a default scenario renamed, given rules or another exit included):
            // nothing was changed on their behalf. Say where the new lines are and how to use them.
            notice += "，线路组「\(group.name)」已建好，可在场景里选用"
        }
        // The result only: the warnings and notes have banners of their own on every platform
        // (`lastSubscriptionWarningReport`, `lastSubscriptionNotes`); repeated here they would say
        // the same thing two or three times.
        lastNotice = notice

        let importedLines = targetLibrary.lines.filter { $0.sourceID == sourceID }
        let importedGroups = targetLibrary.groupsOwned(bySourceID: sourceID)
        let importedRuleSets = targetLibrary.ruleSets.filter { $0.sourceID == sourceID }
        let importedScenario = applied.scenarioID.flatMap { sid in
            targetLibrary.scenarios.first(where: { $0.id == sid })
        }
        return SubscriptionImportResult(
            source: applied.source,
            lines: importedLines,
            groups: importedGroups,
            ruleSets: importedRuleSets,
            scenario: importedScenario,
            credentials: applied.credentials,
            warnings: applied.warnings,
            notes: applied.notes
        )
    }

    /// The group of a source that stands for it in a scenario: its selector group, else its first.
    static func preferredGroup(ofSourceID sourceID: String, in library: XDialLibrary) -> XDialLineGroup? {
        let groups = library.groupsOwned(bySourceID: sourceID)
        return groups.first(where: { $0.mode == XDialConstants.groupModeSelector }) ?? groups.first
    }

    /// True while the library still is the untouched built-in one (single `default` scenario, still
    /// named "默认直连", without rules, exiting direct). Capture it BEFORE an import when activating in
    /// a separate step.
    public var hasOnlyPristineDefaultScenario: Bool {
        library.hasOnlyPristineDefaultScenario
    }

    /// Two-step form of `activateAfterImport` for hosts that import first and decide afterwards.
    /// Only acts when `hadOnlyPristineDefaultScenario` (captured BEFORE the import) is true; with
    /// scenarios of the user's own in the library it changes nothing and returns `nil`.
    /// Returns the ID of the scenario that became active, or `nil` when nothing was switched.
    @discardableResult
    public func activateImportedSubscription(
        sourceID: String,
        hadOnlyPristineDefaultScenario: Bool
    ) throws -> String? {
        var nextLib = library
        guard let scenarioID = nextLib.activateImportedSubscription(
            sourceID: sourceID,
            hadOnlyPristineDefaultScenario: hadOnlyPristineDefaultScenario
        ) else {
            return nil
        }
        if nextLib != library {
            try saveLibrary(nextLib)
        }
        return scenarioID
    }

    /// Warnings and notes are kept apart. Notes: the most recent run's (empty notes clear them only
    /// when `clearsWhenEmpty`: an automatic update leaves what the user has not seen yet).
    ///
    /// Warnings go to the source's own report (`subscriptionWarningReports`); `importWarningsBefore`:
    /// the source's import warnings before this run (an automatic update keeps the earlier report's
    /// once-only warnings, `SubscriptionWarningBoard.record`).
    private func recordSubscriptionWarnings(
        _ warnings: [String],
        notes: [String],
        sourceID: String,
        sourceName: String,
        operation: SubscriptionWarningReport.Operation,
        importWarningsBefore: [String],
        clearsWhenEmpty: Bool
    ) {
        subscriptionWarningBoard.record(
            warnings,
            sourceID: sourceID,
            sourceName: sourceName,
            operation: operation,
            importWarningsBefore: importWarningsBefore
        )
        if !notes.isEmpty {
            lastSubscriptionNotes = SubscriptionNotesReport(
                sourceID: sourceID,
                sourceName: sourceName,
                operation: operation,
                notes: notes
            )
        } else if clearsWhenEmpty {
            lastSubscriptionNotes = nil
        }
    }

    /// Dismisses the newest report (`lastSubscriptionWarningReport`); the next source's, if any, is
    /// the newest then. For a banner that was showing a report the user may have looked at a while
    /// (a list sheet), prefer `clearSubscriptionWarningReport(report)`: a report that came in
    /// meanwhile stays.
    public func clearSubscriptionWarningReport() {
        subscriptionWarningBoard.dismissNewest()
    }

    /// Dismisses what `report` showed: those warnings leave its source's report (which goes when
    /// nothing is left); what an automatic update added meanwhile, and every other source's report,
    /// stay.
    public func clearSubscriptionWarningReport(_ report: SubscriptionWarningReport) {
        subscriptionWarningBoard.dismiss(report)
    }

    public func clearSubscriptionNotes() {
        lastSubscriptionNotes = nil
    }

    /// A failure says which source: "刷新「速云机场」失败：服务器返回 404" (`XDialCopy.refreshFailed`),
    /// two sources failing at once must not read alike.
    @discardableResult
    public func refreshSubscription(
        sourceID: String,
        content: Data? = nil
    ) async throws -> SubscriptionRefreshResult {
        do {
            return try await performSubscriptionRefresh(sourceID: sourceID, content: content, isAutomatic: false)
        } catch {
            throw refreshFailure(error, sourceID: sourceID)
        }
    }

    /// `error` of a manual refresh with the source's name in front. Cancellation, and a source that
    /// is gone (its own error says so), stay as they are.
    private func refreshFailure(_ error: Error, sourceID: String) -> Error {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return error
        }
        guard let name = library.sources.first(where: { $0.id == sourceID })?.name else {
            return error
        }
        if case let CoreBridgeError.validationFailed(readable, raw) = error {
            return CoreBridgeError.validationFailed(readable: XDialCopy.refreshFailed(sourceName: name, reason: readable), raw: raw)
        }
        return CoreBridgeError.coreFailure(XDialCopy.refreshFailed(sourceName: name, reason: Self.refreshFailureReason(error)))
    }

    /// Why a refresh failed, to follow "…失败：": "服务器返回 404", "无法连接服务器" (no full stop).
    static func refreshFailureReason(_ error: Error) -> String {
        var reason = SystemErrorText.describe(error).trimmingCharacters(in: .whitespacesAndNewlines)
        while reason.hasSuffix("。") {
            reason.removeLast()
        }
        return reason
    }

    /// "自动更新「速云机场」失败：服务器返回 404" while the last automatic update of the source failed,
    /// `nil` otherwise. For places that do not show the source already (a banner, a menu).
    public func subscriptionAutoUpdateFailure(sourceID: String) -> String? {
        guard let reason = subscriptionAutoUpdateErrors[sourceID],
              let name = library.sources.first(where: { $0.id == sourceID })?.name else {
            return nil
        }
        return XDialCopy.autoUpdateFailed(sourceName: name, reason: reason)
    }

    /// - Parameter isAutomatic: a scheduled background refresh. It must stay out of the user's way:
    ///   no busy indicator and no change to `lastError`; failures are reported through
    ///   `subscriptionAutoUpdateErrors` by the caller.
    private func performSubscriptionRefresh(
        sourceID: String,
        content: Data?,
        isAutomatic: Bool
    ) async throws -> SubscriptionRefreshResult {
        guard let source = library.sources.first(where: { $0.id == sourceID }) else {
            throw CoreBridgeError.coreFailure("找不到这个订阅来源（可能已被删除）")
        }
        if !isAutomatic {
            beginBusy()
        }
        defer {
            if !isAutomatic {
                endBusy()
            }
        }

        let previousUpdatedAt = source.updatedAt ?? 0
        let payloadData: Data
        if let content {
            payloadData = content
        } else if let urlString = source.url, let url = URL(string: urlString) {
            payloadData = try await downloadSubscription(from: url)
        } else {
            throw CoreBridgeError.coreFailure("没有订阅链接")
        }

        let bridge = coreBridge
        var refreshed: SubscriptionRefreshResult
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

        // `updated_at` drives the auto-update schedule. The core sets it; make sure it moved even if
        // an engine ever returns it untouched, otherwise a due source would be refreshed in a loop.
        if let index = refreshed.library.sources.firstIndex(where: { $0.id == sourceID }),
           (refreshed.library.sources[index].updatedAt ?? 0) <= previousUpdatedAt {
            refreshed.library.sources[index].updatedAt = Int64(now().timeIntervalSince1970)
        }

        try persistLibrary(refreshed.library, credentials: refreshed.credentials, updatesLastError: !isAutomatic)

        autoUpdateRetryNotBefore[sourceID] = nil
        autoUpdateFailureCounts[sourceID] = nil
        if subscriptionAutoUpdateErrors[sourceID] != nil {
            subscriptionAutoUpdateErrors[sourceID] = nil
        }

        let sourceName = library.sources.first(where: { $0.id == sourceID })?.name ?? source.name
        recordSubscriptionWarnings(
            refreshed.warnings,
            notes: refreshed.notes,
            sourceID: sourceID,
            sourceName: sourceName,
            operation: isAutomatic ? .autoUpdated : .refreshed,
            importWarningsBefore: source.importWarnings ?? [],
            clearsWhenEmpty: !isAutomatic
        )
        // The result, and for a refresh by hand how many warnings it brought: the prompt slot may be
        // showing something else first (missing passwords). The warnings themselves, the notes and an
        // automatic update's warnings are in their own prompts.
        let warnings = isAutomatic || refreshed.warnings.isEmpty ? "" : "，有 \(refreshed.warnings.count) 条警告"
        lastNotice = isAutomatic ? "订阅「\(sourceName)」已自动更新" : "已刷新订阅「\(sourceName)」" + warnings
        return refreshed
    }

    // MARK: Subscription auto-update

    /// Smallest wait before a scheduled pass, also when a source is already overdue at launch.
    @ObservationIgnored var subscriptionAutoUpdateMinimumDelay: TimeInterval = 5.0

    private func autoUpdateInterval(for source: XDialSource) -> TimeInterval? {
        guard let minutes = source.autoUpdateIntervalMinutes, minutes > 0 else {
            return nil
        }
        let rawURL = (source.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL), url.scheme == "http" || url.scheme == "https" else {
            return nil
        }
        // Editors only accept 15 minutes or more; libraries written by older builds, the CLI or a
        // hand-edited file may carry less, which must not turn into hammering the provider.
        return max(TimeInterval(minutes) * 60, Self.subscriptionAutoUpdateMinimumInterval)
    }

    /// Lower bound applied to every source's auto-update interval.
    public nonisolated static let subscriptionAutoUpdateMinimumInterval: TimeInterval = 15 * 60

    /// `updated_at` is seconds since 1970. A value this large (year 5138 as seconds) is milliseconds.
    nonisolated static let millisecondTimestampThreshold: TimeInterval = 100_000_000_000
    /// How far ahead of the clock `updated_at` may be and still count as "just updated".
    nonisolated static let futureTimestampTolerance: TimeInterval = 120

    /// When this source's next automatic update is due (a past date means "due now"), or `nil` when
    /// it has no auto-update interval or no downloadable URL. Includes the back-off after a failure.
    public func nextSubscriptionAutoUpdateDate(forSourceID sourceID: String) -> Date? {
        guard isBootstrapped, let source = library.sources.first(where: { $0.id == sourceID }) else {
            return nil
        }
        return autoUpdateDueDate(for: source, relativeTo: now())
    }

    private func autoUpdateDueDate(for source: XDialSource, relativeTo reference: Date) -> Date? {
        guard let interval = autoUpdateInterval(for: source) else {
            return nil
        }
        var updatedAt = TimeInterval(source.updatedAt ?? 0)
        if updatedAt >= Self.millisecondTimestampThreshold {
            // Milliseconds where seconds belong (written by an older build or another tool).
            updatedAt /= 1000
        }
        var lastUpdate = Date(timeIntervalSince1970: max(0, updatedAt))
        if lastUpdate.timeIntervalSince(reference) > Self.futureTimestampTolerance {
            // A timestamp from the future (the clock was moved back, or the value is garbage) says
            // nothing about when the source was last fetched. Clamping it to "now" would push the
            // next update one interval ahead on every look, i.e. forever: treat it as never updated.
            lastUpdate = .distantPast
        }
        let scheduled = lastUpdate == .distantPast ? reference : lastUpdate.addingTimeInterval(interval)
        if let notBefore = autoUpdateRetryNotBefore[source.id], notBefore > scheduled {
            return notBefore
        }
        return scheduled
    }

    /// When the automatic update of this source is retried after failing, or `nil` when it is not
    /// backing off (it has not failed since its last success, auto-update is off, no such source).
    /// Why it failed is in `subscriptionAutoUpdateErrors[sourceID]`; both clear on the next success
    /// (automatic or manual) and when auto-update is switched off.
    ///
    /// Relation to `nextSubscriptionAutoUpdateDate(forSourceID:)`: that one is when the next
    /// automatic update of the source runs, whatever the reason: the later of its regular schedule
    /// (last update + interval) and this retry date. So while backing off it equals this date unless
    /// the regular schedule comes later anyway; use this one to say "下次重试 …" and that one for
    /// "下次自动更新 …". A past date means the retry is due and runs with the next pass.
    public func subscriptionAutoUpdateRetryDate(forSourceID sourceID: String) -> Date? {
        guard isBootstrapped,
              let source = library.sources.first(where: { $0.id == sourceID }),
              autoUpdateInterval(for: source) != nil,
              (autoUpdateFailureCounts[sourceID] ?? 0) > 0 else {
            return nil
        }
        return autoUpdateRetryNotBefore[sourceID]
    }

    /// When the next automatic subscription update is due (a past date means "due now"), or `nil`
    /// when no source has auto-update configured.
    public func nextSubscriptionAutoUpdateDate() -> Date? {
        guard isBootstrapped else {
            return nil
        }
        let reference = now()
        return library.sources.compactMap { autoUpdateDueDate(for: $0, relativeTo: reference) }.min()
    }

    /// Sources whose automatic update is due right now, most overdue first.
    public func subscriptionSourceIDsDueForAutoUpdate() -> [String] {
        guard isBootstrapped else {
            return []
        }
        let reference = now()
        return library.sources
            .compactMap { source -> (id: String, due: Date)? in
                guard let due = autoUpdateDueDate(for: source, relativeTo: reference), due <= reference else {
                    return nil
                }
                return (source.id, due)
            }
            .sorted { $0.due < $1.due }
            .map(\.id)
    }

    /// Wait before retrying a source whose automatic update failed `failureCount` times in a row:
    /// 5, 10, 20, 40, 80, 160 minutes, then capped at 6 hours.
    public nonisolated static func subscriptionAutoUpdateRetryDelay(failureCount: Int) -> TimeInterval {
        let exponent = min(max(failureCount, 1) - 1, 10)
        return min(300 * Double(1 << exponent), 6 * 3600)
    }

    /// Refreshes every source whose auto-update interval has elapsed. Runs by itself on a timer once
    /// the store is bootstrapped; public so hosts can trigger a pass (app activation, a "check now"
    /// action) and tests can drive it. Returns the IDs that were updated successfully. A failed source
    /// is retried with backoff and reported in `subscriptionAutoUpdateErrors`.
    @discardableResult
    public func runDueSubscriptionAutoUpdates() async -> [String] {
        guard isBootstrapped, !isAutoUpdatePassRunning else {
            return []
        }
        isAutoUpdatePassRunning = true
        defer {
            isAutoUpdatePassRunning = false
            scheduleSubscriptionAutoUpdateTimer()
        }

        var updated: [String] = []
        for sourceID in subscriptionSourceIDsDueForAutoUpdate() {
            // Re-check: an earlier refresh in this pass or a user edit may have changed things.
            let reference = now()
            guard let source = library.sources.first(where: { $0.id == sourceID }),
                  let due = autoUpdateDueDate(for: source, relativeTo: reference),
                  due <= reference else {
                continue
            }
            do {
                _ = try await performSubscriptionRefresh(sourceID: sourceID, content: nil, isAutomatic: true)
                updated.append(sourceID)
            } catch {
                let failures = (autoUpdateFailureCounts[sourceID] ?? 0) + 1
                autoUpdateFailureCounts[sourceID] = failures
                autoUpdateRetryNotBefore[sourceID] = now().addingTimeInterval(
                    Self.subscriptionAutoUpdateRetryDelay(failureCount: failures)
                )
                subscriptionAutoUpdateErrors[sourceID] = Self.refreshFailureReason(error)
            }
        }
        return updated
    }

    private func pruneSubscriptionAutoUpdateState() {
        guard !autoUpdateRetryNotBefore.isEmpty
                || !autoUpdateFailureCounts.isEmpty
                || !subscriptionAutoUpdateErrors.isEmpty else {
            return
        }
        let eligible = Set(library.sources.filter { autoUpdateInterval(for: $0) != nil }.map(\.id))
        if autoUpdateRetryNotBefore.keys.contains(where: { !eligible.contains($0) }) {
            autoUpdateRetryNotBefore = autoUpdateRetryNotBefore.filter { eligible.contains($0.key) }
        }
        autoUpdateFailureCounts = autoUpdateFailureCounts.filter { eligible.contains($0.key) }
        if subscriptionAutoUpdateErrors.keys.contains(where: { !eligible.contains($0) }) {
            subscriptionAutoUpdateErrors = subscriptionAutoUpdateErrors.filter { eligible.contains($0.key) }
        }
    }

    /// (Re)arms the timer for the next due source. Safe to call often. While a pass is running the
    /// timer is left alone (the pass re-arms it when it finishes), so saving the library from inside
    /// a refresh never cancels the pass that is performing it.
    private func scheduleSubscriptionAutoUpdateTimer() {
        guard isBootstrapped, !isAutoUpdatePassRunning else {
            return
        }
        autoUpdateTimerTask?.cancel()
        autoUpdateTimerTask = nil
        guard let due = nextSubscriptionAutoUpdateDate() else {
            return
        }
        let wait = max(subscriptionAutoUpdateMinimumDelay, due.timeIntervalSince(now()))
        // Sleep in bounded slices and re-evaluate against the wall clock: task timers stand still
        // while the machine sleeps, and the schedule may have moved meanwhile.
        let slice = min(wait, 600)
        autoUpdateTimerTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0, slice) * 1_000_000_000))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.autoUpdateTimerTask = nil
            if let due = self.nextSubscriptionAutoUpdateDate(), due <= self.now() {
                await self.runDueSubscriptionAutoUpdates()
            } else {
                self.scheduleSubscriptionAutoUpdateTimer()
            }
        }
    }

    // MARK: - Tunnel & Scenario Execution

    public func selectScenario(_ scenarioID: String) throws {
        guard library.scenarios.contains(where: { $0.id == scenarioID }) else {
            let message = "找不到场景（可能已被删除）"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        if library.settings.activeScenarioID != scenarioID {
            try updateSettings { $0.activeScenarioID = scenarioID }
        }
    }

    /// Connects, or reloads the running tunnel with the given scenario. Returns once the request has
    /// really been carried out. A request issued while another connect is in flight is merged into it:
    /// the latest request wins and every caller gets the final outcome. When the requested scenario
    /// and configuration are already running nothing is restarted. Throws
    /// `AppStoreError.connectCancelledByDisconnect` when `disconnect()` is called meanwhile and
    /// `AppStoreError.libraryNotLoaded` when the library never finished loading.
    public func connect(scenarioID: String? = nil) async throws {
        try await startUserConnect(scenarioID: scenarioID, forcesReload: false)
    }

    /// Like `connect()`, but always restarts the engine even when nothing changed. For an explicit
    /// "reconnect" action; existing connections are interrupted.
    public func reconnect() async throws {
        try await startUserConnect(scenarioID: nil, forcesReload: true)
    }

    private func startUserConnect(scenarioID: String?, forcesReload: Bool) async throws {
        guard isBootstrapped else {
            // Checked before any intent is recorded: a store without a library must not arm
            // automatic reconnection either.
            throw AppStoreError.libraryNotLoaded(bootstrapFailure?.message)
        }
        userIntentEpoch &+= 1
        recoveryCoordinator.recordUserConnectIntent()
        automaticReconnectStoppedReason = nil
        reloadedOpenConnectErrorSignatures.removeAll()
        try await performConnect(
            ConnectRequest(scenarioID: scenarioID, origin: .user, forcesReload: forcesReload)
        )
    }

    public func applyPendingChanges() async throws {
        try await connect(scenarioID: activeScenarioID)
    }

    public func switchScenario(_ scenarioID: String) async throws {
        guard library.scenarios.contains(where: { $0.id == scenarioID }) else {
            let message = "找不到场景（可能已被删除）"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        if tunnelController.phase.isActive {
            try await connect(scenarioID: scenarioID)
        } else {
            try selectScenario(scenarioID)
        }
    }

    /// Stops the tunnel and cancels whatever connect is in flight or queued (their callers get
    /// `AppStoreError.connectCancelledByDisconnect`), as well as any scheduled automatic reconnect.
    public func disconnect() async {
        userIntentEpoch &+= 1
        userDisconnectEpoch &+= 1
        recoveryCoordinator.recordUserDisconnectIntent()
        automaticReconnectStoppedReason = nil
        let opGen = nextGeneration()
        queuedConnectRequest = nil
        isConnecting = false
        isDisconnecting = true
        streamReconnectAttempt = 0
        hasDeferredAutomaticReload = false
        deferredAutomaticReloadIsForced = false
        resumeConnectWaiters(with: .failure(AppStoreError.connectCancelledByDisconnect))
        defer {
            if self.tunnelOpGeneration == opGen {
                self.isDisconnecting = false
            }
            // Connects that were waiting for this stop to settle go on now (or find out that a
            // later disconnect cancelled them).
            let settled = self.disconnectSettleWaiters
            self.disconnectSettleWaiters.removeAll()
            for waiter in settled {
                waiter.resume()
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

    #if os(macOS)
    /// Works even when the library failed to load. A disconnected display does not rule out
    /// a queued connect, a scheduled retry or a second VPN configuration in System Settings.
    public func prepareForLegacyRollback() async throws {
        await disconnect()
        envelopeRefreshTask?.cancel()
        envelopeRefreshTask = nil
        try await tunnelController.removeConfigurationsForLegacyRollback()
    }
    #endif

    /// The main button: stops when the tunnel is up or a connect is in flight, connects otherwise.
    /// "In flight" includes a connect queued behind a disconnect that is still settling
    /// (`isConnectInFlight`), the same test the hosts use to show "取消": pressing it then stops
    /// and cancels that queued connect instead of queueing yet another one.
    public func toggleConnection() async throws {
        if tunnelController.phase.isActive || isConnectInFlight {
            await disconnect()
        } else {
            try await connect()
        }
    }

    /// Picks a member of a selector group. While connected the engine switches immediately and
    /// existing connections through other members keep running (no tunnel reload).
    public func selectOutbound(groupTag: String, outboundTag: String) async throws {
        guard let initialGroup = library.groups.first(where: { $0.id == groupTag }) else {
            let message = "找不到线路组（可能已被删除）"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        guard initialGroup.mode == XDialConstants.groupModeSelector else {
            let message = "线路组「\(initialGroup.name)」不是手动选择 (selector) 模式，无法手动切换出口"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }
        let enabledLineIDs = Set(library.lines.filter(\.isEnabled).map(\.id))
        let groupIDs = Set(library.groups.map(\.id))
        let effectiveEnabledMembers = library.effectiveGroupMembers(initialGroup).filter { memberID in
            memberID == XDialConstants.lineDirect
                || memberID == XDialConstants.lineBlock
                || enabledLineIDs.contains(memberID)
                || groupIDs.contains(memberID)
        }
        guard effectiveEnabledMembers.contains(outboundTag) else {
            let message = library.knownTargetName(outboundTag).map { "「\($0)」不是线路组「\(initialGroup.name)」里可用的成员（已停用或已移除）" }
                ?? "所选线路已被删除，不是线路组「\(initialGroup.name)」里可用的成员"
            lastError = message
            throw CoreBridgeError.coreFailure(message)
        }

        let wasConnected = tunnelController.phase.isConnected
        // What the engine is using right now, to go back to should the save fail.
        let previousRuntimeSelection = runtimeGroups.first(where: { $0.tag == groupTag })?.selected
            ?? initialGroup.selected
            ?? effectiveEnabledMembers.first
        var didSwitchEngine = false
        if wasConnected && !tunnelController.usingSimulatedBackend {
            if runtimeGroups.isEmpty || runtimeGroups.contains(where: { $0.tag == groupTag }) {
                try await commandStreams.selectOutbound(groupTag: groupTag, outboundTag: outboundTag)
                didSwitchEngine = true
            }
        }
        let previousLibrary = library
        do {
            // The library may have changed while the engine call was in flight: resolve the group again.
            guard let index = library.groups.firstIndex(where: { $0.id == groupTag }) else {
                let message = "找不到线路组（可能已被删除）"
                lastError = message
                throw CoreBridgeError.coreFailure(message)
            }
            var nextLib = library
            nextLib.groups[index].selected = outboundTag
            try saveLibrary(nextLib)
        } catch {
            if didSwitchEngine {
                // The engine already uses the new member, the library does not say so: put the
                // engine back rather than leave the two apart without anyone knowing.
                var didRevert = previousRuntimeSelection == outboundTag
                if !didRevert, let previousRuntimeSelection, !previousRuntimeSelection.isEmpty {
                    didRevert = (try? await commandStreams.selectOutbound(
                        groupTag: groupTag,
                        outboundTag: previousRuntimeSelection
                    )) != nil
                }
                if !didRevert {
                    reportUnsavedLiveSwitch(
                        what: "线路组「\(initialGroup.name)」的出口",
                        saveError: error
                    )
                }
            }
            throw error
        }
        if wasConnected {
            await recordLiveSwitch(.selector(groupTag: groupTag), value: outboundTag, previousLibrary: previousLibrary)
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
        let report = enrichExplainReport(rawReport, using: library, explainedScenarioID: scenarioID ?? activeScenarioID)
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
        let report = enrichExplainReport(rawReport, using: libSnapshot, explainedScenarioID: targetScenarioID)
        self.lastExplainReport = report
        return report
    }

    /// Why an explain verdict for `scenarioID` (default: the selected scenario) may not describe
    /// the traffic of the tunnel that is running right now: explain always works on the SAVED
    /// configuration, and that is not what runs while edits are waiting to be applied or another
    /// scenario is the running one. `nil` when not connected or when the two agree.
    public func explainRuntimeDivergenceNote(forScenarioID scenarioID: String? = nil) -> String? {
        guard connectionPhase.isConnected else {
            return nil
        }
        let explainedID = scenarioID ?? activeScenarioID
        let base = "按已保存的配置计算，尚未应用到当前连接，实际流量可能不同"
        if let runningID = appliedScenarioID, !runningID.isEmpty, runningID != explainedID {
            let running = scenarioDisplayName(forID: runningID)
            let explained = scenarioDisplayName(forID: explainedID)
            return "\(base)（当前连接运行的是「\(running)」，这里按「\(explained)」计算）"
        }
        return hasPendingRuntimeChanges ? base : nil
    }

    private func enrichExplainReport(
        _ report: ExplainReport,
        using lib: XDialLibrary,
        explainedScenarioID: String
    ) -> ExplainReport {
        var enriched = report
        if enriched.routeTargetName.isEmpty || enriched.routeTargetName == enriched.routeTargetID {
            enriched.routeTargetName = lib.targetDisplayNameMap()[enriched.routeTargetID] ?? enriched.routeTargetID
        }
        let ruleSetNames = lib.ruleSetNameMap()
        if let rsID = enriched.matchedRuleSetID, !rsID.isEmpty, (enriched.matchedRuleSetName ?? "").isEmpty {
            enriched.matchedRuleSetName = ruleSetNames[rsID] ?? rsID
        }
        if enriched.scenarioName.isEmpty {
            enriched.scenarioName = lib.scenarios.first(where: { $0.id == explainedScenarioID })?.name ?? ""
        }
        if !enriched.candidateRemoteRuleSetIDs.isEmpty {
            // The core's names where it sent them (index for index), the library's otherwise.
            let coreNames = enriched.candidateRemoteRuleSetNames
            enriched.candidateRemoteRuleSetNames = enriched.candidateRemoteRuleSetIDs.enumerated().map { index, id in
                let coreName = index < coreNames.count ? coreNames[index].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                return coreName.isEmpty ? (ruleSetNames[id] ?? id) : coreName
            }
        }
        // A current core writes its prose with names already; the rewriting below is for older
        // cores, whose prose names things by ID.
        guard !enriched.coreProseUsesNames else {
            enriched.runtimeDivergenceNote = explainRuntimeDivergenceNote(forScenarioID: explainedScenarioID)
            return enriched
        }
        // An older core's reason names rule sets by ID; the user knows them by name.
        if let reason = enriched.matchedCondition, !reason.isEmpty {
            var readable = reason
            let candidateIDs = enriched.candidateRemoteRuleSetIDs
            if !candidateIDs.isEmpty {
                let joinedIDs = candidateIDs.joined(separator: "、")
                let joinedNames = candidateIDs.map { "「\(ruleSetNames[$0] ?? $0)」" }.joined()
                readable = readable.replacingOccurrences(of: "远程规则集 \(joinedIDs)", with: "远程规则集\(joinedNames)")
            }
            if let rsID = enriched.matchedRuleSetID, !rsID.isEmpty, let name = ruleSetNames[rsID] {
                // "取反命中规则集 X（…）" and "命中规则集 X 域名后缀 Y".
                readable = readable.replacingOccurrences(of: "规则集 \(rsID)（", with: "规则集「\(name)」（")
                readable = readable.replacingOccurrences(of: "规则集 \(rsID) ", with: "规则集「\(name)」")
            }
            enriched.matchedCondition = readable
        }
        // "经出口 hk-proxy 隧道加密 DoH 解析", "经 OpenConnect 端点 oc-1 内网 DNS 解析": the exit by name.
        if !enriched.dnsResolutionDescription.isEmpty {
            var readable = enriched.dnsResolutionDescription
            for (id, name) in lib.targetDisplayNameMap()
            where id != XDialConstants.lineDirect && id != XDialConstants.lineBlock && readable.contains(" \(id) ") {
                readable = readable.replacingOccurrences(of: " \(id) ", with: "「\(name)」")
            }
            enriched.dnsResolutionDescription = readable
        }
        enriched.runtimeDivergenceNote = explainRuntimeDivergenceNote(forScenarioID: explainedScenarioID)
        return enriched
    }

    // MARK: - Endpoint Interactive Actions

    /// Whether a host surface should pop the OpenConnect authentication sheet by itself for this
    /// challenge.
    ///
    /// - False for every challenge of an endpoint whose authentication the user put off (see
    ///   `deferredOpenConnectAuthEndpointTags`): after a cancel the gateway keeps asking with new
    ///   challenge IDs, and none of them may bring the sheet back on its own.
    /// - Otherwise true exactly until `markOpenConnectAuthPresented` is called for this challenge, so
    ///   it is not thrown back at the user by every view update or second window. A new challenge
    ///   (new ID) presents again: that is how the next step of a multi-step login shows up after
    ///   the previous one was SUBMITTED.
    public func shouldAutoPresentOpenConnectAuth(endpointTag: String, challengeID: String) -> Bool {
        guard !challengeID.isEmpty, !deferredOpenConnectAuthEndpointTags.contains(endpointTag) else {
            return false
        }
        return !autoPresentedOpenConnectChallenges.contains(Self.openConnectChallengeKey(endpointTag, challengeID))
    }

    /// Records that the sheet for this challenge was shown (call when presenting it).
    public func markOpenConnectAuthPresented(endpointTag: String, challengeID: String) {
        guard !challengeID.isEmpty else { return }
        autoPresentedOpenConnectChallenges.insert(Self.openConnectChallengeKey(endpointTag, challengeID))
    }

    /// The user wants to authenticate after all ("continue" on the status card): ends the
    /// postponement and forgets presentation marks, so the pending challenge auto-presents again.
    /// For one endpoint, or for all when `endpointTag` is `nil`.
    public func clearOpenConnectAuthPresentation(endpointTag: String? = nil) {
        liftOpenConnectAuthDeferral(endpointTag: endpointTag)
        guard let endpointTag else {
            autoPresentedOpenConnectChallenges.removeAll()
            return
        }
        let prefix = "\(endpointTag)\u{1F}"
        autoPresentedOpenConnectChallenges = autoPresentedOpenConnectChallenges.filter { !$0.hasPrefix(prefix) }
    }

    /// Whether the user put off authenticating this endpoint (see `deferredOpenConnectAuthEndpointTags`).
    public func isOpenConnectAuthDeferred(endpointTag: String) -> Bool {
        deferredOpenConnectAuthEndpointTags.contains(endpointTag)
    }

    /// Marks "not now" for an endpoint without cancelling anything in the engine: call it when the
    /// user closes the authentication sheet by hand. `cancelOpenConnectAuth` does the same itself.
    ///
    /// It stays in effect until the user asks to continue (`clearOpenConnectAuthPresentation`),
    /// submits an answer for the endpoint, the endpoint reaches the connected state, the tunnel goes
    /// down, or the user connects / applies again (an automatic reload does not end it).
    public func deferOpenConnectAuth(endpointTag: String) {
        guard !endpointTag.isEmpty, !deferredOpenConnectAuthEndpointTags.contains(endpointTag) else {
            return
        }
        deferredOpenConnectAuthEndpointTags.insert(endpointTag)
    }

    private func liftOpenConnectAuthDeferral(endpointTag: String?) {
        guard let endpointTag else {
            if !deferredOpenConnectAuthEndpointTags.isEmpty {
                deferredOpenConnectAuthEndpointTags.removeAll()
            }
            return
        }
        if deferredOpenConnectAuthEndpointTags.contains(endpointTag) {
            deferredOpenConnectAuthEndpointTags.remove(endpointTag)
        }
    }

    /// An endpoint that made it to "connected" authenticated one way or another (a stored cookie,
    /// another device approving): there is nothing left to postpone.
    private func liftOpenConnectAuthDeferralForConnectedEndpoints(_ snapshots: [OpenConnectRuntimeSnapshot]) {
        guard !deferredOpenConnectAuthEndpointTags.isEmpty else {
            return
        }
        for endpoint in snapshots
        where endpoint.authChallenge == nil && endpoint.state.lowercased() == "connected" {
            liftOpenConnectAuthDeferral(endpointTag: endpoint.endpointTag)
        }
    }

    private static func openConnectChallengeKey(_ endpointTag: String, _ challengeID: String) -> String {
        "\(endpointTag)\u{1F}\(challengeID)"
    }

    /// An interactive answer needs a live command stream. After the app was in the background the
    /// stream is down while the challenge is still on screen: bring the stream back first.
    private func ensureCommandStreamForInteractiveAction() async {
        guard isBootstrapped,
              connectionPhase.isConnected,
              !tunnelController.usingSimulatedBackend,
              !commandStreams.isConnected,
              !isConnecting,
              !isDisconnecting else {
            return
        }
        guard let handshake = try? await tunnelController.requestHandshake(),
              connectionPhase.isConnected,
              !isConnecting,
              !isDisconnecting,
              !commandStreams.isConnected else {
            return
        }
        await commandStreams.connectAndAwaitReadiness(
            handshake: handshake,
            expectsGroups: false,
            preservingPendingAuthentication: handshakeMatchesAppliedBaseline(handshake)
        )
    }

    public func submitOpenConnectForm(
        endpointTag: String,
        challengeID: String,
        values: [String: String]
    ) async throws {
        // Answering is the opposite of "not now": the next step of the login may present itself.
        liftOpenConnectAuthDeferral(endpointTag: endpointTag)
        await ensureCommandStreamForInteractiveAction()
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
        liftOpenConnectAuthDeferral(endpointTag: endpointTag)
        await ensureCommandStreamForInteractiveAction()
        try await commandStreams.submitOpenConnectBrowserAuth(
            endpointTag: endpointTag,
            challengeID: challengeID,
            finalURL: finalURL,
            cookies: cookies,
            headers: headers
        )
    }

    /// Submits a browser result built by the `OpenConnectBrowserRequestSnapshot` helpers, which shape
    /// it exactly the way upstream validation expects for the request's completion mode.
    public func submitOpenConnectBrowserResult(
        endpointTag: String,
        challengeID: String,
        result: OpenConnectBrowserAuthResult
    ) async throws {
        try await submitOpenConnectBrowserResult(
            endpointTag: endpointTag,
            challengeID: challengeID,
            finalURL: result.finalURL,
            cookies: result.cookieTuples,
            headers: result.headerTuples
        )
    }

    /// Cancels the pending challenge and puts authentication for this endpoint off: the gateway
    /// will ask again (new challenge IDs, every 1-60 s), and none of those is presented
    /// automatically until the postponement ends (see `deferOpenConnectAuth`). The mark is set
    /// before the engine is told, so it also holds when that call fails.
    public func cancelOpenConnectAuth(endpointTag: String, challengeID: String) async throws {
        deferOpenConnectAuth(endpointTag: endpointTag)
        await ensureCommandStreamForInteractiveAction()
        try await commandStreams.cancelOpenConnectAuth(endpointTag: endpointTag, challengeID: challengeID)
    }

    /// Whether the Tailscale endpoint has a live runtime snapshot. Exit-node and logout controls only
    /// work (and only show truthful state) while this is true.
    public func hasLiveTailscaleSnapshot(endpointTag: String) -> Bool {
        connectionPhase.isConnected && tailscaleEndpoints.contains { $0.endpointTag == endpointTag }
    }

    /// Sets (or clears, with an empty `stableID`) the Tailscale exit node. The running engine is
    /// switched by StableID; the library stores what the engine configuration understands, i.e. the
    /// peer's Tailscale IP (or host name). The peer is resolved from the live snapshot, so choosing a
    /// node requires a connected endpoint; a value that already is an IP address is accepted as is.
    public func setTailscaleExitNode(endpointTag: String, stableID: String) async throws {
        let trimmedID = stableID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard library.lines.contains(where: {
            $0.id == endpointTag && $0.type == XDialConstants.lineTypeTailscale
        }) else {
            let error = AppStoreError.tailscaleExitNodeUnresolvable("找不到这条 Tailscale 线路（可能已被删除）")
            lastError = error.localizedDescription
            throw error
        }

        let snapshot = tailscaleEndpoints.first { $0.endpointTag == endpointTag }
        var runtimeStableID = trimmedID
        var persistedValue: String?
        if !trimmedID.isEmpty {
            if let peer = snapshot?.peer(stableID: trimmedID) {
                persistedValue = peer.exitNodeConfigurationValue
            } else if let peer = snapshot?.peer(matchingStoredExitNode: trimmedID) {
                // The caller passed an IP / host name of a known peer.
                runtimeStableID = peer.stableID
                persistedValue = peer.exitNodeConfigurationValue ?? trimmedID
            } else if Self.looksLikeIPAddress(trimmedID) {
                persistedValue = trimmedID
                runtimeStableID = ""
            }
            guard let resolved = persistedValue, !resolved.isEmpty else {
                let error = AppStoreError.tailscaleExitNodeUnresolvable(
                    "无法确定出口节点的 Tailscale 地址：请在 Tailscale 已连接并显示节点列表时选择"
                )
                lastError = error.localizedDescription
                throw error
            }
        }

        let wasConnected = tunnelController.phase.isConnected
        // A literal address that matches no known peer cannot be switched live (the engine wants a
        // StableID): it is only saved and stays "pending" until the next reload.
        let canSwitchRuntime = trimmedID.isEmpty || !runtimeStableID.isEmpty
        // The exit node the engine uses right now ("" = none), to go back to should the save fail.
        let previousRuntimeStableID = snapshot?.exitNode?.stableID ?? ""
        var didSwitchRuntime = false
        var didSwitchEngine = false
        if wasConnected && canSwitchRuntime {
            if !tunnelController.usingSimulatedBackend {
                try await commandStreams.setTailscaleExitNode(endpointTag: endpointTag, stableID: runtimeStableID)
                didSwitchEngine = true
            }
            didSwitchRuntime = true
        }

        guard let index = library.lines.firstIndex(where: {
            $0.id == endpointTag && $0.type == XDialConstants.lineTypeTailscale
        }) else {
            return
        }
        let previousLibrary = library
        var nextLib = library
        var ts = nextLib.lines[index].tailscale ?? XDialTailscaleOptions()
        ts.exitNode = persistedValue
        nextLib.lines[index].tailscale = ts
        do {
            try saveLibrary(nextLib)
        } catch {
            if didSwitchEngine {
                var didRevert = previousRuntimeStableID == runtimeStableID
                if !didRevert {
                    didRevert = (try? await commandStreams.setTailscaleExitNode(
                        endpointTag: endpointTag,
                        stableID: previousRuntimeStableID
                    )) != nil
                }
                if !didRevert {
                    reportUnsavedLiveSwitch(
                        what: "Tailscale 线路「\(nextLib.lines[index].name)」的出口节点",
                        saveError: error
                    )
                }
            }
            throw error
        }

        if wasConnected && didSwitchRuntime {
            await recordLiveSwitch(
                .tailscaleExitNode(endpointTag: endpointTag),
                value: persistedValue,
                previousLibrary: previousLibrary
            )
        }
    }

    /// A live switch took effect in the engine, saving it failed, and the engine could not be put
    /// back either: what runs and what is saved now differ without the fingerprints showing it.
    /// Say so and keep "pending changes" up until a real reload brings the two back together.
    private func reportUnsavedLiveSwitch(what: String, saveError: Error) {
        hasUnsavedLiveSwitch = true
        hasPendingRuntimeChanges = true
        let message = "\(what)已在当前连接中切换，但保存失败（\(saveError.localizedDescription)），也没能切回原来的设置。"
            + "当前连接与已保存的配置不一致，请点「立即应用」恢复一致。"
        lastError = message
        runtimeLastError = message
    }

    private nonisolated static func looksLikeIPAddress(_ value: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return value.withCString { inet_pton(AF_INET, $0, &v4) == 1 || inet_pton(AF_INET6, $0, &v6) == 1 }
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
        if busyDepth == 0 {
            drainDeferredAutomaticReloadIfIdle()
        }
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

    private func resumeConnectWaiters(with result: Result<Void, Error>) {
        guard !connectWaiters.isEmpty else { return }
        let waiters = connectWaiters
        connectWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    // MARK: Automatic reloads

    /// Asks for a reload nobody tapped for (the underlay's IPv6 availability changed, an OpenConnect
    /// endpoint is broken after wake). It re-applies the scenario that is RUNNING, never the one that
    /// is merely selected, and it is remembered instead of dropped while the store is busy.
    private func requestAutomaticReload(forced: Bool) {
        guard isBootstrapped, connectionPhase.isConnected else {
            return
        }
        if isConnecting || isDisconnecting || busyDepth > 0 {
            hasDeferredAutomaticReload = true
            deferredAutomaticReloadIsForced = deferredAutomaticReloadIsForced || forced
            return
        }
        Task { @MainActor [weak self] in
            await self?.runAutomaticReload(forced: forced)
        }
    }

    private func runAutomaticReload(forced: Bool) async {
        guard isBootstrapped, connectionPhase.isConnected else {
            return
        }
        if isConnecting || isDisconnecting || busyDepth > 0 {
            hasDeferredAutomaticReload = true
            deferredAutomaticReloadIsForced = deferredAutomaticReloadIsForced || forced
            return
        }
        let runningScenarioID = appliedScenarioID ?? activeScenarioID
        try? await performConnect(
            ConnectRequest(scenarioID: runningScenarioID, origin: .automaticReload, forcesReload: forced)
        )
    }

    private func drainDeferredAutomaticReloadIfIdle() {
        guard hasDeferredAutomaticReload, busyDepth == 0, !isConnecting, !isDisconnecting else {
            return
        }
        let forced = deferredAutomaticReloadIsForced
        hasDeferredAutomaticReload = false
        deferredAutomaticReloadIsForced = false
        guard isBootstrapped, connectionPhase.isConnected else {
            return
        }
        Task { @MainActor [weak self] in
            await self?.runAutomaticReload(forced: forced)
        }
    }

    // MARK: Connect

    private func performConnect(_ request: ConnectRequest) async throws {
        guard isBootstrapped else {
            throw AppStoreError.libraryNotLoaded(bootstrapFailure?.message)
        }
        if isDisconnecting {
            // A stop is still settling. Starting on top of it would race the teardown (the system
            // drops a start issued while the session is disconnecting, which then shows up as
            // "disconnected right after start") and would take this store's state out from under
            // the disconnect that is finishing. Let the stop land first.
            guard request.origin == .user else {
                // Nobody asked for this one, and the user is switching the tunnel off.
                throw AppStoreError.connectCancelledByDisconnect
            }
            let epochAtRequest = userDisconnectEpoch
            connectsWaitingForDisconnect += 1
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                disconnectSettleWaiters.append(continuation)
            }
            connectsWaitingForDisconnect -= 1
            guard userDisconnectEpoch == epochAtRequest else {
                // Disconnected again after this connect was requested.
                throw AppStoreError.connectCancelledByDisconnect
            }
        }
        if isConnecting {
            // Merge into the connect that is already running: the latest request wins and this
            // caller is resumed with the real, final outcome (success, failure or cancellation).
            queuedConnectRequest = request
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connectWaiters.append(continuation)
            }
            return
        }

        isConnecting = true
        isDisconnecting = false
        beginBusy()
        let firstGeneration = nextGeneration()
        // Run outside the caller's task: a SwiftUI `.task` going away, a superseded retry or any
        // other cancellation of the caller must not abort a tunnel start half way through.
        // Only `disconnect()` cancels a connect.
        let runner = Task { @MainActor [weak self] () throws -> Void in
            guard let self else { return }
            try await self.runConnectLoop(startingWith: request, firstGeneration: firstGeneration)
        }
        try await runner.value
    }

    private func runConnectLoop(startingWith firstRequest: ConnectRequest, firstGeneration: UInt64) async throws {
        var currentOpGen = firstGeneration
        defer {
            if self.tunnelOpGeneration == currentOpGen {
                self.isConnecting = false
                self.queuedConnectRequest = nil
            }
            self.endBusy()
            // The tunnel is up but the command stream is not attached (it did not come up in time,
            // or a failed reload left the old service running): nothing else would ever retry,
            // because the stream never connected and so never "dropped". Self-guarding.
            self.startCommandStreamReconnectLoopIfNeeded()
        }

        var request = firstRequest
        var isFirstIteration = true
        while true {
            let opGen: UInt64
            if isFirstIteration {
                isFirstIteration = false
                opGen = firstGeneration
                // `disconnect()` may have run between the request and this task starting.
                guard self.tunnelOpGeneration == opGen else {
                    throw AppStoreError.connectCancelledByDisconnect
                }
            } else {
                opGen = nextGeneration()
            }
            currentOpGen = opGen
            let targetID = request.scenarioID ?? activeScenarioID
            isConnecting = true
            isDisconnecting = false
            streamReconnectAttempt = 0
            cancelStreamReconnect()

            do {
                try await executeConnect(request, targetID: targetID, generation: opGen)
            } catch {
                guard self.tunnelOpGeneration == opGen else {
                    // Superseded by `disconnect()`, which already answered the queued callers.
                    throw AppStoreError.connectCancelledByDisconnect
                }
                if !(error is CancellationError) {
                    let original = Self.recoveryText(for: error)
                    self.showRuntimeFailure(original: original, readableFrom: error.localizedDescription)
                    // An automatic reload that failed AND took the tunnel down with it (the reload
                    // could not be rolled back, or the fresh start that replaced it failed) is an
                    // unexpected drop like any other. The phase change itself was not handled as
                    // one because it happened while this connect was in flight.
                    let reloadLostTheTunnel = request.origin == .automaticReload
                        && !connectionPhase.isActive
                        && connectionPhase != .disconnecting
                    if request.isAutomaticRetry || reloadLostTheTunnel {
                        self.recoveryCoordinator.handleUnexpectedTunnelDrop(
                            lastError: original,
                            systemError: Self.systemError(
                                behind: error,
                                message: original,
                                lastDisconnectError: self.tunnelController.lastDisconnectError
                            ),
                            hasInteractiveChallenge: activeOpenConnectChallenge != nil
                        )
                    }
                }
                if let queued = self.queuedConnectRequest {
                    self.queuedConnectRequest = nil
                    request = queued
                    continue
                }
                self.isConnecting = false
                resumeConnectWaiters(with: .failure(error))
                throw error
            }

            if let queued = queuedConnectRequest {
                queuedConnectRequest = nil
                request = queued
                continue
            }
            isConnecting = false
            resumeConnectWaiters(with: .success(()))
            break
        }
    }

    private func executeConnect(_ request: ConnectRequest, targetID: String, generation opGen: UInt64) async throws {
        func ensureStillCurrent() throws {
            guard self.tunnelOpGeneration == opGen else {
                throw AppStoreError.connectCancelledByDisconnect
            }
        }

        if !tunnelController.usingSimulatedBackend, let preConnectHook {
            try await preConnectHook()
            try ensureStillCurrent()
        }

        // An automatic reload re-applies what is RUNNING. Edits saved since then are still waiting
        // for the user to apply them (the banner says "not in effect yet", they may be half way
        // through a change), so the reload compiles the library and credentials the applied
        // configuration came from, not the current ones.
        // That snapshot only lives in memory. After a host relaunch with edits already pending, or
        // when the extension runs something this process did not apply, there is none: the reload
        // then falls back to the current library, which also applies those pending edits.
        let appliedSource = request.origin == .automaticReload
            ? validAppliedConfiguration(forScenarioID: targetID)
            : nil
        var mutableCandidateLib = appliedSource?.library ?? library
        mutableCandidateLib.settings.activeScenarioID = targetID
        // Immutable from here on: it is handed to the detached compile and kept as the snapshot.
        let candidateLib = mutableCandidateLib

        await prefetchRemoteRuleSets(for: targetID, in: candidateLib)
        try ensureStillCurrent()

        let credsSnapshot = appliedSource?.credentials ?? credentials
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
        try ensureStillCurrent()

        self.lastCompiledPayload = compiled
        self.lastCompileWarnings = compiled.warnings
        let fingerprint: String? = compiled.runtimeFingerprint.isEmpty ? nil : compiled.runtimeFingerprint

        var handshake: TunnelHandshakeResponse?
        var didRestartEngine = true
        if !request.forcesReload,
           !hasUnsavedLiveSwitch,
           let fingerprint,
           connectionPhase.isConnected,
           appliedScenarioID == targetID,
           appliedRuntimeFingerprint == fingerprint,
           let confirmed = try? await tunnelController.requestHandshake(),
           TunnelController.handshake(confirmed, confirmsScenarioID: targetID, runtimeFingerprint: fingerprint) {
            // Exactly this scenario and configuration is already running, and the extension just
            // confirmed it: restarting the engine would only cut every open connection for nothing.
            handshake = confirmed
            didRestartEngine = false
        }
        try ensureStillCurrent()

        if didRestartEngine {
            handshake = try await tunnelController.connectOrReload(
                singBoxJSON: compiled.singBoxJSON,
                scenarioID: targetID,
                runtimeFingerprint: fingerprint
            )
            try ensureStillCurrent()

            if let handshake,
               let fingerprint,
               let runningFingerprint = handshake.runtimeFingerprint,
               !runningFingerprint.isEmpty,
               !TunnelController.handshake(handshake, confirmsScenarioID: targetID, runtimeFingerprint: fingerprint) {
                // The extension answered, but it is running something else than what was requested.
                // Adopt what it reports as the baseline and report the request as not applied.
                syncConnectedBaseline(from: handshake)
                throw TunnelControllerError.reloadUnconfirmed("隧道扩展实际运行的配置与本次请求不一致")
            }
        }

        if let handshake, !tunnelController.usingSimulatedBackend,
           didRestartEngine || !commandStreams.isConnected {
            await commandStreams.connectAndAwaitReadiness(
                handshake: handshake,
                expectsGroups: !compiled.activeGroupIDs.isEmpty,
                preservingPendingAuthentication: !didRestartEngine
            )
            try ensureStillCurrent()
        }

        if request.persistsScenarioSelection, library.settings.activeScenarioID != targetID {
            var persistedLib = library
            persistedLib.settings.activeScenarioID = targetID
            try saveLibrary(persistedLib)
        }

        self.appliedScenarioID = targetID
        self.appliedRuntimeFingerprint = fingerprint
        // Exactly what was compiled is what runs now. For an automatic reload that is the previous
        // snapshot again (with its new fingerprint), so pending edits stay pending below.
        self.appliedConfiguration = AppliedConfigurationSnapshot(
            library: candidateLib,
            credentials: credsSnapshot,
            scenarioID: targetID,
            runtimeFingerprint: fingerprint
        )
        if didRestartEngine {
            // The engine runs exactly what was compiled again.
            hasUnsavedLiveSwitch = false
            liveSwitchSync = nil
            // The service was rebuilt: every earlier interactive challenge is void.
            autoPresentedOpenConnectChallenges.removeAll()
            if request.origin != .automaticReload {
                // Connecting or applying is the user starting over, which also ends "not now" for
                // authentication. A reload nobody asked for (IPv6 change, wake health check) is no
                // such thing: popping the sheet again after it would undo what the user decided.
                liftOpenConnectAuthDeferral(endpointTag: nil)
            }
        }
        self.refreshPendingRuntimeChangesState()
        self.wasTunnelActive = true
        self.lastError = nil
        self.runtimeLastError = nil
        self.recoveryCoordinator.recordTunnelConnected()
        announceCompileWarningsIfChanged(compiled.warnings, announce: request.origin == .user)
    }

    private func announceCompileWarningsIfChanged(_ warnings: [String], announce: Bool) {
        guard warnings != lastNotifiedCompileWarnings else {
            return
        }
        lastNotifiedCompileWarnings = warnings
        if announce, let summary = WarningListFormatter.summary(warnings) {
            lastNotice = "已连接，但配置编译有警告：\(summary)"
        }
    }

    // MARK: Live switches

    private enum HotSwitchKind {
        case selector(groupTag: String)
        case tailscaleExitNode(endpointTag: String)
    }

    private struct LiveSwitch {
        var kind: HotSwitchKind
        var value: String?
    }

    /// Live switches made since a configuration was applied and not yet adopted as the applied
    /// baseline, together with that configuration as it was BEFORE the first of them.
    private struct LiveSwitchSyncState {
        var baseLibrary: XDialLibrary
        var baseCredentials: [String: String]
        var scenarioID: String
        var fingerprint: String
        var switches: [LiveSwitch]
        /// A switch was recorded that no pass has looked at yet.
        var needsPass: Bool
    }

    /// A live switch (selector member, Tailscale exit node) has already changed what the engine does
    /// and was saved. Remembers it, mirrors it into the snapshot of what is running, and brings host,
    /// extension and engine back in step (see `runOneLiveSwitchSyncPass`).
    private func recordLiveSwitch(_ kind: HotSwitchKind, value: String?, previousLibrary: XDialLibrary) async {
        guard connectionPhase.isConnected,
              let scenarioID = appliedScenarioID,
              let fingerprint = appliedRuntimeFingerprint,
              !fingerprint.isEmpty else {
            mirrorLiveSwitchIntoAppliedConfiguration(kind, value: value)
            return
        }
        if let state = liveSwitchSync, state.scenarioID != scenarioID || state.fingerprint != fingerprint {
            // Something else was applied since: those switches belong to a configuration that is gone.
            liveSwitchSync = nil
        }
        if liveSwitchSync == nil {
            // Taken BEFORE the mirror below: what was applied, untouched by any live switch. Without
            // a snapshot (host relaunched next to a tunnel with edits pending) the library as it was
            // before this switch is the best there is.
            let applied = validAppliedConfiguration(forScenarioID: scenarioID)
            liveSwitchSync = LiveSwitchSyncState(
                baseLibrary: applied?.library ?? previousLibrary,
                baseCredentials: applied?.credentials ?? credentials,
                scenarioID: scenarioID,
                fingerprint: fingerprint,
                switches: [],
                needsPass: false
            )
        }
        liveSwitchSync?.switches.append(LiveSwitch(kind: kind, value: value))
        liveSwitchSync?.needsPass = true
        mirrorLiveSwitchIntoAppliedConfiguration(kind, value: value)
        await syncRuntimeAfterLiveSwitches()
    }

    /// Runs the sync passes one at a time, however many switches arrive: every caller returns once
    /// a pass that saw its switch has finished.
    ///
    /// Two quick switches used to run two passes side by side. The first was thrown away because the
    /// library had changed under it, the second compared against a library that already held the
    /// first switch and concluded "other edits are pending": both gave up and "pending changes" stayed
    /// on although engine and library agreed.
    private func syncRuntimeAfterLiveSwitches() async {
        while liveSwitchSync?.needsPass == true || liveSwitchSyncTask != nil {
            if let running = liveSwitchSyncTask {
                await running.value
                continue
            }
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                while self.liveSwitchSync?.needsPass == true {
                    self.liveSwitchSync?.needsPass = false
                    await self.runOneLiveSwitchSyncPass()
                }
                self.liveSwitchSyncTask = nil
            }
            liveSwitchSyncTask = task
            await task.value
        }
    }

    /// When the current library differs from the configuration that was applied ONLY by the live
    /// switches made since (all of which the engine already carries out), the freshly compiled
    /// configuration is handed to the extension (handshake fingerprint + cold-start snapshot) and
    /// adopted as the applied baseline. Anything else, or a failure to tell the extension, leaves the
    /// change pending so a real reload brings host, extension and engine back in step; the switches
    /// stay on record, so a later one can still be adopted together with them.
    private func runOneLiveSwitchSyncPass() async {
        guard let state = liveSwitchSync,
              connectionPhase.isConnected,
              !isConnecting,
              !isDisconnecting,
              appliedScenarioID == state.scenarioID,
              appliedRuntimeFingerprint == state.fingerprint else {
            return
        }
        let scenarioID = state.scenarioID
        let appliedFingerprint = state.fingerprint
        let switches = state.switches
        let baseLibrary = state.baseLibrary
        let baseCredentials = state.baseCredentials
        let opGen = tunnelOpGeneration
        let mutationVersion = libraryMutationVersion
        let currentLibrary = library
        let credsSnapshot = credentials
        let workDir = runtimeWorkingDirPath
        let cachePath = ruleSetCachePath
        let includeLocalPort = BuildIdentity.platform == .macOS
        let materializeLocal = shouldMaterializeLocalRuleSets
        let bridge = coreBridge

        let compiledPair = try? await Task.detached(priority: .userInitiated) {
            () throws -> (before: CompiledScenarioPayload, after: CompiledScenarioPayload) in
            let before = try bridge.compileScenarioWithOptions(
                baseLibrary,
                credentials: baseCredentials,
                scenarioID: scenarioID,
                workingDir: workDir,
                ruleSetCacheDir: cachePath,
                enableTUN: true,
                includeLocalPort: includeLocalPort,
                materializeLocalRuleSets: materializeLocal
            )
            let after = try bridge.compileScenarioWithOptions(
                currentLibrary,
                credentials: credsSnapshot,
                scenarioID: scenarioID,
                workingDir: workDir,
                ruleSetCacheDir: cachePath,
                enableTUN: true,
                includeLocalPort: includeLocalPort,
                materializeLocalRuleSets: materializeLocal
            )
            return (before, after)
        }.value

        func isStillCurrent() -> Bool {
            tunnelOpGeneration == opGen
                && connectionPhase.isConnected
                && !isConnecting
                && !isDisconnecting
                && appliedScenarioID == scenarioID
                && appliedRuntimeFingerprint == appliedFingerprint
        }

        guard isStillCurrent() else {
            return
        }
        if libraryMutationVersion != mutationVersion {
            // The library moved on while compiling (another live switch, or an edit). What was
            // compiled is stale: judge the newest state instead of giving up.
            liveSwitchSync?.needsPass = true
            return
        }
        guard let compiledPair else {
            return
        }
        let before = compiledPair.before
        let after = compiledPair.after
        // The base no longer compiles to what runs (other edits were already waiting when the first
        // switch was made, or the environment changed): these switches do not change that.
        guard before.runtimeFingerprint == appliedFingerprint else {
            return
        }
        guard !after.runtimeFingerprint.isEmpty else {
            return
        }
        guard after.runtimeFingerprint != appliedFingerprint else {
            // The switched objects are not part of the running scenario: nothing to bring in step.
            liveSwitchSync = nil
            return
        }
        var selectorTags: Set<String> = []
        var tailscaleEndpointTags: Set<String> = []
        for item in switches {
            switch item.kind {
            case .selector(let groupTag):
                selectorTags.insert(groupTag)
            case .tailscaleExitNode(let endpointTag):
                tailscaleEndpointTags.insert(endpointTag)
            }
        }
        guard CompiledConfigComparator.differOnlyInLiveSwitches(
            before.singBoxJSON,
            after.singBoxJSON,
            selectorTags: selectorTags,
            tailscaleEndpointTags: tailscaleEndpointTags
        ) else {
            return
        }
        do {
            try await tunnelController.updateRuntimeEnvelope(
                singBoxJSON: after.singBoxJSON,
                scenarioID: scenarioID,
                runtimeFingerprint: after.runtimeFingerprint
            )
        } catch {
            return
        }
        guard isStillCurrent() else {
            return
        }
        appliedRuntimeFingerprint = after.runtimeFingerprint
        // `currentLibrary` is the applied configuration plus these switches (that is what the checks
        // above established): an automatic reload must keep the switches, not undo them.
        appliedConfiguration = AppliedConfigurationSnapshot(
            library: currentLibrary,
            credentials: credsSnapshot,
            scenarioID: scenarioID,
            runtimeFingerprint: after.runtimeFingerprint
        )
        lastCompiledPayload = after
        lastCompileWarnings = after.warnings
        // Switches recorded while the extension was being told start from the new baseline.
        let later = Array((liveSwitchSync?.switches ?? []).dropFirst(switches.count))
        if later.isEmpty {
            liveSwitchSync = nil
        } else {
            liveSwitchSync = LiveSwitchSyncState(
                baseLibrary: currentLibrary,
                baseCredentials: credsSnapshot,
                scenarioID: scenarioID,
                fingerprint: after.runtimeFingerprint,
                switches: later,
                needsPass: true
            )
            for item in later {
                mirrorLiveSwitchIntoAppliedConfiguration(item.kind, value: item.value)
            }
        }
        refreshPendingRuntimeChangesState()
    }

    // MARK: Applied configuration snapshot

    /// The snapshot of what is running, when there is one and it still describes the applied
    /// baseline for `scenarioID`.
    private func validAppliedConfiguration(forScenarioID scenarioID: String) -> AppliedConfigurationSnapshot? {
        guard let snapshot = appliedConfiguration,
              connectionPhase.isConnected,
              snapshot.scenarioID == scenarioID,
              appliedScenarioID == scenarioID,
              snapshot.runtimeFingerprint == appliedRuntimeFingerprint else {
            return nil
        }
        return snapshot
    }

    /// A live switch changed what the engine does without a reload. Mirror it into the snapshot of
    /// what is running, also when the extension could not be told (other edits are pending): an
    /// automatic reload would otherwise put the previous member / exit node back.
    /// The snapshot keeps its fingerprint, which is what ties it to the applied baseline.
    private func mirrorLiveSwitchIntoAppliedConfiguration(_ kind: HotSwitchKind, value: String?) {
        guard var snapshot = appliedConfiguration else {
            return
        }
        switch kind {
        case .selector(let groupTag):
            guard let value,
                  let index = snapshot.library.groups.firstIndex(where: {
                      $0.id == groupTag && $0.mode == XDialConstants.groupModeSelector
                  }),
                  snapshot.library.effectiveGroupMembers(snapshot.library.groups[index]).contains(value) else {
                return
            }
            snapshot.library.groups[index].selected = value
        case .tailscaleExitNode(let endpointTag):
            guard let index = snapshot.library.lines.firstIndex(where: {
                $0.id == endpointTag && $0.type == XDialConstants.lineTypeTailscale
            }) else {
                return
            }
            var options = snapshot.library.lines[index].tailscale ?? XDialTailscaleOptions()
            options.exitNode = value
            snapshot.library.lines[index].tailscale = options
        }
        appliedConfiguration = snapshot
    }

    private func prefetchRemoteRuleSets(for scenarioID: String, in candidateLib: XDialLibrary) async {
        if tunnelController.usingSimulatedBackend && usesSystemDefaultSession {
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
                    // Rule-set URLs from a subscription may carry its token: no cache either.
                    let request = URLRequest(url: target.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.0)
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
            let outcome = await compileTask.result
            guard let self, !Task.isCancelled, !self.connectionPhase.isActive, !self.isConnecting else {
                return
            }
            let compiled: CompiledScenarioPayload
            switch outcome {
            case .success(let payload):
                compiled = payload
            case .failure(let error):
                // The saved configuration does not compile any more. A start snapshot left over from
                // an earlier configuration must not be what a system-initiated start (Settings
                // toggle, on-demand) brings up: withdraw it, and leave the reason for that start to
                // report.
                await self.tunnelController.withdrawPendingStartSnapshot(reason: error.localizedDescription)
                return
            }
            self.lastCompileWarnings = compiled.warnings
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
        self.pendingRuntimeChangesError = nil
    }

    private func clearAppliedRuntimeState() {
        hasPendingRuntimeChanges = false
        pendingRuntimeChangesError = nil
        appliedRuntimeFingerprint = nil
        appliedScenarioID = nil
        appliedConfiguration = nil
        liveSwitchSync = nil
        hasUnsavedLiveSwitch = false
    }

    private func refreshPendingRuntimeChangesState() {
        guard isBootstrapped, connectionPhase.isConnected else {
            hasPendingRuntimeChanges = false
            pendingRuntimeChangesError = nil
            return
        }
        let scenarioDiffers = appliedScenarioID != nil && appliedScenarioID != activeScenarioID
        do {
            let currentFP = try coreBridge.computeRuntimeFingerprintWithOptions(
                library,
                credentials: credentials,
                scenarioID: activeScenarioID,
                workingDir: runtimeWorkingDirPath,
                ruleSetCacheDir: ruleSetCachePath,
                enableTUN: true,
                includeLocalPort: BuildIdentity.platform == .macOS,
                materializeLocalRuleSets: shouldMaterializeLocalRuleSets
            )
            pendingRuntimeChangesError = nil
            hasPendingRuntimeChanges = scenarioDiffers
                || hasUnsavedLiveSwitch
                || (appliedRuntimeFingerprint != nil && !currentFP.isEmpty && currentFP != appliedRuntimeFingerprint)
            if !scenarioDiffers, !currentFP.isEmpty, currentFP == appliedRuntimeFingerprint,
               let appliedScenarioID,
               validAppliedConfiguration(forScenarioID: appliedScenarioID) == nil {
                // The current library provably compiles to what is running. This is how a host that
                // was relaunched next to a running tunnel (it applied nothing itself) gets its
                // snapshot, so that edits made from now on are kept out of automatic reloads too.
                appliedConfiguration = AppliedConfigurationSnapshot(
                    library: library,
                    credentials: credentials,
                    scenarioID: appliedScenarioID,
                    runtimeFingerprint: appliedRuntimeFingerprint
                )
            }
        } catch {
            // The saved configuration no longer compiles, so it certainly is not what is running and
            // "applying" it will fail. Say so instead of silently reporting "nothing to apply".
            pendingRuntimeChangesError = error.localizedDescription
            hasPendingRuntimeChanges = true
        }
    }

    private func handleWakeOrForegroundResume() async {
        guard isBootstrapped else {
            return
        }
        reloadIfExternallyModified()
        scheduleSubscriptionAutoUpdateTimer()
        await tunnelController.notifyWake()

        if connectionPhase.isConnected && !isConnecting && !isDisconnecting && !tunnelController.usingSimulatedBackend && !commandStreams.isConnected {
            if let handshake = try? await tunnelController.requestHandshake() {
                if self.connectionPhase.isConnected,
                   !self.isConnecting,
                   !self.isDisconnecting {
                    let keepsPendingAuthentication = handshakeMatchesAppliedBaseline(handshake)
                    syncConnectedBaseline(from: handshake)
                    if !self.commandStreams.isConnected {
                        await commandStreams.connectAndAwaitReadiness(
                            handshake: handshake,
                            expectsGroups: !library.groups.isEmpty,
                            preservingPendingAuthentication: keepsPendingAuthentication
                        )
                    }
                }
            }
        }

        wakeHealthCheckTask?.cancel()
        wakeHealthCheckTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 1_200_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.reloadBrokenOpenConnectEndpointsIfNeeded()
        }
    }

    /// Post-wake health check: an OpenConnect endpoint that is in an error state gets ONE automatic
    /// reload. The same endpoint failing again with the same error (wrong password, rejected second
    /// factor, expired cookie) is not reloaded on every further wake or foreground resume, which would
    /// re-trigger authentication each time; it is tried again once it has recovered in between, the
    /// error changes, or the user connects. Internal so tests can run the check directly.
    func reloadBrokenOpenConnectEndpointsIfNeeded() {
        guard connectionPhase.isConnected,
              !isConnecting,
              !isDisconnecting,
              !recoveryCoordinator.explicitDisconnect,
              activeOpenConnectChallenge == nil else {
            return
        }
        var brokenSignatures: [String: String] = [:]
        // An endpoint the user declined to authenticate is "broken" by their own choice: reloading
        // the whole tunnel for it would only cut every connection and ask them again.
        for endpoint in openConnectEndpoints
        where !deferredOpenConnectAuthEndpointTags.contains(endpoint.endpointTag) {
            let lowerState = endpoint.state.lowercased()
            if endpoint.error != nil || lowerState.contains("fail") || lowerState.contains("error") {
                brokenSignatures[endpoint.endpointTag] = "\(lowerState)|\(endpoint.error ?? "")"
            }
        }
        reloadedOpenConnectErrorSignatures = reloadedOpenConnectErrorSignatures.filter {
            brokenSignatures[$0.key] != nil
        }
        let unhandled = brokenSignatures.filter { reloadedOpenConnectErrorSignatures[$0.key] != $0.value }
        guard !unhandled.isEmpty else {
            return
        }
        for (endpointTag, signature) in unhandled {
            reloadedOpenConnectErrorSignatures[endpointTag] = signature
        }
        requestAutomaticReload(forced: true)
    }

    private nonisolated static func credentialRefs(in library: XDialLibrary) -> Set<String> {
        library.lines.reduce(into: Set<String>()) { refs, line in
            refs.formUnion(line.credentialRefs)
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
