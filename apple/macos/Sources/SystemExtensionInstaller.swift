import AppKit
import Foundation
@preconcurrency import NetworkExtension
import Observation
import ServiceManagement
@preconcurrency import SystemExtensions

public enum SystemExtensionState: Sendable, Equatable {
    /// Not asked yet, or the last query did not get an answer (`statusDetail` says which).
    case unknown
    /// Asked: no enabled copy of the extension is installed (never activated, or switched off in
    /// System Settings, or on its way out).
    case notActivated
    /// Asked: an enabled copy is installed, but it is older than the one this app carries, or its
    /// version cannot be compared. Activating again replaces it.
    case updateRequired
    case activating
    case deactivating
    case needsUserApproval
    case activated
    /// A deactivation request completed: the extension is no longer loaded.
    case deactivated
    /// macOS accepted the deactivation but only carries it out at the next restart.
    case deactivationPendingReboot
    case failed(String)

    public var summaryLabel: String {
        switch self {
        case .unknown:
            return "未检查"
        case .notActivated:
            return "未激活"
        case .updateRequired:
            return "待更新"
        case .activating:
            return "正在请求激活..."
        case .deactivating:
            return "正在请求停用..."
        case .needsUserApproval:
            return "等待系统设置审批"
        case .activated:
            return "已激活"
        case .deactivated:
            return "已停用"
        case .deactivationPendingReboot:
            return "已停用，重启后生效"
        case .failed(let message):
            return "失败：\(message)"
        }
    }

    public var isReady: Bool {
        if case .activated = self {
            return true
        }
        return false
    }
}

/// Thread-safe box used to pass downgrade warnings synchronously from `nonisolated` delegate callbacks to `@MainActor` handlers.
private final class LockedWarningBox: @unchecked Sendable {
    private let lock = NSLock()
    private var message: String?

    func set(_ value: String?) {
        lock.lock()
        defer { lock.unlock() }
        message = value
    }

    func take() -> String? {
        lock.lock()
        defer { lock.unlock() }
        let value = message
        message = nil
        return value
    }
}

private struct ExtensionPropertySnapshot: Sendable {
    let bundleIdentifier: String
    let bundleVersion: String
    let bundleShortVersion: String
    let isEnabled: Bool
    let isAwaitingUserApproval: Bool
    let isUninstalling: Bool

    // Match v0.9's installation preflight. A retired extension can remain listed
    // until restart, but it no longer blocks a replacement.
    var blocksLegacyInstallation: Bool {
        bundleIdentifier == BuildIdentity.tunnelBundleID && !isUninstalling && !bundleShortVersion.hasPrefix("0.9.")
    }
}

/// Manages macOS `OSSystemExtensionManager` activation & deactivation for `BuildIdentity.tunnelBundleID`.
@MainActor
@Observable
public final class SystemExtensionInstaller: NSObject, SystemExtensionStatusProviding {
    /// How a deactivation request ended.
    public enum DeactivationOutcome: Equatable, Sendable {
        case completed
        /// Accepted, but macOS only removes the extension at the next restart.
        case pendingReboot
        case failed(String)

        public var message: String {
            switch self {
            case .completed:
                return "系统扩展已停用。下次连接前需要重新激活，并在系统设置中批准。"
            case .pendingReboot:
                return "系统扩展的停用已登记，要重启 Mac 后才生效；重启之前它仍留在系统里。"
            case .failed(let reason):
                return "系统扩展没有停用：\(reason)"
            }
        }

        public var isFailure: Bool {
            if case .failed = self {
                return true
            }
            return false
        }
    }

    public private(set) var state: SystemExtensionState = .unknown
    /// Names the buttons of the workspace window's extension card ("激活 / 更新扩展", "刷新状态").
    public private(set) var statusDetail: String = "尚未查询系统扩展状态。在“诊断与设置”点“激活 / 更新扩展”可注册或更新网络扩展，点“刷新状态”只做查询。"
    public private(set) var needsApprovalHint: Bool = false
    public private(set) var downgradeWarning: String?
    /// How the most recent deactivation request ended. `state` and `statusDetail` move on with the next
    /// status refresh; this stays until another activation or deactivation is requested, so the outcome
    /// can be read next to the button that asked for it.
    public private(set) var lastDeactivationOutcome: DeactivationOutcome?

