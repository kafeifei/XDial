import Darwin
import Foundation
import Network
import Observation
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Snapshot of the active physical underlay path used to detect network epoch and IPv6 transitions.
public struct UnderlaySnapshot: Sendable, Hashable {
    public var isSatisfied: Bool
    public var primaryInterface: String
    public var hasGlobalIPv6: Bool

    public init(
        isSatisfied: Bool = false,
        primaryInterface: String = "",
        hasGlobalIPv6: Bool = false
    ) {
        self.isSatisfied = isSatisfied
        self.primaryInterface = primaryInterface
        self.hasGlobalIPv6 = hasGlobalIPv6
    }
}

/// Classification of tunnel failures into non-recoverable terminal errors vs transient network drops.
public enum RecoveryFailureKind: Sendable, Hashable {
    case terminal(String)
    case transient(String)

    public var message: String {
        switch self {
        case .terminal(let msg), .transient(let msg):
            return msg
        }
    }

    public var isTerminal: Bool {
        if case .terminal = self {
            return true
        }
        return false
    }
}

private final class CoordinatorObservationBag: @unchecked Sendable {
    private let lock = NSLock()
    private var pathMonitor: NWPathMonitor?
    private var observerTokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var tasks: [String: Task<Void, Never>] = [:]

    func setPathMonitor(_ monitor: NWPathMonitor?) {
        let oldMonitor: NWPathMonitor?
        lock.lock()
        oldMonitor = pathMonitor
        pathMonitor = monitor
        lock.unlock()
        oldMonitor?.cancel()
    }

    func addObserver(_ token: NSObjectProtocol, center: NotificationCenter) {
        lock.lock()
        observerTokens.append((center: center, token: token))
        lock.unlock()
    }

    func setTask(_ task: Task<Void, Never>?, forKey key: String) {
        let oldTask: Task<Void, Never>?
        lock.lock()
        oldTask = tasks[key]
        if let task {
            tasks[key] = task
        } else {
            tasks.removeValue(forKey: key)
        }
        lock.unlock()
        oldTask?.cancel()
    }

    func invalidate() {
        let monitor: NWPathMonitor?
        let tokens: [(center: NotificationCenter, token: NSObjectProtocol)]
        let pendingTasks: [Task<Void, Never>]

        lock.lock()
        monitor = pathMonitor
        pathMonitor = nil
        tokens = observerTokens
        observerTokens = []
        pendingTasks = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()

        monitor?.cancel()
        for entry in tokens {
            entry.center.removeObserver(entry.token)
        }
        for task in pendingTasks {
            task.cancel()
        }
    }
}

/// Coordinates tunnel auto-recovery, bounded exponential backoff, physical IPv6 detection,
/// and macOS sleep/wake or iOS/tvOS foreground transitions.
@MainActor
@Observable
public final class NetworkRecoveryCoordinator {
    public nonisolated static let defaultRetryDelays: [TimeInterval] = [1.0, 2.0, 5.0, 10.0]

    public private(set) var explicitDisconnect: Bool
    public private(set) var attemptCount: Int = 0
    public private(set) var isParked: Bool = false
    public private(set) var parkedTerminalReason: String?
    public private(set) var isSleeping: Bool = false
    public private(set) var currentUnderlay: UnderlaySnapshot?
    public private(set) var isMonitoring: Bool = false

    public var onReconnectRequested: (@MainActor () async -> Void)?
    public var onPhysicalIPv6Changed: (@MainActor (Bool) -> Void)?
    public var onSystemWake: (@MainActor () -> Void)?
    public var onForegroundResume: (@MainActor () -> Void)?
    public var onParked: (@MainActor (String) -> Void)?

    private let userDefaults: UserDefaults
    private let explicitDisconnectKey: String
    private let retryDelays: [TimeInterval]
    private let pathDebounceInterval: TimeInterval
    private let wakeSettleDelay: TimeInterval

    private let observationBag = CoordinatorObservationBag()
    private let monitorQueue = DispatchQueue(label: "com.kafeifei.xdial.network-recovery.path-monitor")

    private var pendingRetryTask: Task<Void, Never>?
    private var pathDebounceTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?

    private var lastSatisfiedInterface: String?
    private var lastSatisfiedHasGlobalIPv6: Bool?
    private var pendingReconnectOnSatisfied = false
    private var pendingReconnectAfterWake = false
    private var pendingWakeHealthCheck = false
    private var lastForegroundResumeUptime: TimeInterval = 0

