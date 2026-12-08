import SwiftUI

public struct TVRootView: View {
    @Bindable var store: AppStore

    @State private var selectedTab: TVTab = .dashboard
    @State private var showOpenConnectSheet = false
    @State private var inspectingTailscale: TailscaleRuntimeSnapshot?

    @State private var sourcePendingDeletion: XDialSource?
    @State private var scenarioPendingDeletion: XDialScenario?
    @State private var editingScenario: XDialScenario?
    @State private var showNewScenarioSheet = false
    @State private var quickLinePreset: TVQuickLinePreset?

    @State private var actionError: String?

    enum TVTab: Hashable {
        case dashboard
        case subscriptions
        case diagnostics
    }

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            TVDashboardTabView(
                store: store,
                showOpenConnectSheet: $showOpenConnectSheet,
                inspectingTailscale: $inspectingTailscale,
                actionError: $actionError
            )
            .tabItem {
                Label("连接", systemImage: "dial.high.fill")
            }
            .tag(TVTab.dashboard)

            TVSubscriptionsTabView(
                store: store,
                inspectingTailscale: $inspectingTailscale,
                sourcePendingDeletion: $sourcePendingDeletion,
                scenarioPendingDeletion: $scenarioPendingDeletion,
                editingScenario: $editingScenario,
                showNewScenarioSheet: $showNewScenarioSheet,
                quickLinePreset: $quickLinePreset,
                actionError: $actionError
            )
            .tabItem {
                Label("订阅与配置", systemImage: "square.and.arrow.down")
            }
            .tag(TVTab.subscriptions)

