import AppKit
import Foundation
import NetworkExtension
import Observation
import ServiceManagement
import SystemExtensions

public enum SystemExtensionState: Sendable, Equatable {
    case unknown
    case activating
    case deactivating
    case needsUserApproval
    case activated
    case failed(String)

    public var summaryLabel: String {
        switch self {
        case .unknown:
            return "未检查"
        case .activating:
            return "正在请求激活..."
        case .deactivating:
            return "正在请求停用..."
        case .needsUserApproval:
            return "等待系统设置审批"
        case .activated:
            return "已激活"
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

/// Manages macOS `OSSystemExtensionManager` activation & deactivation for `BuildIdentity.tunnelBundleID`.
@MainActor
@Observable
public final class SystemExtensionInstaller: NSObject, SystemExtensionStatusProviding {
    public private(set) var state: SystemExtensionState = .unknown
    public private(set) var statusDetail: String = "点击“检查系统扩展”以注册或更新网络扩展"
    public private(set) var needsApprovalHint: Bool = false

    public var statusSummaryForDoctor: String {
        state.summaryLabel
    }

    private enum PendingOperation {
        case activation
        case deactivation
    }

    private var activeRequest: OSSystemExtensionRequest?
    private var pendingOperation: PendingOperation?
    private var activationContinuations: [CheckedContinuation<Void, Error>] = []

    public override init() {
        super.init()
    }

    /// Best-effort cleanup of legacy v0.9 SMAppService LaunchDaemon and NETransparentProxyManager entries.
    public func unregisterLegacyDaemonIfPresent() {
        let daemon = SMAppService.daemon(plistName: "\(BuildIdentity.appBundleID).daemon.plist")
        if daemon.status == .enabled || daemon.status == .requiresApproval {
            daemon.unregister { _ in }
        }
        Task { @MainActor in
            guard let legacyManagers = try? await NETransparentProxyManager.loadAllFromPreferences() else {
                return
            }
            for manager in legacyManagers {
                let bundleID = (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                if bundleID == BuildIdentity.tunnelBundleID {
                    manager.connection.stopVPNTunnel()
                    try? await manager.removeFromPreferences()
                }
            }
        }
    }

    public func ensureActivated() async throws {
        if case .activated = state {
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activationContinuations.append(continuation)
            if activeRequest == nil {
                activateExtension()
            }
        }
    }

    public func activateExtension() {
        if activeRequest != nil, pendingOperation == .activation {
            return
        }
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: BuildIdentity.tunnelBundleID,
            queue: .main
        )
        request.delegate = self
        activeRequest = request
        pendingOperation = .activation
        needsApprovalHint = false
        state = .activating
        statusDetail = "正在向 macOS 提交系统扩展激活请求（\(BuildIdentity.tunnelBundleID)）"
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    public func deactivateExtension() {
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

    fileprivate func handleNeedsUserApproval() {
        needsApprovalHint = true
        state = .needsUserApproval
        statusDetail = "请在“系统设置 → 通用 → 登录项与扩展 / 隐私与安全性”中允许 \(BuildIdentity.tunnelDisplayName) 网络扩展。"
        resumeActivationWaiters(throwing: NSError(
            domain: "com.kafeifei.xdial.sysex",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: statusDetail]
        ))
    }

    fileprivate func handleFinished(result: OSSystemExtensionRequest.Result) {
        let op = pendingOperation
        activeRequest = nil
        pendingOperation = nil
        needsApprovalHint = false

        switch op {
        case .deactivation:
            state = .unknown
            statusDetail = "系统扩展已停用"
        case .activation, .none:
            switch result {
            case .completed:
                state = .activated
                statusDetail = "系统扩展已激活并就绪（\(BuildIdentity.tunnelBundleID)）"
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

    fileprivate func handleFailed(error: Error) {
        activeRequest = nil
        pendingOperation = nil
        needsApprovalHint = false
        state = .failed(error.localizedDescription)
        statusDetail = "系统扩展请求失败：\(error.localizedDescription)"
        resumeActivationWaiters(throwing: error)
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
        _ = (request, existing, ext)
        return .replace
    }

    nonisolated public func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        _ = request
        Task { @MainActor [weak self] in
            self?.handleNeedsUserApproval()
        }
    }

    nonisolated public func request(
        _ request: OSSystemExtensionRequest,
        didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        _ = request
        Task { @MainActor [weak self] in
            self?.handleFinished(result: result)
        }
    }

    nonisolated public func request(
        _ request: OSSystemExtensionRequest,
        didFailWithError error: Error
    ) {
        _ = request
        Task { @MainActor [weak self] in
            self?.handleFailed(error: error)
        }
    }
}
