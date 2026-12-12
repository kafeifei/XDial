import Foundation
import Observation

/// One line of the banner slot, `[icon] text [action] [另有 N 条] [✕]`, worded the same on every
/// platform. Platforms render prompts and add their own, placed by `rank`.
public struct XDialPrompt: Sendable, Hashable, Identifiable {
    /// `.error` red: an operation or the connection failed. `.attention` orange: needs the user.
    public enum Level: Sendable, Hashable {
        case error, attention
    }

    /// Banner order (spec §1.3); platforms place their own prompts with the last three.
    public enum Rank: Sendable, Hashable, Comparable {
        case error, authentication
        /// Automatic reconnection stopped or waiting, live status unavailable.
        case connection
        case pendingChanges, missingCredentials, subscriptionWarnings
        /// The migration report, a library rebuilt from a backup or without backup.
        case report
        case installLocation, controlService, update
    }

    public enum Action: Sendable, Hashable {
        case applyChanges, reconnect, stopReconnecting, viewLines, viewMigrationReport
        /// The OpenConnect login of that endpoint.
        case authenticate(endpointTag: String)
        /// The Tailscale login link (TV: as a QR code).
        case openLogin(endpointTag: String, url: URL)
        case viewWarnings(sourceID: String)
        /// A platform's own, `title` is the button.
        case custom(id: String, title: String)

        public var title: String {
            switch self {
            case .applyChanges: return "立即应用"
            case .reconnect: return "重新连接"
            case .stopReconnecting: return "停止重连"
            case .viewLines, .viewWarnings: return "查看"
            case .viewMigrationReport: return "查看报告"
            case .authenticate: return "去认证"
            case .openLogin: return "打开链接"
            case .custom(_, let title): return title
            }
        }
    }

    public let id: String
    public let rank: Rank
    public let level: Level
    public let systemImage: String
    /// One sentence. `detail`: the Mac's `.help`, the line under it in the "另有 N 条" list.
    public let text: String
    public let detail: String?
    public internal(set) var action: Action?
    /// Has ✕. Dismissed, it stays away for this run while `fingerprint` (default: `text`) is the same.
    public let isDismissible: Bool
    public let fingerprint: String

    public init(
        id: String, rank: Rank, level: Level = .attention, systemImage: String, text: String,
        detail: String? = nil, action: Action? = nil, isDismissible: Bool = true, fingerprint: String? = nil
    ) {
        self.id = id
        self.rank = rank
        self.level = level
        self.systemImage = systemImage
        self.text = text
        self.detail = detail
        self.action = action
        self.isDismissible = isDismissible
        self.fingerprint = fingerprint ?? text
    }
}

/// The banner slot's prompts, assembled from `AppStore` (spec §1.2–1.3, S2); "N 条线路需要重新填写密码"
/// comes from the data itself (S3). Keep ONE per app run: it remembers what was dismissed.
///
/// Usage: `let prompts = promptList.prompts(on: .all, adding: macOnly)`; show `prompts.first`,
/// `XDialPromptList.moreTitle(prompts.count - 1)` opens the rest; ✕ calls `dismiss(_:)`.
@MainActor
@Observable
public final class XDialPromptList {
    /// Where the slot is (TV tabs: spec 3.B.0).
    public enum Page: Sendable, Hashable {
        /// Mac window and menu bar, iOS.
        case all
        /// Like `all` while the lines are on screen: their prompt has no "查看".
        case lines
        case tvConnection, tvConfiguration, tvDiagnostics
    }

    /// What the prompts are made of.
    struct Inputs {
        var error: String?
        /// OpenConnect (`url` nil: challenge pending or put off) and Tailscale logins.
        var logins: [(endpointTag: String, lineName: String, url: URL?)] = []
        var reconnectStoppedReason: String?
        var isWaitingToReconnect = false
        var isLiveStatusUnavailable = false
        /// Connected, and the saved configuration differs from what runs.
        var hasPendingChanges = false
        var pendingSwitchTarget: String?
        var pendingChangesError: String?
        var missingCredentialCount = 0
        var warnings: [(sourceID: String, sourceName: String, count: Int)] = []
        /// `nil`: no migration report.
        var migrationWarningCount: Int?
        var storageWarning: String?

