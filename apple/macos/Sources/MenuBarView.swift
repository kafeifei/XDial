import AppKit
import SwiftUI

public struct MenuBarView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    let onOpenWorkspace: () -> Void
    var onOpenOpenConnectAuth: (() -> Void)? = nil
    var onOpenTailscaleAuth: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @AppStorage("com.kafeifei.xdial.menubar.groupsExpanded") private var groupsExpanded = true
    @State private var isTestingGroup: String?
    @State private var localActionError: String?

    public init(
        store: AppStore,
        extensionInstaller: SystemExtensionInstaller,
        onOpenWorkspace: @escaping () -> Void,
        onOpenOpenConnectAuth: (() -> Void)? = nil,
        onOpenTailscaleAuth: ((String) -> Void)? = nil
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.onOpenWorkspace = onOpenWorkspace
        self.onOpenOpenConnectAuth = onOpenOpenConnectAuth
        self.onOpenTailscaleAuth = onOpenTailscaleAuth
    }

    public var body: some View {
        let targetNames = store.library.targetDisplayNameMap()
        let scenarioGroups = store.activeScenarioReferencedGroups
        return VStack(alignment: .leading, spacing: 12) {
            headerSection

            if let errorText = localActionError ?? store.runtimeLastError {
                bannerView(text: errorText, tint: XDialTheme.failed, systemImage: "exclamationmark.triangle.fill") {
                    localActionError = nil
                    store.clearError()
                }
            }

            MenuBarEndpointAuthBannersView(
                store: store,
                onOpenWorkspace: openWorkspaceAndDismiss,
                onOpenOpenConnectAuth: openOpenConnectAndDismiss,
                onOpenTailscaleAuth: openTailscaleAndDismiss
            )

            if store.connectionPhase.isConnected && store.hasPendingRuntimeChanges {
                PendingRuntimeChangesBanner(compact: true, isApplying: store.isBusy) {
                    Task { await applyPendingChanges() }
                }
            }

            if !AppInstallLocationHelper.isInApplicationsFolder() {
                interactivePromptButton(
                    title: "未在 /Applications 运行（点击迁移并激活扩展）",
                    systemImage: "exclamationmark.triangle",
                    tint: XDialTheme.connecting,
                    action: openWorkspaceAndDismiss
                )
            }

            Divider()

            scenariosSection(targetNames: targetNames)

            if !store.runtimeGroups.isEmpty || !scenarioGroups.isEmpty {
                Divider()
                groupsSection(targetNames: targetNames, scenarioGroups: scenarioGroups)
            }

            Divider()

            footerSection
        }
        .padding(14)
        .frame(width: 340)
        .xdialOpaquePopoverSurface()
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                            .fill(XDialTheme.phaseColor(store.connectionPhase))
                            .frame(width: 8, height: 8)
                        Text(store.connectionPhase.localizedLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Button {
                    Task { await togglePrimaryConnection() }
                } label: {
                    Text(store.connectionPhase.isActive ? "断开" : "连接")
                        .font(.callout.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(store.connectionPhase.isActive ? XDialTheme.failed : XDialTheme.accent)
                .disabled(store.isBusy)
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
                .frame(height: 210)
            }
        }
    }

    @ViewBuilder
    private func scenarioCards(targetNames: [String: String]) -> some View {
        ForEach(store.library.scenarios) { scenario in
            let isSelected = scenario.id == store.activeScenarioID
            ScenarioOrbCard(
                scenario: scenario,
                finalLineName: targetNames[scenario.finalLineID] ?? scenario.finalLineID,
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
        let needsGroupScroll: Bool = {
            if !store.runtimeGroups.isEmpty {
                return store.runtimeGroups.count > 1
            }
            return scenarioGroups.count > 2
        }()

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
                if needsGroupScroll {
                    ScrollView {
                        groupRowsContent(targetNames: targetNames, scenarioGroups: scenarioGroups)
                    }
                    .frame(height: 216)
                } else {
                    groupRowsContent(targetNames: targetNames, scenarioGroups: scenarioGroups)
                }
            }
        }
    }

    @ViewBuilder
    private func groupRowsContent(targetNames: [String: String], scenarioGroups: [XDialLineGroup]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !store.runtimeGroups.isEmpty {
                ForEach(store.runtimeGroups) { group in
                    runtimeGroupRow(group, targetNames: targetNames)
                }
            } else {
                ForEach(scenarioGroups) { group in
                    configuredGroupRow(group, targetNames: targetNames)
                }
            }
        }
    }

    private func runtimeGroupRow(_ group: RuntimeGroupSnapshot, targetNames: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(targetNames[group.tag] ?? group.tag) (\(group.members.count))")
                    .font(.caption.weight(.semibold))
                Text(group.type)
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
                    Text(targetNames[member.tag] ?? member.tag)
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

    private func configuredGroupRow(_ group: XDialLineGroup, targetNames: [String: String]) -> some View {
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
                    Text("模式：\(group.mode) · 当前：\(currentTarget.map { targetNames[$0] ?? $0 } ?? "自动")")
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
                Picker("预选节点", selection: Binding(
                    get: { currentTarget ?? "" },
                    set: { newMember in
                        guard !newMember.isEmpty else { return }
                        Task { await selectMember(groupTag: group.id, outboundTag: newMember) }
                    }
                )) {
                    if currentTarget == nil {
                        Text("自动（首个成员）").tag("")
                    }
                    ForEach(members, id: \.self) { memberID in
                        Text(targetNames[memberID] ?? memberID).tag(memberID)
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
                Button("检查系统扩展") {
                    extensionInstaller.activateExtension()
                }
                .buttonStyle(.link)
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
                    .lineLimit(2)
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

    private func openOpenConnectAndDismiss() {
        dismiss()
        (onOpenOpenConnectAuth ?? onOpenWorkspace)()
    }

    private func openTailscaleAndDismiss(_ tag: String) {
        dismiss()
        if let onOpenTailscaleAuth {
            onOpenTailscaleAuth(tag)
        } else {
            onOpenWorkspace()
        }
    }

    private func togglePrimaryConnection() async {
        localActionError = nil
        do {
            try await store.toggleConnection()
        } catch {
            localActionError = error.localizedDescription
        }
    }

    private func applyPendingChanges() async {
        localActionError = nil
        do {
            try await store.applyPendingChanges()
        } catch {
            localActionError = error.localizedDescription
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
            localActionError = error.localizedDescription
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
    let onOpenOpenConnectAuth: (() -> Void)?
    let onOpenTailscaleAuth: ((String) -> Void)?

    var body: some View {
        if let challenge = store.activeOpenConnectChallenge {
            MenuBarInteractivePromptButton(
                title: "OpenConnect 需要认证：\(challenge.challenge.message.isEmpty ? challenge.endpointTag : challenge.challenge.message)",
                systemImage: "key.fill",
                tint: XDialTheme.connecting,
                action: onOpenOpenConnectAuth ?? onOpenWorkspace
            )
        }
        if let tsAuth = store.activeTailscaleAuthURL {
            MenuBarInteractivePromptButton(
                title: "Tailscale 需要登录授权（\(tsAuth.endpointTag)）",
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
}
