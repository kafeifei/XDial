import Foundation
@preconcurrency import NetworkExtension
import Observation

public enum TunnelControllerError: Error, LocalizedError, Sendable {
    case managerUnavailable
    case invalidProviderSession
    case invalidIPCResponse
    case reloadFailed(String)
    case startFailed(String)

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
        }
    }
}

/// Abstract tunnel backend allowing unit tests and unsigned simulators to exercise full UI state transitions.
@MainActor
public protocol TunnelBackendControlling: AnyObject {
    var phase: TunnelConnectionPhase { get }
    var activeScenarioID: String? { get }
    var hasConfiguredProfile: Bool { get }
    var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)? { get set }
    var onExternalUserDisconnect: (@MainActor () -> Void)? { get set }

    func prepare() async
    func startTunnel(singBoxJSON: String, scenarioID: String) async throws
    func startTunnel(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async throws
    func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String) async
    func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async
    func stopTunnel() async
    func sendMessage(_ message: TunnelIPCMessage) async throws -> Data?
}

public extension TunnelBackendControlling {
    var hasConfiguredProfile: Bool { false }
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

    public init() {}

    public func prepare() async {}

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
        }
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
            }
        }
    }
    public private(set) var activeScenarioID: String?
    public var hasConfiguredProfile: Bool { manager != nil }
    public var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)?
    public var onExternalUserDisconnect: (@MainActor () -> Void)?

    private var manager: NETunnelProviderManager?
    private var startAttemptID: UInt64 = 0
    private var isStartingInternally = false
    private var isStoppingInternally = false
    nonisolated(unsafe) private var statusObserver: NSObjectProtocol?

    public init() {}

    deinit {
        if let observer = statusObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func prepare() async {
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

    public static func sanitizedProviderConfiguration(scenarioID: String) -> [String: Any] {
        [TunnelProviderOptionKey.scenarioID: scenarioID]
    }

    public func startTunnel(singBoxJSON: String, scenarioID: String) async throws {
        try await startTunnel(singBoxJSON: singBoxJSON, scenarioID: scenarioID, runtimeFingerprint: nil)
    }

    public func startTunnel(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async throws {
        startAttemptID &+= 1
        let attemptID = startAttemptID
        isStartingInternally = true
        defer {
            if self.startAttemptID == attemptID {
                self.isStartingInternally = false
            }
        }
        if case .failed = phase {
            phase = .disconnected
        }
        registerStatusObserverIfNeeded()
        let ensured = try await ensureManager(scenarioID: scenarioID)
        guard self.startAttemptID == attemptID else { return }
        let manager: NETunnelProviderManager
        if ensured.freshlySaved {
            manager = ensured.manager
        } else {
            manager = try await updateAndSaveManager(ensured.manager, scenarioID: scenarioID)
        }
        guard self.startAttemptID == attemptID else { return }
        persistStartEnvelopeIfSupported(
            singBoxJSON: singBoxJSON,
            scenarioID: scenarioID,
            runtimeFingerprint: runtimeFingerprint
        )

        guard let session = manager.connection as? NETunnelProviderSession else {
            throw TunnelControllerError.invalidProviderSession
        }

        activeScenarioID = scenarioID
        var options: [String: NSObject] = [
            TunnelProviderOptionKey.singBoxJSON: singBoxJSON as NSString,
            TunnelProviderOptionKey.scenarioID: scenarioID as NSString
        ]
        if let runtimeFingerprint, !runtimeFingerprint.isEmpty {
            options[TunnelProviderOptionKey.runtimeFingerprint] = runtimeFingerprint as NSString
        }

        do {
            try session.startTunnel(options: options)
            syncPhase(from: session.status)
        } catch {
            phase = .failed(error.localizedDescription)
            throw TunnelControllerError.startFailed(error.localizedDescription)
        }

        // Wait up to 15s for the extension to finish opening utun and report .connected (or fail after entering .connecting).
        var sawNonDisconnected = false
        for tick in 0..<150 {
            if self.startAttemptID != attemptID {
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
                if self.startAttemptID != attemptID {
                    return
                }
                if let disconnectError = await fetchDisconnectError(from: session) {
                    if self.startAttemptID != attemptID {
                        return
                    }
                    let msg = disconnectError.localizedDescription
                    phase = .failed(msg)
                    throw TunnelControllerError.startFailed(msg)
                }
                if self.startAttemptID != attemptID {
                    return
                }
                let fallbackMsg = "隧道启动后断开"
                phase = .failed(fallbackMsg)
                throw TunnelControllerError.startFailed(fallbackMsg)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            if self.startAttemptID != attemptID {
                return
            }
        }
        if self.startAttemptID != attemptID {
            return
        }

        isStoppingInternally = true
        session.stopTunnel()
        isStoppingInternally = false
        let timeoutMsg = "等待隧道连接就绪超时（15 秒）"
        phase = .failed(timeoutMsg)
        throw TunnelControllerError.startFailed(timeoutMsg)
    }

    public func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String) async {
        await persistConfigurationSnapshot(singBoxJSON: singBoxJSON, scenarioID: scenarioID, runtimeFingerprint: nil)
    }

    public func persistConfigurationSnapshot(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String?
    ) async {
        activeScenarioID = scenarioID
        persistStartEnvelopeIfSupported(
            singBoxJSON: singBoxJSON,
            scenarioID: scenarioID,
            runtimeFingerprint: runtimeFingerprint
        )
        guard let manager else { return }
        _ = try? await updateAndSaveManager(manager, scenarioID: scenarioID)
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
        startAttemptID &+= 1
        let stopAttemptID = startAttemptID
        isStartingInternally = false
        guard let session = manager?.connection as? NETunnelProviderSession else {
            phase = .disconnected
            return
        }
        if session.status == .disconnected || session.status == .invalid {
            phase = .disconnected
            return
        }
        isStoppingInternally = true
        defer {
            if self.startAttemptID == stopAttemptID {
                self.isStoppingInternally = false
            }
        }
        phase = .disconnecting
        session.stopTunnel()

        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard self.startAttemptID == stopAttemptID else { return }
            let st = session.status
            if st == .disconnected || st == .invalid {
                phase = .disconnected
                return
            }
            if st != .connected {
                syncPhase(from: st)
            }
        }

        guard self.startAttemptID == stopAttemptID else { return }
        let finalStatus = session.status
        if finalStatus == .disconnected || finalStatus == .invalid {
            phase = .disconnected
        } else {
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
        case .handshake, .status, .wake:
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

    private func ensureManager(scenarioID: String) async throws -> (manager: NETunnelProviderManager, freshlySaved: Bool) {
        if let manager {
            return (manager, false)
        }
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        if let existing = managers.first(where: { managerMatchesIdentity($0) }) {
            self.manager = existing
            return (existing, false)
        }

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

    private func updateAndSaveManager(
        _ manager: NETunnelProviderManager,
        scenarioID: String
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
            let target = managers.first(where: { managerMatchesIdentity($0) }) ?? manager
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
        if NSStringFromClass(type(of: manager)).contains("TransparentProxy") {
            return false
        }
        #endif
        guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else {
            return false
        }
        return proto.providerBundleIdentifier == BuildIdentity.tunnelBundleID
    }

    private func registerStatusObserverIfNeeded() {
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

    private func syncPhase(from status: NEVPNStatus) {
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

/// Cross-platform tunnel lifecycle controller with hot scenario reload and simulator fallback.
@MainActor
@Observable
public final class TunnelController {
    public private(set) var phase: TunnelConnectionPhase = .disconnected
    public private(set) var activeScenarioID: String?
    public private(set) var lastHandshake: TunnelHandshakeResponse?
    public private(set) var usingSimulatedBackend: Bool
    public var hasConfiguredProfile: Bool { backend.hasConfiguredProfile }
    public var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)?
    public var onExternalUserDisconnect: (@MainActor () -> Void)?

    private var backend: any TunnelBackendControlling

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
        if backend.phase.isConnected {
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
                // Transport / IPC timeout (.invalidIPCResponse / .invalidProviderSession) -> fall through to startTunnel.
            } catch {
                // If IPC failed because the extension stopped, fall through to fresh start.
            }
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
        await backend.stopTunnel()
        phase = backend.phase
        lastHandshake = nil
    }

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
            self?.onExternalUserDisconnect?()
        }
    }
}
