import AppKit
import SwiftUI
import UniformTypeIdentifiers

public enum WorkspaceSection: String, CaseIterable, Identifiable {
    case scenarios
    case linesAndSources
    case groups
    case ruleSets
    case diagnostics

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .scenarios:
            return "场景"
        case .linesAndSources:
            return "线路与订阅"
        case .groups:
            return "线路组"
        case .ruleSets:
            return "规则集"
        case .diagnostics:
            return "诊断与通用"
        }
    }

    public var systemImage: String {
        switch self {
        case .scenarios:
            return "dial.medium"
        case .linesAndSources:
            return "point.3.connected.trianglepath.dotted"
        case .groups:
            return "square.stack.3d.up"
        case .ruleSets:
            return "checklist"
        case .diagnostics:
            return "stethoscope"
        }
    }
}

public struct WorkspaceWindowView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    @Bindable var updateManager: UpdateReleaseManager

    @State private var selectedSection: WorkspaceSection = .scenarios
    @State private var selectedScenarioID: String?
    @State private var showSubscriptionImport = false
    @State private var showFileImporter = false
    @State private var editingLine: LineSheetTarget?
    @State private var editingGroup: GroupSheetTarget?
    @State private var editingRuleSet: RuleSetSheetTarget?
    @State private var inspectingTailscale: TailscaleRuntimeSnapshot?
    @State private var showOpenConnectSheet = false
    @State private var showManifestTester = false
    @State private var manifestTestJSON = ""
    @State private var logSearchText = ""
    @State private var minLogLevel: Int32 = 0
    @State private var mixedPortText = ""
    @State private var mixedPortEnabled = false
    @State private var remoteDNSServer = "1.1.1.1"
    @State private var remoteDNSPath = "/dns-query"
    @State private var newRuleSetID = ""
    @State private var newRuleTargetID = XDialConstants.lineDirect
    @State private var newRuleInvert = false
    @State private var newScenarioName = ""
    @State private var showNewScenarioPopover = false
    @State private var actionError: String?

    enum LineSheetTarget: Identifiable {
        case create
        case edit(XDialLine)
        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let line): return line.id
            }
        }
    }

    enum GroupSheetTarget: Identifiable {
        case create
        case edit(XDialLineGroup)
        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let grp): return grp.id
            }
        }
    }

    enum RuleSetSheetTarget: Identifiable {
        case create
        case edit(XDialRuleSet)
        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let rs): return rs.id
            }
        }
    }

    public init(
        store: AppStore,
        extensionInstaller: SystemExtensionInstaller,
        updateManager: UpdateReleaseManager
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.updateManager = updateManager
    }

    public var body: some View {
        NavigationSplitView {
            List(WorkspaceSection.allCases, selection: $selectedSection) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 205, max: 240)
            .safeAreaInset(edge: .bottom) {
                sidebarStatusFooter
            }
        } detail: {
            VStack(spacing: 0) {
                if let err = actionError ?? store.lastError {
                    alertBar(message: err, tint: XDialTheme.failed) {
                        actionError = nil
                        store.clearError()
                    }
                } else if let notice = store.lastNotice {
                    alertBar(message: notice, tint: XDialTheme.connected) {
                        store.clearNotice()
                    }
                }

                detailContent
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if store.connectionPhase.isConnected || store.traffic.trafficAvailable {
                        TrafficRateBadge(traffic: store.traffic, compact: true)
                    }
                    Button {
                        Task { await toggleConnection() }
                    } label: {
                        Label(
                            store.connectionPhase.isActive ? "断开隧道" : "连接当前场景",
                            systemImage: store.connectionPhase.isActive ? "stop.circle.fill" : "play.circle.fill"
                        )
                    }
                    .tint(store.connectionPhase.isActive ? XDialTheme.failed : XDialTheme.accent)
                }
            }
        }
        .frame(minWidth: 860, minHeight: 580)
        .onAppear {
            syncSettingsFields()
            if selectedScenarioID == nil {
                selectedScenarioID = store.activeScenarioID
            }
            if newRuleSetID.isEmpty {
                newRuleSetID = store.library.ruleSets.first?.id ?? ""
            }
        }
        .onChange(of: store.library.settings) { _, _ in
            syncSettingsFields()
        }
        .sheet(isPresented: $showSubscriptionImport) {
            SubscriptionImportSheet(store: store)
        }
        .sheet(item: $editingLine) { target in
            switch target {
            case .create:
                LineEditorSheet(store: store, existingLine: nil)
            case .edit(let line):
                LineEditorSheet(store: store, existingLine: line)
            }
        }
        .sheet(item: $editingGroup) { target in
            switch target {
            case .create:
                GroupEditorSheet(store: store, existingGroup: nil)
            case .edit(let grp):
                GroupEditorSheet(store: store, existingGroup: grp)
            }
        }
        .sheet(item: $editingRuleSet) { target in
            switch target {
            case .create:
                RuleSetEditorSheet(store: store, existingRuleSet: nil)
            case .edit(let rs):
                RuleSetEditorSheet(store: store, existingRuleSet: rs)
            }
        }
        .sheet(item: $inspectingTailscale) { snapshot in
            TailscaleStatusSheet(
                snapshot: snapshot,
                onSelectExitNode: { stableID in
                    try await store.setTailscaleExitNode(endpointTag: snapshot.endpointTag, stableID: stableID)
                },
                onLogout: {
                    try await store.tailscaleLogout(endpointTag: snapshot.endpointTag)
                }
            )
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
                    onSubmitBrowserFinalURL: { finalURL in
                        try await store.submitOpenConnectBrowserResult(
                            endpointTag: challenge.endpointTag,
                            challengeID: challenge.challenge.id,
                            finalURL: finalURL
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
        .sheet(isPresented: $showManifestTester) {
            manifestTesterSheet
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.yaml, .plainText, .json],
            allowsMultipleSelection: false
        ) { result in
            handleImportedFile(result)
        }
    }

    // MARK: - Sidebar Footer & Detail Switcher

    private var sidebarStatusFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 6) {
                Circle()
                    .fill(XDialTheme.phaseColor(store.connectionPhase))
                    .frame(width: 8, height: 8)
                Text(store.connectionPhase.localizedLabel)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            Text(store.activeScenario?.name ?? "未选择场景")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text("身份：\(BuildIdentity.isDevelopmentIdentity ? "Debug" : "正式版")")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedSection {
        case .scenarios:
            scenariosTab
        case .linesAndSources:
            linesAndSourcesTab
        case .groups:
            groupsTab
        case .ruleSets:
            ruleSetsTab
        case .diagnostics:
            diagnosticsAndSettingsTab
        }
    }

    // MARK: - 1. Scenarios

    private var scenariosTab: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("场景列表")
                        .font(.headline)
                    Spacer()
                    Button {
                        newScenarioName = ""
                        showNewScenarioPopover = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .popover(isPresented: $showNewScenarioPopover) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("新建场景")
                                .font(.headline)
                            TextField("场景名称（例如 办公 / 出行）", text: $newScenarioName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 220)
                            HStack {
                                Spacer()
                                Button("取消") { showNewScenarioPopover = false }
                                Button("创建") {
                                    createScenario()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(newScenarioName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        .padding()
                    }
                }
                .padding()

                List(store.library.scenarios, selection: $selectedScenarioID) { scenario in
                    HStack(spacing: 8) {
                        Image(systemName: scenario.icon?.isEmpty == false ? scenario.icon! : "globe")
                            .foregroundStyle(scenario.id == store.activeScenarioID ? XDialTheme.accent : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scenario.name)
                                .font(.body.weight(scenario.id == store.activeScenarioID ? .semibold : .regular))
                            Text("兜底：\(store.library.displayName(forTargetID: scenario.finalLineID))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if scenario.id == store.activeScenarioID && store.connectionPhase.isConnected {
                            Circle()
                                .fill(XDialTheme.connected)
                                .frame(width: 7, height: 7)
                        }
                    }
                    .tag(scenario.id)
                }
            }
            .frame(minWidth: 240, maxWidth: 300)

            if let scenario = currentEditingScenario {
                scenarioDetailEditor(scenario)
            } else {
                ContentUnavailableView("请选择一个场景", systemImage: "dial.medium")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var currentEditingScenario: XDialScenario? {
        if let selectedScenarioID,
           let matched = store.library.scenarios.first(where: { $0.id == selectedScenarioID }) {
            return matched
        }
        return store.activeScenario
    }

    private func scenarioDetailEditor(_ scenario: XDialScenario) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(scenario.name)
                            .font(.title2.bold())
                        Text("ID: \(scenario.id)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    if store.library.scenarios.count > 1 {
                        Button(role: .destructive) {
                            deleteScenario(scenario.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }

                    Button {
                        Task { await activateAndSwitchScenario(scenario.id) }
                    } label: {
                        Label(
                            scenario.id == store.activeScenarioID && store.connectionPhase.isConnected ? "已连接此场景" : "切换并应用",
                            systemImage: "bolt.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                }

                GroupBox("场景配置") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                        GridRow {
                            Text("名称").foregroundStyle(.secondary)
                            TextField("场景名称", text: Binding(
                                get: { scenario.name },
                                set: { updatedName in
                                    var copy = scenario
                                    copy.name = updatedName
                                    saveScenarioQuietly(copy)
                                }
                            ))
                            .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("图标").foregroundStyle(.secondary)
                            Picker("图标", selection: Binding(
                                get: { scenario.icon ?? "globe" },
                                set: { newIcon in
                                    var copy = scenario
                                    copy.icon = newIcon
                                    saveScenarioQuietly(copy)
                                }
                            )) {
                                Label("全球", systemImage: "globe").tag("globe")
                                Label("办公", systemImage: "briefcase").tag("briefcase")
                                Label("居家", systemImage: "house").tag("house")
                                Label("安全", systemImage: "lock.shield").tag("lock.shield")
                                Label("出行", systemImage: "airplane").tag("airplane")
                                Label("游戏", systemImage: "gamecontroller").tag("gamecontroller")
                            }
                            .labelsHidden()
                        }
                        GridRow {
                            Text("默认兜底出口").foregroundStyle(.secondary)
                            Picker("默认兜底出口", selection: Binding(
                                get: { scenario.finalLineID },
                                set: { nextTarget in
                                    var copy = scenario
                                    copy.finalLineID = nextTarget
                                    saveScenarioQuietly(copy)
                                }
                            )) {
                                targetOptions()
                            }
                            .labelsHidden()
                        }
                    }
                    .padding(6)
                }

                GroupBox("有序分流规则（自上而下匹配，DNS 与路由同源生成）") {
                    VStack(alignment: .leading, spacing: 10) {
                        if scenario.rules.isEmpty {
                            Text("当前场景没有绑定规则，所有流量与 DNS 均走默认兜底出口。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                        } else {
                            ForEach(Array(scenario.rules.enumerated()), id: \.offset) { index, rule in
                                scenarioRuleRow(scenario: scenario, index: index, rule: rule)
                            }
                        }

                        Divider()

                        HStack(spacing: 10) {
                            Picker("规则集", selection: $newRuleSetID) {
                                if store.library.ruleSets.isEmpty {
                                    Text("暂无可用规则集").tag("")
                                }
                                ForEach(store.library.ruleSets) { rs in
                                    Text(rs.name).tag(rs.id)
                                }
                            }
                            .frame(maxWidth: 200)

                            Image(systemName: "arrow.right")
                                .foregroundStyle(.secondary)

                            Picker("出口", selection: $newRuleTargetID) {
                                targetOptions()
                            }
                            .frame(maxWidth: 200)

                            Toggle("反选", isOn: $newRuleInvert)
                                .toggleStyle(.checkbox)

                            Spacer()

                            Button("添加规则") {
                                addRule(to: scenario)
                            }
                            .buttonStyle(.bordered)
                            .disabled(newRuleSetID.isEmpty)
                        }
                    }
                    .padding(6)
                }
            }
            .padding(20)
        }
    }

    private func scenarioRuleRow(scenario: XDialScenario, index: Int, rule: XDialScenarioRule) -> some View {
        HStack(spacing: 10) {
            Text("#\(index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)

            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { isOn in
                    var copy = scenario
                    copy.rules[index].enabled = isOn
                    saveScenarioQuietly(copy)
                }
            ))
            .labelsHidden()

            let rsName = store.library.ruleSets.first(where: { $0.id == rule.ruleSetID })?.name ?? rule.ruleSetID
            Text(rule.invert == true ? "非 \(rsName)" : rsName)
                .font(.body.weight(.medium))

            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("", selection: Binding(
                get: { rule.lineID },
                set: { newLineID in
                    var copy = scenario
                    copy.rules[index].lineID = newLineID
                    saveScenarioQuietly(copy)
                }
            )) {
                targetOptions()
            }
            .labelsHidden()
            .frame(maxWidth: 180)

            Spacer()

            Button {
                moveRule(in: scenario, from: index, direction: -1)
            } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)

            Button {
                moveRule(in: scenario, from: index, direction: 1)
            } label: {
                Image(systemName: "arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(index >= scenario.rules.count - 1)

            Button(role: .destructive) {
                var copy = scenario
                copy.rules.remove(at: index)
                saveScenarioQuietly(copy)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func targetOptions() -> some View {
        Text("直连 (direct)").tag(XDialConstants.lineDirect)
        Text("阻断 (block)").tag(XDialConstants.lineBlock)
        ForEach(store.library.groups) { group in
            Text("组：\(group.name)").tag(group.id)
        }
        ForEach(store.library.lines) { line in
            Text("线：\(line.name)").tag(line.id)
        }
    }

    // MARK: - 2. Lines & Sources

    private var linesAndSourcesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Live endpoint interactive cards
                if !store.openConnectEndpoints.isEmpty || !store.tailscaleEndpoints.isEmpty {
                    GroupBox("活动隧道端点状态") {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(store.openConnectEndpoints) { oc in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("OpenConnect · \(store.library.displayName(forTargetID: oc.endpointTag))")
                                            .font(.headline)
                                        Text(oc.stateText.isEmpty ? oc.state : oc.stateText)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if !oc.ipv4.isEmpty {
                                            Text("IP: \(oc.ipv4.joined(separator: ", "))")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if oc.authChallenge != nil {
                                        Button("打开认证表单") {
                                            showOpenConnectSheet = true
                                        }
                                        .buttonStyle(.borderedProminent)
                                    }
                                }
                            }

                            ForEach(store.tailscaleEndpoints) { ts in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Tailscale · \(store.library.displayName(forTargetID: ts.endpointTag))")
                                            .font(.headline)
                                        Text(ts.stateText.isEmpty ? ts.backendState : ts.stateText)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(ts.authURL != nil ? "打开登录链接 / 二维码" : "查看 Tailnet 状态") {
                                        inspectingTailscale = ts
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                // Sources
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("订阅与配置来源")
                                .font(.headline)
                            Spacer()
                            Button("从文件导入…") {
                                showFileImporter = true
                            }
                            Button("导入订阅 / 文本…") {
                                showSubscriptionImport = true
                            }
                            .buttonStyle(.borderedProminent)
                        }

                        if store.library.sources.isEmpty {
                            Text("尚无外部订阅来源，点击右上角导入 Clash YAML、Surge 配置或 URI 订阅。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            ForEach(store.library.sources) { source in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(source.name)
                                            .font(.body.weight(.medium))
                                        if let url = source.url, !url.isEmpty {
                                            Text(url)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        if let warnings = source.importWarnings, !warnings.isEmpty {
                                            Text("提示：\(warnings.joined(separator: "；"))")
                                                .font(.caption2)
                                                .foregroundStyle(XDialTheme.connecting)
                                                .lineLimit(2)
                                        }
                                    }
                                    Spacer()
                                    if let ts = source.updatedAt, ts > 0 {
                                        Text(Date(timeIntervalSince1970: TimeInterval(ts)).formatted(date: .abbreviated, time: .shortened))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if source.url?.isEmpty == false {
                                        Button("刷新") {
                                            Task { await refreshSource(source.id) }
                                        }
                                        .disabled(store.isBusy)
                                    }
                                }
                                .padding(.vertical, 4)
                                Divider()
                            }
                        }
                    }
                    .padding(6)
                }

                // Lines
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("线路列表 (\(store.library.lines.count))")
                                .font(.headline)
                            Spacer()
                            Button {
                                editingLine = .create
                            } label: {
                                Label("新建线路", systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                        }

                        if store.library.lines.isEmpty {
                            Text("暂无代理或 VPN 线路，可新建 Shadowsocks / VLESS / OpenConnect / Tailscale 或导入订阅。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                        } else {
                            ForEach(store.library.lines) { line in
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(line.name)
                                                .font(.body.weight(.medium))
                                            Text(line.type)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.secondary.opacity(0.12), in: Capsule())
                                            if !line.isEnabled {
                                                Text("已停用")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        if let server = line.server {
                                            Text(line.serverPort.map { "\(server):\($0)" } ?? server)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Button("编辑") {
                                        editingLine = .edit(line)
                                    }
                                    Button(role: .destructive) {
                                        deleteLine(line.id)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                }
                                .padding(.vertical, 4)
                                Divider()
                            }
                        }
                    }
                    .padding(6)
                }
            }
            .padding(20)
        }
    }

    // MARK: - 3. Groups

    private var groupsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("线路组 (\(store.library.groups.count))")
                        .font(.title2.bold())
                    Spacer()
                    Button {
                        editingGroup = .create
                    } label: {
                        Label("新建线路组", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }

                if store.library.groups.isEmpty {
                    ContentUnavailableView("暂无自定义线路组", systemImage: "square.stack.3d.up")
                } else {
                    ForEach(store.library.groups) { group in
                        let runtime = store.runtimeGroups.first(where: { $0.tag == group.id })
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(group.name)
                                                .font(.headline)
                                            Text(group.mode)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(XDialTheme.accent.opacity(0.12), in: Capsule())
                                                .foregroundStyle(XDialTheme.accent)
                                        }
                                        Text("ID: \(group.id)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if runtime != nil {
                                        Button("测速") {
                                            Task {
                                                try? await store.triggerURLTest(groupTag: group.id)
                                            }
                                        }
                                    }
                                    Button("编辑") {
                                        editingGroup = .edit(group)
                                    }
                                    Button(role: .destructive) {
                                        try? store.deleteGroup(id: group.id)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                }

                                if let runtime {
                                    Divider()
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 8)], spacing: 8) {
                                        ForEach(runtime.members) { member in
                                            Button {
                                                Task {
                                                    try? await store.selectOutbound(groupTag: group.id, outboundTag: member.tag)
                                                }
                                            } label: {
                                                HStack {
                                                    Image(systemName: runtime.selected == member.tag ? "checkmark.circle.fill" : "circle")
                                                        .foregroundStyle(runtime.selected == member.tag ? XDialTheme.accent : .secondary)
                                                    Text(store.library.displayName(forTargetID: member.tag))
                                                        .lineLimit(1)
                                                    Spacer()
                                                    LineLatencyBadge(delayMS: member.urlTestDelayMS)
                                                }
                                                .padding(8)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 8)
                                                        .fill(runtime.selected == member.tag ? XDialTheme.accent.opacity(0.12) : Color.secondary.opacity(0.08))
                                                )
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                } else {
                                    let count = group.members?.count ?? 0
                                    Text("成员数：\(count)\(group.followSourceID != nil ? "（另自动收录来源节点）" : "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(6)
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    // MARK: - 4. RuleSets

    private var ruleSetsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("规则集 (\(store.library.ruleSets.count))")
                        .font(.title2.bold())
                    Spacer()
                    Button {
                        editingRuleSet = .create
                    } label: {
                        Label("新建规则集", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }

                if store.library.ruleSets.isEmpty {
                    ContentUnavailableView("暂无规则集", systemImage: "checklist")
                } else {
                    ForEach(store.library.ruleSets) { rs in
                        GroupBox {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(rs.name)
                                            .font(.headline)
                                        Text(rs.kind)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.secondary.opacity(0.14), in: Capsule())
                                    }
                                    if rs.kind == XDialConstants.ruleSetRemote, let url = rs.url {
                                        Text(url)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    } else {
                                        let summary = [
                                            rs.domains.map { "域名 \($0.count)" },
                                            rs.domainSuffixes.map { "后缀 \($0.count)" },
                                            rs.domainKeywords.map { "关键词 \($0.count)" },
                                            rs.ipCIDRs.map { "CIDR \($0.count)" }
                                        ].compactMap { $0 }.joined(separator: " · ")
                                        Text(summary.isEmpty ? "无条件" : summary)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button("编辑") {
                                    editingRuleSet = .edit(rs)
                                }
                                Button(role: .destructive) {
                                    try? store.deleteRuleSet(id: rs.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                            .padding(4)
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    // MARK: - 5. Diagnostics & Settings

    private var diagnosticsAndSettingsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupBox("路由与 DNS 归因分析 (Explain)") {
                    ExplainInspectorView(scenarioName: store.activeScenario?.name ?? "默认") { target in
                        try store.explain(target: target)
                    }
                    .padding(6)
                }

                GroupBox("通用网络设置") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                        GridRow {
                            Text("本地 HTTP / SOCKS5 混合端口").foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                Toggle("启用", isOn: $mixedPortEnabled)
                                    .onChange(of: mixedPortEnabled) { _, _ in applyGeneralSettings() }
                                TextField("7890", text: $mixedPortText)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 90)
                                    .disabled(!mixedPortEnabled)
                                    .onSubmit { applyGeneralSettings() }
                                Button("应用") { applyGeneralSettings() }
                                    .buttonStyle(.bordered)
                            }
                        }
                        GridRow {
                            Text("IPv6 策略").foregroundStyle(.secondary)
                            Picker("IPv6 策略", selection: Binding(
                                get: { store.library.settings.ipv6Mode ?? "auto" },
                                set: { next in
                                    try? store.updateSettings { $0.ipv6Mode = next }
                                }
                            )) {
                                Text("自动 (auto)").tag("auto")
                                Text("优先 IPv4 (prefer_ipv4)").tag("prefer_ipv4")
                                Text("仅 IPv4 (ipv4_only)").tag("ipv4_only")
                            }
                            .labelsHidden()
                            .frame(maxWidth: 240)
                        }
                        GridRow {
                            Text("远端加密 DNS (DoH)").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                TextField("1.1.1.1", text: $remoteDNSServer)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 150)
                                TextField("/dns-query", text: $remoteDNSPath)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 140)
                                Button("保存 DNS") { applyGeneralSettings() }
                                    .buttonStyle(.bordered)
                            }
                        }
                        GridRow {
                            Text("登录时自动启动").foregroundStyle(.secondary)
                            Toggle("开机自启", isOn: Binding(
                                get: { store.library.settings.launchAtLogin ?? false },
                                set: { next in
                                    try? store.updateSettings { $0.launchAtLogin = next }
                                }
                            ))
                            .labelsHidden()
                        }
                    }
                    .padding(6)
                }

                HStack(alignment: .top, spacing: 14) {
                    GroupBox("macOS 系统扩展") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("状态：\(extensionInstaller.state.summaryLabel)")
                                    .font(.callout.weight(.semibold))
                                Spacer()
                            }
                            Text(extensionInstaller.statusDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("Bundle ID: \(BuildIdentity.tunnelBundleID)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            HStack {
                                Button("激活 / 更新扩展") {
                                    extensionInstaller.activateExtension()
                                }
                                .buttonStyle(.borderedProminent)
                                Button("停用") {
                                    extensionInstaller.deactivateExtension()
                                }
                                if extensionInstaller.needsApprovalHint {
                                    Button("打开系统设置") {
                                        extensionInstaller.openPrivacySecuritySettings()
                                    }
                                }
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    GroupBox("更新通道与版本回退") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Picker("更新通道", selection: Binding(
                                    get: { UpdateChannel.resolved(from: store.library.settings.updateChannel) },
                                    set: { next in
                                        try? store.updateSettings { $0.updateChannel = next.rawValue }
                                    }
                                )) {
                                    ForEach(UpdateChannel.allCases) { ch in
                                        Text(ch.displayName).tag(ch)
                                    }
                                }
                                .frame(maxWidth: 240)
                            }

                            Text("当前版本：\(updateManager.currentVersion) · 身份：\(BuildIdentity.appBundleID)")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            if let decision = updateManager.lastDecision {
                                Text(decision.statusSummary)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(decision.isRollbackRequired ? XDialTheme.failed : .primary)
                            }
                            if let checkError = updateManager.checkError {
                                Text("检查失败：\(checkError)")
                                    .font(.caption)
                                    .foregroundStyle(XDialTheme.failed)
                            }

                            HStack {
                                Button(updateManager.isChecking ? "检查中..." : "检查更新") {
                                    Task {
                                        let ch = UpdateChannel.resolved(from: store.library.settings.updateChannel)
                                        await updateManager.checkForUpdates(channel: ch)
                                    }
                                }
                                .disabled(updateManager.isChecking)
                                Button("验证清单 JSON…") {
                                    showManifestTester = true
                                }
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                GroupBox("实时结构化运行日志") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            TextField("搜索日志…", text: $logSearchText)
                                .textFieldStyle(.roundedBorder)
                            Picker("级别", selection: $minLogLevel) {
                                Text("全部").tag(Int32(0))
                                Text("Info+").tag(Int32(2))
                                Text("Warn+").tag(Int32(3))
                                Text("Error+").tag(Int32(4))
                            }
                            .frame(width: 110)
                            Button("清空") {
                                store.commandStreams.clearLogs()
                            }
                        }

                        let filteredLogs = store.logs.filter { entry in
                            entry.level >= minLogLevel &&
                            (logSearchText.isEmpty || entry.message.localizedCaseInsensitiveContains(logSearchText))
                        }

                        if filteredLogs.isEmpty {
                            Text("暂无匹配日志（连接隧道后将通过 Libbox 实时推送）。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(filteredLogs.suffix(120).reversed()) { entry in
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Text(entry.message)
                                            .font(.caption.monospaced())
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                    .padding(6)
                }
            }
            .padding(20)
        }
    }

    private var manifestTesterSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text("粘贴更新清单 JSON 以验证通道与 `withdrawn_versions` 回退判定：")
                    .font(.callout)
                TextEditor(text: $manifestTestJSON)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 220)
            }
            .padding()
            .navigationTitle("更新清单验证")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showManifestTester = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("评估") {
                        let ch = UpdateChannel.resolved(from: store.library.settings.updateChannel)
                        do {
                            _ = try updateManager.evaluateLocalManifestData(Data(manifestTestJSON.utf8), channel: ch)
                            showManifestTester = false
                        } catch {
                            actionError = error.localizedDescription
                        }
                    }
                }
            }
        }
        .frame(minWidth: 500, minHeight: 340)
    }

    // MARK: - Helpers & Actions

    private func alertBar(message: String, tint: Color, onDismiss: @escaping () -> Void) -> some View {
        HStack {
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button("关闭", action: onDismiss)
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(tint.opacity(0.12))
    }

    private func syncSettingsFields() {
        let port = store.library.settings.localMixedPort ?? 0
        mixedPortEnabled = port > 0
        mixedPortText = port > 0 ? String(port) : "7890"
        remoteDNSServer = store.library.settings.remoteDNSServer ?? "1.1.1.1"
        remoteDNSPath = store.library.settings.remoteDNSPath ?? "/dns-query"
    }

    private func applyGeneralSettings() {
        let parsedPort = UInt16(mixedPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 7890
        do {
            try store.updateSettings { settings in
                settings.localMixedPort = mixedPortEnabled ? parsedPort : nil
                settings.remoteDNSServer = remoteDNSServer.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.remoteDNSPath = remoteDNSPath.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func toggleConnection() async {
        actionError = nil
        do {
            try await store.toggleConnection()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func activateAndSwitchScenario(_ scenarioID: String) async {
        actionError = nil
        do {
            if store.connectionPhase.isActive {
                try await store.switchScenario(scenarioID)
            } else {
                try await store.connect(scenarioID: scenarioID)
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func createScenario() {
        let clean = newScenarioName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let newID = "sc-\(UUID().uuidString.prefix(6).lowercased())"
        let scenario = XDialScenario(id: newID, name: clean, icon: "globe", rules: [], finalLineID: XDialConstants.lineDirect)
        do {
            try store.upsertScenario(scenario)
            selectedScenarioID = newID
            showNewScenarioPopover = false
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func deleteScenario(_ id: String) {
        do {
            try store.deleteScenario(id: id)
            selectedScenarioID = store.activeScenarioID
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func saveScenarioQuietly(_ scenario: XDialScenario) {
        do {
            try store.upsertScenario(scenario)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func addRule(to scenario: XDialScenario) {
        guard !newRuleSetID.isEmpty else { return }
        var copy = scenario
        copy.rules.append(XDialScenarioRule(
            ruleSetID: newRuleSetID,
            lineID: newRuleTargetID,
            enabled: true,
            invert: newRuleInvert ? true : nil
        ))
        saveScenarioQuietly(copy)
    }

    private func moveRule(in scenario: XDialScenario, from index: Int, direction: Int) {
        let destination = index + direction
        guard scenario.rules.indices.contains(index), scenario.rules.indices.contains(destination) else { return }
        var copy = scenario
        copy.rules.swapAt(index, destination)
        saveScenarioQuietly(copy)
    }

    private func refreshSource(_ sourceID: String) async {
        actionError = nil
        do {
            _ = try await store.refreshSubscription(sourceID: sourceID)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func deleteLine(_ id: String) {
        do {
            try store.deleteLine(id: id)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func handleImportedFile(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try Data(contentsOf: url)
                _ = try store.importSubscription(
                    content: data,
                    sourceName: url.deletingPathExtension().lastPathComponent,
                    sourceURL: ""
                )
            } catch {
                actionError = error.localizedDescription
            }
        case .failure(let error):
            actionError = error.localizedDescription
        }
    }
}
