import AppKit
import SwiftUI

public struct MenuBarView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    var updateManager: UpdateReleaseManager? = nil
    let recovery: LibraryRecoveryModel
    /// Whether the control socket is listening; a failure is offered as a prompt.
    var controlService: ControlServiceStatus? = nil
    let onOpenWorkspace: () -> Void
    /// "去认证" for one OpenConnect endpoint (by endpoint tag).
    var onOpenOpenConnectAuth: ((String) -> Void)? = nil
    var onOpenTailscaleAuth: ((String) -> Void)? = nil
    /// Opens the workspace on its line list.
    var onOpenLines: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @AppStorage("com.kafeifei.xdial.menubar.groupsExpanded") private var groupsExpanded = true
    @State private var isTestingGroup: String?
    @State private var localActionError: String?
    @State private var isCheckingExtension = false
    /// How far the popover would reach past the screen's usable height with its scrolling lists at full
    /// height (a 768-point display with the credential card showing). The lists give that up, scenarios
    /// first and each down to 76 points, so the footer stays on screen.
    @State private var listOverflow: CGFloat = 0

    public init(
        store: AppStore,
        extensionInstaller: SystemExtensionInstaller,
        updateManager: UpdateReleaseManager? = nil,
        recovery: LibraryRecoveryModel,
        controlService: ControlServiceStatus? = nil,
        onOpenWorkspace: @escaping () -> Void,
        onOpenOpenConnectAuth: ((String) -> Void)? = nil,
        onOpenTailscaleAuth: ((String) -> Void)? = nil,
        onOpenLines: (() -> Void)? = nil
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.updateManager = updateManager
        self.recovery = recovery
        self.controlService = controlService
        self.onOpenWorkspace = onOpenWorkspace
        self.onOpenOpenConnectAuth = onOpenOpenConnectAuth
        self.onOpenTailscaleAuth = onOpenTailscaleAuth
        self.onOpenLines = onOpenLines
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if store.isBootstrapped {
                loadedLibraryContent
            } else {
                libraryUnavailableContent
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
        let scenarios = store.library.scenarios.count > 3 ? min(overflow, 210 - 76) : 0
        let groupsScroll = groupsExpanded
            && (!store.runtimeGroups.isEmpty || !scenarioGroups.isEmpty)
            && needsGroupScroll(scenarioGroups: scenarioGroups)
        let groups = groupsScroll ? min(overflow - scenarios, 216 - 76) : 0
        return (scenarios, groups)
    }

    /// Everything that reads the library. Only built once the library is really loaded.
    @ViewBuilder
    private var loadedLibraryContent: some View {
        let targetNames = store.library.targetDisplayNameMap()
        let scenarioGroups = store.activeScenarioReferencedGroups

        if let errorText = localActionError ?? store.runtimeLastError {
            bannerView(text: errorText, tint: XDialTheme.failed, systemImage: "exclamationmark.triangle.fill") {
                localActionError = nil
                store.clearError()
            }
        }

        ConnectionAdvisoryView(
            store: store,
            compact: true,
            onReconnect: { Task { await connectFromAdvisory() } },
            onStopReconnecting: { Task { await store.disconnect() } }
        )

        MenuBarEndpointAuthBannersView(
            store: store,
            onOpenWorkspace: openWorkspaceAndDismiss,
            onOpenOpenConnectAuth: openOpenConnectAndDismiss,
            onOpenTailscaleAuth: openTailscaleAndDismiss
        )

        if store.connectionPhase.isConnected && store.hasPendingRuntimeChanges {
            PendingRuntimeChangesBanner(
                compact: true,
                // Only a connect-type request is "applying"; a subscription refresh keeps the store busy too.
                isApplying: store.isConnectInFlight,
                scenarioSwitch: store.pendingScenarioSwitch,
                errorMessage: store.pendingRuntimeChangesError
            ) {
                Task { await applyPendingChanges() }
            }
        }

        updateAndInstallPrompts

        Divider()

        scenariosSection(targetNames: targetNames)

        if !store.runtimeGroups.isEmpty || !scenarioGroups.isEmpty {
            Divider()
            groupsSection(targetNames: targetNames, scenarioGroups: scenarioGroups)
        }
    }

    /// Until the library is loaded the store only holds a placeholder: no scenarios, groups or
    /// configuration prompts are shown, only what went wrong and how to recover.
    @ViewBuilder
    private var libraryUnavailableContent: some View {
        if let localActionError {
            bannerView(text: localActionError, tint: XDialTheme.failed, systemImage: "exclamationmark.triangle.fill") {
                self.localActionError = nil
            }
        }

        if let failure = store.bootstrapFailure {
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

        updateAndInstallPrompts
    }

    @ViewBuilder
    private var updateAndInstallPrompts: some View {
        if let decision = updateManager?.lastDecision, decision.requiresAction {
            interactivePromptButton(
                title: decision.statusSummary,
                systemImage: decision.isRollbackRequired ? "exclamationmark.arrow.circlepath" : "arrow.down.circle",
                tint: decision.isRollbackRequired ? XDialTheme.failed : XDialTheme.accent,
                action: openWorkspaceAndDismiss
            )
        }

        // Follows the lines still missing a secret; gone once they all have it again.
        if let followUp = recovery.credentialResetFollowUp {
            VStack(alignment: .leading, spacing: 4) {
                Label(followUp.title, systemImage: "key.slash")
                    .font(.caption.weight(.medium))
                Text(followUp.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                HStack(spacing: 12) {
                    Button("去填写密码") {
                        dismiss()
                        if let onOpenLines {
                            onOpenLines()
                        } else {
                            onOpenWorkspace()
                        }
                    }
                    Button("知道了") {
                        recovery.dismissCredentialResetFollowUp()
                    }
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(XDialTheme.connecting.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }

        if let backupURL = recovery.backupURL, store.isBootstrapped {
            VStack(alignment: .leading, spacing: 4) {
                Label("无法读取的配置库已备份，当前是全新的配置库", systemImage: "externaldrive.badge.checkmark")
                    .font(.caption.weight(.medium))
                Text(backupURL.path)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .help(backupURL.path)
                HStack(spacing: 12) {
                    Button("在访达中显示") {
                        recovery.revealBackupInFinder()
                    }
                    Button("知道了") {
                        recovery.dismissBackupNotice()
                    }
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(XDialTheme.connecting.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }

        if controlService?.unacknowledgedFailureReason != nil {
            interactivePromptButton(
                title: "命令行控制接口没有启动，xdial 命令连不上本应用（点击查看原因）",
                systemImage: "terminal",
                tint: XDialTheme.connecting,
                action: openWorkspaceAndDismiss
            )
        }

        if !AppInstallLocationHelper.isInApplicationsFolder() {
            interactivePromptButton(
                title: "未在 /Applications 运行（点击迁移并激活扩展）",
                systemImage: "exclamationmark.triangle",
                tint: XDialTheme.connecting,
                action: openWorkspaceAndDismiss
            )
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
                        Text(BuildIdentity.isDevelopmentIdentity ? "Debug" : "v3")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                            .foregroundStyle(.secondary)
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
                    Task { await togglePrimaryConnection() }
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("网络场景")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                // Tapping a card switches the running tunnel right away, but only selects while disconnected.
                Text(store.connectionPhase.isActive ? "点按即切换并重载隧道" : "点按选中，连接后生效")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                if let port = store.library.settings.localMixedPort, port > 0, store.connectionPhase.isConnected {
                    Text("本地代理 :\(port)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if store.library.scenarios.count <= 3 {
                VStack(spacing: 6) {
                    scenarioCards(targetNames: targetNames)
                }
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        scenarioCards(targetNames: targetNames)
                    }
                }
                .frame(height: 210 - listCuts(listOverflow).scenarios)
            }
        }
    }

    @ViewBuilder
    private func scenarioCards(targetNames: [String: String]) -> some View {
        ForEach(store.library.scenarios) { scenario in
            let isSelected = scenario.id == store.activeScenarioID
            ScenarioOrbCard(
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

    // MARK: - Groups

    private func groupsSection(targetNames: [String: String], scenarioGroups: [XDialLineGroup]) -> some View {
        // When there is only 1 runtime group, `runtimeGroupRow` manages its own member scroll view
        // so we never nest two competing vertical ScrollViews inside the popover.
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                groupsExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: groupsExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text("线路组与测速")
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

    private func needsGroupScroll(scenarioGroups: [XDialLineGroup]) -> Bool {
        if !store.runtimeGroups.isEmpty {
            return store.runtimeGroups.count > 1
        }
        return scenarioGroups.count > 2
    }

    @ViewBuilder
    private func groupRowsContent(targetNames: [String: String], scenarioGroups: [XDialLineGroup]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !store.runtimeGroups.isEmpty {
                ForEach(store.runtimeGroups) { group in
                    runtimeGroupRow(group, targetNames: targetNames)
                }
            } else {
                let exits = ExitAvailabilityTable(library: store.library)
                ForEach(scenarioGroups) { group in
                    configuredGroupRow(group, targetNames: targetNames, exits: exits)
                }
            }
        }
    }

    private func runtimeGroupRow(_ group: RuntimeGroupSnapshot, targetNames: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(targetNames[group.tag] ?? "已删除的线路组") (\(group.members.count))")
                    .font(.caption.weight(.semibold))
                Text(XDialConstants.groupModeDisplayName(group.type))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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

            if group.members.count > 6 {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        runtimeMemberRows(group, targetNames: targetNames)
                    }
                }
                .frame(height: 186)
            } else {
                VStack(spacing: 4) {
                    runtimeMemberRows(group, targetNames: targetNames)
                }
            }
        }
        .padding(8)
        .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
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
            }
            .buttonStyle(.plain)
            .disabled(!group.selectable)
        }
    }

    private func configuredGroupRow(
        _ group: XDialLineGroup,
        targetNames: [String: String],
        exits: ExitAvailabilityTable
    ) -> some View {
        let members = store.library.effectiveGroupMembers(group)
        let currentTarget = group.selected.flatMap { members.contains($0) ? $0 : nil }
        let statusLabel: String = {
            if store.connectionPhase.isConnected {
                return "同步中…"
            }
            if store.connectionPhase.isActive {
                return store.connectionPhase.localizedLabel
            }
            return "待连接"
        }()
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(group.name) (\(members.count))")
                        .font(.caption.weight(.medium))
                    Text("模式：\(group.modeDisplayName) · 当前：\(currentTarget.map { targetNames[$0] ?? "已删除的成员" } ?? "自动")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(statusLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if group.mode == XDialConstants.groupModeSelector && !members.isEmpty {
                Picker("选用线路", selection: Binding(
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
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(spacing: 6) {
            HStack {
                Button("打开配置与诊断…", action: openWorkspaceAndDismiss)
                    .buttonStyle(.link)
                Spacer()
                if extensionInstaller.needsApprovalHint {
                    Button("去批准") {
                        extensionInstaller.openPrivacySecuritySettings()
                    }
                    .buttonStyle(.link)
                    .help("打开系统设置，允许 \(BuildIdentity.tunnelDisplayName) 的网络扩展")
                }
                Button(isCheckingExtension ? "检查中…" : "检查系统扩展") {
                    Task { await checkSystemExtension() }
                }
                .buttonStyle(.link)
                .disabled(isCheckingExtension)
                .help("查询系统扩展状态；尚未激活或有新版本时才向 macOS 提交激活请求，结果显示在下方")
            }
            .font(.callout)

            HStack(spacing: 6) {
                Text("扩展：\(extensionInstaller.state.summaryLabel)")
                    .font(.caption2)
                    .foregroundStyle(extensionInstaller.needsApprovalHint ? XDialTheme.connecting : .secondary)
                    .lineLimit(1)
                    .help(extensionInstaller.statusDetail)
                Text("·")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(BuildIdentity.versionDisplayString)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("退出") {
                    MacHostTerminationPolicy.shared.markExplicitQuitRequested()
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if !extensionInstaller.statusDetail.isEmpty {
                Text(extensionInstaller.statusDetail)
                    .font(.caption2)
                    .foregroundStyle(extensionInstaller.needsApprovalHint ? XDialTheme.connecting : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(extensionInstaller.statusDetail)
            }
        }
    }

    // MARK: - Banners & Actions

    private func bannerView(text: String, tint: Color, systemImage: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .help(text)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help(text)
    }

    private func interactivePromptButton(title: String, systemImage: String, tint: Color, action: @escaping () -> Void) -> some View {
        MenuBarInteractivePromptButton(title: title, systemImage: systemImage, tint: tint, action: action)
    }

    private func openWorkspaceAndDismiss() {
        dismiss()
        onOpenWorkspace()
    }

    private func openOpenConnectAndDismiss(_ endpointTag: String) {
        dismiss()
        if let onOpenOpenConnectAuth {
            onOpenOpenConnectAuth(endpointTag)
        } else {
            onOpenWorkspace()
        }
    }

    private func openTailscaleAndDismiss(_ tag: String) {
        dismiss()
        if let onOpenTailscaleAuth {
            onOpenTailscaleAuth(tag)
        } else {
            onOpenWorkspace()
        }
    }

    /// Connect-type requests end with `connectCancelledByDisconnect` when the user stops them on purpose;
    /// that is not an error worth showing.
    private func reportConnectFailure(_ error: Error) {
        guard !AppStoreError.isUserCancellation(error) else { return }
        localActionError = error.localizedDescription
    }

    private func togglePrimaryConnection() async {
        localActionError = nil
        do {
            // Stops the tunnel or whatever connect is in flight (no matter who started it); connects otherwise.
            try await store.toggleConnection()
        } catch {
            reportConnectFailure(error)
        }
    }

    /// "重新连接" after automatic reconnection gave up.
    private func connectFromAdvisory() async {
        localActionError = nil
        do {
            try await store.connect()
        } catch {
            reportConnectFailure(error)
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

    private func applyPendingChanges() async {
        localActionError = nil
        do {
            try await store.applyPendingChanges()
        } catch {
            reportConnectFailure(error)
        }
    }

    private func handleScenarioTap(_ scenario: XDialScenario, isSelected: Bool) async {
        localActionError = nil
        let isAlreadyApplied = isSelected && (!store.connectionPhase.isConnected || store.appliedScenarioID == nil || store.appliedScenarioID == scenario.id)
        guard !isAlreadyApplied else { return }
        do {
            if store.connectionPhase.isActive {
                try await store.switchScenario(scenario.id)
            } else {
                try store.selectScenario(scenario.id)
            }
        } catch {
            reportConnectFailure(error)
        }
    }

    private func selectMember(groupTag: String, outboundTag: String) async {
        localActionError = nil
        do {
            try await store.selectOutbound(groupTag: groupTag, outboundTag: outboundTag)
        } catch {
            localActionError = error.localizedDescription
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

private struct MenuBarInteractivePromptButton: View {
    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(title)
    }
}

/// Isolates OpenConnect and Tailscale `@Observable` challenge/auth-URL tracking from `MenuBarView.body`
/// so endpoint stream updates do not re-evaluate scenario and group rows.
private struct MenuBarEndpointAuthBannersView: View {
    let store: AppStore
    let onOpenWorkspace: () -> Void
    let onOpenOpenConnectAuth: (String) -> Void
    let onOpenTailscaleAuth: ((String) -> Void)?

    var body: some View {
        // Every OpenConnect endpoint keeps a standing row here. The authentication sheet comes up by itself
        // only for a fresh challenge; once the user put it off, this row is the way back to it.
        ForEach(store.openConnectEndpoints) { endpoint in
            let name = store.endpointLineName(endpoint.endpointTag)
            if store.isOpenConnectAuthDeferred(endpointTag: endpoint.endpointTag) {
                // Holds between the gateway's repeated challenges too, so the row does not flicker.
                MenuBarInteractivePromptButton(
                    title: "OpenConnect「\(name)」已暂缓认证，线路暂时连不上 · 去认证",
                    systemImage: "pause.circle.fill",
                    tint: XDialTheme.connecting,
                    action: { onOpenOpenConnectAuth(endpoint.endpointTag) }
                )
            } else if let challenge = endpoint.authChallenge {
                MenuBarInteractivePromptButton(
                    title: "OpenConnect「\(name)」需要认证\(challenge.message.isEmpty ? "" : "：\(challenge.message)") · 去认证",
                    systemImage: "key.fill",
                    tint: XDialTheme.connecting,
                    action: { onOpenOpenConnectAuth(endpoint.endpointTag) }
                )
            } else {
                openConnectStatusRow(endpoint)
            }
        }
        if let tsAuth = store.activeTailscaleAuthURL {
            MenuBarInteractivePromptButton(
                title: "Tailscale 需要登录授权（\(store.endpointLineName(tsAuth.endpointTag))）",
                systemImage: "person.badge.key.fill",
                tint: XDialTheme.connecting,
                action: {
                    if let onOpenTailscaleAuth {
                        onOpenTailscaleAuth(tsAuth.endpointTag)
                    } else {
                        onOpenWorkspace()
                    }
                }
            )
        }
    }

    private func openConnectStatusRow(_ endpoint: OpenConnectRuntimeSnapshot) -> some View {
        let failure = (endpoint.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let text = "OpenConnect「\(store.endpointLineName(endpoint.endpointTag))」：\(failure.isEmpty ? endpoint.statusDescription : failure)"
        return HStack(spacing: 6) {
            Image(systemName: failure.isEmpty ? "lock.shield" : "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(failure.isEmpty ? Color.secondary : XDialTheme.failed)
            Text(text)
                .font(.caption2)
                .foregroundStyle(failure.isEmpty ? Color.secondary : XDialTheme.failed)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .help(text)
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

/// Notes about the connection that are not errors of the current action: automatic reconnection waiting
/// or given up, and the live status channel being down.
struct ConnectionAdvisoryView: View {
    let store: AppStore
    let compact: Bool
    let onReconnect: () -> Void
    let onStopReconnecting: () -> Void

    var body: some View {
        if let reason = store.automaticReconnectStoppedReason, !reason.isEmpty {
            row(
                systemImage: "arrow.clockwise.circle.fill",
                tint: XDialTheme.failed,
                text: "已停止自动重连：\(reason)",
                actionTitle: "重新连接",
                isActionDisabled: store.isBusy,
                action: onReconnect
            )
        } else if store.isAutomaticReconnectScheduled,
                  !store.connectionPhase.isActive,
                  !store.isConnectInFlight {
            row(
                systemImage: "clock.arrow.circlepath",
                tint: XDialTheme.connecting,
                text: "等待自动重连…网络恢复或到时间后会自动再试",
                actionTitle: "停止重连",
                isActionDisabled: false,
                action: onStopReconnecting
            )
        }

        if store.isCommandStreamUnavailable {
            row(
                systemImage: "antenna.radiowaves.left.and.right.slash",
                tint: XDialTheme.connecting,
                text: "实时状态暂不可用（流量、线路组状态与认证提示可能不更新）",
                actionTitle: nil,
                isActionDisabled: true,
                action: {}
            )
        }
    }

    private func row(
        systemImage: String,
        tint: Color,
        text: String,
        actionTitle: String?,
        isActionDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            Text(text)
                .font(compact ? .caption : .callout)
                .lineLimit(compact ? 3 : 2)
                .help(text)
            Spacer(minLength: 4)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .controlSize(compact ? .small : .regular)
                    .disabled(isActionDisabled)
            }
        }
        .padding(.horizontal, compact ? 8 : 16)
        .padding(.vertical, 8)
        .background(
            tint.opacity(0.12),
            in: RoundedRectangle(cornerRadius: compact ? 8 : 0, style: .continuous)
        )
    }
}

/// Shown instead of the configuration UI while `AppStore.bootstrapFailure` is set: says what went wrong
/// and offers the recovery actions that apply. The two that give up on the existing data ask again in
/// place, spelling out what is lost and what is kept.
struct LibraryRecoveryPanel: View {
    let failure: BootstrapFailure
    let recovery: LibraryRecoveryModel
    let compact: Bool

    @State private var confirming: LibraryRecoveryModel.Action?

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "externaldrive.badge.xmark")
                    .font(compact ? .title3 : .largeTitle)
                    .foregroundStyle(XDialTheme.failed)
                VStack(alignment: .leading, spacing: 3) {
                    Text("配置库没有加载成功")
                        .font(compact ? .subheadline.weight(.semibold) : .title2.bold())
                    Text(failure.title)
                        .font(compact ? .caption.weight(.semibold) : .headline)
                        .foregroundStyle(XDialTheme.failed)
                }
            }

            Text(failure.message)
                .font(compact ? .caption : .callout)
                .textSelection(.enabled)
                .lineLimit(compact ? 5 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .help(failure.message)

            Text(failure.recoveryHint)
                .font(compact ? .caption : .callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("恢复之前不能连接、切换场景，也不能编辑或导入配置。")
                .font(compact ? .caption2 : .caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let confirming {
                confirmationBox(for: confirming)
            } else {
                actionButtons
            }

            if let error = recovery.errorMessage {
                Text("操作没有成功：\(error)")
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(XDialTheme.failed)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let backupURL = recovery.backupURL {
                // The backup was made but loading still fails: keep saying where the file went.
                VStack(alignment: .leading, spacing: 2) {
                    Text("原配置库已备份到：")
                        .font(compact ? .caption2 : .caption)
                        .foregroundStyle(.secondary)
                    Text(backupURL.path)
                        .font(.system(compact ? .caption2 : .caption, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        let layout = compact
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            if failure.canRetry {
                Button {
                    Task { await recovery.perform(.retry) }
                } label: {
                    HStack(spacing: 6) {
                        if recovery.runningAction == .retry {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(recovery.runningAction == .retry ? "正在重试…" : "重试")
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            if failure.canSkipLegacyMigration {
                Button(recovery.runningAction == .skipLegacyMigration ? "正在创建…" : "跳过旧版迁移，从全新配置开始…") {
                    confirming = .skipLegacyMigration
                }
            }
            if failure.canBackupAndReset {
                Button(recovery.runningAction == .backupAndReset ? "正在备份并重置…" : "备份损坏的配置库并重置…") {
                    confirming = .backupAndReset
                }
            }
            if failure.canResetCredentials {
                Button(recovery.runningAction == .resetCredentials ? "正在清除并加载…" : "清除已保存的密码并继续…") {
                    confirming = .resetCredentials
                }
            }
        }
        .controlSize(compact ? .small : .regular)
        .disabled(recovery.isRunning)
    }

    private func confirmationBox(for action: LibraryRecoveryModel.Action) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.confirmationTitle(for: action))
                .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
            Text(Self.consequences(of: action))
                .font(compact ? .caption2 : .callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("取消") {
                    confirming = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(Self.confirmButtonTitle(for: action), role: .destructive) {
                    confirming = nil
                    Task { await recovery.perform(action) }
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

    private static func confirmationTitle(for action: LibraryRecoveryModel.Action) -> String {
        switch action {
        case .retry:
            return "重试"
        case .skipLegacyMigration:
            return "确认跳过旧版迁移？"
        case .backupAndReset:
            return "确认备份并重置配置库？"
        case .resetCredentials:
            return "确认清除已保存的密码？"
        }
    }

    private static func consequences(of action: LibraryRecoveryModel.Action) -> String {
        switch action {
        case .retry:
            return ""
        case .skipLegacyMigration:
            return "会创建一份全新的空白配置库并立即使用。旧版配置库文件不会被改动或删除，但里面的线路、规则和场景不会带过来，以后也不会再自动迁移，需要的话只能重新导入订阅或手动配置。"
        case .backupAndReset:
            return "无法读取的配置库文件会被改名备份到原来的文件夹（不会删除），然后创建一份全新的空白配置库并立即使用。原来的线路、线路组、规则集和场景不会出现在新库里，需要重新导入或配置。"
        case .resetCredentials:
            return "钥匙串里保存的密码数据已经损坏，读不出来。继续后：线路、线路组、规则集和场景都原样保留；所有线路保存过的密码、密钥、令牌都要重新填写，填好之前这些线路连不上；损坏的原数据会先原样另存为一个钥匙串条目（不会删除），然后清空并继续加载配置库。"
        }
    }

    private static func confirmButtonTitle(for action: LibraryRecoveryModel.Action) -> String {
        switch action {
        case .retry:
            return "重试"
        case .skipLegacyMigration:
            return "跳过迁移，从全新配置开始"
        case .backupAndReset:
            return "备份并重置"
        case .resetCredentials:
            return "清除密码并继续"
        }
    }
}