        init() {}

        @MainActor
        init(store: AppStore) {
            error = store.lastError
            for endpoint in store.openConnectEndpoints
            where endpoint.authChallenge != nil || store.isOpenConnectAuthDeferred(endpointTag: endpoint.endpointTag) {
                logins.append((endpoint.endpointTag, endpoint.lineName ?? "已删除的线路", nil))
            }
            for endpoint in store.tailscaleEndpoints {
                if let url = endpoint.authURL.flatMap({ URL(string: $0) }) {
                    logins.append((endpoint.endpointTag, endpoint.lineName ?? "已删除的线路", url))
                }
            }
            reconnectStoppedReason = store.automaticReconnectStoppedReason
            isWaitingToReconnect = store.isAutomaticReconnectScheduled && !store.connectionPhase.isActive && !store.isConnectInFlight
            isLiveStatusUnavailable = store.isCommandStreamUnavailable
            hasPendingChanges = store.connectionPhase.isConnected && store.hasPendingRuntimeChanges
            pendingSwitchTarget = store.pendingScenarioSwitch?.target
            pendingChangesError = store.pendingRuntimeChangesError
            missingCredentialCount = store.linesMissingCredentials.count
            warnings = store.subscriptionWarningReports.filter { !$0.warnings.isEmpty }.map { ($0.sourceID, $0.sourceName, $0.warnings.count) }
            migrationWarningCount = store.migrationSummary?.warnings.count
            storageWarning = store.libraryStorageWarning
        }
    }

    private let store: AppStore?
    private let readInputs: @MainActor () -> Inputs
    /// Dismissed for this run: prompt ID → its fingerprint then.
    private var dismissed: [String: String] = [:]

    public init(store: AppStore) {
        self.store = store
        readInputs = { Inputs(store: store) }
    }

    /// Tests: prompts made of `inputs`, nothing cleared in a store.
    init(inputs: @escaping @MainActor () -> Inputs) {
        store = nil
        readInputs = inputs
    }

    /// The prompts for `page`, in banner order, without those dismissed; `extra` (a platform's own)
    /// after the shared ones of the same rank.
    public func prompts(on page: Page = .all, adding extra: [XDialPrompt] = []) -> [XDialPrompt] {
        (Self.assemble(readInputs()) + extra).enumerated()
            .filter { dismissed[$0.element.id] != $0.element.fingerprint }
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .compactMap { Self.fit($0.element, on: page) }
    }

    /// ✕: an error, a source's warnings and the migration report are cleared in the store; anything
    /// else stays away for this run until it changes.
    public func dismiss(_ prompt: XDialPrompt) {
        guard prompt.isDismissible else {
            return
        }
        if let store {
            if case .viewWarnings(let sourceID) = prompt.action,
               let report = store.subscriptionWarningReports.first(where: { $0.sourceID == sourceID }) {
                return store.clearSubscriptionWarningReport(report)
            }
            if prompt.action == .viewMigrationReport {
                return store.dismissMigrationSummary()
            }
            if prompt.id == Self.errorID {
                return store.clearError()
            }
        }
        dismissed[prompt.id] = prompt.fingerprint
    }

    /// "另有 2 条", `nil` for none.
    public nonisolated static func moreTitle(_ count: Int) -> String? {
        count > 0 ? "另有 \(count) 条" : nil
    }

    private nonisolated static let errorID = "error"
    private nonisolated static let storageID = "storage"