    public var statusSummaryForDoctor: String {
        state.summaryLabel
    }

    public var isExtensionReadyForDoctor: Bool {
        state.isReady
    }

    public func refreshStatusForDoctor() async {
        await refreshStatus()
    }

    private enum PendingOperation {
        case activation
        case deactivation
    }

    private var activeRequest: OSSystemExtensionRequest?
    private var pendingOperation: PendingOperation?
    private var activationContinuations: [CheckedContinuation<Void, Error>] = []

    private var activePropertiesRequest: OSSystemExtensionRequest?
    private var propertiesContinuations: [CheckedContinuation<[ExtensionPropertySnapshot], Error>] = []

    private let downgradeWarningBox = LockedWarningBox()

    public override init() {
        super.init()
    }

    static var isInstalledCopy: Bool {
        AppInstallLocationHelper.canonicalBundleURL().path == AppInstallLocationHelper.targetInstallURL.path
    }

    static let rollbackKey = "xdial.v3.deferActivationForRollback"
    private(set) var isRollbackRequested = UserDefaults.standard.bool(forKey: rollbackKey) {
        didSet { UserDefaults.standard.set(isRollbackRequested, forKey: Self.rollbackKey) }
    }
    private(set) var isPreparingRollback = false
    private var rollbackWaiter: CheckedContinuation<DeactivationOutcome, Never>?
    private var hostReady = false
    private var hostFailure: String?
    private static let resumeHint = "已暂停新版网络服务。如要继续使用，请在「诊断与设置」中点「激活 / 更新扩展」。"

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "com.kafeifei.xdial.installation", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// The in-app installer normally removed these while the old bundle still existed. Finder
    /// replacements bypass it. Never start another provider while the old service is still running.
    func prepareInstalledHost() async {
        guard Self.isInstalledCopy, !isRollbackRequested else { return }
        do {
            let daemon = SMAppService.daemon(plistName: "\(BuildIdentity.appBundleID).daemon.plist")
            let loaded = try AppInstallLocationHelper.legacyDaemonLoaded(bundleID: BuildIdentity.appBundleID)
            if loaded || daemon.status == .enabled || daemon.status == .requiresApproval {
                do {
                    try await daemon.unregister()
                    for _ in 0..<20 {
                        if try !AppInstallLocationHelper.legacyDaemonLoaded(bundleID: BuildIdentity.appBundleID) { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    if try AppInstallLocationHelper.legacyDaemonLoaded(bundleID: BuildIdentity.appBundleID) {
                        throw Self.failure("旧版后台服务仍在运行")
                    }
                } catch {
                    throw Self.failure("旧版后台服务未移除。请先装回旧版，再双击下载的新版进行覆盖安装。")
                }
            }
            for manager in try await NETransparentProxyManager.loadAllFromPreferences() {
                guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
                      proto.providerBundleIdentifier == BuildIdentity.tunnelBundleID,
                      proto.providerConfiguration?["schema_version"] as? Int == 1 else { continue }
                manager.connection.stopVPNTunnel()
                try await manager.removeFromPreferences()
            }
            hostFailure = nil
            hostReady = true
        } catch {
            let reason = SystemErrorText.describe(error)
            hostFailure = reason
            state = .failed(reason)
            statusDetail = reason
        }
    }

    /// Deactivation alone leaves a packet tunnel in System Settings. Stop it first, then
    /// verify removal of the newer extension before telling the user they can install v0.9.
    func prepareForRollback(store: AppStore) async throws {
        guard Self.isInstalledCopy, !isPreparingRollback, activeRequest == nil || state == .needsUserApproval else {
            throw Self.failure("请等系统扩展操作完成后再试。")
        }
        isPreparingRollback = true
        defer { isPreparingRollback = false }
        isRollbackRequested = true
        try await store.prepareForLegacyRollback()

        let existing = try await queryProperties()
        if activeRequest != nil || existing.contains(where: \.blocksLegacyInstallation) {
            let result = await withCheckedContinuation { continuation in
                rollbackWaiter = continuation
                deactivateExtension()
            }
            guard result == .completed else { throw Self.failure(result.message) }
        }
        let remaining = try await queryProperties()
        if remaining.contains(where: \.blocksLegacyInstallation) {
            throw Self.failure("新版扩展尚未移除。请重启 Mac 后再点「准备退回旧版」。")
        }
        state = .deactivated
        lastDeactivationOutcome = nil
        statusDetail = "可以退出并用旧版覆盖安装。两版配置均已保留。"
    }

    /// Only a deliberate press can undo the persistent guard. Launching at login or retrying
    /// after a reboot must not put the extension back just as the user is downgrading.
    func explicitlyActivate() async {
        guard !isPreparingRollback, activeRequest == nil || state == .needsUserApproval else { return }
        isRollbackRequested = false
        if !hostReady { await prepareInstalledHost() }
        activateExtension()
    }

    private var activationBlock: String? {
        if isRollbackRequested { return Self.resumeHint }
        if !hostReady { return hostFailure ?? "正在检查原有网络服务，请稍后再试。" }
        return nil
    }

    /// Queries `OSSystemExtensionRequest.propertiesRequest` and reconciles installed extension state
    /// against the bundled `.systemextension`'s `CFBundleVersion` without submitting an unnecessary activation request.
    public func refreshStatus() async {
        if let block = activationBlock {
            if !isPreparingRollback {
                state = isRollbackRequested ? .notActivated : .failed(block)
                statusDetail = block
            }
            return
        }
        do {
            let snapshots = try await queryProperties()
            if activeRequest != nil, state != .needsUserApproval {
                return
            }

            let matching = snapshots.filter { $0.bundleIdentifier == BuildIdentity.tunnelBundleID }
            if matching.contains(where: { $0.isAwaitingUserApproval }) {
                needsApprovalHint = true
                state = .needsUserApproval
                statusDetail = "请在“系统设置 → 通用 → 登录项与扩展 / 隐私与安全性”中允许 \(BuildIdentity.tunnelDisplayName) 网络扩展。"
                return
            }

            if let enabledEntry = matching.first(where: { $0.isEnabled && !$0.isAwaitingUserApproval && !$0.isUninstalling }) {
                let installedBuild = Int64(enabledEntry.bundleVersion.trimmingCharacters(in: .whitespacesAndNewlines))
                let bundledBuild = Self.bundledExtensionBuildNumber()

                if let installedBuild, let bundledBuild {
                    if installedBuild >= bundledBuild && !enabledEntry.bundleShortVersion.hasPrefix("0.9.") {
                        needsApprovalHint = false
                        activeRequest = nil
                        pendingOperation = nil
                        state = .activated
                        if installedBuild > bundledBuild {
                            statusDetail = "系统扩展已激活并就绪（已安装构建 \(installedBuild) ≥ 当前 \(bundledBuild)）"
                        } else {
                            statusDetail = "系统扩展已激活并就绪"
                        }
                        resumeActivationWaiters(throwing: nil)
                    } else {
                        needsApprovalHint = false
                        activeRequest = nil
                        pendingOperation = nil
                        state = .updateRequired
                        statusDetail = "系统扩展需要更新后才能连接"
                    }
                } else if bundledBuild == nil {
                    needsApprovalHint = false
                    activeRequest = nil
                    pendingOperation = nil
                    state = .updateRequired
                    statusDetail = "读不出本应用自带的系统扩展构建号，无法确认已安装的是否为当前版本，需要重新激活校验"
                } else {
                    needsApprovalHint = false
                    activeRequest = nil
                    pendingOperation = nil
                    state = .updateRequired
                    statusDetail = "读不懂已安装系统扩展的构建号（\(enabledEntry.bundleVersion)），无法确认是否为当前版本，需要重新激活"
                }
                return
            }

            needsApprovalHint = false
            activeRequest = nil
            pendingOperation = nil
            // A deactivation this app asked for is a known state, which the query just confirmed; it
            // keeps its own label. Anything else found here is "未激活", with the detail saying why.
            if matching.contains(where: { $0.isUninstalling }) {
                if state != .deactivationPendingReboot {
                    state = .notActivated
                }
                statusDetail = "系统扩展正在卸载，完成（或重启 Mac）之后才能重新激活"
            } else if state == .deactivated {
                statusDetail = DeactivationOutcome.completed.message
            } else {
                state = .notActivated
                statusDetail = "系统扩展尚未激活，或已在系统设置中停用；连接时会自动请求激活，也可点“激活 / 更新扩展”"
            }
        } catch {
            if activeRequest != nil, state != .needsUserApproval {
                return
            }
            needsApprovalHint = false
            if case .activated = state {
                state = .unknown
            }
            statusDetail = "系统扩展状态查询失败：\(SystemErrorText.describe(error))"
        }
    }

    public func ensureActivated() async throws {
        if let block = activationBlock { throw Self.failure(block) }
        if activeRequest == nil || state == .needsUserApproval {
            await refreshStatus()
        }
        if let block = activationBlock { throw Self.failure(block) }
        if case .activated = state {
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activationContinuations.append(continuation)
            if activeRequest == nil || state == .needsUserApproval {
                activateExtension()
            }
        }
    }

    public func activateExtension() {
        guard activationBlock == nil else { return }
        if activeRequest != nil, state != .needsUserApproval {
            return
        }
        downgradeWarning = nil
        lastDeactivationOutcome = nil
        _ = downgradeWarningBox.take()

        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: BuildIdentity.tunnelBundleID,
            queue: .main
        )
        request.delegate = self
        activeRequest = request
        pendingOperation = .activation
        needsApprovalHint = false
        state = .activating
        statusDetail = "正在向 macOS 提交系统扩展激活请求"
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Submits a deactivation request. The caller is expected to have stopped the tunnel first (the
    /// extension is what runs it) and to have told the user what this costs; the outcome arrives in
    /// `lastDeactivationOutcome`.
    public func deactivateExtension() {
        if activeRequest != nil, pendingOperation == .deactivation {
            return
        }
        lastDeactivationOutcome = nil
        if !activationContinuations.isEmpty {
            let cancelError = NSError(
                domain: "com.kafeifei.xdial.sysex",
                code: Int(OSSystemExtensionError.requestCanceled.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "系统扩展激活请求已被停用操作取消"]
            )
            resumeActivationWaiters(throwing: cancelError)
        }

        downgradeWarning = nil
        _ = downgradeWarningBox.take()

        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: BuildIdentity.tunnelBundleID,
            queue: .main
        )
        request.delegate = self
        activeRequest = request
        pendingOperation = .deactivation
        needsApprovalHint = false
        state = .deactivating
        statusDetail = "正在向 macOS 提交系统扩展停用请求"
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    public func openPrivacySecuritySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.security?Privacy"
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private func queryProperties() async throws -> [ExtensionPropertySnapshot] {
        try await withCheckedThrowingContinuation { continuation in
            propertiesContinuations.append(continuation)
            if activePropertiesRequest == nil {
                let request = OSSystemExtensionRequest.propertiesRequest(
                    forExtensionWithIdentifier: BuildIdentity.tunnelBundleID,
                    queue: .main
                )
                request.delegate = self
                activePropertiesRequest = request
                OSSystemExtensionManager.shared.submitRequest(request)
            }
        }
    }

    private static func bundledExtensionBuildNumber() -> Int64? {
        let candidateInfoURLs: [URL] = [
            Bundle.main.bundleURL
                .appendingPathComponent(
                    "Contents/Library/SystemExtensions/\(BuildIdentity.tunnelBundleID).systemextension/Contents/Info.plist",
                    isDirectory: false
                ),
            Bundle.main.builtInPlugInsURL?
                .deletingLastPathComponent()
                .appendingPathComponent(
                    "Library/SystemExtensions/\(BuildIdentity.tunnelBundleID).systemextension/Contents/Info.plist",
                    isDirectory: false
                )
        ].compactMap { $0 }

        for infoURL in candidateInfoURLs {
            if let dict = NSDictionary(contentsOf: infoURL),
               let rawVersion = dict["CFBundleVersion"] as? String,
               let parsed = Int64(rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return parsed
            }
        }
        return nil
    }

    fileprivate func handleNeedsUserApproval(for requestID: ObjectIdentifier) {
        guard activeRequest.map(ObjectIdentifier.init) == requestID else {
            return
        }
        needsApprovalHint = true
        state = .needsUserApproval
        // Canonical wording (contains the keywords the recovery coordinator classifies as terminal),
        // so automatic reconnection parks instead of resubmitting activation requests while the
        // user has not approved the extension yet.
        statusDetail = NetworkRecoveryCoordinator.systemExtensionApprovalPendingMessage(
            detail: "请在“系统设置 → 通用 → 登录项与扩展 / 隐私与安全性”中允许 \(BuildIdentity.tunnelDisplayName) 网络扩展。"
        )
        resumeActivationWaiters(throwing: NSError(
            domain: "com.kafeifei.xdial.sysex",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: statusDetail]
        ))
    }

    fileprivate func handleFoundProperties(_ properties: [ExtensionPropertySnapshot], for requestID: ObjectIdentifier) {
        guard activePropertiesRequest.map(ObjectIdentifier.init) == requestID else {
            return
        }
        activePropertiesRequest = nil
        let waiters = propertiesContinuations
        propertiesContinuations.removeAll()
        for waiter in waiters {
            waiter.resume(returning: properties)
        }
    }

    fileprivate func handleFinished(result: OSSystemExtensionRequest.Result, for requestID: ObjectIdentifier) {
        guard activeRequest.map(ObjectIdentifier.init) == requestID else {
            return
        }
        let op = pendingOperation
        activeRequest = nil
        pendingOperation = nil
        needsApprovalHint = false

        switch op {
        case .deactivation:
            let outcome: DeactivationOutcome
            switch result {
            case .completed:
                outcome = .completed
                state = .deactivated
            case .willCompleteAfterReboot:
                outcome = .pendingReboot
                state = .deactivationPendingReboot
            @unknown default:
                outcome = .failed("无法确认系统是否已停用扩展，请刷新状态。")
                state = .unknown
            }
            lastDeactivationOutcome = outcome
            rollbackWaiter?.resume(returning: outcome)
            rollbackWaiter = nil
            statusDetail = outcome.message
            resumeActivationWaiters(throwing: NSError(
                domain: "com.kafeifei.xdial.sysex",
                code: Int(OSSystemExtensionError.requestCanceled.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "系统扩展已停用"]
            ))
        case .activation, .none:
            switch result {
            case .completed:
                downgradeWarning = nil
                state = .activated
                statusDetail = "系统扩展已激活并就绪"
                resumeActivationWaiters(throwing: nil)
            case .willCompleteAfterReboot:
                let msg = "系统扩展更新已登记，需重启 Mac 后生效"
                state = .failed(msg)
                statusDetail = msg
                resumeActivationWaiters(throwing: NSError(
                    domain: "com.kafeifei.xdial.sysex",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: msg]
                ))
            @unknown default:
                state = .activated
                statusDetail = "系统扩展请求已完成"
                resumeActivationWaiters(throwing: nil)
            }
        }
    }

    fileprivate func handleFailed(error: Error, for requestID: ObjectIdentifier) {
        if activePropertiesRequest.map(ObjectIdentifier.init) == requestID {
            activePropertiesRequest = nil
            let waiters = propertiesContinuations
            propertiesContinuations.removeAll()
            for waiter in waiters {
                waiter.resume(throwing: error)
            }
            return
        }

        guard activeRequest.map(ObjectIdentifier.init) == requestID else {
            return
        }

        let failedOperation = pendingOperation
        activeRequest = nil
        pendingOperation = nil
        needsApprovalHint = false

        if failedOperation == .deactivation {
            let nsError = error as NSError
            let notInstalled = nsError.domain == OSSystemExtensionErrorDomain
                && nsError.code == OSSystemExtensionError.extensionNotFound.rawValue
            let outcome = DeactivationOutcome.failed(
                notInstalled ? "系统里没有找到已安装的扩展（可能本来就没有激活，或已经停用）" : SystemErrorText.describe(error)
            )
            lastDeactivationOutcome = outcome
            rollbackWaiter?.resume(returning: outcome)
            rollbackWaiter = nil
            // Nothing was removed, so what the extension really is right now has to be asked again;
            // the reason stays readable in `lastDeactivationOutcome`.
            state = .unknown
            statusDetail = outcome.message
            let errorCode = nsError.code
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.refreshStatus()
                // A connect that came in while the request was pending is still waiting. The refresh let
                // it through if the extension turned out to be active; otherwise it is told now instead
                // of being left hanging.
                self.resumeActivationWaiters(throwing: NSError(
                    domain: "com.kafeifei.xdial.sysex",
                    code: errorCode,
                    userInfo: [NSLocalizedDescriptionKey: "系统扩展当前不可用（停用请求没有完成），请重新连接"]
                ))
            }
            return
        }

        if let warning = downgradeWarningBox.take() {
            downgradeWarning = warning
            state = .failed(warning)
            statusDetail = warning
            resumeActivationWaiters(throwing: NSError(
                domain: "com.kafeifei.xdial.sysex",
                code: Int(OSSystemExtensionError.requestCanceled.rawValue),
                userInfo: [NSLocalizedDescriptionKey: warning]
            ))
            return
        }

        // System extension errors often carry no text ("OSSystemExtensionErrorDomain error 8").
        let reason = SystemErrorText.describe(error)
        state = .failed(reason)
        statusDetail = "系统扩展请求失败：\(reason)"
        // Surface the failure under the same wording: a rejected activation request is not something
        // a blind retry fixes, and the prefix lets the recovery coordinator treat it as terminal.
        resumeActivationWaiters(throwing: NSError(
            domain: "com.kafeifei.xdial.sysex",
            code: (error as NSError).code,
            userInfo: [
                NSLocalizedDescriptionKey: statusDetail,
                NSUnderlyingErrorKey: error as NSError
            ]
        ))
    }

