import Foundation
@preconcurrency import NetworkExtension
import Observation

public enum TunnelControllerError: Error, LocalizedError, Sendable {
    case managerUnavailable
    case invalidProviderSession
    case invalidIPCResponse
    case reloadFailed(String)
    case startFailed(String)
    /// The reload request timed out or returned nothing, and a follow-up handshake shows the
    /// extension is NOT running the requested configuration (or could not be reached at all).
    case reloadUnconfirmed(String)
    /// The extension refused or failed to persist a hot-switch configuration envelope.
    case envelopeUpdateFailed(String)
    /// The system did not let the app add (or change) its VPN configuration: the user answered
    /// "Don't Allow" in the system dialog, or dismissed it. Carries the system's own text.
    case vpnPermissionDenied(String)
    /// Saving the EXISTING VPN configuration (done on every connect) failed to read or write the
    /// system preferences. Not a refusal: an ordinary failure that may pass, so automatic
    /// reconnection may retry it. Carries the system's own text.
    case vpnConfigurationSaveFailed(String)

    /// What `vpnPermissionDenied` says. `NetworkRecoveryCoordinator.classifyFailure` treats it as
    /// terminal: retrying would only put the system dialog in front of the user again and again.
    public static let vpnPermissionDeniedMessage = "需要允许添加 VPN 配置才能连接，请再点一次连接并在系统弹窗里选择允许"

    /// Translates what saving the VPN configuration to the system preferences threw.
    ///
    /// Only a refusal counts as "permission denied" (terminal: retrying would put the system dialog
    /// in front of the user again and again):
    /// - the system says so: `NEConfigurationErrorDomain` code 10 (by its code, the text follows the
    ///   language), or, from any other `NE…` domain, the untranslated "permission denied" the system
    ///   puts in the error (a fallback for codes not known here), or
    /// - `NEVPNError.configurationReadWriteFailed` while the configuration is being CREATED
    ///   (`creatingConfiguration`): that save is what shows the "add VPN configuration" dialog,
    ///   and refusing it arrives as this error on all three platforms.
    ///
    /// Every connect also saves the EXISTING configuration (scenario, on-demand state); a read/write
    /// failure there is an ordinary, possibly passing failure (`vpnConfigurationSaveFailed`) that
    /// automatic reconnection may retry. Everything else is passed through.
    public static func mappingPreferencesSaveError(_ error: Error, creatingConfiguration: Bool) -> Error {
        let nsError = error as NSError
        let description = nsError.localizedDescription
        let isReadWriteFailure = nsError.domain == NEVPNErrorDomain
            && nsError.code == NEVPNError.Code.configurationReadWriteFailed.rawValue
        // Other domains have been seen to carry the same refusal: NEConfigurationErrorDomain, code 10.
        let isPermissionDeniedCode = nsError.domain == NetworkRecoveryCoordinator.neConfigurationErrorDomain
            && nsError.code == NetworkRecoveryCoordinator.neConfigurationPermissionDeniedCode
        let saysPermissionDenied = isPermissionDeniedCode
            || (nsError.domain.hasPrefix("NE") && description.range(of: "permission denied", options: .caseInsensitive) != nil)
        if saysPermissionDenied || (isReadWriteFailure && creatingConfiguration) {
            return TunnelControllerError.vpnPermissionDenied(description)
        }
        if isReadWriteFailure {
            return TunnelControllerError.vpnConfigurationSaveFailed(description)
        }
        return error
    }

    /// Same, for a save whose failure made the backend look at the system preferences again:
    /// `configurationStillExists == false` means the configuration the app had cached was removed
    /// meanwhile (System Settings, a profile, another device management action), so the save that
    /// failed was in fact a creation (it is what shows the "add VPN configuration" dialog) and is
    /// judged as one: a refusal is terminal. `nil` (not checked, or the check failed) and `true`
    /// change nothing.
    public static func mappingPreferencesSaveError(
        _ error: Error,
        creatingConfiguration: Bool,
        configurationStillExists: Bool?
    ) -> Error {
        mappingPreferencesSaveError(error, creatingConfiguration: creatingConfiguration || configurationStillExists == false)
    }

    /// Whether `error` came from the system's VPN preferences (worth checking whether the
    /// configuration still exists before judging it).
    static func isPreferencesError(_ error: Error) -> Bool {
        (error as NSError).domain.hasPrefix("NE")
    }

    /// Same as `mappingPreferencesSaveError(_:creatingConfiguration:)` for the creation of the
    /// configuration (the old behaviour of this signature).
    public static func mappingPreferencesSaveError(_ error: Error) -> Error {
        mappingPreferencesSaveError(error, creatingConfiguration: true)
    }

    public var errorDescription: String? {
        switch self {
        case .managerUnavailable:
            return "未找到可用的 VPN 隧道配置"
        case .invalidProviderSession:
            return "隧道会话未就绪"
        case .invalidIPCResponse:
            return "隧道扩展返回了无效的控制响应"
        case .reloadFailed(let message):
            return "切换场景重载失败：\(message)"
        case .startFailed(let message):
            return "启动隧道失败：\(message)"
        case .reloadUnconfirmed(let message):
            return "重载未确认：\(message)"
        case .vpnPermissionDenied(let detail):
            // The refusal itself reads "permission denied"; anything else the system said is kept.
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.range(of: "permission denied", options: .caseInsensitive) != nil {
                return Self.vpnPermissionDeniedMessage
            }
            return "\(Self.vpnPermissionDeniedMessage)（系统信息：\(trimmed)）"
        case .envelopeUpdateFailed(let message):
            return "同步运行配置快照失败：\(message)"
        case .vpnConfigurationSaveFailed(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? "暂时无法保存 VPN 配置，请稍后再试"
                : "暂时无法保存 VPN 配置（系统信息：\(trimmed)），请稍后再试"
        }
    }
}

/// Outcome of asking the system why the tunnel session last went down.
public enum TunnelLastDisconnectProbe: Sendable, Hashable {
    /// The backend cannot tell (no VPN profile / session, or a simulated backend).
    case unavailable
    /// The session stopped without an error, i.e. a deliberate stop (System Settings toggle, app, or API).
    case cleanStop
    /// The session went down with an error (crash, provider failure, network loss).
    case error(String)
}

/// Abstract tunnel backend allowing unit tests and unsigned simulators to exercise full UI state transitions.
@MainActor
public protocol TunnelBackendControlling: AnyObject {
    var phase: TunnelConnectionPhase { get }
    var activeScenarioID: String? { get }
    var hasConfiguredProfile: Bool { get }
    var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)? { get set }
    var onExternalUserDisconnect: (@MainActor () -> Void)? { get set }
    /// The system's error behind the latest `.failed` phase, with its domain and code: the session
    /// went down with it (`fetchLastDisconnectError`), or the system refused to start the session
    /// with it (`NEVPNError.configurationInvalid`, say). Forgotten when the next start begins, so it
    /// never explains a failure of a later attempt. `nil` by default.
    var lastDisconnectError: NSError? { get }