    public init(
        userDefaults: UserDefaults = .standard,
        retryDelays: [TimeInterval] = NetworkRecoveryCoordinator.defaultRetryDelays,
        pathDebounceInterval: TimeInterval = 0.6,
        wakeSettleDelay: TimeInterval = 0.5
    ) {
        self.userDefaults = userDefaults
        self.explicitDisconnectKey = "xdial.v3.explicitDisconnect.\(BuildIdentity.runtimeSubdirectoryName)"
        self.retryDelays = retryDelays
        self.pathDebounceInterval = max(0, pathDebounceInterval)
        self.wakeSettleDelay = max(0, wakeSettleDelay)

        if userDefaults.object(forKey: explicitDisconnectKey) != nil {
            self.explicitDisconnect = userDefaults.bool(forKey: explicitDisconnectKey)
        } else {
            self.explicitDisconnect = true
        }
    }

    deinit {
        observationBag.invalidate()
    }

    // MARK: - User Intent & Lifecycle

    public func recordUserConnectIntent() {
        setExplicitDisconnect(false)
        attemptCount = 0
        isParked = false
        parkedTerminalReason = nil
        pendingReconnectOnSatisfied = false
        pendingReconnectAfterWake = false
        cancelPendingRetry()
    }

    public func recordUserDisconnectIntent() {
        setExplicitDisconnect(true)
        attemptCount = 0
        isParked = false
        parkedTerminalReason = nil
        pendingReconnectOnSatisfied = false
        pendingReconnectAfterWake = false
        pendingWakeHealthCheck = false
        cancelPendingRetry()
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        observationBag.setTask(nil, forKey: "debounce")
        wakeTask?.cancel()
        wakeTask = nil
        observationBag.setTask(nil, forKey: "wake")
    }

    public func recordTunnelConnected() {
        attemptCount = 0
        isParked = false
        parkedTerminalReason = nil
        pendingReconnectOnSatisfied = false
        pendingReconnectAfterWake = false
        cancelPendingRetry()
    }

    // MARK: - Failure Classification

    public nonisolated static func classifyFailure(
        _ message: String,
        hasInteractiveAuthChallenge: Bool = false
    ) -> RecoveryFailureKind {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasInteractiveAuthChallenge {
            let reason = trimmed.isEmpty ? "需要完成交互式认证" : trimmed
            return .terminal(reason)
        }

        let terminalKeywords = [
            "校验",
            "不存在",
            "已禁用",
            "成员为空",
            "循环引用",
            "系统扩展",
            "审批",
            "重启 Mac",
            "authentication",
            "auth failed",
            "invalid credential",
            "permission denied",
            "缺少"
        ]
        for keyword in terminalKeywords {
            if trimmed.localizedCaseInsensitiveContains(keyword) {
                return .terminal(trimmed)
            }
        }

        let fallbackMessage = trimmed.isEmpty ? "隧道连接意外断开" : trimmed
        return .transient(fallbackMessage)
    }

    // MARK: - Drop & Recovery State Machine