            TVDiagnosticsTabView(
                store: store,
                actionError: $actionError
            )
            .tabItem {
                Label("诊断与设置", systemImage: "stethoscope")
            }
            .tag(TVTab.diagnostics)
        }
        .onChange(of: selectedTab) { _, _ in
            actionError = nil
        }
        .onChange(of: store.activeOpenConnectChallenge == nil) { _, isNil in
            if isNil {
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
        .sheet(item: $editingScenario) { scenario in
            TVScenarioEditorSheet(store: store, initialScenario: scenario)
        }
        .sheet(isPresented: $showNewScenarioSheet) {
            TVNewScenarioSheet(store: store)
        }
        .sheet(item: $quickLinePreset) { preset in
            TVNewLineSheet(store: store, preset: preset)
        }
        .alert(
            "确认删除来源？",
            isPresented: Binding(
                get: { sourcePendingDeletion != nil },
                set: { if !$0 { sourcePendingDeletion = nil } }
            ),
            presenting: sourcePendingDeletion
        ) { source in
            Button("删除", role: .destructive) {
                deleteSourceConfirmed(source)
                sourcePendingDeletion = nil
            }
            Button("取消", role: .cancel) {
                sourcePendingDeletion = nil
            }
        } message: { source in
            Text("将移除来源「\(source.name)」及其导入的线路、规则集与关联场景，引用了该来源的规则也会被清理。")
        }
        .alert("确认删除场景？", isPresented: Binding(
            get: { scenarioPendingDeletion != nil },
            set: { if !$0 { scenarioPendingDeletion = nil } }
        ), presenting: scenarioPendingDeletion) { scenario in
            Button("删除", role: .destructive) {
                deleteScenarioConfirmed(scenario)
                scenarioPendingDeletion = nil
            }
            Button("取消", role: .cancel) {
                scenarioPendingDeletion = nil
            }
        } message: { scenario in
            Text("确认删除场景「\(scenario.name)」？该操作不可撤销。")
        }
    }

    private func deleteSourceConfirmed(_ source: XDialSource) {
        actionError = nil
        do {
            try store.deleteSource(id: source.id, forceCascade: true)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func deleteScenarioConfirmed(_ scenario: XDialScenario) {
        actionError = nil
        do {
            try store.deleteScenario(id: scenario.id)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

// MARK: - Shared Banners

private struct TVSharedBannersView: View {
    let store: AppStore
    @Binding var actionError: String?

    var body: some View {
        if store.connectionPhase.isConnected && store.hasPendingRuntimeChanges {
            PendingRuntimeChangesBanner(compact: false, isApplying: store.isBusy) {
                Task { await applyPendingChanges() }
            }
            .focusSection()
        }

        if let err = actionError ?? store.lastError {
            HStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(XDialTheme.failed)
                Text(err)
                    .font(.callout)
                Spacer()
                Button("关闭") {
                    actionError = nil
                    store.clearError()
                }
                .buttonStyle(.bordered)
            }
            .padding(20)
            .background(XDialTheme.failed.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .focusSection()
        }

        if let notice = store.lastNotice {
            HStack(spacing: 16) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(XDialTheme.accent)
                Text(notice)
                    .font(.callout)
                Spacer()
                Button("关闭") {
                    store.clearNotice()
                }
                .buttonStyle(.bordered)
            }
            .padding(20)
            .background(XDialTheme.accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .focusSection()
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
}

// MARK: - 1. Dashboard Tab

private struct TVDashboardTabView: View {
    let store: AppStore
    @Binding var showOpenConnectSheet: Bool
    @Binding var inspectingTailscale: TailscaleRuntimeSnapshot?
    @Binding var actionError: String?

    var body: some View {
        let targetNames = store.library.targetDisplayNameMap()
        return ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                heroBanner

                TVSharedBannersView(store: store, actionError: $actionError)

                if let challenge = store.activeOpenConnectChallenge {
                    Button {
                        showOpenConnectSheet = true
                    } label: {
                        HStack(spacing: 16) {
                            Image(systemName: "key.fill")
                                .font(.title2)
                                .foregroundStyle(XDialTheme.connecting)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("OpenConnect 需要输入认证凭据")
                                    .font(.headline)
                                Text(challenge.challenge.message.isEmpty ? challenge.endpointTag : challenge.challenge.message)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("打开认证")
                                .font(.callout.weight(.semibold))
                        }
                        .padding(22)
                    }
                    .buttonStyle(.card)
                }

                if let tsAuth = store.tailscaleEndpoints.first(where: { $0.authURL != nil }) {
                    tailscaleLargeQRCodeCard(tsAuth)
                }

                // Scenarios Grid
                VStack(alignment: .leading, spacing: 18) {
                    Text("网络场景")
                        .font(.title3.weight(.semibold))

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 24)], spacing: 24) {
                        ForEach(store.library.scenarios) { scenario in
                            let isSelected = scenario.id == store.activeScenarioID
                            Button {
                                Task { await handleScenarioTap(scenario, isSelected: isSelected) }
                            } label: {
                                tvScenarioCardContent(
                                    scenario,
                                    isSelected: isSelected,
                                    finalLineName: targetNames[scenario.finalLineID] ?? scenario.finalLineID
                                )
                            }
                            .buttonStyle(.card)
                        }
                    }
                }
                .focusSection()

                // Groups & Latency
                if !store.runtimeGroups.isEmpty || !store.library.groups.isEmpty {
                    tvGroupsSection(targetNames: targetNames)
                        .focusSection()
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
        }
    }

    private var heroBanner: some View {
        let phaseColor = XDialTheme.phaseColor(store.connectionPhase)
        return HStack(spacing: 28) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(phaseColor)
                        .frame(width: 14, height: 14)
                    Text(store.connectionPhase.localizedLabel)
                        .font(.headline)
                        .foregroundStyle(phaseColor)
                }

                Text(store.activeScenario?.name ?? "默认直连")
                    .font(.largeTitle.bold())

                LiveTrafficRateBadge(
                    store: store,
                    compact: false,
                    emptyHint: "使用 Siri Remote 选中下方场景，再点击右侧「立即连接」；已连接时点击其他场景可热切换"
                )
            }

            Spacer()

            Button {
                Task { await togglePrimaryConnection() }
            } label: {
                Label(
                    store.connectionPhase.isActive ? "断开连接" : "立即连接",
                    systemImage: store.connectionPhase.isActive ? "stop.fill" : "play.fill"
                )
                .font(.headline)
                .padding(.horizontal, 26)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(store.connectionPhase.isActive ? XDialTheme.failed : XDialTheme.accent)
            .disabled(store.isBusy)
        }
        .padding(28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(phaseColor.opacity(0.45), lineWidth: 2)
        )
        .focusSection()
    }

    private func tvScenarioCardContent(_ scenario: XDialScenario, isSelected: Bool, finalLineName: String) -> some View {
        let activeColor = isSelected
            ? (store.connectionPhase.isActive ? XDialTheme.phaseColor(store.connectionPhase) : XDialTheme.accent)
            : Color.secondary
        return HStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(activeColor.opacity(isSelected ? 0.2 : 0.1))
                    .frame(width: 64, height: 64)
                Image(systemName: ScenarioIconCatalog.symbolName(for: scenario))
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(isSelected ? activeColor : .primary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(scenario.name)
                        .font(.title3.weight(.semibold))
                    if isSelected {
                        Text(store.connectionPhase.isConnected ? "运行中" : "当前")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(activeColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(activeColor)
                    }
                }
                Text("\(scenario.rules.filter(\.isEnabled).count) 条规则 · 兜底 \(finalLineName)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tailscaleLargeQRCodeCard(_ snapshot: TailscaleRuntimeSnapshot) -> some View {
        HStack(spacing: 32) {
            if let authURL = snapshot.authURL, let qrImage = XDialTheme.makeQRCodeImage(from: authURL) {
                qrImage
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 240, height: 240)
                    .padding(14)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 12) {
                Label("Tailscale 扫码登录授权", systemImage: "qrcode")
                    .font(.title2.bold())
                Text("请使用手机相机扫描左侧二维码完成设备授权（端点：\(snapshot.endpointTag)）。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let authURL = snapshot.authURL {
                    Text(authURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Button("查看 Tailscale 详情与 Exit Node") {
                    inspectingTailscale = snapshot
                }
                .buttonStyle(.bordered)
            }
            Spacer()
        }
        .padding(26)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .focusSection()
    }

    private func tvGroupsSection(targetNames: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("线路组选线与测速")
                .font(.title3.weight(.semibold))

            if !store.runtimeGroups.isEmpty {
                ForEach(store.runtimeGroups) { group in
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text(targetNames[group.tag] ?? group.tag)
                                .font(.headline)
                            Text(group.type)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if store.connectionPhase.isConnected {
                                Button {
                                    Task { await runURLTest(groupTag: group.tag) }
                                } label: {
                                    Label("一键测速", systemImage: "bolt.horizontal")
                                }
                                .buttonStyle(.bordered)
                            }
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 18)], spacing: 18) {
                            ForEach(group.members) { member in
                                Button {
                                    Task { await selectGroupMember(groupTag: group.tag, outboundTag: member.tag) }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: group.selected == member.tag ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(group.selected == member.tag ? XDialTheme.accent : .secondary)
                                        Text(targetNames[member.tag] ?? member.tag)
                                            .lineLimit(1)
                                        Spacer()
                                        LineLatencyBadge(delayMS: member.urlTestDelayMS)
                                    }
                                    .padding(18)
                                }
                                .buttonStyle(.card)
                                .disabled(!group.selectable)
                            }
                        }
                    }
                    .padding(22)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            } else {
                ForEach(store.library.groups) { group in
                    let members = store.library.effectiveGroupMembers(group)
                    let isSelector = group.mode == XDialConstants.groupModeSelector
                    let effectiveSelected = (group.selected?.isEmpty == false) ? group.selected : members.first

                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.name)
                                    .font(.headline)
                                Text("模式：\(group.mode) · 成员 \(members.count)")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(isSelector ? "可预设默认节点" : "连接后自动测速")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if isSelector {
                            if members.isEmpty {
                                Text("该线路组暂无可用成员")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            } else {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 18)], spacing: 18) {
                                    ForEach(members, id: \.self) { memberID in
                                        let isMemberSelected = effectiveSelected == memberID
                                        Button {
                                            Task { await selectGroupMember(groupTag: group.id, outboundTag: memberID) }
                                        } label: {
                                            HStack(spacing: 12) {
                                                Image(systemName: isMemberSelected ? "checkmark.circle.fill" : "circle")
                                                    .foregroundStyle(isMemberSelected ? XDialTheme.accent : .secondary)
                                                Text(targetNames[memberID] ?? memberID)
                                                    .lineLimit(1)
                                                Spacer()
                                            }
                                            .padding(18)
                                        }
                                        .buttonStyle(.card)
                                    }
                                }
                            }
                        } else if !members.isEmpty {
                            let previewNames = members.prefix(6).map { targetNames[$0] ?? $0 }
                            Text(previewNames.joined(separator: " · ") + (members.count > 6 ? " · 等 \(members.count) 个节点" : ""))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(22)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            }
        }
    }

    private func togglePrimaryConnection() async {
        actionError = nil
        do {
            try await store.toggleConnection()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func handleScenarioTap(_ scenario: XDialScenario, isSelected: Bool) async {
        actionError = nil
        guard !isSelected else { return }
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

    private func selectGroupMember(groupTag: String, outboundTag: String) async {
        actionError = nil
        do {
            try await store.selectOutbound(groupTag: groupTag, outboundTag: outboundTag)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func runURLTest(groupTag: String) async {
        actionError = nil
        do {
            try await store.triggerURLTest(groupTag: groupTag)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

// MARK: - 2. Subscriptions & Config Tab

private struct TVSubscriptionsTabView: View {
    let store: AppStore
    @Binding var inspectingTailscale: TailscaleRuntimeSnapshot?
    @Binding var sourcePendingDeletion: XDialSource?
    @Binding var scenarioPendingDeletion: XDialScenario?
    @Binding var editingScenario: XDialScenario?
    @Binding var showNewScenarioSheet: Bool
    @Binding var quickLinePreset: TVQuickLinePreset?
    @Binding var actionError: String?

    @State private var importMode: TVSubscriptionImportMode = .url
    @State private var subscriptionName = ""
    @State private var subscriptionURL = ""
    @State private var subscriptionText = ""
    @State private var importLinesOnly = false
    @State private var activateAfterImport = true

    enum TVSubscriptionImportMode: String, CaseIterable, Identifiable {
        case url = "远程订阅链接"
        case text = "粘贴节点 / 配置文本"

        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                TVSharedBannersView(store: store, actionError: $actionError)

                importSubscriptionCard
                    .focusSection()

                sourcesSection
                    .focusSection()

                scenariosManagementSection
                    .focusSection()

                quickEndpointsAndLinesSection
                    .focusSection()

                if !store.tailscaleEndpoints.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Tailscale 运行端点")
                            .font(.title3.weight(.semibold))
                        ForEach(store.tailscaleEndpoints) { ts in
                            Button {
                                inspectingTailscale = ts
                            } label: {
                                HStack {
                                    Text(ts.endpointTag)
                                    Spacer()
                                    Text(ts.stateText.isEmpty ? ts.backendState : ts.stateText)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(18)
                            }
                            .buttonStyle(.card)
                        }
                    }
                    .focusSection()
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
        }
    }

    private var importSubscriptionCard: some View {
        let trimmedPayload = (importMode == .url ? subscriptionURL : subscriptionText)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("导入订阅与配置")
                    .font(.title3.weight(.semibold))
                Spacer()
                Picker("导入方式", selection: $importMode) {
                    ForEach(TVSubscriptionImportMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
            }

            TextField("来源名称（例如 公司 / 机场，留空自动命名）", text: $subscriptionName)

            if importMode == .url {
                TextField("订阅 URL（https://...）", text: $subscriptionURL)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            } else {
                TextField(
                    "粘贴节点 URI / Base64 / Clash YAML / Surge 配置（支持 iPhone 连续互通键盘）",
                    text: $subscriptionText,
                    axis: .vertical
                )
                .lineLimit(3...6)
                .autocorrectionDisabled()
            }

            HStack(spacing: 28) {
                Toggle("仅导入节点 (linesOnly)", isOn: $importLinesOnly)
                Toggle("导入后设为当前场景", isOn: $activateAfterImport)
                Spacer()
                Button(store.isBusy ? "导入中..." : "导入") {
                    Task { await importSubscription() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isBusy || trimmedPayload.isEmpty)
            }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var sourcesSection: some View {
        let lineCountBySourceID = store.library.lines.reduce(into: [String: Int]()) { acc, line in
            if let sid = line.sourceID, !sid.isEmpty {
                acc[sid, default: 0] += 1
            }
        }
        return VStack(alignment: .leading, spacing: 14) {
            Text("已导入来源 (\(store.library.sources.count)) · 线路 (\(store.library.lines.count))")
                .font(.title3.weight(.semibold))

            if store.library.sources.isEmpty {
                Text("暂无外部订阅来源，请使用上方输入框或 iPhone 连续互通键盘导入订阅地址或配置文本。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.library.sources) { source in
                    let lineCount = lineCountBySourceID[source.id] ?? 0
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 16) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 10) {
                                    Text(source.name)
                                        .font(.headline)
                                    Text(source.kind)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(XDialTheme.accent.opacity(0.14), in: Capsule())
                                        .foregroundStyle(XDialTheme.accent)
                                    Text("\(lineCount) 条线路")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                if let url = source.url, !url.isEmpty {
                                    Text(url)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                if let updatedAt = source.updatedAt, updatedAt > 0 {
                                    let updatedDate = Date(timeIntervalSince1970: TimeInterval(updatedAt))
                                    Text("更新于 \(updatedDate.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            HStack(spacing: 12) {
                                if let url = source.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Button("刷新") {
                                        Task { await refreshSource(source) }
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(store.isBusy)
                                }

                                Button("删除", role: .destructive) {
                                    sourcePendingDeletion = source
                                }
                                .buttonStyle(.bordered)
                                .disabled(store.isBusy)
                            }
                        }

                        if let warnings = source.importWarnings, !warnings.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(warnings, id: \.self) { warning in
                                    Label(warning, systemImage: "exclamationmark.triangle")
                                        .font(.caption)
                                        .foregroundStyle(XDialTheme.connecting)
                                }
                            }
                        }
                    }
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
    }

    private var scenariosManagementSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("场景与默认出口管理 (\(store.library.scenarios.count))")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    showNewScenarioSheet = true
                } label: {
                    Label("新建场景", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }

            ForEach(store.library.scenarios) { scenario in
                let isActive = scenario.id == store.activeScenarioID
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(scenario.name)
                                .font(.headline)
                            if isActive {
                                Text("当前场景")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(XDialTheme.accent.opacity(0.16), in: Capsule())
                                    .foregroundStyle(XDialTheme.accent)
                            }
                        }
                        Text("兜底出口：\(store.library.displayName(forTargetID: scenario.finalLineID)) · \(scenario.rules.count) 条规则")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !isActive {
                        Button("设为当前") {
                            actionError = nil
                            do {
                                try store.selectScenario(scenario.id)
                            } catch {
                                actionError = error.localizedDescription
                            }
                        }
                        .buttonStyle(.bordered)
                    }

                    Button("编辑出口与规则") {
                        editingScenario = scenario
                    }
                    .buttonStyle(.bordered)

                    if store.library.scenarios.count > 1 {
                        Button("删除", role: .destructive) {
                            scenarioPendingDeletion = scenario
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(18)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var quickEndpointsAndLinesSection: some View {
        let manualOrEndpointLines = store.library.lines.filter { ($0.sourceID ?? "").isEmpty || $0.isEndpoint }
        let subscriptionLineCount = store.library.lines.count - manualOrEndpointLines.count

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Text("快速添加端点与线路")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    quickLinePreset = .tailscale
                } label: {
                    Label("添加 Tailscale", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    quickLinePreset = .openconnect
                } label: {
                    Label("添加 OpenConnect / 代理", systemImage: "plus.circle")
                }
                .buttonStyle(.bordered)
            }

            if manualOrEndpointLines.isEmpty {
                Text("暂无手动或端点线路；可直接添加 Tailscale 后在电视扫码加入 Tailnet，或手动添加 OpenConnect / 代理节点。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(manualOrEndpointLines) { line in
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(line.name)
                                .font(.headline)
                            Text(lineSubtitle(for: line))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if (line.sourceID ?? "").isEmpty {
                            Button("删除", role: .destructive) {
                                actionError = nil
                                do {
                                    try store.deleteLine(id: line.id)
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }

            if subscriptionLineCount > 0 {
                Text("另有 \(subscriptionLineCount) 条来自外部订阅的线路（可在上方「已导入来源」刷新或删除）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func importSubscription() async {
        actionError = nil
        let cleanPayload = (importMode == .url ? subscriptionURL : subscriptionText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPayload.isEmpty else { return }

        let customName = subscriptionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if !customName.isEmpty {
            resolvedName = customName
        } else if importMode == .url, let host = URL(string: cleanPayload)?.host, !host.isEmpty {
            resolvedName = host
        } else {
            resolvedName = "导入订阅 \(store.library.sources.count + 1)"
        }

        let previousScenarioCount = store.library.scenarios.count
        let onlyHadDefaultDirect = previousScenarioCount == 1
            && store.library.scenarios.first?.id == "default"
            && store.library.scenarios.first?.rules.isEmpty == true
            && store.library.scenarios.first?.finalLineID == XDialConstants.lineDirect

        do {
            let importedSourceID: String
            if importMode == .url {
                let result = try await store.importSubscription(
                    fromURL: cleanPayload,
                    name: resolvedName,
                    linesOnly: importLinesOnly
                )
                importedSourceID = result.source.id
            } else {
                let source = try await store.importSubscriptionAsync(
                    content: Data(cleanPayload.utf8),
                    name: resolvedName,
                    sourceURL: nil,
                    linesOnly: importLinesOnly
                )
                importedSourceID = source.id
            }

            if activateAfterImport {
                try applyPostImportActivation(sourceID: importedSourceID, onlyHadDefaultDirect: onlyHadDefaultDirect)
            }

            subscriptionName = ""
            if importMode == .url {
                subscriptionURL = ""
            } else {
                subscriptionText = ""
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func applyPostImportActivation(
        sourceID: String,
        onlyHadDefaultDirect: Bool
    ) throws {
        if let importedScenario = store.library.scenarios.first(where: { $0.id == "\(sourceID)-scenario" }) {
            try store.selectScenario(importedScenario.id)
            return
        }

        let sourceGroups = store.library.groups.filter { $0.followSourceID == sourceID }
        let sourceLines = store.library.lines.filter { $0.sourceID == sourceID }
        let preferredTargetID = (
            sourceGroups.first(where: { $0.mode == XDialConstants.groupModeSelector })
                ?? sourceGroups.first
        )?.id ?? sourceLines.first?.id

        guard let targetID = preferredTargetID,
              onlyHadDefaultDirect,
              var defaultScenario = store.library.scenarios.first(where: { $0.id == "default" }) else {
            return
        }

        defaultScenario.finalLineID = targetID
        try store.upsertScenario(defaultScenario)
        try store.selectScenario(defaultScenario.id)
    }

    private func refreshSource(_ source: XDialSource) async {
        actionError = nil
        do {
            _ = try await store.refreshSubscription(sourceID: source.id)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func lineSubtitle(for line: XDialLine) -> String {
        if line.type == XDialConstants.lineTypeTailscale {
            var details = ["tailscale"]
            if let hostname = line.tailscale?.hostname, !hostname.isEmpty {
                details.append("主机名 \(hostname)")
            }
            if let controlURL = line.tailscale?.controlURL, !controlURL.isEmpty {
                details.append(controlURL)
            }
            return details.joined(separator: " · ")
        }
        if let server = line.server, !server.isEmpty {
            if let port = line.serverPort, port > 0 {
                return "\(line.type) · \(server):\(port)"
            }
            return "\(line.type) · \(server)"
        }
        return line.type
    }
}

// MARK: - 3. Diagnostics & Settings Tab

private struct TVDiagnosticsTabView: View {
    let store: AppStore
    @Binding var actionError: String?

    @State private var remoteDNSServer = "1.1.1.1"
    @State private var remoteDNSPath = "/dns-query"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                TVSharedBannersView(store: store, actionError: $actionError)

                VStack(alignment: .leading, spacing: 14) {
                    Text("路由与 DNS 归因分析 (Explain)")
                        .font(.title3.weight(.semibold))
                    ExplainInspectorView(
                        scenarioName: store.activeScenario?.name ?? "默认",
                        onExplainAsync: { target in
                            try await store.explainAsync(target: target)
                        }
                    )
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .focusSection()

                VStack(alignment: .leading, spacing: 16) {
                    Text("网络与远端 DNS 设置")
                        .font(.title3.weight(.semibold))

                    HStack(spacing: 20) {
                        Text("IPv6 策略")
                            .font(.headline)
                        Spacer()
                        Picker("IPv6 策略", selection: Binding(
                            get: { store.library.settings.ipv6Mode ?? "auto" },
                            set: { next in
                                actionError = nil
                                do {
                                    try store.updateSettings { $0.ipv6Mode = next }
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                        )) {
                            Text("自动 (auto)").tag("auto")
                            Text("优先 IPv4").tag("prefer_ipv4")
                            Text("仅 IPv4").tag("ipv4_only")
                        }
                    }

                    Divider()

                    Text("远端加密 DNS (DoH)")
                        .font(.headline)

                    VStack(alignment: .leading, spacing: 14) {
                        TextField("远端加密 DNS 服务器（如 1.1.1.1 或 dns.google）", text: $remoteDNSServer)
                            .autocorrectionDisabled()
                        TextField("DoH 路径（如 /dns-query）", text: $remoteDNSPath)
                            .autocorrectionDisabled()
                        HStack {
                            Spacer()
                            Button("保存 DNS") {
                                saveRemoteDNSSettings()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }

                    Divider()

                    HStack {
                        Text("应用版本").foregroundStyle(.secondary)
                        Spacer()
                        Text(BuildIdentity.versionDisplayString)
                    }
                    HStack {
                        Text("Bundle ID").foregroundStyle(.secondary)
                        Spacer()
                        Text(BuildIdentity.appBundleID)
                    }
                    HStack {
                        Text("Tunnel ID").foregroundStyle(.secondary)
                        Spacer()
                        Text(BuildIdentity.tunnelBundleID)
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .focusSection()

                TVLiveLogsCard(store: store)
                    .focusSection()
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
            .onAppear {
                syncDNSFieldsFromStore()
            }
            .onChange(of: store.library.settings.remoteDNSServer) { _, _ in
                syncDNSFieldsFromStore()
            }
            .onChange(of: store.library.settings.remoteDNSPath) { _, _ in
                syncDNSFieldsFromStore()
            }
        }
    }

    private func syncDNSFieldsFromStore() {
        let server = (store.library.settings.remoteDNSServer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let path = (store.library.settings.remoteDNSPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        remoteDNSServer = server.isEmpty ? "1.1.1.1" : server
        remoteDNSPath = path.isEmpty ? "/dns-query" : path
    }

    private func saveRemoteDNSSettings() {
        actionError = nil
        let rawServer = remoteDNSServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPath = remoteDNSPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedServer = rawServer.isEmpty ? "1.1.1.1" : rawServer
        let normalizedPath: String
        if rawPath.isEmpty {
            normalizedPath = "/dns-query"
        } else if rawPath.hasPrefix("/") {
            normalizedPath = rawPath
        } else {
            normalizedPath = "/" + rawPath
        }

        do {
            try store.updateSettings { settings in
                settings.remoteDNSServer = normalizedServer
                settings.remoteDNSPath = normalizedPath
            }
            remoteDNSServer = normalizedServer
            remoteDNSPath = normalizedPath
        } catch {
            actionError = error.localizedDescription
        }
    }
}

// MARK: - Supporting tvOS Sheets & Pickers

private enum TVQuickLinePreset: String, Identifiable {
    case tailscale
    case openconnect

    var id: String { rawValue }
}

@ViewBuilder
private func tvTargetPickerOptions(for library: XDialLibrary) -> some View {
    Text("直连 (direct)").tag(XDialConstants.lineDirect)
    Text("阻断 (block)").tag(XDialConstants.lineBlock)
    ForEach(library.groups) { group in
        Text("线路组：\(group.name)").tag(group.id)
    }
    ForEach(library.lines) { line in
        Text("线路：\(line.name)").tag(line.id)
    }
}

private struct TVNewScenarioSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var finalLineID = XDialConstants.lineDirect
    @State private var setAsActive = true
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("新建网络场景") {
                    TextField("场景名称（例如 公司内网 / 客厅默认）", text: $name)
                    Picker("兜底出口 (finalLineID)", selection: $finalLineID) {
                        tvTargetPickerOptions(for: store.library)
                    }
                    Toggle("创建后设为当前场景", isOn: $setAsActive)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .navigationTitle("新建场景")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") { createScenario() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func createScenario() {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            errorMessage = "请输入场景名称"
            return
        }
        let scenario = XDialScenario(
            id: "sc-\(UUID().uuidString.prefix(6).lowercased())",
            name: cleanName,
            icon: nil,
            finalLineID: finalLineID
        )
        do {
            try store.upsertScenario(scenario)
            if setAsActive {
                try store.selectScenario(scenario.id)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct TVLiveLogsCard: View {
    let store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("实时运行日志")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("清空") {
                    store.commandStreams.clearLogs()
                }
                .buttonStyle(.bordered)
            }
            if store.logs.isEmpty {
                Text("暂无运行日志")
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(store.logs.suffix(40).reversed())) { entry in
                        TVLogRowView(text: "[\(XDialTheme.formatLogTime(entry.timestamp))] \(entry.message)")
                    }
                }
            }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct TVLogRowView: View {
    let text: String
    @FocusState private var isFocused: Bool

    var body: some View {
        Text(text)
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isFocused ? Color.white.opacity(0.14) : Color.clear)
            )
            .focusable()
            .focused($isFocused)
    }
}

private struct TVScenarioEditorSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var scenario: XDialScenario
    @State private var newRuleSetID = ""
    @State private var newRuleTargetID = XDialConstants.lineDirect
    @State private var showDeleteConfirm = false
    @State private var errorMessage: String?

    init(store: AppStore, initialScenario: XDialScenario) {
        self.store = store
        self._scenario = State(initialValue: initialScenario)
    }

    var body: some View {
        let ruleSetNames = store.library.ruleSetNameMap()
        let targetNames = store.library.targetDisplayNameMap()
        return NavigationStack {
            Form {
                Section("基本信息与兜底出口") {
                    TextField("场景名称", text: $scenario.name)
                    Picker("兜底出口 (finalLineID)", selection: $scenario.finalLineID) {
                        tvTargetPickerOptions(for: store.library)
                    }
                    Button("保存场景设置") {
                        saveScenario(dismissAfter: false)
                    }
                }

                Section("分流规则 (\(scenario.rules.count))") {
                    if scenario.rules.isEmpty {
                        Text("暂无分流规则，所有流量将走上方设定的兜底出口。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(scenario.rules) { rule in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ruleSetNames[rule.ruleSetID] ?? rule.ruleSetID)
                                    Text("→ \(targetNames[rule.lineID] ?? rule.lineID)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("移除", role: .destructive) {
                                    removeRule(id: rule.id)
                                }
                            }
                        }
                    }

                    if !store.library.ruleSets.isEmpty {
                        Picker("规则集", selection: $newRuleSetID) {
                            ForEach(store.library.ruleSets) { rs in
                                Text(rs.name).tag(rs.id)
                            }
                        }
                        Picker("目标出口", selection: $newRuleTargetID) {
                            tvTargetPickerOptions(for: store.library)
                        }
                        Button("添加规则") {
                            addRule()
                        }
                    } else {
                        Text("暂无可用规则集；可通过导入包含规则集的订阅来生成规则集。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if store.library.scenarios.count > 1 {
                    Section {
                        Button("删除此场景", role: .destructive) {
                            showDeleteConfirm = true
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .navigationTitle(scenario.name.isEmpty ? "编辑场景" : scenario.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saveScenario(dismissAfter: true)
                    }
                }
            }
            .onAppear {
                if newRuleSetID.isEmpty {
                    newRuleSetID = store.library.ruleSets.first?.id ?? ""
                }
            }
            .alert("确认删除场景？", isPresented: $showDeleteConfirm) {
                Button("删除", role: .destructive) {
                    do {
                        try store.deleteScenario(id: scenario.id)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("确认删除场景「\(scenario.name)」？")
            }
        }
    }

    private func addRule() {
        let rsID = newRuleSetID.isEmpty ? (store.library.ruleSets.first?.id ?? "") : newRuleSetID
        guard !rsID.isEmpty else { return }
        var candidate = scenario
        candidate.rules.append(XDialScenarioRule(ruleSetID: rsID, lineID: newRuleTargetID, enabled: true))
        persistCandidate(candidate, dismissAfter: false)
    }

    private func removeRule(id: String) {
        guard let index = scenario.rules.firstIndex(where: { $0.id == id }) else { return }
        var candidate = scenario
        candidate.rules.remove(at: index)
        persistCandidate(candidate, dismissAfter: false)
    }

    private func saveScenario(dismissAfter: Bool) {
        var candidate = scenario
        candidate.name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.name.isEmpty else {
            errorMessage = "场景名称不能为空"
            return
        }
        persistCandidate(candidate, dismissAfter: dismissAfter)
    }

    private func persistCandidate(_ candidate: XDialScenario, dismissAfter: Bool) {
        errorMessage = nil
        do {
            try store.upsertScenario(candidate)
            scenario = candidate
            if dismissAfter {
                dismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct TVNewLineSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var lineType: String
    @State private var server = ""
    @State private var portText = "443"
    @State private var username = ""
    @State private var secret = ""
    @State private var ssMethod = "aes-256-gcm"
    @State private var tlsEnabled: Bool
    @State private var tailscaleHostname = ""
    @State private var tailscaleControlURL = ""
    @State private var tailscaleAcceptRoutes = true
    @State private var setAsCurrentScenarioFinal = true
    @State private var savedLineID: String?
    @State private var errorMessage: String?

    init(store: AppStore, preset: TVQuickLinePreset) {
        self.store = store
        switch preset {
        case .tailscale:
            self._name = State(initialValue: "Tailscale")
            self._lineType = State(initialValue: XDialConstants.lineTypeTailscale)
            self._tlsEnabled = State(initialValue: false)
        case .openconnect:
            self._name = State(initialValue: "")
            self._lineType = State(initialValue: XDialConstants.lineTypeOpenConnect)
            self._tlsEnabled = State(initialValue: true)
        }
    }

    private var isTailscale: Bool {
        lineType == XDialConstants.lineTypeTailscale
    }

    private var isOpenConnect: Bool {
        lineType == XDialConstants.lineTypeOpenConnect
    }

    private var isUUIDProtocol: Bool {
        lineType == XDialConstants.lineTypeVLESS
            || lineType == XDialConstants.lineTypeVMess
            || lineType == XDialConstants.lineTypeTUIC
    }

    private var supportsOptionalTLS: Bool {
        !isTailscale && !isOpenConnect && lineType != XDialConstants.lineTypeShadowsocks
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("线路类型与名称") {
                    Picker("线路类型", selection: $lineType) {
                        Text("Tailscale").tag(XDialConstants.lineTypeTailscale)
                        Text("OpenConnect / AnyConnect").tag(XDialConstants.lineTypeOpenConnect)
                        Text("VLESS").tag(XDialConstants.lineTypeVLESS)
                        Text("Trojan").tag(XDialConstants.lineTypeTrojan)
                        Text("Shadowsocks").tag(XDialConstants.lineTypeShadowsocks)
                        Text("VMess").tag(XDialConstants.lineTypeVMess)
                        Text("Hysteria2").tag(XDialConstants.lineTypeHysteria2)
                        Text("TUIC").tag(XDialConstants.lineTypeTUIC)
                        Text("AnyTLS").tag(XDialConstants.lineTypeAnyTLS)
                        Text("SOCKS5").tag(XDialConstants.lineTypeSOCKS)
                        Text("HTTP").tag(XDialConstants.lineTypeHTTP)
                    }
                    TextField("线路名称", text: $name)
                }

                if isTailscale {
                    Section("Tailscale 配置") {
                        TextField("主机名（可选，如 apple-tv）", text: $tailscaleHostname)
                            .autocorrectionDisabled()
                        TextField("Control URL（可选，留空用官方）", text: $tailscaleControlURL)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        SecureField("Auth Key（可选，留空则在电视扫码登录）", text: $secret)
                        Toggle("接受子网路由 (accept_routes)", isOn: $tailscaleAcceptRoutes)
                    }
                } else {
                    Section("服务器与认证") {
                        TextField("服务器地址（域名或 IP）", text: $server)
                            .autocorrectionDisabled()
                        TextField("端口（默认 443）", text: $portText)
                            .keyboardType(.numberPad)

                        if lineType == XDialConstants.lineTypeShadowsocks {
                            Picker("加密方式", selection: $ssMethod) {
                                Text("aes-256-gcm").tag("aes-256-gcm")
                                Text("aes-128-gcm").tag("aes-128-gcm")
                                Text("chacha20-ietf-poly1305").tag("chacha20-ietf-poly1305")
                                Text("2022-blake3-aes-128-gcm").tag("2022-blake3-aes-128-gcm")
                                Text("2022-blake3-aes-256-gcm").tag("2022-blake3-aes-256-gcm")
                            }
                        }

                        if isOpenConnect || lineType == XDialConstants.lineTypeSOCKS || lineType == XDialConstants.lineTypeHTTP {
                            TextField("用户名（可选）", text: $username)
                                .autocorrectionDisabled()
                        }

                        if isUUIDProtocol {
                            TextField("UUID", text: $secret)
                                .autocorrectionDisabled()
                        } else {
                            SecureField(isOpenConnect ? "密码（可选）" : "密码", text: $secret)
                        }

                        if supportsOptionalTLS {
                            Toggle("启用 TLS", isOn: $tlsEnabled)
                        }
                    }
                }

                Section {
                    Toggle("保存后设为当前场景兜底出口", isOn: $setAsCurrentScenarioFinal)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .navigationTitle(isTailscale ? "添加 Tailscale" : "添加线路")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveLine() }
                }
            }
            .onChange(of: lineType) { _, nextType in
                switch nextType {
                case XDialConstants.lineTypeSOCKS, XDialConstants.lineTypeHTTP, XDialConstants.lineTypeShadowsocks:
                    tlsEnabled = false
                default:
                    tlsEnabled = true
                }
                if nextType == XDialConstants.lineTypeTailscale && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    name = "Tailscale"
                }
            }
        }
    }

    private func saveLine() {
        errorMessage = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            errorMessage = "请输入线路名称"
            return
        }

        let lineID = savedLineID ?? "line-\(UUID().uuidString.prefix(6).lowercased())"
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)

        let parsedPort: UInt16?
        if isTailscale {
            parsedPort = nil
        } else {
            let cleanPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanPort.isEmpty {
                parsedPort = 443
            } else if let portValue = UInt16(cleanPort), portValue > 0 {
                parsedPort = portValue
            } else {
                errorMessage = "请输入有效的端口号 (1-65535)"
                return
            }
        }

        var line = XDialLine(
            id: lineID,
            name: cleanName,
            type: lineType,
            server: trimmedServer.isEmpty ? nil : trimmedServer,
            serverPort: parsedPort,
            username: trimmedUser.isEmpty ? nil : trimmedUser
        )

        var secretToSave: String?
        if isTailscale {
            let cleanHost = tailscaleHostname.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanControl = tailscaleControlURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let authRef = trimmedSecret.isEmpty ? nil : "line:\(lineID):ts-auth"
            line.tailscale = XDialTailscaleOptions(
                controlURL: cleanControl.isEmpty ? nil : cleanControl,
                hostname: cleanHost.isEmpty ? nil : cleanHost,
                acceptRoutes: tailscaleAcceptRoutes,
                authKeyRef: authRef
            )
        } else if isOpenConnect {
            line.openconnect = XDialOpenConnectOptions(flavor: "anyconnect")
            if !trimmedSecret.isEmpty {
                secretToSave = trimmedSecret
            }
        } else {
            if lineType == XDialConstants.lineTypeShadowsocks {
                line.method = ssMethod
            }
            if isUUIDProtocol {
                line.uuid = trimmedSecret.isEmpty ? nil : trimmedSecret
            } else if !trimmedSecret.isEmpty {
                secretToSave = trimmedSecret
            }
            if supportsOptionalTLS && tlsEnabled {
                line.tls = XDialTLSOptions(enabled: true)
            }
        }

        var updatedLib = store.library
        var updatedCreds = store.credentials

        if let secretToSave, !secretToSave.isEmpty {
            let ref = line.credentialRef?.isEmpty == false
                ? line.credentialRef!
                : "line:\(lineID):secret"
            line.credentialRef = ref
            updatedCreds[ref] = secretToSave
        }
        if isTailscale, let authRef = line.tailscale?.authKeyRef, !trimmedSecret.isEmpty {
            updatedCreds[authRef] = trimmedSecret
        }

        if let index = updatedLib.lines.firstIndex(where: { $0.id == line.id }) {
            updatedLib.lines[index] = line
        } else {
            updatedLib.lines.append(line)
        }

        if setAsCurrentScenarioFinal,
           let activeID = updatedLib.activeScenario()?.id,
           let scIndex = updatedLib.scenarios.firstIndex(where: { $0.id == activeID }) {
            updatedLib.scenarios[scIndex].finalLineID = lineID
        }

        do {
            try store.saveLibrary(updatedLib, credentials: updatedCreds)
            savedLineID = lineID
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