    func prepare() async
    func startTunnel(singBoxJSON: String, scenarioID: String) async throws
    func startTunnel(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async throws
    func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String) async
    func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async
    func stopTunnel() async
    func sendMessage(_ message: TunnelIPCMessage) async throws -> Data?
    func probeLastDisconnect() async -> TunnelLastDisconnectProbe
    /// Withdraws a start snapshot the host wrote for system-initiated starts (iOS / tvOS shared
    /// envelope), because the configuration it was compiled from is no longer valid.
    func clearPendingStartSnapshot() async
    /// Same, with the reason a start that finds nothing valid should report. Defaults to
    /// `clearPendingStartSnapshot()`.
    func withdrawPendingStartSnapshot(reason: String) async
}

public extension TunnelBackendControlling {
    var hasConfiguredProfile: Bool { false }
    var lastDisconnectError: NSError? { nil }
    var onExternalUserDisconnect: (@MainActor () -> Void)? {
        get { nil }
        set { _ = newValue }
    }

    func startTunnel(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async throws {
        _ = runtimeFingerprint
        try await startTunnel(singBoxJSON: singBoxJSON, scenarioID: scenarioID)
    }

    func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async {
        _ = runtimeFingerprint
        await persistConfigurationSnapshot(singBoxJSON: singBoxJSON, scenarioID: scenarioID)
    }

    func probeLastDisconnect() async -> TunnelLastDisconnectProbe {
        .unavailable
    }

    func clearPendingStartSnapshot() async {}

    func withdrawPendingStartSnapshot(reason: String) async {
        _ = reason
        await clearPendingStartSnapshot()
    }
}

@MainActor
public final class SimulatedTunnelBackend: TunnelBackendControlling {
    public private(set) var phase: TunnelConnectionPhase = .disconnected {
        didSet {
            onPhaseChanged?(phase)
        }
    }
    public private(set) var activeScenarioID: String?
    public private(set) var activeRuntimeFingerprint: String?
    public private(set) var lastSingBoxJSON: String?
    public var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)?
    public var onExternalUserDisconnect: (@MainActor () -> Void)?

    // Deterministic fault / state injection for unit tests.
    /// When set, `.updateEnvelope` is answered with a failure carrying this message.
    public var envelopeUpdateError: String?
    /// When true, `.reloadConfig` is answered with `nil` (as if the IPC timed out) and nothing is applied.
    public var dropsReloadResponses = false
    /// Answer returned by `probeLastDisconnect()`.
    public var simulatedLastDisconnect: TunnelLastDisconnectProbe = .unavailable
    public private(set) var reloadRequestCount = 0
    public private(set) var envelopeUpdateCount = 0
    public private(set) var clearedStartSnapshotCount = 0

    public init() {}

    public func prepare() async {}

    public func probeLastDisconnect() async -> TunnelLastDisconnectProbe {
        simulatedLastDisconnect
    }

    public func clearPendingStartSnapshot() async {
        clearedStartSnapshotCount += 1
    }

    /// Simulates the system (or the user in System Settings) tearing the tunnel down.
    public func simulateExternalStop(userInitiated: Bool) {
        activeRuntimeFingerprint = nil
        if userInitiated {
            onExternalUserDisconnect?()
        }
        phase = .disconnected
    }

    public func startTunnel(singBoxJSON: String, scenarioID: String) async throws {
        try await startTunnel(singBoxJSON: singBoxJSON, scenarioID: scenarioID, runtimeFingerprint: nil)
    }

    public func startTunnel(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async throws {
        phase = .connecting
        lastSingBoxJSON = singBoxJSON
        activeScenarioID = scenarioID
        activeRuntimeFingerprint = runtimeFingerprint
        phase = .connected
    }

    public func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String) async {
        await persistConfigurationSnapshot(singBoxJSON: singBoxJSON, scenarioID: scenarioID, runtimeFingerprint: nil)
    }

    public func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async {
        lastSingBoxJSON = singBoxJSON
        activeScenarioID = scenarioID
        if let runtimeFingerprint {
            activeRuntimeFingerprint = runtimeFingerprint
        }
    }

    public func stopTunnel() async {
        phase = .disconnecting
        activeRuntimeFingerprint = nil
        phase = .disconnected
    }

    public func sendMessage(_ message: TunnelIPCMessage) async throws -> Data? {
        switch message {
        case .handshake:
            let response = TunnelHandshakeResponse(
                commandPort: 0,
                commandSecret: "",
                scenarioID: activeScenarioID ?? "",
                runtimeFingerprint: activeRuntimeFingerprint,
                lastError: nil
            )
            return try JSONEncoder().encode(response)
        case .reloadConfig(let singBoxJSON, let scenarioID, let runtimeFingerprint):
            reloadRequestCount += 1
            if dropsReloadResponses {
                return nil
            }
            lastSingBoxJSON = singBoxJSON
            activeScenarioID = scenarioID
            activeRuntimeFingerprint = runtimeFingerprint
            let response = TunnelReloadResponse(ok: true, scenarioID: scenarioID, error: nil)
            return try JSONEncoder().encode(response)
        case .status:
            let response = TunnelStatusResponse(
                scenarioID: activeScenarioID ?? "",
                running: phase.isConnected,
                lastError: nil
            )
            return try JSONEncoder().encode(response)
        case .wake:
            return Data("{\"ok\":true}".utf8)
        case .updateEnvelope(let singBoxJSON, let scenarioID, let runtimeFingerprint):
            envelopeUpdateCount += 1
            if let envelopeUpdateError {
                let response = TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: envelopeUpdateError)
                return try JSONEncoder().encode(response)
            }
            guard phase.isConnected else {
                let response = TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: "隧道服务未启动")
                return try JSONEncoder().encode(response)
            }
            lastSingBoxJSON = singBoxJSON
            activeScenarioID = scenarioID
            activeRuntimeFingerprint = runtimeFingerprint
            let response = TunnelReloadResponse(ok: true, scenarioID: scenarioID, error: nil)
            return try JSONEncoder().encode(response)
        }
    }
}

/// Who issued the start or stop that is in progress, and whether a teardown is one this backend
/// asked for itself.
///
/// Every start and every stop takes a new attempt ID, and "starting" / "stopping" only hold while
/// the attempt that set them is still the current one. A connect that supersedes an unfinished stop
/// therefore ends "stopping" by itself; with plain flags the superseded stop returned early without
/// clearing its flag, and from then on a VPN switched off in System Settings was no longer
/// recognized as the user's doing.
struct TunnelAttemptLedger {
    /// How long a `.disconnected` after a stop this backend issued itself (start timeout) is
    /// attributed to that stop.
    static let internalStopGraceSeconds: TimeInterval = 20

    private(set) var currentAttemptID: UInt64 = 0
    private var startingAttemptID: UInt64?
    private var stoppingAttemptID: UInt64?
    private var internalStopDeadline: TimeInterval?

    /// A new start: supersedes whatever start or stop was in progress.
    mutating func beginStart() -> UInt64 {
        currentAttemptID &+= 1
        startingAttemptID = currentAttemptID
        return currentAttemptID
    }