    public func handleUnexpectedTunnelDrop(
        lastError: String?,
        hasInteractiveChallenge: Bool = false
    ) {
        if explicitDisconnect {
            cancelPendingRetry()
            return
        }

        if isSleeping {
            cancelPendingRetry()
            pendingReconnectAfterWake = true
            return
        }

        let rawMessage = (lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch Self.classifyFailure(rawMessage, hasInteractiveAuthChallenge: hasInteractiveChallenge) {
        case .terminal(let reason):
            cancelPendingRetry()
            isParked = true
            parkedTerminalReason = reason
            pendingReconnectOnSatisfied = false
            onParked?(reason)

        case .transient(let reason):
            if isParked {
                return
            }
            guard attemptCount < retryDelays.count else {
                cancelPendingRetry()
                isParked = true
                parkedTerminalReason = nil
                pendingReconnectOnSatisfied = false
                onParked?(reason)
                return
            }

            let delay = retryDelays[attemptCount]
            attemptCount += 1
            scheduleRetry(after: delay)
        }
    }

    // MARK: - Monitoring

    public func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        let monitor = NWPathMonitor()
        observationBag.setPathMonitor(monitor)
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = Self.makeUnderlaySnapshot(from: path)
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedPathUpdate(snapshot)
            }
        }
        monitor.start(queue: monitorQueue)

        let initialSnapshot = Self.makeUnderlaySnapshot(from: monitor.currentPath)
        if initialSnapshot.isSatisfied {
            applyUnderlaySnapshot(initialSnapshot)
        }

        #if os(macOS)
        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepToken = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSimulatedWillSleep()
            }
        }
        observationBag.addObserver(sleepToken, center: wsCenter)

        let wakeToken = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSimulatedDidWake()
            }
        }
        observationBag.addObserver(wakeToken, center: wsCenter)

        let screenWakeToken = wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSimulatedScreenOrSessionWake()
            }
        }
        observationBag.addObserver(screenWakeToken, center: wsCenter)

        let sessionActiveToken = wsCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSimulatedScreenOrSessionWake()
            }
        }
        observationBag.addObserver(sessionActiveToken, center: wsCenter)
        #elseif canImport(UIKit)
        let defaultCenter = NotificationCenter.default
        let foregroundToken = defaultCenter.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSimulatedForegroundResume()
            }
        }
        observationBag.addObserver(foregroundToken, center: defaultCenter)

        let activeToken = defaultCenter.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSimulatedForegroundResume()
            }
        }
        observationBag.addObserver(activeToken, center: defaultCenter)
        #endif
    }

    public func stopMonitoring() {
        guard isMonitoring || pathDebounceTask != nil || wakeTask != nil else {
            observationBag.invalidate()
            return
        }
        isMonitoring = false
        observationBag.invalidate()
        cancelPendingRetry()
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        observationBag.setTask(nil, forKey: "debounce")
        wakeTask?.cancel()
        wakeTask = nil
        observationBag.setTask(nil, forKey: "wake")
    }

    // MARK: - Deterministic Simulation Triggers (Unit Tests)

    public func handleSimulatedPathUpdate(_ snapshot: UnderlaySnapshot) {
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        applyUnderlaySnapshot(snapshot)
    }

    public func handleSimulatedWillSleep() {
        isSleeping = true
        cancelPendingRetry()
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        observationBag.setTask(nil, forKey: "debounce")
        wakeTask?.cancel()
        wakeTask = nil
        observationBag.setTask(nil, forKey: "wake")
    }

    public func handleSimulatedDidWake() {
        isSleeping = false
        wakeTask?.cancel()
        wakeTask = nil
        pendingWakeHealthCheck = true

        if wakeSettleDelay <= 0, (currentUnderlay?.isSatisfied ?? true) {
            completeWakeSequence()
            return
        }

        let delay = wakeSettleDelay
        let task = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, !Task.isCancelled, !self.isSleeping else { return }
            self.completeWakeSequence()
        }
        wakeTask = task
        observationBag.setTask(task, forKey: "wake")
    }

    public func handleSimulatedForegroundResume() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastForegroundResumeUptime < 0.25 {
            return
        }
        lastForegroundResumeUptime = now
        onForegroundResume?()
    }

    public func handleSimulatedScreenOrSessionWake() {
        if isSleeping {
            handleSimulatedDidWake()
        } else {
            handleSimulatedForegroundResume()
        }
    }

    // MARK: - Physical IPv6 Detection

    /// Returns true only when an active physical (non-loopback, non-tunnel; cellular pdp_ip* allowed)
    /// interface holds a global unicast IPv6 address (2000::/3).
    public nonisolated static func detectPhysicalGlobalIPv6() -> Bool {
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0, let firstAddr = ifaddrsPtr else {
            return false
        }
        defer { freeifaddrs(firstAddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let cName = entry.pointee.ifa_name,
                  let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET6) else {
                continue
            }
            let name = String(cString: cName)
            let lower = name.lowercased()
            let flags = Int32(entry.pointee.ifa_flags)
            if (flags & Int32(IFF_UP)) == 0 ||
                (flags & Int32(IFF_LOOPBACK)) != 0 ||
                ((flags & Int32(IFF_POINTOPOINT)) != 0 && !lower.hasPrefix("pdp_ip")) {
                continue
            }
            if isExcludedInterfaceName(name) {
                continue
            }
            let rawLen = Int(addr.pointee.sa_len)
            let effectiveLen = rawLen == 0 ? MemoryLayout<sockaddr_in6>.size : rawLen
            guard effectiveLen >= 24 else {
                continue
            }
            let firstByte = UnsafeRawPointer(addr).load(fromByteOffset: 8, as: UInt8.self)
            if (firstByte & 0xE0) == 0x20 {
                return true
            }
        }
        return false
    }

    // MARK: - Private Helpers

    private func setExplicitDisconnect(_ value: Bool) {
        explicitDisconnect = value
        userDefaults.set(value, forKey: explicitDisconnectKey)
    }

    private func cancelPendingRetry() {
        pendingRetryTask?.cancel()
        pendingRetryTask = nil
        observationBag.setTask(nil, forKey: "retry")
    }

    private func scheduleRetry(after delay: TimeInterval) {
        cancelPendingRetry()
        let task = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, !Task.isCancelled else { return }
            guard !self.explicitDisconnect, !self.isSleeping, !self.isParked else {
                self.pendingRetryTask = nil
                self.observationBag.setTask(nil, forKey: "retry")
                return
            }
            if let underlay = self.currentUnderlay, !underlay.isSatisfied {
                self.pendingReconnectOnSatisfied = true
                self.pendingRetryTask = nil
                self.observationBag.setTask(nil, forKey: "retry")
                return
            }
            await self.onReconnectRequested?()
            if !Task.isCancelled {
                self.pendingRetryTask = nil
                self.observationBag.setTask(nil, forKey: "retry")
            }
        }
        pendingRetryTask = task
        observationBag.setTask(task, forKey: "retry")
    }

    private func scheduleDebouncedPathUpdate(_ snapshot: UnderlaySnapshot) {
        guard isMonitoring else { return }
        pathDebounceTask?.cancel()
        if pathDebounceInterval <= 0 {
            observationBag.setTask(nil, forKey: "debounce")
            applyUnderlaySnapshot(snapshot)
            return
        }
        let delay = pathDebounceInterval
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.isMonitoring else { return }
            self.pathDebounceTask = nil
            self.observationBag.setTask(nil, forKey: "debounce")
            self.applyUnderlaySnapshot(snapshot)
        }
        pathDebounceTask = task
        observationBag.setTask(task, forKey: "debounce")
    }

    private func applyUnderlaySnapshot(_ snapshot: UnderlaySnapshot) {
        currentUnderlay = snapshot

        guard snapshot.isSatisfied else {
            return
        }

        let epochInterfaceChanged = lastSatisfiedInterface != nil && lastSatisfiedInterface != snapshot.primaryInterface
        let epochIPv6Changed = lastSatisfiedHasGlobalIPv6 != nil && lastSatisfiedHasGlobalIPv6 != snapshot.hasGlobalIPv6

        lastSatisfiedInterface = snapshot.primaryInterface
        lastSatisfiedHasGlobalIPv6 = snapshot.hasGlobalIPv6

        if epochIPv6Changed && !isSleeping {
            onPhysicalIPv6Changed?(snapshot.hasGlobalIPv6)
        }

        if pendingWakeHealthCheck && !isSleeping {
            completeWakeSequence()
        }

        var shouldRequestReconnect = false

        if epochInterfaceChanged || epochIPv6Changed {
            attemptCount = 0
            if isParked, parkedTerminalReason == nil, !explicitDisconnect {
                isParked = false
                shouldRequestReconnect = true
            }
        }

        if pendingReconnectOnSatisfied, !explicitDisconnect, !isParked, !isSleeping {
            pendingReconnectOnSatisfied = false
            shouldRequestReconnect = true
        }

        if shouldRequestReconnect, !isSleeping {
            triggerImmediateReconnect()
        }
    }

    private func completeWakeSequence() {
        guard pendingWakeHealthCheck else { return }
        pendingWakeHealthCheck = false
        wakeTask?.cancel()
        wakeTask = nil
        observationBag.setTask(nil, forKey: "wake")

        onSystemWake?()

        if pendingReconnectAfterWake {
            pendingReconnectAfterWake = false
            if !explicitDisconnect && !isParked && !isSleeping {
                triggerImmediateReconnect()
            }
        }
    }

    private func triggerImmediateReconnect() {
        guard pendingRetryTask == nil else { return }
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            guard !self.explicitDisconnect, !self.isSleeping, !self.isParked else {
                self.pendingRetryTask = nil
                self.observationBag.setTask(nil, forKey: "retry")
                return
            }
            await self.onReconnectRequested?()
            if !Task.isCancelled {
                self.pendingRetryTask = nil
                self.observationBag.setTask(nil, forKey: "retry")
            }
        }
        pendingRetryTask = task
        observationBag.setTask(task, forKey: "retry")
    }

    private nonisolated static func isExcludedInterfaceName(_ name: String) -> Bool {
        if name.isEmpty {
            return true
        }
        let lower = name.lowercased()
        return lower.hasPrefix("lo") ||
            lower.hasPrefix("utun") ||
            lower.hasPrefix("awdl") ||
            lower.hasPrefix("llw") ||
            lower.hasPrefix("anpi") ||
            lower.hasPrefix("gif") ||
            lower.hasPrefix("stf") ||
            lower.hasPrefix("xhc") ||
            lower.hasPrefix("ppp") ||
            lower.hasPrefix("ipsec")
    }

    private nonisolated static func primaryPhysicalInterfaceName(from path: NWPath) -> String {
        let physical = path.availableInterfaces.filter { !isExcludedInterfaceName($0.name) }
        let priority: [NWInterface.InterfaceType] = [.wiredEthernet, .wifi, .cellular]
        for kind in priority {
            if let match = physical.first(where: { $0.type == kind }) {
                return match.name
            }
        }
        return physical.first?.name ?? ""
    }

    private nonisolated static func makeUnderlaySnapshot(from path: NWPath) -> UnderlaySnapshot {
        let satisfied = path.status == .satisfied
        let primaryInterface = satisfied ? primaryPhysicalInterfaceName(from: path) : ""
        let hasGlobalIPv6 = satisfied ? detectPhysicalGlobalIPv6() : false
        return UnderlaySnapshot(
            isSatisfied: satisfied,
            primaryInterface: primaryInterface,
            hasGlobalIPv6: hasGlobalIPv6
        )
    }
}
