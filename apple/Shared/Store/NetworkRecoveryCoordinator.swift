import Darwin
#if os(macOS)
import Darwin.bsm
#endif
import Foundation
import Network
import NetworkExtension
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

/// Identifies one boot of the device so state persisted before a reboot can be told apart from
/// state persisted during the current uptime.
public struct BootIdentity: Sendable, Hashable, Codable {
    /// `kern.bootsessionuuid` when the kernel exposes it.
    public var sessionUUID: String?
    /// `kern.boottime` as seconds since 1970; shifts slightly whenever the wall clock is adjusted.
    public var bootTime: TimeInterval?

    public static let bootTimeToleranceSeconds: TimeInterval = 120

    public init(sessionUUID: String? = nil, bootTime: TimeInterval? = nil) {
        self.sessionUUID = sessionUUID
        self.bootTime = bootTime
    }

    /// Conservative comparison: only returns true when both sides positively describe the same boot.
    public func isSameBoot(as other: BootIdentity) -> Bool {
        if let lhs = sessionUUID, let rhs = other.sessionUUID, !lhs.isEmpty, !rhs.isEmpty {
            return lhs == rhs
        }
        if let lhs = bootTime, let rhs = other.bootTime, lhs > 0, rhs > 0 {
            return abs(lhs - rhs) <= Self.bootTimeToleranceSeconds
        }
        return false
    }

    public static func current() -> BootIdentity {
        BootIdentity(sessionUUID: readBootSessionUUID(), bootTime: readBootTime())
    }

    private static func readBootSessionUUID() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func readBootTime() -> TimeInterval? {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &bootTime, &size, nil, 0) == 0, bootTime.tv_sec > 0 else {
            return nil
        }
        return TimeInterval(bootTime.tv_sec) + TimeInterval(bootTime.tv_usec) / 1_000_000
    }
}

/// Identifies the login session a host process runs in. On macOS a user can log out and back in
/// within one boot, and the system may stop the tunnel cleanly on logout without anyone having
/// switched it off; a tunnel found down in ANOTHER login session therefore proves nothing.
public enum LoginSessionIdentity: Sendable, Hashable, Codable {
    /// The platform has a single user session for the whole uptime (iOS, tvOS): nothing to compare.
    case notApplicable
    /// macOS audit session ID (`ai_asid`): assigned at login, different after logging out and in.
    case auditSession(Int64)
    /// The session could not be determined, so nothing may be concluded from it.
    case unknown

    /// Conservative comparison: true only when both sides positively describe the same session.
    public func isConfirmedSameSession(as other: LoginSessionIdentity) -> Bool {
        switch (self, other) {
        case (.notApplicable, .notApplicable):
            return true
        case (.auditSession(let lhs), .auditSession(let rhs)):
            return lhs == rhs
        default:
            return false
        }
    }

    public static func current() -> LoginSessionIdentity {
        #if os(macOS)
        var info = auditinfo_addr_t()
        guard getaudit_addr(&info, Int32(MemoryLayout<auditinfo_addr_t>.size)) == 0 else {
            return .unknown
        }
        // 0 is the kernel's default session (no login session was ever assigned), -1 the
        // "assign one" request value: neither identifies a login.
        let sessionID = Int64(info.ai_asid)
        guard sessionID > 0 else {
            return .unknown
        }
        return .auditSession(sessionID)
        #else
        return .notApplicable
        #endif
    }
}

/// Last tunnel reachability this host process observed, persisted on every phase change so the next
/// launch can tell "the user switched the VPN off in System Settings while the app was not running".
public struct ObservedTunnelRecord: Sendable, Hashable, Codable {
    public var online: Bool
    public var boot: BootIdentity
    public var observedAt: TimeInterval
    /// Build of the host that wrote the record. An app update replaces the tunnel extension, which
    /// stops the tunnel without any user involvement, so records from another build prove nothing.
    public var hostBuild: String?
    /// Login session of the host that wrote the record. `nil` in records written before the field
    /// existed, which is treated like `.unknown`.
    public var loginSession: LoginSessionIdentity?