    private func resumeActivationWaiters(throwing error: Error?) {
        let waiters = activationContinuations
        activationContinuations.removeAll()
        for waiter in waiters {
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume()
            }
        }
    }
}

extension SystemExtensionInstaller: OSSystemExtensionRequestDelegate {
    nonisolated public func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        _ = request
        let existingVersion = existing.bundleVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let extVersion = ext.bundleVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existingBuild = Int64(existingVersion),
           let extBuild = Int64(extVersion),
           extBuild < existingBuild {
            let warning = "已安装的系统扩展构建号 (\(existing.bundleVersion)) 高于当前应用 (\(ext.bundleVersion))，已跳过降级覆盖"
            downgradeWarningBox.set(warning)
            return .cancel
        }
        downgradeWarningBox.set(nil)
        return .replace
    }

    nonisolated public func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        let requestID = ObjectIdentifier(request)
        Task { @MainActor [weak self] in
            self?.handleNeedsUserApproval(for: requestID)
        }
    }

    nonisolated public func request(
        _ request: OSSystemExtensionRequest,
        foundProperties properties: [OSSystemExtensionProperties]
    ) {
        let requestID = ObjectIdentifier(request)
        let snapshots = properties.map {
            ExtensionPropertySnapshot(
                bundleIdentifier: $0.bundleIdentifier,
                bundleVersion: $0.bundleVersion,
                bundleShortVersion: $0.bundleShortVersion,
                isEnabled: $0.isEnabled,
                isAwaitingUserApproval: $0.isAwaitingUserApproval,
                isUninstalling: $0.isUninstalling
            )
        }
        Task { @MainActor [weak self] in
            self?.handleFoundProperties(snapshots, for: requestID)
        }
    }

    nonisolated public func request(
        _ request: OSSystemExtensionRequest,
        didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        let requestID = ObjectIdentifier(request)
        Task { @MainActor [weak self] in
            self?.handleFinished(result: result, for: requestID)
        }
    }

    nonisolated public func request(
        _ request: OSSystemExtensionRequest,
        didFailWithError error: Error
    ) {
        let requestID = ObjectIdentifier(request)
        Task { @MainActor [weak self] in
            self?.handleFailed(error: error, for: requestID)
        }
    }
}
