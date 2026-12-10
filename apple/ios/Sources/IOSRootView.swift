import SwiftUI

public struct IOSRootView: View {
    @Bindable var store: AppStore

    @State private var selectedTab: IOSTab = .home
    @State private var showOpenConnectSheet = false
    @State private var inspectingTailscale: TailscaleRuntimeSnapshot?
    @State private var actionError: String?
    @State private var remoteDNSServerDraft = ""
    @State private var remoteDNSPathDraft = ""
    @State private var settingsError: String?
    @State private var settingsNotice: String?

    enum IOSTab: Hashable {
        case home
        case config
        case diagnostics
        case settings
    }

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            IOSHomeTabView(
                store: store,
                showOpenConnectSheet: $showOpenConnectSheet,
                inspectingTailscale: $inspectingTailscale,
                actionError: $actionError
            )
            .tabItem {
                Label("连接", systemImage: "dial.high.fill")
            }
            .tag(IOSTab.home)

            IOSConfigView(store: store)
                .tabItem {
                    Label("配置", systemImage: "slider.horizontal.3")
                }
                .tag(IOSTab.config)

            IOSDiagnosticsTabView(store: store)
                .tabItem {
                    Label("诊断", systemImage: "stethoscope")
                }
                .tag(IOSTab.diagnostics)

            settingsTab
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
                .tag(IOSTab.settings)
        }
        .onAppear {
            if store.activeOpenConnectChallenge != nil {
                showOpenConnectSheet = true
            }
        }
        .onChange(of: selectedTab) { _, _ in
            actionError = nil
            settingsNotice = nil
        }
        .onChange(of: store.activeOpenConnectChallenge?.challenge.id) { oldID, newID in
            if let newID, !newID.isEmpty, newID != oldID {
                showOpenConnectSheet = true
            } else if newID == nil {
                showOpenConnectSheet = false
            }
        }
        .sheet(isPresented: $showOpenConnectSheet) {
            if let challenge = store.activeOpenConnectChallenge {
                OpenConnectAuthSheet(
                    endpointTag: challenge.endpointTag,
                    challenge: challenge.challenge,
                    onSubmitForm: { values in
                        try await store.submitOpenConnectForm(
                            endpointTag: challenge.endpointTag,
                            challengeID: challenge.challenge.id,
                            values: values
                        )
                    },
                    onSubmitBrowserAuth: { finalURL, cookies, headers in
                        try await store.submitOpenConnectBrowserResult(
                            endpointTag: challenge.endpointTag,
                            challengeID: challenge.challenge.id,
                            finalURL: finalURL,
                            cookies: cookies,
                            headers: headers
                        )
                    },
                    onCancel: {
                        try await store.cancelOpenConnectAuth(
                            endpointTag: challenge.endpointTag,
                            challengeID: challenge.challenge.id
                        )
                    }
                )
            }
        }
        .sheet(item: $inspectingTailscale) { snapshot in
            TailscaleStatusSheet(
                initialSnapshot: snapshot,
                liveSnapshot: {
                    store.tailscaleEndpoints.first(where: { $0.endpointTag == snapshot.endpointTag })
                },
                onSelectExitNode: { stableID in
                    try await store.setTailscaleExitNode(endpointTag: snapshot.endpointTag, stableID: stableID)
                },
                onLogout: {
                    try await store.tailscaleLogout(endpointTag: snapshot.endpointTag)
                }
            )
        }
    }

    // MARK: - 4. Settings Tab

    private var settingsTab: some View {
        NavigationStack {
            Form {
                Section("网络与 DNS") {
                    Picker("IPv6 策略", selection: Binding(
                        get: { store.library.settings.ipv6Mode ?? "auto" },
                        set: { next in
                            settingsError = nil
                            settingsNotice = nil
                            do {
                                try store.updateSettings { $0.ipv6Mode = next }
                            } catch {
                                settingsError = error.localizedDescription
                            }
                        }
                    )) {
                        Text("自动 (auto)").tag("auto")
                        Text("优先 IPv4 (prefer_ipv4)").tag("prefer_ipv4")
                        Text("仅 IPv4 (ipv4_only)").tag("ipv4_only")
                    }

                    TextField("远端 DoH 服务器", text: $remoteDNSServerDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { saveDNSSettings() }

                    TextField("DoH 路径", text: $remoteDNSPathDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { saveDNSSettings() }

                    Button("保存 DNS 设置") {
                        saveDNSSettings()
                    }
                }

                if let settingsError {
                    Section {
                        Text(settingsError)
                            .foregroundStyle(XDialTheme.failed)
                            .font(.callout)
                    }
                } else if let settingsNotice {
                    Section {
                        Text(settingsNotice)
                            .foregroundStyle(XDialTheme.connected)
                            .font(.callout)
                    }
                }

                Section("应用与扩展信息") {
                    LabeledContent("应用版本", value: BuildIdentity.versionDisplayString)
                    LabeledContent("Bundle ID", value: BuildIdentity.appBundleID)
                    LabeledContent("Tunnel ID", value: BuildIdentity.tunnelBundleID)
                    if let groupID = BuildIdentity.appGroupID {
                        LabeledContent("App Group", value: groupID)
                    }
                    LabeledContent("核心引擎", value: "sing-box + libbox")
                    LabeledContent("Schema 版本", value: "v\(XDialConstants.currentSchemaVersion)")
                }
            }
            .navigationTitle("设置")
            .onAppear {
                syncDNSDrafts()
            }
            .onChange(of: store.library.settings.remoteDNSServer) { _, newValue in
                remoteDNSServerDraft = newValue ?? "1.1.1.1"
            }
            .onChange(of: store.library.settings.remoteDNSPath) { _, newValue in
                remoteDNSPathDraft = newValue ?? "/dns-query"
            }
        }
    }

    // MARK: - DNS Actions

    private func syncDNSDrafts() {
        remoteDNSServerDraft = store.library.settings.remoteDNSServer ?? "1.1.1.1"
        remoteDNSPathDraft = store.library.settings.remoteDNSPath ?? "/dns-query"
    }

    private func saveDNSSettings() {
        settingsError = nil
        settingsNotice = nil
        let server = remoteDNSServerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = remoteDNSPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try store.updateSettings { settings in
                settings.remoteDNSServer = server.isEmpty ? nil : server
                settings.remoteDNSPath = path.isEmpty ? nil : path
            }
            settingsNotice = "DNS 设置已保存"
        } catch {
            settingsError = error.localizedDescription
        }
    }
}