    public init(
        online: Bool,
        boot: BootIdentity,
        observedAt: TimeInterval,
        hostBuild: String? = nil,
        loginSession: LoginSessionIdentity? = nil
    ) {
        self.online = online
        self.boot = boot
        self.observedAt = observedAt
        self.hostBuild = hostBuild
        self.loginSession = loginSession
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

    /// What the previous host process last observed, captured once at init before this process
    /// records anything. `nil` when nothing was ever recorded.
    public let previousObservedTunnelRecord: ObservedTunnelRecord?

    private let userDefaults: UserDefaults
    private let explicitDisconnectKey: String
    private let observedTunnelKey: String
    private let bootIdentityProvider: @Sendable () -> BootIdentity
    private let loginSessionProvider: @Sendable () -> LoginSessionIdentity
    private let hostBuild: String
    private var lastRecordedTunnelOnline: Bool?
    private var isReconnectInFlight = false
    private var hasQueuedReconnectRequest = false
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
        wakeSettleDelay: TimeInterval = 0.5,
        bootIdentityProvider: @escaping @Sendable () -> BootIdentity = { BootIdentity.current() },
        hostBuild: String = BuildIdentity.appBuildNumber,
        loginSessionProvider: @escaping @Sendable () -> LoginSessionIdentity = { LoginSessionIdentity.current() }
    ) {
        self.userDefaults = userDefaults
        self.explicitDisconnectKey = "xdial.v3.explicitDisconnect.\(BuildIdentity.runtimeSubdirectoryName)"
        self.observedTunnelKey = "xdial.v3.observedTunnel.\(BuildIdentity.runtimeSubdirectoryName)"
        self.bootIdentityProvider = bootIdentityProvider
        self.loginSessionProvider = loginSessionProvider
        self.hostBuild = hostBuild
        if let data = userDefaults.data(forKey: observedTunnelKey),
           let record = try? JSONDecoder().decode(ObservedTunnelRecord.self, from: data) {
            self.previousObservedTunnelRecord = record
        } else {
            self.previousObservedTunnelRecord = nil
        }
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
        hasQueuedReconnectRequest = false
        cancelPendingRetry()
    }

