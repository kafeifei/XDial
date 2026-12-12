import AppKit
import SwiftUI

/// The banner slot of the menu bar and the workspace window: the shared prompts (`XDialPromptList`)
/// plus the Mac's own, in banner order. One per app run, shared by both, so a prompt closed in one is
/// gone in the other too.
@MainActor
@Observable
public final class MacPromptCenter {
    static let revealBackup = "reveal-backup"
    static let relocate = "relocate"
    static let controlService = "control-service"
    static let update = "update"
    private static let localErrorID = "local-error"

    @ObservationIgnored private let list: XDialPromptList
    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private let recovery: LibraryRecoveryModel
    @ObservationIgnored private let updateManager: UpdateReleaseManager
    @ObservationIgnored private let controlServiceStatus: ControlServiceStatus

    init(store: AppStore, recovery: LibraryRecoveryModel, updateManager: UpdateReleaseManager, controlService: ControlServiceStatus) {
        list = XDialPromptList(store: store)
        self.store = store
        self.recovery = recovery
        self.updateManager = updateManager
        controlServiceStatus = controlService
    }

    /// `localError`: an error a view keeps to itself (a failed action of that window), shown with the
    /// store's; its ✕ goes to the view (`dismiss(_:localError:clear:)`).
    func prompts(on page: XDialPromptList.Page = .all, localError: String? = nil) -> [XDialPrompt] {
        var own: [XDialPrompt] = []
        // A failed action the store reported as well is shown once, as the store's.
        if let localError = Self.trimmed(localError), localError != Self.trimmed(store.lastError) {
            own.append(XDialPrompt(id: Self.localErrorID, rank: .error, level: .error,
                                   systemImage: "exclamationmark.octagon.fill", text: localError))
        }
        if let backupURL = recovery.backupURL, store.isBootstrapped {
            own.append(XDialPrompt(id: Self.revealBackup, rank: .report, systemImage: "externaldrive.badge.checkmark",
                                   text: "无法读取的配置库已备份，现在是新的配置库", detail: backupURL.path,
                                   action: .custom(id: Self.revealBackup, title: "在访达中显示")))
        }
        if !AppInstallLocationHelper.isInApplicationsFolder() {
            own.append(XDialPrompt(id: Self.relocate, rank: .installLocation, systemImage: "exclamationmark.triangle.fill",
                                   text: "需要移到「应用程序」文件夹才能连接",
                                   action: .custom(id: Self.relocate, title: "移过去并重启")))
        }
        if let reason = controlServiceStatus.unacknowledgedFailureReason {
            own.append(XDialPrompt(id: Self.controlService, rank: .controlService, systemImage: "terminal",
                                   text: "命令行接口没有启动", detail: reason,
                                   action: .custom(id: Self.controlService, title: "查看")))
        }
        if let decision = updateManager.lastDecision, decision.requiresAction {
            own.append(XDialPrompt(id: Self.update, rank: .update, level: decision.isRollbackRequired ? .error : .attention,
                                   systemImage: decision.isRollbackRequired ? "exclamationmark.arrow.circlepath" : "arrow.down.circle",
                                   text: decision.statusSummary, action: .custom(id: Self.update, title: "查看")))
        }
        // While the library cannot be loaded the recovery panel says why; the store's error is the same.
        let failure = store.bootstrapFailure?.message
        return list.prompts(on: page, adding: own).filter { $0.rank != .error || $0.text != failure }
    }

    private static func trimmed(_ text: String?) -> String? {
        text.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `clear` forgets `localError`: closing it, or the store's error it was shown as (see `prompts`).
    func dismiss(_ prompt: XDialPrompt, localError: String? = nil, clear clearLocalError: () -> Void = {}) {
        if prompt.id == Self.localErrorID || (prompt.rank == .error && prompt.text == Self.trimmed(localError)) {
            clearLocalError()
        }
        switch prompt.id {
        case Self.localErrorID:
            return
        case Self.controlService:
            // A later failed attempt is announced again.
            return controlServiceStatus.acknowledgeFailure()
        case Self.revealBackup:
            recovery.dismissBackupNotice()
        default:
            // The store's one-line notice about the migration goes with its report.
            if prompt.action == .viewMigrationReport, store.lastNotice?.hasPrefix(MigrationSummary.migrationNoticePrefix) == true {
                store.clearNotice()
            }
        }
        list.dismiss(prompt)
    }

    /// "立即应用" turns into "应用中…" while the reload runs; "重新连接" waits for the store.
    func title(of action: XDialPrompt.Action) -> String {
        action == .applyChanges && store.isConnectInFlight ? "应用中…" : action.title
    }

    func isDisabled(_ action: XDialPrompt.Action) -> Bool {
        switch action {
        case .applyChanges: return store.isConnectInFlight
        case .reconnect: return store.isBusy
        default: return false
        }
    }

    /// The `.help` of a prompt: its detail, and where the damaged credentials went after they were reset.
    func help(for prompt: XDialPrompt) -> String {
        if prompt.id == "missing-credentials", recovery.didResetCredentials {
            return prompt.text + "\n" + AppStore.unreadableCredentialsBackupNote()
        }
        return [prompt.text, prompt.detail].compactMap { $0 }.joined(separator: "\n")
    }
}

/// `[icon] one sentence [action] [另有 N 条] [✕]`, one line. The window lists the others in a popover;
/// the menu bar (`compact`) opens the window instead, and its sentence does too.
struct PromptSlot: View {
    let center: MacPromptCenter
    let prompts: [XDialPrompt]
    var compact = false
    let perform: (XDialPrompt) -> Void
    let dismiss: (XDialPrompt) -> Void
    /// The menu bar's "另有 N 条" and sentence: open the window.
    var openWindow: (() -> Void)?
    @State private var showsMore = false