// MARK: - 1. Home Tab

private struct IOSHomeTabView: View {
    let store: AppStore
    @Binding var showOpenConnectSheet: Bool
    @Binding var inspectingTailscale: TailscaleRuntimeSnapshot?
    @Binding var actionError: String?

    var body: some View {
        let targetNames = store.library.targetDisplayNameMap()
        let scenarioGroups = store.activeScenarioReferencedGroups
        return NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    heroConnectionCard

                    if store.connectionPhase.isConnected && store.hasPendingRuntimeChanges {
                        PendingRuntimeChangesBanner(compact: false, isApplying: store.isBusy) {
                            Task { await applyPendingChanges() }
                        }
                    }

                    if let err = actionError ?? store.lastError {
                        statusBanner(err, tint: XDialTheme.failed) {
                            actionError = nil
                            store.clearError()
                        }
                    } else if let notice = store.lastNotice {
                        statusBanner(notice, tint: XDialTheme.connected) {
                            store.clearNotice()
                        }
                    }

                    if let challenge = store.activeOpenConnectChallenge {
                        Button {
                            showOpenConnectSheet = true
                        } label: {
                            HStack {
                                Image(systemName: "key.fill")
                                    .foregroundStyle(XDialTheme.connecting)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("OpenConnect 需要认证")
                                        .font(.subheadline.weight(.semibold))
                                    Text(challenge.challenge.message.isEmpty ? challenge.endpointTag : challenge.challenge.message)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(.secondary)
                            }
                            .padding()
                            .background(XDialTheme.connecting.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    if !store.tailscaleEndpoints.isEmpty {
                        ForEach(store.tailscaleEndpoints) { ts in
                            Button {
                                inspectingTailscale = ts
                            } label: {
                                HStack {
                                    Image(systemName: "network.badge.shield.half.filled")
                                        .foregroundStyle(ts.authURL != nil ? XDialTheme.connecting : XDialTheme.connected)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Tailscale · \(targetNames[ts.endpointTag] ?? ts.endpointTag)")
                                            .font(.subheadline.weight(.semibold))
                                        Text(ts.authURL != nil ? "需要登录授权（点击查看链接或二维码）" : (ts.stateText.isEmpty ? ts.backendState : ts.stateText))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.secondary)
                                }
                                .padding()
                                .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("网络场景")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], spacing: 12) {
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
                    }

                    if !store.runtimeGroups.isEmpty || !scenarioGroups.isEmpty {
                        quickGroupsSection(targetNames: targetNames, scenarioGroups: scenarioGroups)
                    }
                }
                .padding()
            }
            .background(XDialTheme.windowCanvas)
            .navigationTitle("XDial")
        }
    }