    public func recordUserDisconnectIntent() {
        setExplicitDisconnect(true)
        attemptCount = 0
        isParked = false
        parkedTerminalReason = nil
        pendingReconnectOnSatisfied = false
        pendingReconnectAfterWake = false
        hasQueuedReconnectRequest = false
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

    // MARK: - Observed Tunnel State (cross-launch)

    /// Persists whether the tunnel is currently up, together with the boot identity, the login
    /// session and the host build. Called on every phase change so it never depends on an exit hook
    /// running.
    public func recordObservedTunnelState(online: Bool) {
        if lastRecordedTunnelOnline == online {
            return
        }
        lastRecordedTunnelOnline = online
        let record = ObservedTunnelRecord(
            online: online,
            boot: bootIdentityProvider(),
            observedAt: Date().timeIntervalSince1970,
            hostBuild: hostBuild,
            loginSession: loginSessionProvider()
        )
        if let data = try? JSONEncoder().encode(record) {
            userDefaults.set(data, forKey: observedTunnelKey)
        }
    }

    /// True only when the previous host process last saw the tunnel up, during the current boot and
    /// running this very build. A reboot, an app update or an unknown boot identity returns false so
    /// launch-time auto-connect survives.
    public var previousProcessSawTunnelOnlineThisBoot: Bool {
        guard let record = previousObservedTunnelRecord, record.online else {
            return false
        }
        guard let recordedBuild = record.hostBuild, recordedBuild == hostBuild else {
            return false
        }
        return record.boot.isSameBoot(as: bootIdentityProvider())
    }

    /// True only when the previous host process positively ran in the login session this process
    /// runs in. Logging out and back in (macOS), a record without the session, or a session that
    /// cannot be read returns false: a logout can stop the tunnel cleanly without the user having
    /// switched it off. Always true on iOS / tvOS, which have a single session per boot.
    public var previousProcessSharedThisLoginSession: Bool {
        guard let recorded = previousObservedTunnelRecord?.loginSession else {
            return false
        }
        return recorded.isConfirmedSameSession(as: loginSessionProvider())
    }

    /// A reconnect is scheduled, waiting for the network / wake, or currently being attempted.
    public var hasScheduledReconnect: Bool {
        guard !explicitDisconnect, !isParked else {
            return false
        }
        return pendingRetryTask != nil
            || isReconnectInFlight
            || pendingReconnectOnSatisfied
            || pendingReconnectAfterWake
    }

    /// Decides whether a tunnel found down at launch was switched off by the user while the app was
    /// not running. Every condition must hold (seen up by the previous process, same boot, same
    /// build, same login session, down now, stopped cleanly); anything uncertain keeps auto-connect
    /// enabled.
    public func shouldTreatLaunchStateAsUserDisconnect(
        isTunnelActiveNow: Bool,
        lastDisconnect: TunnelLastDisconnectProbe
    ) -> Bool {
        guard previousProcessSawTunnelOnlineThisBoot,
              previousProcessSharedThisLoginSession,
              !isTunnelActiveNow else {
            return false
        }
        return lastDisconnect == .cleanStop
    }

    /// Canonical wording for "the system extension is waiting for the user's approval". Contains the
    /// terminal keywords so `classifyFailure` parks instead of resubmitting activation requests.
    public nonisolated static func systemExtensionApprovalPendingMessage(detail: String) -> String {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "系统扩展等待审批" : "系统扩展等待审批：\(trimmed)"
    }

    // MARK: - Failure Classification

    /// Words that make a failure TERMINAL: retrying the same configuration cannot help, the user has
    /// to change something (or approve something) first. Matched case-insensitively anywhere in the
    /// failure text. Everything else is transient and retried with back-off.
    ///
    /// Most of these are the core's (Go) Chinese wording, so keep this table in step with it. Each
    /// entry names where its text comes from; `XDialSharedRound3Tests` checks the table against the
    /// core's current messages. Pass the core's ORIGINAL text, not a humanized one:
    /// `CoreErrorHumanizer` keeps these words for library problems but rewrites engine errors.
    public nonisolated static let terminalFailureKeywords: [String] = [
        // `core/xdialbox/bridge.go`: "生成的 sing-box 配置校验未通过: …" (the engine refused the
        // compiled configuration); Swift `CoreBridge`: "配置校验失败".
        "校验",
        // `core/xdialbox/bridge.go`: "解析配置失败: …", "解析凭据失败: …" (unreadable library).
        "解析配置失败",
        "解析凭据失败",
        // `core/compiler/compile.go`: "规则集 %q 不存在", "引用的目标 %q 不存在";
        // `core/model/validate.go`: "兜底出口 %q 不存在", "出口 %q 不存在", "引用了不存在的…".
        "不存在",
        "找不到场景",          // validate.go FindScenario: "找不到场景 %q"
        "没有可用场景",        // validate.go FindScenario: "配置中没有可用场景"
        // A disabled line in use. compile.go: "引用的线路 %q 已停用"; validate.go: "兜底出口线路 %q 已停用",
        // "启用规则引用的出口线路 %q 已停用", "引用的前置代理或下载出口线路 %q 已停用".
        "已停用",
        // The same, as older cores and tunnel extensions still in the field word it.
        "已禁用",
        "成员为空",            // compile.go: "线路组 %q 成员为空"
        "没有可用启用成员",    // validate.go: "场景 %q 引用的线路组 %q 没有可用启用成员"
        "循环引用",            // validate.go: "线路或线路组存在循环引用：「A」→「B」→「A」"
        // compile.go: "%s 缺少凭据 %q", "WireGuard 线路 %s 缺少 wireguard 配置";
        // tunnel extension: "缺少已编译的 sing-box 配置，无法启动隧道".
        "缺少",
        // compile.go: "不支持的代理线路类型 %q", "不支持的端点类型 %q"; validate.go: "不支持的线路类型 %q" …
        "不支持的",
        // macOS system extension (Swift): waiting for approval, needs a restart.
        "系统扩展",
        "审批",
        "重启 Mac",
        // Engine / server refusing the credentials, in the engine's own (English) words: sing-box,
        // OpenConnect. The SYSTEM's errors are not judged by their text, which depends on the language
        // (zh-Hans turns "User Authentication failed." into "用户认证失败。"): see `isTerminalSystemError`.
        "authentication",
        "auth failed",
        "invalid credential",
        "permission denied",
        // `TunnelControllerError.vpnPermissionDenied`: the user refused the system's "add VPN
        // configuration" dialog; asking again and again behind their back must not happen.
        "允许添加 VPN 配置"
    ]

    /// Whether a SYSTEM error ends automatic reconnection, judged by its domain and code: its
    /// `localizedDescription` follows the app's language and must not be matched against words
    /// (nor can it accidentally hit one of the core's Chinese keywords). `nil`: not a system error
    /// known here, e.g. the tunnel extension's own errors, which carry the core's text and are judged
    /// by `terminalFailureKeywords`.
    ///
    /// Terminal (retrying the same configuration cannot help):
    /// - `NEVPNConnectionErrorDomain`: credentials rejected (`authenticationFailed`), client or server
    ///   certificate invalid / not yet valid / expired, configuration invalid (`configurationFailed`)
    ///   or gone (`configurationNotFound`), plugin missing or outdated (`pluginDisabled`);
    /// - `NEVPNErrorDomain`: configuration invalid or not enabled;
    /// - `NETunnelProviderErrorDomain`: the tunnel's network settings are invalid;
    /// - `NEConfigurationErrorDomain` 10: "permission denied" (not allowed to manage VPN configurations).
    /// Every other code of these domains, and URL / POSIX errors, are transient (network gone, server
    /// unreachable or gone away, slept too long, plugin died…).
    public nonisolated static func isTerminalSystemError(_ error: Error) -> Bool? {
        let nsError = error as NSError
        switch nsError.domain {
        case NEVPNConnectionErrorDomain:
            // Imported as a plain enum (no `.Code`), unlike `NEVPNError`.
            let terminal: Set<NEVPNConnectionError> = [
                .configurationFailed, .authenticationFailed,
                .clientCertificateInvalid, .clientCertificateNotYetValid, .clientCertificateExpired,
                .configurationNotFound, .pluginDisabled,
                .serverCertificateInvalid, .serverCertificateNotYetValid, .serverCertificateExpired
            ]
            return NEVPNConnectionError(rawValue: nsError.code).map(terminal.contains) ?? false
        case NEVPNErrorDomain:
            return nsError.code == NEVPNError.Code.configurationInvalid.rawValue
                || nsError.code == NEVPNError.Code.configurationDisabled.rawValue
        case NETunnelProviderErrorDomain:
            return nsError.code == NETunnelProviderError.Code.networkSettingsInvalid.rawValue
        case neConfigurationErrorDomain:
            return nsError.code == neConfigurationPermissionDeniedCode
        case NSURLErrorDomain, NSPOSIXErrorDomain:
            return false
        default:
            return nil
        }
    }

    /// Not in the SDK headers; seen as `Error Domain=NEConfigurationErrorDomain Code=10 "permission denied"`
    /// when the app may not manage VPN configurations.
    public nonisolated static let neConfigurationErrorDomain = "NEConfigurationErrorDomain"
    public nonisolated static let neConfigurationPermissionDeniedCode = 10

    /// `classifyFailure(_:hasInteractiveAuthChallenge:)` for a failure whose cause is known as an
    /// error: a system error (`isTerminalSystemError` not nil) is judged by its domain and code,
    /// with `message` as the reason shown; anything else by the words of `message`.
    public nonisolated static func classifyFailure(
        _ message: String,
        systemError: Error?,
        hasInteractiveAuthChallenge: Bool = false
    ) -> RecoveryFailureKind {
        guard !hasInteractiveAuthChallenge,
              let systemError,
              let terminal = isTerminalSystemError(systemError) else {
            return classifyFailure(message, hasInteractiveAuthChallenge: hasInteractiveAuthChallenge)
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = trimmed.isEmpty ? systemError.localizedDescription : trimmed
        return terminal ? .terminal(reason) : .transient(reason.isEmpty ? "隧道连接意外断开" : reason)
    }

    public nonisolated static func classifyFailure(
        _ message: String,
        hasInteractiveAuthChallenge: Bool = false
    ) -> RecoveryFailureKind {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasInteractiveAuthChallenge {
            let reason = trimmed.isEmpty ? "需要完成交互式认证" : trimmed
            return .terminal(reason)
        }

        for keyword in terminalFailureKeywords {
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
        handleUnexpectedTunnelDrop(lastError: lastError, systemError: nil, hasInteractiveChallenge: hasInteractiveChallenge)
    }

    /// The same, with the error behind the drop when it is known (`TunnelController.lastDisconnectError`):
    /// a system error is judged by its domain and code (`isTerminalSystemError`), not its text.
    public func handleUnexpectedTunnelDrop(
        lastError: String?,
        systemError: Error?,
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
        switch Self.classifyFailure(rawMessage, systemError: systemError, hasInteractiveAuthChallenge: hasInteractiveChallenge) {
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
        if pendingRetryTask != nil, !explicitDisconnect, !isParked {
            // A retry was scheduled but will not fire while asleep: make it up after wake.
            pendingReconnectAfterWake = true
        }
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
            self.launchReconnectRequest()
            self.pendingRetryTask = nil
            self.observationBag.setTask(nil, forKey: "retry")
        }
        pendingRetryTask = task
        observationBag.setTask(task, forKey: "retry")
    }

    /// Runs the reconnect callback in its own task. The delay task above is cancelled whenever the
    /// user connects, the lid closes or a newer retry is scheduled; a reconnect already in flight must
    /// not inherit that cancellation (its start polling would otherwise unwind as a fake timeout).
    private func launchReconnectRequest() {
        guard let onReconnectRequested else { return }
        if isReconnectInFlight {
            // Never drop a request: replay it once the running attempt has reported back.
            hasQueuedReconnectRequest = true
            return
        }
        isReconnectInFlight = true
        Task { @MainActor [weak self] in
            await onReconnectRequested()
            guard let self else { return }
            self.isReconnectInFlight = false
            if self.hasQueuedReconnectRequest {
                self.hasQueuedReconnectRequest = false
                // Skip the replay when the attempt that just finished already scheduled its own retry.
                if !self.explicitDisconnect, !self.isSleeping, !self.isParked, self.pendingRetryTask == nil {
                    self.launchReconnectRequest()
                }
            }
        }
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
        if isReconnectInFlight {
            hasQueuedReconnectRequest = true
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            guard !self.explicitDisconnect, !self.isSleeping, !self.isParked else {
                self.pendingRetryTask = nil
                self.observationBag.setTask(nil, forKey: "retry")
                return
            }
            self.launchReconnectRequest()
            self.pendingRetryTask = nil
            self.observationBag.setTask(nil, forKey: "retry")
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