    /// A new stop request: supersedes whatever was in progress. "Stopping" only begins with
    /// `markStopIssued`, once a stop was really sent to a live session.
    mutating func beginStop() -> UInt64 {
        currentAttemptID &+= 1
        return currentAttemptID
    }

    mutating func markStopIssued(_ attemptID: UInt64) {
        guard attemptID == currentAttemptID else { return }
        stoppingAttemptID = attemptID
    }

    mutating func finishStart(_ attemptID: UInt64) {
        if startingAttemptID == attemptID {
            startingAttemptID = nil
        }
    }

    mutating func finishStop(_ attemptID: UInt64) {
        if stoppingAttemptID == attemptID {
            stoppingAttemptID = nil
        }
    }

    func isCurrent(_ attemptID: UInt64) -> Bool {
        attemptID == currentAttemptID
    }

    var isStarting: Bool {
        startingAttemptID == currentAttemptID
    }

    var isStopping: Bool {
        stoppingAttemptID == currentAttemptID
    }

    /// The backend is about to stop the session itself. `session.stopTunnel()` returns at once and
    /// the status change arrives later, so the expectation has to outlive the call.
    mutating func expectInternalStop(now: TimeInterval) {
        internalStopDeadline = now + Self.internalStopGraceSeconds
    }

    /// Whether a teardown observed now is the one this backend asked for. Expires by itself.
    mutating func isInternalStopPending(now: TimeInterval) -> Bool {
        guard let deadline = internalStopDeadline else { return false }
        if now < deadline {
            return true
        }
        internalStopDeadline = nil
        return false
    }

    /// The session reported `.disconnected` / `.invalid`: the stop this backend issued has landed.
    /// Nothing else ends the expectation early. In particular a late `.connected` does not: the
    /// tunnel may come up in the very moment the start timeout stops it, and the `.disconnected`
    /// that follows is still this backend's own doing, not the user switching the VPN off.
    mutating func internalStopDidLand() {
        internalStopDeadline = nil
    }
}

private final class IPCContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data?, Error>?

    init(_ continuation: CheckedContinuation<Data?, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: Data?) {
        takeContinuation()?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        takeContinuation()?.resume(throwing: error)
    }

    private func takeContinuation() -> CheckedContinuation<Data?, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let cont = continuation
        continuation = nil
        return cont
    }
}