    private var heroConnectionCard: some View {
        let phaseColor = XDialTheme.phaseColor(store.connectionPhase)
        return VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.activeScenario?.name ?? "默认直连")
                        .font(.title2.bold())
                    HStack(spacing: 6) {
                        Circle()
                            .fill(phaseColor)
                            .frame(width: 9, height: 9)
                        Text(store.connectionPhase.localizedLabel)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    Task { await togglePrimaryConnection() }
                } label: {
                    Text(store.connectionPhase.isActive ? "断开" : "连接")
                        .font(.headline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(store.connectionPhase.isActive ? XDialTheme.failed : XDialTheme.accent)
                .disabled(store.isBusy)
            }

            LiveTrafficRateBadge(store: store, compact: false, fillsLeadingWidth: true)
        }
        .padding(16)
        .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(phaseColor.opacity(store.connectionPhase.isActive ? 0.5 : 0.15), lineWidth: 1.5)
        )
    }

    private func quickGroupsSection(targetNames: [String: String], scenarioGroups: [XDialLineGroup]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("线路组")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !store.runtimeGroups.isEmpty {
                ForEach(store.runtimeGroups) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("\(targetNames[group.tag] ?? group.tag) (\(group.members.count))")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if store.connectionPhase.isConnected {
                                Button {
                                    Task { await triggerURLTest(groupTag: group.tag) }
                                } label: {
                                    Label("测速", systemImage: "bolt.horizontal")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }

                        let memberList = LazyVStack(spacing: 0) {
                            ForEach(group.members) { member in
                                Button {
                                    Task { await selectOutbound(groupTag: group.tag, outboundTag: member.tag) }
                                } label: {
                                    HStack {
                                        Image(systemName: group.selected == member.tag ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(group.selected == member.tag ? XDialTheme.accent : .secondary)
                                        Text(targetNames[member.tag] ?? member.tag)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        LineLatencyBadge(delayMS: member.urlTestDelayMS)
                                    }
                                    .padding(.vertical, 6)
                                }
                                .buttonStyle(.plain)
                                .disabled(!group.selectable)
                            }
                        }
                        if group.members.count > 8 {
                            ScrollView {
                                memberList
                            }
                            .frame(maxHeight: 240)
                        } else {
                            memberList
                        }
                    }
                    .padding(14)
                    .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            } else {
                ForEach(scenarioGroups) { group in
                    let members = store.library.effectiveGroupMembers(group)
                    let isSelector = group.mode == XDialConstants.groupModeSelector
                    let statusHint: String = {
                        if store.connectionPhase.isConnected {
                            return "同步中…"
                        }
                        if store.connectionPhase.isActive {
                            return store.connectionPhase.localizedLabel
                        }
                        return isSelector ? "手动选择 · 待连接可预设" : "自动测速 · 连接后可用"
                    }()
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("\(group.name) (\(members.count))")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(statusHint)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        if isSelector {
                            if members.isEmpty {
                                Text("暂无可用成员")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                let offlineList = LazyVStack(spacing: 0) {
                                    ForEach(members, id: \.self) { memberID in
                                        let isPicked = (group.selected ?? members.first) == memberID
                                        Button {
                                            Task { await selectOutbound(groupTag: group.id, outboundTag: memberID) }
                                        } label: {
                                            HStack {
                                                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                                                    .foregroundStyle(isPicked ? XDialTheme.accent : .secondary)
                                                Text(targetNames[memberID] ?? memberID)
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                Spacer()
                                                if group.selected == nil && memberID == members.first {
                                                    Text("默认")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            .padding(.vertical, 6)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                if members.count > 8 {
                                    ScrollView {
                                        offlineList
                                    }
                                    .frame(maxHeight: 240)
                                } else {
                                    offlineList
                                }
                            }
                        } else {
                            Text("\(group.mode) · \(members.count) 个成员")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                    .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }

    private func statusBanner(_ text: String, tint: Color, onDismiss: @escaping () -> Void) -> some View {
        HStack {
            Text(text)
                .font(.caption)
            Spacer()
            Button("关闭", action: onDismiss)
                .font(.caption.weight(.semibold))
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private func togglePrimaryConnection() async {
        actionError = nil
        do {
            try await store.toggleConnection()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func applyPendingChanges() async {
        actionError = nil
        do {
            try await store.applyPendingChanges()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func handleScenarioTap(_ scenario: XDialScenario, isSelected: Bool) async {
        let isAlreadyApplied = isSelected && (!store.connectionPhase.isConnected || store.appliedScenarioID == nil || store.appliedScenarioID == scenario.id)
        guard !isAlreadyApplied else { return }
        actionError = nil
        do {
            if store.connectionPhase.isActive {
                try await store.switchScenario(scenario.id)
            } else {
                try store.selectScenario(scenario.id)
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func selectOutbound(groupTag: String, outboundTag: String) async {
        actionError = nil
        do {
            try await store.selectOutbound(groupTag: groupTag, outboundTag: outboundTag)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func triggerURLTest(groupTag: String) async {
        actionError = nil
        do {
            try await store.triggerURLTest(groupTag: groupTag)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

private struct IOSDiagnosticsTabView: View {
    let store: AppStore

    var body: some View {
        NavigationStack {
            List {
                Section("路由与 DNS 归因分析 (Explain)") {
                    ExplainInspectorView(
                        scenarioName: store.activeScenario?.name ?? "默认",
                        onExplainAsync: { target in
                            try await store.explainAsync(target: target)
                        }
                    )
                    .padding(.vertical, 4)
                }

                IOSLogsSectionView(store: store)
            }
            .navigationTitle("诊断")
        }
    }
}

private struct IOSLogsSectionView: View {
    let store: AppStore

    var body: some View {
        Section {
            if store.logs.isEmpty {
                Text("暂无运行日志，连接隧道后自动接收实时日志。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(store.logs.suffix(120).reversed())) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(XDialTheme.formatLogTime(entry.timestamp))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(entry.message)
                            .font(.caption.monospaced())
                    }
                }
            }
        } header: {
            HStack {
                Text("运行日志")
                Spacer()
                Button("清空") { store.commandStreams.clearLogs() }
                    .font(.caption)
            }
        }
    }
}
