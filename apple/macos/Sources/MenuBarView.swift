import AppKit
import SwiftUI

public struct MenuBarView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    let onOpenWorkspace: () -> Void

    @State private var groupsExpanded = true
    @State private var isTestingGroup: String?
    @State private var localActionError: String?

    public init(
        store: AppStore,
        extensionInstaller: SystemExtensionInstaller,
        onOpenWorkspace: @escaping () -> Void
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.onOpenWorkspace = onOpenWorkspace
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if let errorText = localActionError ?? store.lastError {
                bannerView(text: errorText, tint: XDialTheme.failed, systemImage: "exclamationmark.triangle.fill") {
                    localActionError = nil
                    store.clearError()
                }
            } else if let challenge = store.activeOpenConnectChallenge {
                interactivePromptButton(
                    title: "OpenConnect 需要认证：\(challenge.challenge.message.isEmpty ? challenge.endpointTag : challenge.challenge.message)",
                    systemImage: "key.fill",
                    tint: XDialTheme.connecting,
                    action: onOpenWorkspace
                )
            } else if let tsAuth = store.activeTailscaleAuthURL {
                interactivePromptButton(
                    title: "Tailscale 需要登录授权（\(tsAuth.endpointTag)）",
                    systemImage: "person.badge.key.fill",
                    tint: XDialTheme.connecting,
                    action: onOpenWorkspace
                )
            }

            Divider()

            scenariosSection

            if !store.runtimeGroups.isEmpty || !store.library.groups.isEmpty {
                Divider()
                groupsSection
            }

            Divider()

            footerSection
        }
        .padding(14)
        .frame(width: 340)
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

            if store.connectionPhase.isConnected || store.traffic.trafficAvailable {
                TrafficRateBadge(traffic: store.traffic, compact: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Scenarios

    private var scenariosSection: some View {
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

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(store.library.scenarios) { scenario in
                        let isSelected = scenario.id == store.activeScenarioID
                        ScenarioOrbCard(
                            scenario: scenario,
                            finalLineName: store.library.displayName(forTargetID: scenario.finalLineID),
                            isSelected: isSelected,
                            phase: store.connectionPhase
                        ) {
                            Task { await handleScenarioTap(scenario, isSelected: isSelected) }
                        }
                    }
                }
            }
            .frame(maxHeight: 210)
        }
    }

    // MARK: - Groups

    private var groupsSection: some View {
        DisclosureGroup(isExpanded: $groupsExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if !store.runtimeGroups.isEmpty {
                    ForEach(store.runtimeGroups) { group in
                        runtimeGroupRow(group)
                    }
                } else {
                    ForEach(store.library.groups) { group in
                        configuredGroupRow(group)
                    }
                }
            }
            .padding(.top, 6)
        } label: {
            Text("线路组与测速")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }

    private func runtimeGroupRow(_ group: RuntimeGroupSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(store.library.displayName(forTargetID: group.tag))
                    .font(.caption.weight(.semibold))
                Text(group.type)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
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

            VStack(spacing: 4) {
                ForEach(group.members.prefix(6)) { member in
                    Button {
                        Task { await selectMember(groupTag: group.tag, outboundTag: member.tag) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: group.selected == member.tag ? "checkmark.circle.fill" : "circle")
                                .font(.caption)
                                .foregroundStyle(group.selected == member.tag ? XDialTheme.accent : .secondary)
                            Text(store.library.displayName(forTargetID: member.tag))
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
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func configuredGroupRow(_ group: XDialLineGroup) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name)
                    .font(.caption.weight(.medium))
                Text("模式：\(group.mode) · 当前：\(store.library.displayName(forTargetID: group.selected ?? ""))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text("未连接")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(spacing: 6) {
            HStack {
                Button("打开配置与诊断…", action: onOpenWorkspace)
                    .buttonStyle(.link)
                Spacer()
                Button("检查系统扩展") {
                    extensionInstaller.activateExtension()
                }
                .buttonStyle(.link)
            }
            .font(.callout)

            HStack {
                Text("扩展：\(extensionInstaller.state.summaryLabel)")
                    .font(.caption2)
                    .foregroundStyle(extensionInstaller.needsApprovalHint ? XDialTheme.connecting : .secondary)
                    .lineLimit(1)
                Spacer()
                Button("退出") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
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
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func interactivePromptButton(title: String, systemImage: String, tint: Color, action: @escaping () -> Void) -> some View {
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
    }

    private func togglePrimaryConnection() async {
        localActionError = nil
        do {
            try await store.toggleConnection()
        } catch {
            localActionError = error.localizedDescription
        }
    }

    private func handleScenarioTap(_ scenario: XDialScenario, isSelected: Bool) async {
        localActionError = nil
        do {
            if isSelected && store.connectionPhase.isActive {
                await store.disconnect()
            } else if store.connectionPhase.isActive {
                try await store.switchScenario(scenario.id)
            } else {
                try await store.connect(scenarioID: scenario.id)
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