@MainActor
public final class NetworkExtensionTunnelBackend: TunnelBackendControlling {
    public private(set) var phase: TunnelConnectionPhase = .disconnected {
        didSet {
            if oldValue != phase {
                onPhaseChanged?(phase)
                // The session went down (also because its configuration was removed in System
                // Settings while it ran): a change of the configurations seen meanwhile is checked now.
                if cachedManagerNeedsCheck, !phase.isActive, phase != .disconnecting {
                    Task { @MainActor [weak self] in
                        await self?.forgetRemovedConfigurationIfIdle()
                    }
                }
            }
        }
    }
    public private(set) var activeScenarioID: String?
    public var hasConfiguredProfile: Bool { manager != nil }
    public var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)?
    public var onExternalUserDisconnect: (@MainActor () -> Void)?
    /// Set right before the phase becomes `.failed` from a system error (the session went down with
    /// it, or the system refused to start it: `requestSessionStart`), so the phase handler and the
    /// caller of the failed start see it; cleared when a start begins (`beginStartAttempt`).
    public private(set) var lastDisconnectError: NSError?

    private var manager: NETunnelProviderManager?
    /// Attempt ownership of "starting" / "stopping" and the expectation of a self-issued stop.
    private var ledger = TunnelAttemptLedger()
    private var isStartingInternally: Bool { ledger.isStarting }
    private var isStoppingInternally: Bool { ledger.isStopping }
    /// How long a start waits for a session that is still tearing down before it starts it again
    /// (ticks of 100 ms: 8 s).
    private static let stopSettleTicks = 80
    /// How long `stopTunnel()` waits for the session to report `.disconnected` (ticks of 100 ms: 5 s).
    static let stopPollTicks = 50
    nonisolated(unsafe) private var statusObserver: NSObjectProtocol?
    nonisolated(unsafe) private var configurationObserver: NSObjectProtocol?
    /// Set when the system reports a change of VPN configurations (`NEVPNConfigurationChange`):
    /// the cached `manager` may stand for a configuration that was removed in System Settings. It
    /// is checked as soon as nothing runs (right away, or when the session goes down), and at the
    /// latest by the next connect before it saves the configuration as an "update" (see
    /// `ensureManager`).
    private(set) var cachedManagerNeedsCheck = false
    /// Counts the changes of the configurations, so a check only clears the mark of the changes it
    /// has seen.
    private var configurationChangeCount = 0

    #if os(macOS)
    // A cancelled connect or background save may still be awaiting a system preferences call.
    // Drain those calls before removing profiles so a late save cannot resurrect one.
    private var preferenceOperations = 0
    private var rollbackInProgress = false
    var rollbackPreferences = RollbackPreferences()
    #endif

    // Test seams (the system's VPN preferences cannot be used from unit tests).
    /// Answers "does the system still hold this app's VPN configuration?" instead of the system.
    var configurationPresenceOverride: (@MainActor () async -> Bool?)?
    /// Replaces saving the cached configuration in `persistConfigurationSnapshot`.
    var snapshotSaveOverride: (@MainActor (NETunnelProviderManager, String) async -> Void)?

    /// Puts `manager` in the cache as if it had been loaded from the system preferences (tests).
    func cacheManagerForTesting(_ manager: NETunnelProviderManager?) {
        self.manager = manager
    }

    public init() {}

    deinit {
        if let observer = statusObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func prepare() async {
        #if os(macOS)
        guard !rollbackInProgress else { return }
        preferenceOperations += 1
        defer { preferenceOperations -= 1 }
        #endif
        registerStatusObserverIfNeeded()
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            if let existing = managers.first(where: { managerMatchesIdentity($0) }) {
                self.manager = existing
                if case .failed = phase,
                   existing.connection.status == .disconnected || existing.connection.status == .invalid {
                    phase = .disconnected
                }
                syncPhase(from: existing.connection.status)
            }
        } catch {
            // Delay throwing until explicit connect attempt so simulator fallback can trigger cleanly.
        }
    }

    /// Begins a start attempt (`ledger.beginStart()`). The error kept from an earlier failure
    /// (`lastDisconnectError`) explains nothing about this attempt and is forgotten.
    func beginStartAttempt() -> UInt64 {
        lastDisconnectError = nil
        return ledger.beginStart()
    }

    /// Asks the system to start the session (`start`: `session.startTunnel(options:)`). When the
    /// system refuses right away (`NEVPNError.configurationInvalid` / `.configurationDisabled`, …),
    /// its error is kept as `lastDisconnectError` (automatic reconnection judges it by domain and
    /// code: `AppStore.systemError(behind:message:lastDisconnectError:)`), the phase becomes
    /// `.failed` with its description, and `TunnelControllerError.startFailed` carrying that
    /// description is thrown.
    func requestSessionStart(_ start: () throws -> Void) throws {
        do {
            try start()
        } catch {
            let systemError = error as NSError
            lastDisconnectError = systemError
            phase = .failed(systemError.localizedDescription)
            throw TunnelControllerError.startFailed(systemError.localizedDescription)
        }
    }

    public static func sanitizedProviderConfiguration(scenarioID: String) -> [String: Any] {
        [TunnelProviderOptionKey.scenarioID: scenarioID]
    }

    public func startTunnel(singBoxJSON: String, scenarioID: String) async throws {
        try await startTunnel(singBoxJSON: singBoxJSON, scenarioID: scenarioID, runtimeFingerprint: nil)
    }

    public func startTunnel(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async throws {
        #if os(macOS)
        guard !rollbackInProgress else { throw RollbackError.busy }
        #endif
        // Takes over from an unfinished stop as well: "stopping" belongs to that stop's attempt.
        let attemptID = beginStartAttempt()
        defer { self.ledger.finishStart(attemptID) }
        if case .failed = phase {
            phase = .disconnected
        }
        registerStatusObserverIfNeeded()
        let manager: NETunnelProviderManager
        // Whether the failing step was creating the configuration (the save that shows the system's
        // "add VPN configuration" dialog) rather than updating the one that exists.
        var isCreatingConfiguration = false
        do {
            #if os(macOS)
            preferenceOperations += 1
            defer { preferenceOperations -= 1 }
            #endif
            let ensured = try await ensureManager(scenarioID: scenarioID, creating: &isCreatingConfiguration)
            guard self.ledger.isCurrent(attemptID) else { return }
            if ensured.freshlySaved {
                manager = ensured.manager
            } else {
                manager = try await updateAndSaveManager(ensured.manager, scenarioID: scenarioID)
            }
        } catch {
            // The user refusing the "add VPN configuration" dialog ends up here, and so does an
            // ordinary preferences failure while updating the existing configuration. An "update"
            // of a configuration that was removed meanwhile (System Settings) re-creates it, shows
            // the dialog and fails the same way when refused: check whether it is still there, and
            // judge the failure as a creation (and forget the cached manager) when it is not.
            var stillExists: Bool?
            if !isCreatingConfiguration, TunnelControllerError.isPreferencesError(error) {
                stillExists = await configurationPresence()
                if stillExists == false {
                    self.manager = nil
                    self.cachedManagerNeedsCheck = false
                }
            }
            throw TunnelControllerError.mappingPreferencesSaveError(
                error,
                creatingConfiguration: isCreatingConfiguration,
                configurationStillExists: stillExists
            )
        }
        guard self.ledger.isCurrent(attemptID) else { return }
        persistStartEnvelopeIfSupported(
            singBoxJSON: singBoxJSON,
            scenarioID: scenarioID,
            runtimeFingerprint: runtimeFingerprint
        )

        guard let session = manager.connection as? NETunnelProviderSession else {
            throw TunnelControllerError.invalidProviderSession
        }

        // A stop that has not settled yet (the user connected again right after disconnecting, or a
        // start timeout just tore the session down): starting a session that is still disconnecting
        // is dropped by the system and would be reported as "disconnected right after start". Wait
        // for the teardown to finish first.
        if session.status == .disconnecting {
            for _ in 0..<Self.stopSettleTicks {
                do {
                    try await Task.sleep(nanoseconds: 100_000_000)
                } catch {
                    throw CancellationError()
                }
                guard self.ledger.isCurrent(attemptID) else { return }
                if session.status != .disconnecting {
                    break
                }
            }
        }

        activeScenarioID = scenarioID
        var options: [String: NSObject] = [
            TunnelProviderOptionKey.singBoxJSON: singBoxJSON as NSString,
            TunnelProviderOptionKey.scenarioID: scenarioID as NSString
        ]
        if let runtimeFingerprint, !runtimeFingerprint.isEmpty {
            options[TunnelProviderOptionKey.runtimeFingerprint] = runtimeFingerprint as NSString
        }

        try requestSessionStart { try session.startTunnel(options: options) }
        syncPhase(from: session.status)

        // Wait up to 15s for the extension to finish opening utun and report .connected (or fail after entering .connecting).
        var sawNonDisconnected = false
        for tick in 0..<150 {
            if !self.ledger.isCurrent(attemptID) {
                return
            }
            let currentStatus = session.status
            syncPhase(from: currentStatus)
            if currentStatus == .connected {
                return
            }
            if currentStatus != .disconnected {
                sawNonDisconnected = true
            }
            if (sawNonDisconnected || tick >= 20) && (currentStatus == .disconnected || currentStatus == .invalid) {
                if !self.ledger.isCurrent(attemptID) {
                    return
                }
                if let disconnectError = await fetchDisconnectError(from: session) {
                    if !self.ledger.isCurrent(attemptID) {
                        return
                    }
                    let msg = disconnectError.localizedDescription
                    lastDisconnectError = disconnectError as NSError
                    phase = .failed(msg)
                    throw TunnelControllerError.startFailed(msg)
                }
                if !self.ledger.isCurrent(attemptID) {
                    return
                }
                let fallbackMsg = "隧道启动后断开"
                phase = .failed(fallbackMsg)
                throw TunnelControllerError.startFailed(fallbackMsg)
            }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                // The awaiting task was cancelled (superseded reconnect, lid close, user action).
                // That is neither a timeout nor a failure: leave the session alone so we never stop a
                // connection somebody else just started, and let status notifications drive the phase.
                throw CancellationError()
            }
            if !self.ledger.isCurrent(attemptID) {
                return
            }
        }
        if !self.ledger.isCurrent(attemptID) {
            return
        }

        let statusBeforeStop = session.status
        if statusBeforeStop == .connected {
            // It came up during the last wait: that is a success, not a timeout to tear down.
            syncPhase(from: statusBeforeStop)
            return
        }
        let timeoutMsg = "等待隧道连接就绪超时（15 秒）"
        if statusBeforeStop != .disconnected && statusBeforeStop != .invalid {
            // Keep the internal-stop marker until the status really reaches `.disconnected`.
            ledger.expectInternalStop(now: ProcessInfo.processInfo.systemUptime)
        }
        phase = .failed(timeoutMsg)
        session.stopTunnel()
        throw TunnelControllerError.startFailed(timeoutMsg)
    }

    public func clearPendingStartSnapshot() async {
        await withdrawPendingStartSnapshot(reason: "")
    }

    public func withdrawPendingStartSnapshot(reason: String) async {
        #if !os(macOS)
        // The extension's working directory lives in the app group container, so its own sealed
        // copy of the last configuration can be removed from here too; the marker covers whatever
        // could not be removed.
        TunnelEnvelopeStore.withdrawStartSnapshots(
            reason: reason,
            extensionWorkingDirectory: BuildIdentity.workingDirectoryURL
        )
        #else
        // Accepted limitation: the system extension keeps its copy in its own container, which the
        // host cannot write to. A start from System Settings while the saved configuration does not
        // compile brings up the last configuration that ran.
        _ = reason
        #endif
    }

    public func probeLastDisconnect() async -> TunnelLastDisconnectProbe {
        guard let session = manager?.connection as? NETunnelProviderSession else {
            return .unavailable
        }
        if let error = await fetchDisconnectError(from: session) {
            return .error(error.localizedDescription)
        }
        return .cleanStop
    }

    private var isInternalStopPending: Bool {
        ledger.isInternalStopPending(now: ProcessInfo.processInfo.systemUptime)
    }

    public func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String) async {
        await persistConfigurationSnapshot(singBoxJSON: singBoxJSON, scenarioID: scenarioID, runtimeFingerprint: nil)
    }

    public func persistConfigurationSnapshot(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String?
    ) async {
        #if os(macOS)
        guard !rollbackInProgress else { return }
        preferenceOperations += 1
        defer { preferenceOperations -= 1 }
        #endif
        activeScenarioID = scenarioID
        persistStartEnvelopeIfSupported(
            singBoxJSON: singBoxJSON,
            scenarioID: scenarioID,
            runtimeFingerprint: runtimeFingerprint
        )
        guard let cached = manager else { return }
        // A write in the background must never create the VPN configuration: saving a configuration
        // the user removed in System Settings would show the "add VPN configuration" dialog or
        // silently bring it back. Only a configuration the system still holds is updated; when it
        // is gone the cache is dropped (the next connect creates it, as a creation), and when that
        // cannot be told nothing is written (the next connect saves it anyway).
        let changesSeen = configurationChangeCount
        guard let stillExists = await configurationPresence(), manager === cached else {
            return
        }
        guard stillExists else {
            forgetCachedManager()
            return
        }
        if configurationChangeCount == changesSeen {
            cachedManagerNeedsCheck = false
        }
        if let snapshotSaveOverride {
            await snapshotSaveOverride(cached, scenarioID)
            return
        }
        _ = try? await updateAndSaveManager(cached, scenarioID: scenarioID, recreatingMissing: false)
    }

    private func persistStartEnvelopeIfSupported(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String? = nil
    ) {
        #if !os(macOS)
        try? TunnelEnvelopeStore.saveSharedEnvelope(
            singBoxJSON: singBoxJSON,
            scenarioID: scenarioID,
            runtimeFingerprint: runtimeFingerprint
        )
        #else
        _ = (singBoxJSON, scenarioID, runtimeFingerprint)
        #endif
    }

    private func fetchDisconnectError(from session: NETunnelProviderSession) async -> Error? {
        await withCheckedContinuation { continuation in
            session.fetchLastDisconnectError { error in
                continuation.resume(returning: error)
            }
        }
    }

    public func stopTunnel() async {
        // Supersedes a start in progress: "starting" belongs to that start's attempt.
        let stopAttemptID = ledger.beginStop()
        guard let session = manager?.connection as? NETunnelProviderSession else {
            phase = .disconnected
            return
        }
        if session.status == .disconnected || session.status == .invalid {
            phase = .disconnected
            return
        }
        ledger.markStopIssued(stopAttemptID)
        defer { self.ledger.finishStop(stopAttemptID) }
        phase = .disconnecting
        session.stopTunnel()

        // Bounded: at most `Self.stopPollTicks` × 100 ms (5 s). A session the system still reports as
        // disconnecting after that is left to the status observer, and the phase falls back to
        // `.disconnected` instead of staying "disconnecting" for as long as the system takes: a host
        // must never be stuck on "正在断开…" with connecting disabled. A start issued meanwhile waits
        // for the teardown itself (`stopSettleTicks`) before it starts the session again.
        for _ in 0..<Self.stopPollTicks {
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                break
            }
            guard self.ledger.isCurrent(stopAttemptID) else { return }
            let st = session.status
            if st == .disconnected || st == .invalid {
                phase = .disconnected
                return
            }
            if st != .connected {
                syncPhase(from: st)
            }
        }

        guard self.ledger.isCurrent(stopAttemptID) else { return }
        let finalStatus = session.status
        switch finalStatus {
        case .disconnected, .invalid, .disconnecting:
            // `.disconnecting` past the bound: see above. The observer still reports whatever the
            // session does next (a late `.disconnected`, or `.connected` should the stop not take).
            phase = .disconnected
        default:
            syncPhase(from: finalStatus)
        }
    }

    public func sendMessage(_ message: TunnelIPCMessage) async throws -> Data? {
        guard let session = manager?.connection as? NETunnelProviderSession else {
            throw TunnelControllerError.invalidProviderSession
        }
        let payload = try message.encoded()
        let timeoutSeconds: TimeInterval
        switch message {
        case .reloadConfig:
            timeoutSeconds = 15.0
        case .handshake, .status, .wake, .updateEnvelope:
            timeoutSeconds = 5.0
        }
        return try await withCheckedThrowingContinuation { continuation in
            let gate = IPCContinuationGate(continuation)
            let timeoutItem = DispatchWorkItem {
                gate.resume(throwing: TunnelControllerError.invalidIPCResponse)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + timeoutSeconds,
                execute: timeoutItem
            )
            do {
                try session.sendProviderMessage(payload) { responseData in
                    timeoutItem.cancel()
                    gate.resume(returning: responseData)
                }
            } catch {
                timeoutItem.cancel()
                gate.resume(throwing: error)
            }
        }
    }

    /// `creating` is set right before a new configuration is saved, so a failure can tell that save
    /// (the permission dialog) from the rest.
    private func ensureManager(
        scenarioID: String,
        creating: inout Bool
    ) async throws -> (manager: NETunnelProviderManager, freshlySaved: Bool) {
        if let manager {
            guard cachedManagerNeedsCheck else {
                return (manager, false)
            }
            // The configurations changed since it was cached: saving a removed configuration would
            // be a creation (the system dialog) taken for an update. The cached instance is kept
            // while its configuration exists (a session it runs keeps being observed).
            cachedManagerNeedsCheck = false
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            if managers.contains(where: { managerMatchesIdentity($0) }) {
                return (manager, false)
            }
            self.manager = nil
        }
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        if let existing = managers.first(where: { managerMatchesIdentity($0) }) {
            self.manager = existing
            return (existing, false)
        }

        creating = true
        let created = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = BuildIdentity.tunnelBundleID
        proto.serverAddress = "XDial"
        proto.providerConfiguration = Self.sanitizedProviderConfiguration(scenarioID: scenarioID)
        created.protocolConfiguration = proto
        created.localizedDescription = BuildIdentity.tunnelDisplayName
        created.isEnabled = true

        try await saveAndReload(created)
        self.manager = created
        return (created, true)
    }

    /// `recreatingMissing`: when the system reports the cached configuration stale and no longer
    /// holds one, save the cached one again (a connect: it is a creation, the dialog the user
    /// expects) or give up and drop the cache (a background write).
    private func updateAndSaveManager(
        _ manager: NETunnelProviderManager,
        scenarioID: String,
        recreatingMissing: Bool = true
    ) async throws -> NETunnelProviderManager {
        try await loadPreferences(manager)
        applyConfiguration(to: manager, scenarioID: scenarioID)
        do {
            try await saveAndReload(manager)
            return manager
        } catch {
            let nsError = error as NSError
            guard nsError.domain == NEVPNErrorDomain,
                  nsError.code == NEVPNError.Code.configurationStale.rawValue else {
                throw error
            }
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            guard let target = managers.first(where: { managerMatchesIdentity($0) })
                    ?? (recreatingMissing ? manager : nil) else {
                forgetCachedManager()
                throw TunnelControllerError.managerUnavailable
            }
            self.manager = target
            try await loadPreferences(target)
            applyConfiguration(to: target, scenarioID: scenarioID)
            try await saveAndReload(target)
            return target
        }
    }

    private func applyConfiguration(to manager: NETunnelProviderManager, scenarioID: String) {
        if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
            proto.providerConfiguration = Self.sanitizedProviderConfiguration(scenarioID: scenarioID)
        }
        manager.isEnabled = true
    }

    private func saveAndReload(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.saveToPreferences { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        try await loadPreferences(manager)
    }

    private func loadPreferences(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.loadFromPreferences { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func managerMatchesIdentity(_ manager: NETunnelProviderManager) -> Bool {
        #if os(macOS)
        if manager is NEAppProxyProviderManager || NSStringFromClass(type(of: manager)).contains("TransparentProxy") {
            return false
        }
        #endif
        guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else {
            return false
        }
        #if os(macOS)
        // v0.9.12 shares the extension identifier and tags its transparent proxy with schema 1.
        if proto.providerConfiguration?["schema_version"] as? Int == 1 { return false }
        #endif
        return proto.providerBundleIdentifier == BuildIdentity.tunnelBundleID
    }

    /// Whether the system preferences still hold this app's VPN configuration. `nil` when they could
    /// not be read.
    private func configurationPresence() async -> Bool? {
        if let configurationPresenceOverride {
            return await configurationPresenceOverride()
        }
        guard let managers = try? await NETunnelProviderManager.loadAllFromPreferences() else {
            return nil
        }
        return managers.contains(where: { managerMatchesIdentity($0) })
    }

    private func forgetCachedManager() {
        manager = nil
        cachedManagerNeedsCheck = false
    }

    /// `NEVPNConfigurationChange`: VPN configurations were added, changed or removed (by this app's
    /// own saves too). Marks the cached manager for a check (see `cachedManagerNeedsCheck`) and
    /// makes it right away when nothing runs.
    private func registerConfigurationObserverIfNeeded() {
        guard configurationObserver == nil else { return }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.configurationsDidChange()
            }
        }
    }

    /// What `NEVPNConfigurationChange` does.
    func configurationsDidChange() async {
        guard manager != nil else { return }
        cachedManagerNeedsCheck = true
        configurationChangeCount &+= 1
        await forgetRemovedConfigurationIfIdle()
    }

    /// While nothing runs or is being started / stopped and the configurations changed since the
    /// manager was cached: forgets it when its configuration is gone (`hasConfiguredProfile` then
    /// says so, and the next connect creates it as a creation), clears the mark when it is still
    /// there. Called when the configurations change and when the session goes down.
    func forgetRemovedConfigurationIfIdle() async {
        guard manager != nil, cachedManagerNeedsCheck, isIdleForConfigurationCheck else { return }
        let changesSeen = configurationChangeCount
        guard let stillExists = await configurationPresence(),
              manager != nil,
              isIdleForConfigurationCheck else {
            return
        }
        if !stillExists {
            forgetCachedManager()
        } else if configurationChangeCount == changesSeen {
            cachedManagerNeedsCheck = false
        }
    }

    private var isIdleForConfigurationCheck: Bool {
        guard !isStartingInternally, !isStoppingInternally, !isInternalStopPending else {
            return false
        }
        switch phase {
        case .disconnected, .failed:
            return true
        default:
            return false
        }
    }

    private func registerStatusObserverIfNeeded() {
        registerConfigurationObserverIfNeeded()
        guard statusObserver == nil else { return }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let connection = notification.object as? NEVPNConnection else { return }
            let connectionID = ObjectIdentifier(connection)
            let status = connection.status
            Task { @MainActor [weak self] in
                guard let self, let current = self.manager?.connection, ObjectIdentifier(current) == connectionID else { return }
                if self.isInternalStopPending {
                    // Teardown we issued ourselves after a start timeout: keep the `.failed` phase
                    // (and its message) instead of flapping through `.disconnecting`, and never
                    // report it as a user disconnect. A late `.connected` does not end the
                    // expectation (see `TunnelAttemptLedger`): only the `.disconnected` of the stop
                    // this backend issued does, or its expiry.
                    if status == .disconnected || status == .invalid {
                        self.ledger.internalStopDidLand()
                        self.syncPhase(from: status)
                    } else if case .failed = self.phase, status == .disconnecting || status == .connected {
                        // Swallow: the failure is already on screen, and a session that is being
                        // torn down must not be shown as connected for a moment.
                    } else {
                        self.syncPhase(from: status)
                    }
                    return
                }
                if status == .disconnected,
                   !self.isStartingInternally,
                   !self.isStoppingInternally,
                   (self.phase.isActive || self.phase == .disconnecting),
                   let session = current as? NETunnelProviderSession {
                    let disconnectError = await self.fetchDisconnectError(from: session)
                    guard let latest = self.manager?.connection,
                          ObjectIdentifier(latest) == connectionID,
                          latest.status == .disconnected,
                          !self.isStartingInternally,
                          !self.isStoppingInternally else {
                        return
                    }
                    if let disconnectError {
                        self.lastDisconnectError = disconnectError as NSError
                        self.phase = .failed(disconnectError.localizedDescription)
                        return
                    } else {
                        self.onExternalUserDisconnect?()
                    }
                }
                self.syncPhase(from: status)
            }
        }
    }

    /// Internal (not private) so tests can drive the phase as the session's status would.
    func syncPhase(from status: NEVPNStatus) {
        switch status {
        case .invalid, .disconnected:
            if case .failed = phase {
                return
            }
            phase = .disconnected
        case .connecting:
            phase = .connecting
        case .connected:
            phase = .connected
        case .reasserting:
            phase = .reasserting
        case .disconnecting:
            phase = .disconnecting
        @unknown default:
            if case .failed = phase {
                return
            }
            phase = .disconnected
        }
    }
}

