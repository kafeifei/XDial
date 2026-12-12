import AppKit
import SwiftUI

public struct MenuBarView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    let recovery: LibraryRecoveryModel
    let prompts: MacPromptCenter
    /// Opens the workspace window, on `link` when there is one.
    let onOpenWorkspace: (WorkspaceDeepLink?) -> Void
    /// "去认证" for one OpenConnect endpoint (by endpoint tag).
    let onOpenOpenConnectAuth: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("com.kafeifei.xdial.menubar.groupsExpanded") private var groupsExpanded = true
    @State private var isTestingGroup: String?
    @State private var localActionError: String?
    @State private var isCheckingExtension = false
    /// How far the popover would reach past the screen's usable height with its scrolling lists at full
    /// height. The lists give that up, scenarios first and each down to 56 points, so the footer stays
    /// on screen.
    @State private var listOverflow: CGFloat = 0

    public init(
        store: AppStore,
        extensionInstaller: SystemExtensionInstaller,
        recovery: LibraryRecoveryModel,
        prompts: MacPromptCenter,
        onOpenWorkspace: @escaping (WorkspaceDeepLink?) -> Void,
        onOpenOpenConnectAuth: @escaping (String) -> Void
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.recovery = recovery
        self.prompts = prompts
        self.onOpenWorkspace = onOpenWorkspace
        self.onOpenOpenConnectAuth = onOpenOpenConnectAuth
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            // At most one line; "另有 N 条" and the sentence open the window.
            PromptSlot(
                center: prompts,
                prompts: prompts.prompts(localError: localActionError),
                compact: true,
                perform: performPrompt,
                dismiss: { prompts.dismiss($0, localError: localActionError) { localActionError = nil } },
                openWindow: { open(nil) }
            )

            if store.isBootstrapped {
                loadedLibraryContent
            } else if let failure = store.bootstrapFailure {
                // Until the library is loaded the store only holds a placeholder: no scenarios or groups.
                LibraryRecoveryPanel(failure: failure, recovery: recovery, compact: true)
                    .padding(10)
                    .background(XDialTheme.failed.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在加载配置库…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            footerSection
        }
        .padding(14)
        .frame(width: 340)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            let limit = (NSScreen.main?.visibleFrame.height ?? 800) - 12
            let cuts = listCuts(listOverflow)
            listOverflow = max(0, height + cuts.scenarios + cuts.groups - limit)
        }
        .xdialOpaquePopoverSurface()
    }

    /// What the scenario and group lists give up for `overflow`. Only lists that scroll can.
    private func listCuts(_ overflow: CGFloat) -> (scenarios: CGFloat, groups: CGFloat) {
        guard store.isBootstrapped else { return (0, 0) }
        let scenarioGroups = store.activeScenarioReferencedGroups
        let scenarios = store.library.scenarios.count > Self.scenarioRowsShown ? min(overflow, Self.scenarioListHeight - 56) : 0
        let groupsScroll = groupsExpanded
            && (!store.runtimeGroups.isEmpty || !scenarioGroups.isEmpty)
            && needsGroupScroll(scenarioGroups: scenarioGroups)
        let groups = groupsScroll ? min(overflow - scenarios, 216 - 56) : 0
        return (scenarios, groups)
    }

    private static let scenarioRowsShown = 6
    private static let scenarioListHeight: CGFloat = 6 * 28

    /// Everything that reads the library. Only built once the library is really loaded.
    @ViewBuilder
    private var loadedLibraryContent: some View {
        let targetNames = store.library.targetDisplayNameMap()
        let scenarioGroups = store.activeScenarioReferencedGroups

        Divider()

        scenariosSection(targetNames: targetNames)

        if !store.runtimeGroups.isEmpty || !scenarioGroups.isEmpty {
            Divider()
            groupsSection(targetNames: targetNames, scenarioGroups: scenarioGroups)
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        let control = ConnectionControlState(store: store)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(BuildIdentity.tunnelDisplayName)
                            .font(.headline)
                        if BuildIdentity.isDevelopmentIdentity {
                            Text("Debug")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 6) {
                        Circle()
                            .fill(control.statusColor)
                            .frame(width: 8, height: 8)
                        Text(control.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(control.statusText)
                    }
                }

                Spacer()

                Button {
                    Task { await runConnect { try await store.toggleConnection() } }
                } label: {
                    Text(control.shortTitle)
                        .font(.callout.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(control.showsStopAction ? XDialTheme.failed : XDialTheme.accent)
                // Stopping (a tunnel, or a connect that is still in flight no matter who started it) is always
                // possible; only starting a new connection waits for the store and needs a loaded library.
                .disabled(control.isDisabled)
            }

            LiveTrafficRateBadge(store: store, compact: false, fillsLeadingWidth: true)
        }
    }

    // MARK: - Scenarios

    private func scenariosSection(targetNames: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("场景")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let port = store.library.settings.localMixedPort, port > 0, store.connectionPhase.isConnected {
                    Text("本机代理 :\(String(port))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if store.library.scenarios.count <= Self.scenarioRowsShown {
                scenarioRows(targetNames: targetNames)
            } else {
                ScrollView {
                    scenarioRows(targetNames: targetNames)
                }
                .frame(height: Self.scenarioListHeight - listCuts(listOverflow).scenarios)
            }
        }
    }

    private func scenarioRows(targetNames: [String: String]) -> some View {
        VStack(spacing: 0) {
            ForEach(store.library.scenarios) { scenario in
                let isSelected = scenario.id == store.activeScenarioID
                ScenarioCompactRow(
                    scenario: scenario,
                    finalLineName: targetNames[scenario.finalLineID] ?? "已删除的出口",
                    isSelected: isSelected,
                    appliedScenarioID: store.appliedScenarioID,
                    phase: store.connectionPhase
                ) {
                    Task { await handleScenarioTap(scenario, isSelected: isSelected) }
                }
            }
        }
    }

    // MARK: - Groups

    private func groupsSection(targetNames: [String: String], scenarioGroups: [XDialLineGroup]) -> some View {
        // When there is only 1 runtime group, `runtimeGroupRow` manages its own member scroll view
        // so we never nest two competing vertical ScrollViews inside the popover.
        VStack(alignment: .leading, spacing: 6) {
            Button {
                groupsExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: groupsExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text("线路组")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if groupsExpanded {
                if needsGroupScroll(scenarioGroups: scenarioGroups) {
                    ScrollView {
                        groupRowsContent(targetNames: targetNames, scenarioGroups: scenarioGroups)
                    }
                    .frame(height: 216 - listCuts(listOverflow).groups)
                } else {
                    groupRowsContent(targetNames: targetNames, scenarioGroups: scenarioGroups)
                }
            }
        }
    }

    /// Connected, each group lists its members; otherwise a group is one row, so the list only scrolls
    /// past 4 of them.
    private func needsGroupScroll(scenarioGroups: [XDialLineGroup]) -> Bool {
        if !store.runtimeGroups.isEmpty {
            return store.runtimeGroups.count > 1
        }
        return scenarioGroups.count > 4
    }

    @ViewBuilder
    private func groupRowsContent(targetNames: [String: String], scenarioGroups: [XDialLineGroup]) -> some View {
        if !store.runtimeGroups.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(store.runtimeGroups) { group in
                    runtimeGroupRow(group, targetNames: targetNames)
                }
            }
        } else {
            let exits = ExitAvailabilityTable(library: store.library)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(scenarioGroups) { group in
                    configuredGroupRow(group, targetNames: targetNames, exits: exits)
                }
            }
        }
    }

    private func runtimeGroupRow(_ group: RuntimeGroupSnapshot, targetNames: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(targetNames[group.tag] ?? "已删除的线路组")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if group.type == XDialConstants.groupModeURLTest {
                    Text("自动")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.connectionPhase.isConnected {
                    Button {
                        Task { await runURLTest(groupTag: group.tag) }
                    } label: {
                        if isTestingGroup == group.tag {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Label("测速", systemImage: "bolt.horizontal")
                                .font(.caption2)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isTestingGroup == group.tag)
                }
            }
            .padding(.horizontal, 8)

            if group.members.count > 6 {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        runtimeMemberRows(group, targetNames: targetNames)
                    }
                }
                .frame(height: 186)
            } else {
                VStack(spacing: 2) {
                    runtimeMemberRows(group, targetNames: targetNames)
                }
            }
        }
    }

    @ViewBuilder
    private func runtimeMemberRows(_ group: RuntimeGroupSnapshot, targetNames: [String: String]) -> some View {
        ForEach(group.members) { member in
            Button {
                Task { await selectMember(groupTag: group.tag, outboundTag: member.tag) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: group.selected == member.tag ? "checkmark.circle.fill" : "circle")
                        .font(.caption)
                        .foregroundStyle(group.selected == member.tag ? XDialTheme.accent : .secondary)
                    Text(targetNames[member.tag] ?? "已删除的线路")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    LineLatencyBadge(delayMS: member.urlTestDelayMS)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(group.selected == member.tag ? XDialTheme.accent.opacity(0.1) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!group.selectable)
        }
    }

    /// Not connected: the group's name and what it will use, which is its picker.
    private func configuredGroupRow(
        _ group: XDialLineGroup,
        targetNames: [String: String],
        exits: ExitAvailabilityTable
    ) -> some View {
        let members = store.library.effectiveGroupMembers(group)
        let currentTarget = group.selected.flatMap { members.contains($0) ? $0 : nil }
        let picker = Picker("选用线路", selection: Binding(
            get: { currentTarget ?? "" },
            set: { newMember in
                guard !newMember.isEmpty, newMember != currentTarget else { return }
                // Backstop behind the greyed-out entries.
                if let reason = exits.reason(for: newMember) {
                    localActionError = "「\(targetNames[newMember] ?? "这个成员")」\(reason)，不能选它"
                    return
                }
                Task { await selectMember(groupTag: group.id, outboundTag: newMember) }
            }
        )) {
            if currentTarget == nil {
                Text("自动（首个成员）").tag("")
            }
            // The shared exit judgement: members that cannot carry traffic are listed with the
            // reason and not offered; the current pick stays readable, marked "已失效".
            ForEach(members, id: \.self) { memberID in
                Text(exits.optionTitle(targetNames[memberID] ?? "已删除的成员", id: memberID, selectedID: currentTarget ?? ""))
                    .tag(memberID)
                    .selectionDisabled(exits.reason(for: memberID) != nil && memberID != currentTarget)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(.small)
        return HStack(spacing: 8) {
            Text(group.name)
                .font(.callout)
                .lineLimit(1)
            Spacer(minLength: 8)
            if group.mode == XDialConstants.groupModeSelector && !members.isEmpty {
                // As wide as the current pick; capped (and truncated) only when it does not fit.
                ViewThatFits(in: .horizontal) {
                    picker.fixedSize()
                    picker.frame(maxWidth: 180)
                }
            } else {
                Text(group.mode == XDialConstants.groupModeURLTest ? "自动" : group.modeDisplayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 28)
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(spacing: 8) {
            // Only while the extension is not ready; details on the diagnostics page.
            if !extensionInstaller.state.isReady {
                HStack(spacing: 6) {
                    Text("系统扩展：\(extensionInstaller.state.summaryLabel)")
                        .foregroundStyle(XDialTheme.connecting)
                        .lineLimit(1)
                        .help(extensionInstaller.statusDetail)
                    Spacer()
                    if extensionInstaller.needsApprovalHint {
                        Button("去批准") {
                            extensionInstaller.openPrivacySecuritySettings()
                        }
                        .help("打开系统设置，允许 \(BuildIdentity.tunnelDisplayName) 的网络扩展")
                    } else {
                        Button(isCheckingExtension ? "检查中…" : "检查") {
                            Task { await checkSystemExtension() }
                        }
                        .disabled(isCheckingExtension)
                    }
                }
                .font(.caption)
                .buttonStyle(.link)
            }

            HStack {
                Button("打开主窗口") { open(nil) }
                    .buttonStyle(.link)
                Spacer()
                Button("退出") {
                    MacHostTerminationPolicy.shared.markExplicitQuitRequested()
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .font(.callout)
        }
    }

    // MARK: - Actions

    private func open(_ link: WorkspaceDeepLink?) {
        dismiss()
        onOpenWorkspace(link)
    }

    /// What a prompt's button does from the menu bar; what needs the window opens it.
    private func performPrompt(_ prompt: XDialPrompt) {
        switch prompt.action {
        case .applyChanges:
            Task { await runConnect { try await store.applyPendingChanges() } }
        case .reconnect:
            Task { await runConnect { try await store.connect() } }
        case .stopReconnecting:
            Task { await store.disconnect() }
        case .authenticate(let endpointTag):
            dismiss()
            onOpenOpenConnectAuth(endpointTag)
        case .openLogin(let endpointTag, _):
            open(.tailscale(endpointTag))
        case .viewLines:
            open(.lines)
        case .custom(MacPromptCenter.revealBackup, _):
            recovery.revealBackupInFinder()
        case .custom(MacPromptCenter.controlService, _), .custom(MacPromptCenter.update, _):
            open(.diagnostics)
        case .custom, .viewWarnings, .viewMigrationReport, nil:
            open(nil)
        }
    }

    /// Connect-type requests end with `connectCancelledByDisconnect` when the user stops them on purpose;
    /// that is not an error worth showing.
    private func runConnect(_ request: () async throws -> Void) async {
        localActionError = nil
        do {
            try await request()
        } catch {
            guard !AppStoreError.isUserCancellation(error) else { return }
            localActionError = SystemErrorText.describe(error)
        }
    }

    /// "检查" really checks first: an extension that is already active and current is left alone,
    /// and an activation request is only submitted when one is needed.
    private func checkSystemExtension() async {
        guard !isCheckingExtension else { return }
        isCheckingExtension = true
        defer { isCheckingExtension = false }
        await extensionInstaller.refreshStatus()
        if !extensionInstaller.state.isReady && extensionInstaller.state != .needsUserApproval {
            extensionInstaller.activateExtension()
        }
    }

    private func handleScenarioTap(_ scenario: XDialScenario, isSelected: Bool) async {
        let isAlreadyApplied = isSelected && (!store.connectionPhase.isConnected || store.appliedScenarioID == nil || store.appliedScenarioID == scenario.id)
        guard !isAlreadyApplied else { return }
        await runConnect {
            if store.connectionPhase.isActive {
                try await store.switchScenario(scenario.id)
            } else {
                try store.selectScenario(scenario.id)
            }
        }
    }

    private func selectMember(groupTag: String, outboundTag: String) async {
        localActionError = nil
        do {
            try await store.selectOutbound(groupTag: groupTag, outboundTag: outboundTag)
        } catch {
            localActionError = SystemErrorText.describe(error)
        }
    }

    private func runURLTest(groupTag: String) async {
        localActionError = nil
        isTestingGroup = groupTag
        defer { isTestingGroup = nil }
        do {
            try await store.triggerURLTest(groupTag: groupTag)
        } catch {
            localActionError = error.localizedDescription
        }
    }
}

// MARK: - Shared by the menu bar popover and the workspace window

/// What the primary connection control and the status line show. Derived from the store in one place so
/// the popover and the workspace window always agree.
@MainActor
struct ConnectionControlState {
    enum Action {
        case connect
        /// Stops a connect that has not produced a tunnel yet (whoever started it: the user, automatic
        /// reconnection or the CLI).
        case cancel
        case disconnect
        /// The tunnel is on its way down and nothing is queued behind it. There is nothing to press:
        /// "连接" here would start a connection on top of a stop that has not finished.
        case waitForDisconnect
    }

    let action: Action
    let statusText: String
    let statusColor: Color
    /// Starting a connection can be unavailable, and so is everything while the tunnel is going down;
    /// stopping never is.
    let isDisabled: Bool

    init(store: AppStore) {
        let phase = store.connectionPhase
        let inFlight = store.isConnectInFlight

        // `isDisconnecting` is the store's own, bounded notion of "a stop is under way" (it gives up
        // after a few seconds, so the button can never stay on "正在断开…" for good).
        if store.isDisconnecting {
            // A connect queued behind the stop can still be called off; otherwise there is nothing to press.
            action = inFlight ? .cancel : .waitForDisconnect
        } else if phase.isConnected || phase == .reasserting {
            action = .disconnect
        } else if inFlight || phase == .connecting {
            action = .cancel
        } else {
            action = .connect
        }
        isDisabled = action == .waitForDisconnect
            || (action == .connect && (store.isBusy || !store.isBootstrapped))

        if store.isDisconnecting {
            // With a connect queued behind the stop, that connect starts once the tunnel is down.
            statusText = inFlight ? "正在断开，随后重新连接…" : "正在断开…"
            statusColor = XDialTheme.connecting
        } else if phase.isConnected {
            // A request in flight while the tunnel is up is a reload (scenario switch, applied changes).
            statusText = inFlight ? "已连接，正在重载配置…" : phase.localizedLabel
            statusColor = XDialTheme.phaseColor(phase)
        } else if phase.isActive {
            statusText = phase.localizedLabel
            statusColor = XDialTheme.phaseColor(phase)
        } else if inFlight {
            // Rule-set prefetch, compile, waiting for the system extension: no tunnel phase yet.
            statusText = "正在准备连接…"
            statusColor = XDialTheme.connecting
        } else if !store.isBootstrapped {
            statusText = store.bootstrapFailure == nil ? "正在加载配置库…" : "配置库未加载，无法连接"
            statusColor = store.bootstrapFailure == nil ? XDialTheme.connecting : XDialTheme.failed
        } else if store.isAutomaticReconnectScheduled {
            statusText = "等待自动重连…"
            statusColor = XDialTheme.connecting
        } else {
            statusText = phase.localizedLabel
            statusColor = XDialTheme.phaseColor(phase)
        }
    }

    /// The button stops something rather than starting a connection.
    var showsStopAction: Bool {
        action != .connect
    }

    var shortTitle: String {
        switch action {
        case .connect:
            return "连接"
        case .cancel:
            return "取消"
        case .disconnect:
            return "断开"
        case .waitForDisconnect:
            return "正在断开…"
        }
    }

    var longTitle: String {
        switch action {
        case .connect:
            return "连接当前场景"
        case .cancel:
            return "取消连接"
        case .disconnect:
            return "断开隧道"
        case .waitForDisconnect:
            return "正在断开…"
        }
    }

    var systemImage: String {
        action == .connect ? "play.circle.fill" : "stop.circle.fill"
    }
}

/// Shown instead of the configuration UI while `AppStore.bootstrapFailure` is set: what broke, what the
/// way out costs (`LibraryRecoveryCopy`), the ways out, and the raw reason in small grey type. The
/// irreversible ones ask again in place.
struct LibraryRecoveryPanel: View {
    let failure: BootstrapFailure
    let recovery: LibraryRecoveryModel
    let compact: Bool

    @State private var confirming: LibraryRecoveryCopy.Action?

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            Label {
                Text(LibraryRecoveryCopy.title(for: failure))
                    .font(compact ? .subheadline.weight(.semibold) : .title2.bold())
            } icon: {
                Image(systemName: "externaldrive.badge.xmark")
                    .foregroundStyle(XDialTheme.failed)
            }

            Text(LibraryRecoveryCopy.consequence(for: failure))
                .font(compact ? .caption : .callout)
                .fixedSize(horizontal: false, vertical: true)

            if let confirming {
                confirmationBox(for: confirming)
            } else {
                actionButtons
            }

            if let result = recovery.errorMessage ?? recovery.resultMessage {
                Text(result)
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(XDialTheme.failed)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let backupURL = recovery.backupURL {
                // The backup was made but loading still fails: keep saying where the file went.
                Text("原配置库已备份到 \(backupURL.path)")
                    .font(compact ? .caption2 : .caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(failure.message)
                .font(compact ? .caption2 : .caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(compact ? 4 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .help(failure.message)
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        let layout = compact
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 10))
        // Damaged password data reads the same on every retry: clearing it is the main button then,
        // the one the sentence above is about.
        let retryIsMain = !failure.canResetCredentials
        layout {
            if retryIsMain, failure.canRetry {
                retryButton
                    .buttonStyle(.borderedProminent)
            }
            ForEach(LibraryRecoveryCopy.actions(for: failure), id: \.self) { action in
                let button = Button {
                    confirming = action
                } label: {
                    busyLabel(action.buttonTitle + "…", isRunning: recovery.runningAction == .recover(action))
                }
                if retryIsMain {
                    button
                } else {
                    button
                        .buttonStyle(.borderedProminent)
                }
            }
            if !retryIsMain, failure.canRetry {
                retryButton
            }
        }
        .controlSize(compact ? .small : .regular)
        .disabled(recovery.isRunning)
    }

    private var retryButton: some View {
        Button {
            Task { await recovery.perform(.retry) }
        } label: {
            busyLabel("重试", isRunning: recovery.runningAction == .retry)
        }
    }

    private func busyLabel(_ title: String, isRunning: Bool) -> some View {
        HStack(spacing: 6) {
            if isRunning {
                ProgressView()
                    .controlSize(.small)
            }
            Text(title)
        }
    }

    private func confirmationBox(for action: LibraryRecoveryCopy.Action) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(action.confirmationTitle)
                .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
            Text(action.confirmationMessage)
                .font(compact ? .caption2 : .callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("取消") {
                    confirming = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(action.buttonTitle, role: .destructive) {
                    confirming = nil
                    Task { await recovery.perform(.recover(action)) }
                }
                .buttonStyle(.borderedProminent)
                .tint(XDialTheme.failed)
            }
            .controlSize(compact ? .small : .regular)
        }
        .padding(compact ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            XDialTheme.failed.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(XDialTheme.failed.opacity(0.4), lineWidth: 1)
        )
    }
}