    var body: some View {
        if let first = prompts.first {
            HStack(spacing: 8) {
                if compact, let openWindow {
                    Button(action: openWindow) {
                        sentence(first)
                    }
                    .buttonStyle(.plain)
                } else {
                    sentence(first)
                }
                Spacer(minLength: 4)
                actionButton(first)
                if let more = XDialPromptList.moreTitle(prompts.count - 1) {
                    Button(compact ? more : "\(more) ▾") {
                        if compact, let openWindow {
                            openWindow()
                        } else {
                            showsMore = true
                        }
                    }
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .popover(isPresented: $showsMore, arrowEdge: .bottom) {
                        moreList(Array(prompts.dropFirst()))
                    }
                }
                dismissButton(first)
            }
            .font(compact ? .caption : .callout)
            .controlSize(compact ? .small : .regular)
            .padding(.horizontal, compact ? 8 : 16)
            .frame(minHeight: compact ? 28 : 36)
            .background(tint(first).opacity(0.12), in: RoundedRectangle(cornerRadius: compact ? 8 : 0, style: .continuous))
        }
    }

    private func tint(_ prompt: XDialPrompt) -> Color {
        prompt.level == .error ? XDialTheme.failed : XDialTheme.connecting
    }

    private func sentence(_ prompt: XDialPrompt) -> some View {
        HStack(spacing: 8) {
            Image(systemName: prompt.systemImage)
                .foregroundStyle(tint(prompt))
            Text(prompt.text)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .contentShape(Rectangle())
        .help(center.help(for: prompt))
    }

    @ViewBuilder
    private func actionButton(_ prompt: XDialPrompt) -> some View {
        if let action = prompt.action {
            Button(center.title(of: action)) {
                showsMore = false
                perform(prompt)
            }
            .disabled(center.isDisabled(action))
            .fixedSize()
        }
    }

    @ViewBuilder
    private func dismissButton(_ prompt: XDialPrompt) -> some View {
        if prompt.isDismissible {
            Button {
                dismiss(prompt)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭")
            .accessibilityLabel("关闭")
        }
    }

    private func moreList(_ rest: [XDialPrompt]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(rest) { prompt in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: prompt.systemImage)
                        .foregroundStyle(tint(prompt))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(prompt.text)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = prompt.detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    actionButton(prompt)
                    dismissButton(prompt)
                }
            }
        }
        .font(.callout)
        .padding(14)
        .frame(width: 440, alignment: .leading)
    }
}

/// A result (imported, refreshed, saved) at the bottom of the window, one at a time: a newer one takes
/// its place. Gone after 4 seconds, counted again once the pointer leaves it; VoiceOver reads it out.
struct NoticeToast: View {
    let store: AppStore
    /// A notice the banner slot already says (the migration report's).
    let isCovered: (String) -> Bool
    @State private var isHovered = false

    private struct Countdown: Equatable {
        let notice: String
        let isHovered: Bool
    }

    var body: some View {
        ZStack {
            if let notice = store.lastNotice, !isCovered(notice) {
                toast(notice)
            }
        }
        .animation(.default, value: store.lastNotice)
    }

    private func toast(_ notice: String) -> some View {
        Label(notice, systemImage: "checkmark.circle.fill")
            .font(.callout)
            .labelStyle(ToastLabelStyle())
            .lineLimit(2)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(XDialTheme.connected.opacity(0.45), lineWidth: 1))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .frame(maxWidth: 560)
            .padding(.bottom, 18)
            .padding(.horizontal, 24)
            .onHover { isHovered = $0 }
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: Countdown(notice: notice, isHovered: isHovered)) {
                guard !isHovered else { return }
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, store.lastNotice == notice else { return }
                store.clearNotice()
            }
            .onChange(of: notice, initial: true) { _, text in
                AccessibilityNotification.Announcement(text).post()
            }
    }

    private struct ToastLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 8) {
                configuration.icon
                    .foregroundStyle(XDialTheme.connected)
                configuration.title
            }
        }
    }
}