#if os(macOS)
extension NetworkExtensionTunnelBackend {
    enum RollbackError: LocalizedError {
        case unavailable, busy, timeout, unidentified, onDemand, stillPresent

        var errorDescription: String? {
            switch self {
            case .unavailable: return "模拟连接无法检查系统中的 VPN 配置"
            case .busy: return "正在准备退回旧版，请稍候"
            case .timeout: return "等待系统断开或移除 VPN 配置超时，请检查系统设置后重试"
            case .unidentified: return "无法确认 VPN 配置属于当前版本，已停止清理"
            case .onDemand: return "未能关闭 VPN 按需连接，请在系统设置中关闭后重试"
            case .stillPresent: return "系统中仍有当前版本的 VPN 配置，请重试"
            }
        }
    }

    /// All preferences I/O can be replaced in tests without reading or changing system VPNs.
    struct RollbackPreferences {
        var load: @MainActor () async throws -> [NETunnelProviderManager] = {
            try await NETunnelProviderManager.loadAllFromPreferences()
        }
        var saveAndReload: (@MainActor (NETunnelProviderManager) async throws -> Void)?
        var status: @MainActor (NETunnelProviderManager) -> NEVPNStatus = { $0.connection.status }
        var stop: @MainActor (NETunnelProviderManager) -> Void = { $0.connection.stopVPNTunnel() }
        var remove: @MainActor (NETunnelProviderManager) async throws -> Void = { try await $0.removeFromPreferences() }
        var timeout: Duration = .seconds(20)
    }