    /// Every prompt `inputs` makes, in banner order.
    nonisolated static func assemble(_ inputs: Inputs) -> [XDialPrompt] {
        var prompts: [XDialPrompt] = []
        func add(_ id: String, _ rank: XDialPrompt.Rank, _ icon: String, _ text: String, detail: String? = nil,
                 action: XDialPrompt.Action? = nil, isDismissible: Bool = true, fingerprint: String? = nil) {
            prompts.append(XDialPrompt(id: id, rank: rank, level: rank == .error ? .error : .attention, systemImage: icon,
                                       text: text, detail: detail, action: action, isDismissible: isDismissible,
                                       fingerprint: fingerprint))
        }
        if let error = trimmed(inputs.error) {
            add(errorID, .error, "exclamationmark.octagon.fill", error)
        }
        for login in inputs.logins {
            if let url = login.url {
                add("login-\(login.endpointTag)", .authentication, "person.badge.key.fill", "「\(login.lineName)」需要授权",
                    action: .openLogin(endpointTag: login.endpointTag, url: url))
            } else {
                add("login-\(login.endpointTag)", .authentication, "key.fill", "「\(login.lineName)」等待登录",
                    action: .authenticate(endpointTag: login.endpointTag))
            }
        }
        if let reason = trimmed(inputs.reconnectStoppedReason) {
            add("reconnect", .connection, "arrow.clockwise.circle.fill", "已停止自动重连：\(reason)", action: .reconnect)
        } else if inputs.isWaitingToReconnect {
            add("reconnect", .connection, "clock.arrow.circlepath", "等待自动重连…", action: .stopReconnecting)
        }
        if inputs.isLiveStatusUnavailable {
            add("live-status", .connection, "antenna.radiowaves.left.and.right.slash", "实时状态暂不可用")
        }
        if inputs.hasPendingChanges {
            let error = trimmed(inputs.pendingChangesError)
            let text = error != nil ? "改动无法应用" : inputs.pendingSwitchTarget.map { "应用后切到「\($0)」" } ?? "改动尚未生效"
            add("pending-changes", .pendingChanges, "arrow.triangle.2.circlepath", text,
                detail: error ?? "应用时网络会短暂中断", action: .applyChanges, fingerprint: text + (error ?? ""))
        }
        if inputs.missingCredentialCount > 0 {
            add("missing-credentials", .missingCredentials, "key.slash",
                XDialCopy.missingCredentialsTitle(count: inputs.missingCredentialCount), action: .viewLines)
        }
        for report in inputs.warnings {
            add("warnings-\(report.sourceID)", .subscriptionWarnings, "exclamationmark.triangle.fill",
                XDialCopy.warningsTitle(sourceName: report.sourceName, count: report.count),
                action: .viewWarnings(sourceID: report.sourceID))
        }
        if let count = inputs.migrationWarningCount {
            add("migration", .report, "shippingbox", count > 0 ? "已从旧版迁移，有 \(count) 条警告" : "已从旧版迁移",
                action: .viewMigrationReport)
        }
        if let reason = trimmed(inputs.storageWarning) {
            add(storageID, .report, "externaldrive.badge.exclamationmark", "配置没有备份，可能被系统清掉",
                detail: reason, isDismissible: false)
        }
        return prompts
    }

    /// `prompt` as the slot on `page` shows it, `nil` when it does not belong there. TV (spec 3.B.0):
    /// "连接"'s main card has the logins and the reconnection; "诊断与设置" also shows pending changes,
    /// since saving the DNS settings there needs applying.
    nonisolated static func fit(_ prompt: XDialPrompt, on page: Page) -> XDialPrompt? {
        let onTVCard = [.authentication, .connection].contains(prompt.rank)
        switch page {
        case .all, .lines: break
        case .tvConnection where onTVCard || prompt.rank == .subscriptionWarnings: return nil
        case .tvConfiguration where onTVCard || prompt.id == storageID: return nil
        case .tvDiagnostics where ![.error, .pendingChanges].contains(prompt.rank) && prompt.id != storageID: return nil
        case .tvConnection, .tvConfiguration, .tvDiagnostics: break
        }
        var shown = prompt
        if page == .lines || page == .tvConfiguration, prompt.action == .viewLines {
            shown.action = nil
        }
        return shown
    }

    private nonisolated static func trimmed(_ text: String?) -> String? {
        let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