    /// A system preferences callback may arrive late, even after cancellation. Bound the caller's
    /// wait, keep other writers out until the outstanding call returns and never issue a subsequent
    /// mutation from a cancelled task.
    func removeConfigurationsForLegacyRollback() async throws {
        guard !rollbackInProgress else { throw RollbackError.busy }
        try Task.checkCancellation()
        rollbackInProgress = true
        let deadline = ContinuousClock.now + rollbackPreferences.timeout
        var result: Result<Void, Error>?
        let work = Task { @MainActor in
            defer { rollbackInProgress = false }
            do {
                try await removePacketTunnelConfigurations()
                result = .success(())
            } catch {
                result = .failure(error)
            }
        }
        defer { work.cancel() }
        while true {
            try Task.checkCancellation()
            if let result { return try result.get() }
            guard ContinuousClock.now < deadline else { throw RollbackError.timeout }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func removePacketTunnelConfigurations() async throws {
        let preferences = rollbackPreferences
        func requireV3(_ profile: NETunnelProviderManager) throws {
            guard managerMatchesIdentity(profile),
                  let proto = profile.protocolConfiguration as? NETunnelProviderProtocol,
                  proto.providerConfiguration?[TunnelProviderOptionKey.scenarioID] is String else {
                throw RollbackError.unidentified
            }
        }
        func stopped(_ profile: NETunnelProviderManager) -> Bool {
            let status = preferences.status(profile)
            return status == .invalid || status == .disconnected
        }

        while preferenceOperations > 0 { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        let profiles = try await preferences.load().filter { managerMatchesIdentity($0) }
        try Task.checkCancellation()
        for profile in profiles { try requireV3(profile) }
        for profile in profiles {
            try Task.checkCancellation()
            if profile.isOnDemandEnabled {
                profile.isOnDemandEnabled = false
                if let save = preferences.saveAndReload {
                    try await save(profile)
                } else {
                    try await saveAndReload(profile)
                }
                try Task.checkCancellation()
                try requireV3(profile)
                guard !profile.isOnDemandEnabled else { throw RollbackError.onDemand }
            }
            if !stopped(profile) { preferences.stop(profile) }
        }
        // Ordinary stopTunnel() may have settled its UI phase after five seconds. Only the
        // actual session statuses, including the previously cached one, count here.
        var sessions = profiles
        if let manager, managerMatchesIdentity(manager) { sessions.append(manager) }
        while sessions.contains(where: { !stopped($0) }) { try await Task.sleep(for: .milliseconds(100)) }

        // Even partial removal invalidates the cached manager. Never save it back on a retry.
        forgetCachedManager()
        for profile in profiles {
            try Task.checkCancellation()
            try requireV3(profile)
            guard stopped(profile), !profile.isOnDemandEnabled else { throw RollbackError.stillPresent }
            try await preferences.remove(profile)
        }
        try Task.checkCancellation()
        let remaining = try await preferences.load()
        guard !remaining.contains(where: { managerMatchesIdentity($0) }) else {
            throw RollbackError.stillPresent
        }
        try Task.checkCancellation()
        activeScenarioID = nil
        lastDisconnectError = nil
        phase = .disconnected
    }
}
#endif

/// Cross-platform tunnel lifecycle controller with hot scenario reload and simulator fallback.
@MainActor
@Observable
public final class TunnelController {
    public private(set) var phase: TunnelConnectionPhase = .disconnected
    public private(set) var activeScenarioID: String?
    public private(set) var lastHandshake: TunnelHandshakeResponse?
    public private(set) var usingSimulatedBackend: Bool
    public var hasConfiguredProfile: Bool { backend.hasConfiguredProfile }
    /// The system's error behind the latest `.failed` phase: a session that went down with it, or a
    /// start the system refused (see `TunnelBackendControlling.lastDisconnectError`). Judge it by
    /// domain and code (`NetworkRecoveryCoordinator.isTerminalSystemError`), not by its localized text.
    public var lastDisconnectError: NSError? { backend.lastDisconnectError }
    public var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)?
    public var onExternalUserDisconnect: (@MainActor () -> Void)?

    private var backend: any TunnelBackendControlling
    /// Counts every "the user wants the tunnel down": `disconnect()` and a stop from outside the app
    /// that the backend attributes to the user. A connect that began before the latest one is no
    /// longer wanted.
    @ObservationIgnored private var disconnectEpoch: UInt64 = 0

    public init(backend: (any TunnelBackendControlling)? = nil) {
        if let backend {
            self.backend = backend
            self.usingSimulatedBackend = backend is SimulatedTunnelBackend
        } else if ProcessInfo.processInfo.environment["XDIAL_SIMULATE_TUNNEL"] == "1" {
            self.backend = SimulatedTunnelBackend()
            self.usingSimulatedBackend = true
        } else {
            self.backend = NetworkExtensionTunnelBackend()
            self.usingSimulatedBackend = false
        }
        self.bindBackendCallbacks()
    }

    public func prepare() async {
        await backend.prepare()
        phase = backend.phase
        activeScenarioID = backend.activeScenarioID
        if phase.isConnected {
            _ = try? await requestHandshake()
        }
    }

    public func connectOrReload(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String? = nil
    ) async throws -> TunnelHandshakeResponse? {
        let epochAtEntry = disconnectEpoch
        if backend.phase.isConnected {
            var unconfirmedReason = "隧道扩展未返回重载结果"
            do {
                if let data = try await backend.sendMessage(
                    .reloadConfig(
                        singBoxJSON: singBoxJSON,
                        scenarioID: scenarioID,
                        runtimeFingerprint: runtimeFingerprint
                    )
                ),
                   let response = try? JSONDecoder().decode(TunnelReloadResponse.self, from: data) {
                    if !response.ok {
                        throw TunnelControllerError.reloadFailed(response.error ?? "未知错误")
                    }
                    activeScenarioID = response.scenarioID.isEmpty ? scenarioID : response.scenarioID
                    await backend.persistConfigurationSnapshot(
                        singBoxJSON: singBoxJSON,
                        scenarioID: activeScenarioID ?? scenarioID,
                        runtimeFingerprint: runtimeFingerprint
                    )
                    return try await requestHandshake()
                }
            } catch let error as TunnelControllerError {
                if case .reloadFailed = error {
                    throw error
                }
                // Transport / IPC timeout (.invalidIPCResponse / .invalidProviderSession).
                unconfirmedReason = error.localizedDescription
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unconfirmedReason = error.localizedDescription
            }

            // The reload outcome is unknown. While the session is still connected a fresh
            // `startTunnel` would return immediately ("already connected") and report a success that
            // never happened, so ask the extension what it is actually running instead.
            if backend.phase.isConnected {
                let confirmed = try? await requestHandshake()
                if let confirmed,
                   Self.handshake(confirmed, confirmsScenarioID: scenarioID, runtimeFingerprint: runtimeFingerprint) {
                    activeScenarioID = scenarioID
                    await backend.persistConfigurationSnapshot(
                        singBoxJSON: singBoxJSON,
                        scenarioID: scenarioID,
                        runtimeFingerprint: runtimeFingerprint
                    )
                    return confirmed
                }
                if backend.phase.isConnected {
                    throw TunnelControllerError.reloadUnconfirmed(unconfirmedReason)
                }
            }
            // The session went away in the meantime. When that is because the user stopped the
            // tunnel while the reload was in flight (`disconnect()`, or the VPN switch in System
            // Settings), starting it again here would bring back a tunnel they just switched off.
            guard disconnectEpoch == epochAtEntry else {
                throw CancellationError()
            }
            // Otherwise (the extension died under the reload) fall through to a fresh start.
        }

        do {
            try await backend.startTunnel(
                singBoxJSON: singBoxJSON,
                scenarioID: scenarioID,
                runtimeFingerprint: runtimeFingerprint
            )
        } catch {
            #if targetEnvironment(simulator)
            if !(backend is SimulatedTunnelBackend) {
                let simulated = SimulatedTunnelBackend()
                self.backend = simulated
                self.usingSimulatedBackend = true
                bindBackendCallbacks()
                try await simulated.startTunnel(
                    singBoxJSON: singBoxJSON,
                    scenarioID: scenarioID,
                    runtimeFingerprint: runtimeFingerprint
                )
            } else {
                throw error
            }
            #else
            throw error
            #endif
        }

        activeScenarioID = scenarioID
        phase = backend.phase
        if phase.isConnected {
            return try? await requestHandshake()
        }
        return nil
    }

    public func disconnect() async {
        disconnectEpoch &+= 1
        await backend.stopTunnel()
        phase = backend.phase
        lastHandshake = nil
    }

    #if os(macOS)
    func removeConfigurationsForLegacyRollback() async throws {
        guard let system = backend as? NetworkExtensionTunnelBackend else {
            throw NetworkExtensionTunnelBackend.RollbackError.unavailable
        }
        try await system.removeConfigurationsForLegacyRollback()
        phase = system.phase
        activeScenarioID = nil
        lastHandshake = nil
    }
    #endif

    @discardableResult
    public func requestHandshake() async throws -> TunnelHandshakeResponse? {
        guard let data = try await backend.sendMessage(.handshake) else {
            return nil
        }
        let response = try JSONDecoder().decode(TunnelHandshakeResponse.self, from: data)
        self.lastHandshake = response
        if !response.scenarioID.isEmpty {
            self.activeScenarioID = response.scenarioID
        }
        return response
    }

    public func queryStatus() async throws -> TunnelStatusResponse? {
        guard let data = try await backend.sendMessage(.status) else {
            return nil
        }
        return try JSONDecoder().decode(TunnelStatusResponse.self, from: data)
    }

    public func notifyWake() async {
        if phase.isConnected {
            _ = try? await backend.sendMessage(.wake)
        }
    }

    /// True when `handshake` reports exactly the requested scenario and (when both sides carry one)
    /// runtime fingerprint. A handshake without a fingerprint can only confirm the scenario.
    public nonisolated static func handshake(
        _ handshake: TunnelHandshakeResponse,
        confirmsScenarioID scenarioID: String,
        runtimeFingerprint: String?
    ) -> Bool {
        let runningScenario = handshake.scenarioID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !runningScenario.isEmpty, runningScenario != scenarioID {
            return false
        }
        let runningFingerprint = handshake.runtimeFingerprint ?? ""
        let expectedFingerprint = runtimeFingerprint ?? ""
        if !expectedFingerprint.isEmpty {
            // A reload we cannot positively confirm must not be reported as applied.
            return runningFingerprint == expectedFingerprint
        }
        return !runningScenario.isEmpty
    }

    /// After a live hot switch, hands the freshly compiled configuration to the running extension so
    /// its handshake fingerprint and sealed cold-start snapshot match what is running, WITHOUT
    /// reloading the service. Also refreshes the iOS / tvOS shared start envelope.
    @discardableResult
    public func updateRuntimeEnvelope(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String?
    ) async throws -> TunnelHandshakeResponse? {
        guard backend.phase.isConnected else {
            throw TunnelControllerError.envelopeUpdateFailed("隧道未连接")
        }
        let data: Data?
        do {
            data = try await backend.sendMessage(
                .updateEnvelope(
                    singBoxJSON: singBoxJSON,
                    scenarioID: scenarioID,
                    runtimeFingerprint: runtimeFingerprint
                )
            )
        } catch {
            throw TunnelControllerError.envelopeUpdateFailed(error.localizedDescription)
        }
        guard let data,
              let response = try? JSONDecoder().decode(TunnelReloadResponse.self, from: data) else {
            // Includes extensions that predate this message and answer with nil.
            throw TunnelControllerError.envelopeUpdateFailed("隧道扩展未确认")
        }
        guard response.ok else {
            throw TunnelControllerError.envelopeUpdateFailed(response.error ?? "未知错误")
        }
        await backend.persistConfigurationSnapshot(
            singBoxJSON: singBoxJSON,
            scenarioID: scenarioID,
            runtimeFingerprint: runtimeFingerprint
        )
        return try? await requestHandshake()
    }

    /// Asks the system why the tunnel session last stopped. See `TunnelLastDisconnectProbe`.
    public func probeLastDisconnect() async -> TunnelLastDisconnectProbe {
        await backend.probeLastDisconnect()
    }

    /// See `TunnelBackendControlling.clearPendingStartSnapshot()`.
    public func clearPendingStartSnapshot() async {
        await backend.clearPendingStartSnapshot()
    }

    /// See `TunnelBackendControlling.withdrawPendingStartSnapshot(reason:)`.
    public func withdrawPendingStartSnapshot(reason: String) async {
        await backend.withdrawPendingStartSnapshot(reason: reason)
    }

    public func persistConfigurationSnapshot(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String? = nil
    ) async {
        await backend.persistConfigurationSnapshot(
            singBoxJSON: singBoxJSON,
            scenarioID: scenarioID,
            runtimeFingerprint: runtimeFingerprint
        )
    }

    private func bindBackendCallbacks() {
        backend.onPhaseChanged = { [weak self] newPhase in
            guard let self else { return }
            self.phase = newPhase
            if !newPhase.isActive {
                self.lastHandshake = nil
            }
            self.onPhaseChanged?(newPhase)
        }
        backend.onExternalUserDisconnect = { [weak self] in
            self?.disconnectEpoch &+= 1
            self?.onExternalUserDisconnect?()
        }
    }
}
