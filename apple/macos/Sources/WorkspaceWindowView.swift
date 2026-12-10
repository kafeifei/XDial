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

public enum WorkspaceDeepLink: Equatable, Sendable {
    case openConnectAuth
    case tailscale(String)
}

public struct WorkspaceWindowView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    @Bindable var updateManager: UpdateReleaseManager
    @Binding private var deepLink: WorkspaceDeepLink?

    @State private var selectedSection: WorkspaceSection = .scenarios
    @State private var selectedScenarioID: String?
    @State private var scenarioNameDraft = ""
    @State private var showSubscriptionImport = false
    @State private var showFileImporter = false
    @State private var editingSource: XDialSource?
    @State private var editingLine: LineSheetTarget?
    @State private var editingGroup: GroupSheetTarget?
    @State private var editingRuleSet: RuleSetSheetTarget?
    @State private var inspectingTailscale: TailscaleRuntimeSnapshot?
    @State private var showOpenConnectSheet = false
    @State private var showManifestTester = false
    @State private var manifestTestJSON = ""
    @State private var manifestTestError: String?
    @State private var lineSearchText = ""
    @State private var lineSourceFilter = ""
    @State private var ruleSetSearchText = ""
    @State private var ruleSetKindFilter = ""
    @State private var ruleSetSourceFilter = ""
    @State private var addRuleSetSearchText = ""
    @State private var addRuleTargetSearchText = ""
    @State private var mixedPortText = ""
    @State private var mixedPortEnabled = false
    @State private var remoteDNSServer = "1.1.1.1"
    @State private var remoteDNSPath = "/dns-query"
    @State private var lastSyncedMixedPort: UInt16?
    @State private var lastSyncedRemoteDNSServer: String?
    @State private var lastSyncedRemoteDNSPath: String?
    @State private var didInitialSettingsSync = false
    @State private var newRuleSetID = ""
    @State private var newRuleTargetID = XDialConstants.lineDirect
    @State private var newRuleInvert = false
    @State private var newScenarioName = ""
    @State private var showNewScenarioPopover = false
    @State private var pendingCascadeDeleteSource: (source: XDialSource, message: String)?
    @State private var pendingCascadeDeleteRuleSet: (ruleSet: XDialRuleSet, refs: [String])?
    @State private var pendingDeleteTarget: PendingDeleteTarget?
    @State private var isRelocatingBundle = false
    @State private var actionError: String?

    private let onBeforeRelocateRelaunch: (@MainActor () async -> Void)?

    private enum PendingDeleteTarget {
        case scenario(XDialScenario)
        case line(XDialLine)
        case group(XDialLineGroup)

        var title: String {
            switch self {
            case .scenario(let s):
                return "确认删除场景「\(s.name)」？"
            case .line(let l):
                return "确认删除线路「\(l.name)」？"
            case .group(let g):
                return "确认删除线路组「\(g.name)」？"
            }
        }

        var message: String {
            switch self {
            case .scenario:
                return "删除后将移除该场景及其分流规则配置，且无法恢复。"
            case .line:
                return "若该线路仍被场景或规则集引用，删除将被安全阻止。"
            case .group:
                return "若该线路组仍被场景引用，删除将被安全阻止。"
            }
        }
    }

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
        updateManager: UpdateReleaseManager,
        deepLink: Binding<WorkspaceDeepLink?> = .constant(nil),
        onBeforeRelocateRelaunch: (@MainActor () async -> Void)? = nil
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.updateManager = updateManager
        self._deepLink = deepLink
        self.onBeforeRelocateRelaunch = onBeforeRelocateRelaunch
    }

    public var body: some View {
        let withLifecycle = applyLifecycleModifiers(to: splitLayoutContent)
        let withEditorSheets = applyEditorSheets(to: withLifecycle)
        let withAuthSheets = applyEndpointSheets(to: withEditorSheets)
        return applyDialogsAndImporter(to: withAuthSheets)
    }

    private var splitLayoutContent: some View {
        NavigationSplitView {
            sidebarColumnContent
        } detail: {
            detailColumnContent
        }
        .frame(minWidth: 860, minHeight: 580)
        .xdialOpaqueWorkspaceSurface()
    }

    private var sidebarColumnContent: some View {
        List(WorkspaceSection.allCases, selection: $selectedSection) { section in
            Label(section.title, systemImage: section.systemImage)
                .tag(section)
        }
        .scrollContentBackground(.hidden)
        .background(XDialTheme.sidebarSurface)
        .navigationSplitViewColumnWidth(min: 180, ideal: 205, max: 240)
        .safeAreaInset(edge: .bottom) {
            sidebarStatusFooter
                .background(XDialTheme.sidebarSurface)
        }
    }

    private var detailColumnContent: some View {
        VStack(spacing: 0) {
            if !AppInstallLocationHelper.isInApplicationsFolder() {
                installLocationWarningBar
            }

            if store.connectionPhase.isConnected && store.hasPendingRuntimeChanges {
                PendingRuntimeChangesBanner(compact: false, isApplying: store.isBusy) {
                    Task { await applyPendingChanges() }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            EndpointAuthBannersView(
                store: store,
                onOpenOpenConnectAuth: {
                    showOpenConnectSheet = true
                },
                onOpenTailscaleAuth: { snapshot in
                    inspectingTailscale = snapshot
                }
            )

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
        .background(XDialTheme.windowCanvas)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                LiveTrafficRateBadge(store: store, compact: true)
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

    private func applyLifecycleModifiers<Content: View>(to content: Content) -> some View {
        content
            .onAppear {
                syncSettingsFields(force: true)
                if selectedScenarioID == nil {
                    selectedScenarioID = store.activeScenarioID
                }
                scenarioNameDraft = currentEditingScenario?.name ?? ""
                if newRuleSetID.isEmpty {
                    newRuleSetID = store.library.ruleSets.first?.id ?? ""
                }
                if store.activeOpenConnectChallenge != nil {
                    showOpenConnectSheet = true
                }
                consumeDeepLinkIfNeeded()
            }
            .onChange(of: store.library.settings) { _, _ in
                syncSettingsFields(force: false)
            }
            .onChange(of: store.library.scenarios) { _, scenarios in
                if let sel = selectedScenarioID, !scenarios.contains(where: { $0.id == sel }) {
                    selectedScenarioID = store.activeScenarioID
                }
            }
            .onChange(of: store.library.ruleSets) { _, ruleSets in
                if newRuleSetID.isEmpty || !ruleSets.contains(where: { $0.id == newRuleSetID }) {
                    newRuleSetID = ruleSets.first?.id ?? ""
                }
            }
            .onChange(of: selectedSection) { _, _ in
                actionError = nil
            }
            .onChange(of: currentEditingScenario?.id) { _, _ in
                scenarioNameDraft = currentEditingScenario?.name ?? ""
            }
            .onChange(of: deepLink) { _, _ in
                consumeDeepLinkIfNeeded()
            }
            .onChange(of: store.activeOpenConnectChallenge?.challenge.id) { oldID, newID in
                if let newID, !newID.isEmpty, newID != oldID {
                    showOpenConnectSheet = true
                } else if newID == nil && showOpenConnectSheet {
                    showOpenConnectSheet = false
                }
            }
    }

    private func applyEditorSheets<Content: View>(to content: Content) -> some View {
        content
            .sheet(isPresented: $showSubscriptionImport) {
                SubscriptionImportSheet(store: store)
            }
            .sheet(item: $editingSource) { source in
                SourceEditorSheet(store: store, existingSource: source)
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
    }

    private func applyEndpointSheets<Content: View>(to content: Content) -> some View {
        let base = content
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
        #if DEBUG
        return base.sheet(isPresented: $showManifestTester) {
            manifestTesterSheet
        }
        #else
        return base
        #endif
    }

    private func applyDialogsAndImporter<Content: View>(to content: Content) -> some View {
        content
            .alert(
                "确认级联删除订阅来源",
                isPresented: Binding(
                    get: { pendingCascadeDeleteSource != nil },
                    set: { if !$0 { pendingCascadeDeleteSource = nil } }
                ),
                presenting: pendingCascadeDeleteSource
            ) { item in
                Button("取消", role: .cancel) {
                    pendingCascadeDeleteSource = nil
                }
                Button("强制删除并清理引用", role: .destructive) {
                    let source = item.source
                    pendingCascadeDeleteSource = nil
                    do {
                        try store.deleteSource(id: source.id, forceCascade: true)
                        if lineSourceFilter == source.id { lineSourceFilter = "" }
                        if ruleSetSourceFilter == source.id { ruleSetSourceFilter = "" }
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            } message: { item in
                Text(item.message)
            }
            .alert(
                "确认删除规则集",
                isPresented: Binding(
                    get: { pendingCascadeDeleteRuleSet != nil },
                    set: { if !$0 { pendingCascadeDeleteRuleSet = nil } }
                ),
                presenting: pendingCascadeDeleteRuleSet
            ) { item in
                Button("取消", role: .cancel) {
                    pendingCascadeDeleteRuleSet = nil
                }
                Button("移除规则并删除", role: .destructive) {
                    let rs = item.ruleSet
                    pendingCascadeDeleteRuleSet = nil
                    do {
                        try store.deleteRuleSet(id: rs.id, removeReferencingRules: true)
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            } message: { item in
                Text("规则集「\(item.ruleSet.name)」正被 \(item.refs.joined(separator: "、")) 引用，是否同时移除这些场景中的对应规则并删除该规则集？")
            }
            .confirmationDialog(
                pendingDeleteTarget?.title ?? "确认删除？",
                isPresented: Binding(
                    get: { pendingDeleteTarget != nil },
                    set: { if !$0 { pendingDeleteTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteTarget
            ) { target in
                Button("删除", role: .destructive) {
                    pendingDeleteTarget = nil
                    switch target {
                    case .scenario(let s):
                        deleteScenario(s.id)
                    case .line(let l):
                        deleteLine(l.id)
                    case .group(let g):
                        deleteGroup(g.id)
                    }
                }
                Button("取消", role: .cancel) {
                    pendingDeleteTarget = nil
                }
            } message: { target in
                Text(target.message)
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
            Text("版本：\(BuildIdentity.versionDisplayString)")
                .font(.caption2.monospacedDigit())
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
        let targetNames = store.library.targetDisplayNameMap()
        let ruleSetNames = store.library.ruleSetNameMap()
        return HSplitView {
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
                                .onSubmit {
                                    createScenario()
                                }
                            HStack {
                                Spacer()
                                Button("取消") { showNewScenarioPopover = false }
                                Button("创建") {
                                    createScenario()
                                }
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.defaultAction)
                                .disabled(newScenarioName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        .padding()
                    }
                }
                .padding()

                List(store.library.scenarios, selection: $selectedScenarioID) { scenario in
                    HStack(spacing: 8) {
                        Image(systemName: ScenarioIconCatalog.symbolName(for: scenario))
                            .foregroundStyle(scenario.id == store.activeScenarioID ? XDialTheme.accent : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scenario.name)
                                .font(.body.weight(scenario.id == store.activeScenarioID ? .semibold : .regular))
                            Text("兜底：\(targetNames[scenario.finalLineID] ?? scenario.finalLineID)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        let runningScenarioID = store.appliedScenarioID ?? store.activeScenarioID
                        if scenario.id == runningScenarioID && store.connectionPhase.isConnected {
                            Circle()
                                .fill(XDialTheme.connected)
                                .frame(width: 7, height: 7)
                        } else if scenario.id == store.activeScenarioID && store.connectionPhase.isConnected {
                            Circle()
                                .fill(XDialTheme.connecting)
                                .frame(width: 7, height: 7)
                        }
                    }
                    .tag(scenario.id)
                }
            }
            .frame(minWidth: 240, maxWidth: 300)

            if let scenario = currentEditingScenario {
                scenarioDetailEditor(scenario, ruleSetNames: ruleSetNames)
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

    private func scenarioDetailEditor(_ scenario: XDialScenario, ruleSetNames: [String: String]) -> some View {
        let ruleIndexByID = Dictionary(uniqueKeysWithValues: scenario.rules.enumerated().map { ($0.element.id, $0.offset) })
        return ScrollView {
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
                            pendingDeleteTarget = .scenario(scenario)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }

                    let runningScenarioID = store.appliedScenarioID ?? store.activeScenarioID
                    let isCurrentConnected = scenario.id == runningScenarioID && store.connectionPhase.isConnected
                    let needsApplyForScenario = store.connectionPhase.isConnected
                        && ((scenario.id == store.activeScenarioID && store.hasPendingRuntimeChanges)
                            || (scenario.id == store.activeScenarioID && runningScenarioID != scenario.id))
                    Button {
                        Task {
                            if needsApplyForScenario {
                                await applyPendingChanges()
                            } else {
                                await activateAndSwitchScenario(scenario.id)
                            }
                        }
                    } label: {
                        Label(
                            isCurrentConnected
                                ? (store.hasPendingRuntimeChanges ? "重载并应用变更" : "已连接此场景")
                                : (needsApplyForScenario ? "立即应用此场景" : "切换并应用"),
                            systemImage: (isCurrentConnected && store.hasPendingRuntimeChanges) || needsApplyForScenario
                                ? "arrow.triangle.2.circlepath"
                                : "bolt.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy || (isCurrentConnected && !store.hasPendingRuntimeChanges))
                }

                GroupBox("场景配置") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                        GridRow {
                            Text("名称").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                TextField("场景名称", text: $scenarioNameDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { commitScenarioName(scenario) }
                                if scenarioNameDraft != scenario.name {
                                    Button("保存名称") {
                                        commitScenarioName(scenario)
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(scenarioNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }
                        }
                        GridRow {
                            Text("图标").foregroundStyle(.secondary)
                            Picker("图标", selection: Binding(
                                get: { ScenarioIconCatalog.pickerSelectionKey(for: scenario.icon) },
                                set: { nextKey in
                                    var copy = scenario
                                    copy.icon = nextKey.isEmpty ? nil : nextKey
                                    saveScenarioQuietly(copy)
                                }
                            )) {
                                let autoPreset = ScenarioIconCatalog.automaticPreset(name: scenario.name)
                                Label("自动（\(autoPreset.zhName)）", systemImage: autoPreset.symbol).tag("")
                                Divider()
                                ForEach(ScenarioIconCatalog.presets) { preset in
                                    Label(preset.zhName, systemImage: preset.symbol).tag(preset.id)
                                }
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
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(scenario.rules) { rule in
                                    if let index = ruleIndexByID[rule.id] {
                                        scenarioRuleRow(
                                            scenario: scenario,
                                            index: index,
                                            rule: rule,
                                            ruleSetNames: ruleSetNames
                                        )
                                    }
                                }
                            }
                        }

                        Divider()

                        if store.library.ruleSets.count > 15 || store.library.lines.count + store.library.groups.count > 15 {
                            HStack(spacing: 10) {
                                if store.library.ruleSets.count > 15 {
                                    TextField("筛选规则集…", text: $addRuleSetSearchText)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(maxWidth: 200)
                                }
                                if store.library.lines.count + store.library.groups.count > 15 {
                                    TextField("筛选出口…", text: $addRuleTargetSearchText)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(maxWidth: 200)
                                }
                                Spacer()
                            }
                        }

                        HStack(spacing: 10) {
                            Picker("规则集", selection: $newRuleSetID) {
                                if filteredRuleSetsForScenarioPicker.isEmpty {
                                    Text("无匹配规则集").tag("")
                                }
                                ForEach(filteredRuleSetsForScenarioPicker) { rs in
                                    Text(rs.name).tag(rs.id)
                                }
                            }
                            .frame(maxWidth: 200)

                            Image(systemName: "arrow.right")
                                .foregroundStyle(.secondary)

                            Picker("出口", selection: $newRuleTargetID) {
                                filteredTargetOptions(query: addRuleTargetSearchText, preserving: newRuleTargetID)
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

    private func scenarioRuleRow(
        scenario: XDialScenario,
        index: Int,
        rule: XDialScenarioRule,
        ruleSetNames: [String: String]
    ) -> some View {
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

            let rsName = ruleSetNames[rule.ruleSetID] ?? rule.ruleSetID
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

    @ViewBuilder
    private func filteredTargetOptions(query rawQuery: String, preserving selectedID: String) -> some View {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchesDirect = query.isEmpty
            || "直连 direct".localizedCaseInsensitiveContains(query)
            || selectedID == XDialConstants.lineDirect
        let matchesBlock = query.isEmpty
            || "阻断 block".localizedCaseInsensitiveContains(query)
            || selectedID == XDialConstants.lineBlock
        if matchesDirect {
            Text("直连 (direct)").tag(XDialConstants.lineDirect)
        }
        if matchesBlock {
            Text("阻断 (block)").tag(XDialConstants.lineBlock)
        }
        ForEach(store.library.groups.filter {
            query.isEmpty || $0.id == selectedID || $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        }) { group in
            Text("组：\(group.name)").tag(group.id)
        }
        ForEach(store.library.lines.filter {
            query.isEmpty
                || $0.id == selectedID
                || $0.name.localizedCaseInsensitiveContains(query)
                || $0.type.localizedCaseInsensitiveContains(query)
                || ($0.server ?? "").localizedCaseInsensitiveContains(query)
        }) { line in
            Text("线：\(line.name)").tag(line.id)
        }
    }

    private var filteredRuleSetsForScenarioPicker: [XDialRuleSet] {
        let query = addRuleSetSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.library.ruleSets }
        return store.library.ruleSets.filter { rs in
            rs.id == newRuleSetID
                || rs.name.localizedCaseInsensitiveContains(query)
                || rs.id.localizedCaseInsensitiveContains(query)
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
                            .disabled(store.isBusy)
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
                                    Button("编辑") {
                                        editingSource = source
                                    }
                                    Button(role: .destructive) {
                                        deleteSource(source)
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

                // Lines
                let visibleLines = filteredLines
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            let isFiltered = !lineSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !lineSourceFilter.isEmpty
                            Text(isFiltered ? "线路列表 (\(visibleLines.count)/\(store.library.lines.count))" : "线路列表 (\(store.library.lines.count))")
                                .font(.headline)
                            Spacer()
                            Button {
                                editingLine = .create
                            } label: {
                                Label("新建线路", systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                        }

                        if !store.library.lines.isEmpty {
                            HStack(spacing: 10) {
                                TextField("搜索线路（名称、协议、服务器）", text: $lineSearchText)
                                    .textFieldStyle(.roundedBorder)
                                Picker("来源", selection: $lineSourceFilter) {
                                    Text("全部来源").tag("")
                                    Text("手动创建").tag("__manual__")
                                    ForEach(store.library.sources) { source in
                                        Text(source.name).tag(source.id)
                                    }
                                }
                                .frame(maxWidth: 200)
                            }
                        }

                        if store.library.lines.isEmpty {
                            Text("暂无代理或 VPN 线路，可新建 Shadowsocks / VLESS / OpenConnect / Tailscale 或导入订阅。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                        } else if visibleLines.isEmpty {
                            Text("没有匹配的线路，请调整搜索关键词或来源筛选。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(visibleLines) { line in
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
                                            pendingDeleteTarget = .line(line)
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                    .padding(.vertical, 6)
                                    Divider()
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

    // MARK: - 3. Groups

    private var groupsTab: some View {
        let targetNames = store.library.targetDisplayNameMap()
        return ScrollView {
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
                                                do {
                                                    try await store.triggerURLTest(groupTag: group.id)
                                                } catch {
                                                    actionError = error.localizedDescription
                                                }
                                            }
                                        }
                                    }
                                    Button("编辑") {
                                        editingGroup = .edit(group)
                                    }
                                    Button(role: .destructive) {
                                        pendingDeleteTarget = .group(group)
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
                                                    do {
                                                        try await store.selectOutbound(groupTag: group.id, outboundTag: member.tag)
                                                    } catch {
                                                        actionError = error.localizedDescription
                                                    }
                                                }
                                            } label: {
                                                HStack {
                                                    Image(systemName: runtime.selected == member.tag ? "checkmark.circle.fill" : "circle")
                                                        .foregroundStyle(runtime.selected == member.tag ? XDialTheme.accent : .secondary)
                                                    Text(targetNames[member.tag] ?? member.tag)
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
                                            .disabled(!runtime.selectable)
                                        }
                                    }
                                } else {
                                    let effectiveMembers = store.library.effectiveGroupMembers(group)
                                    Text("成员数：\(effectiveMembers.count)\(group.followSourceID != nil ? "（含自动收录来源节点）" : "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)

                                    if group.mode == XDialConstants.groupModeSelector && !effectiveMembers.isEmpty {
                                        Divider()
                                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 8)], spacing: 8) {
                                            ForEach(effectiveMembers, id: \.self) { memberID in
                                                let isSelected = group.selected == memberID
                                                Button {
                                                    Task {
                                                        do {
                                                            try await store.selectOutbound(groupTag: group.id, outboundTag: memberID)
                                                        } catch {
                                                            actionError = error.localizedDescription
                                                        }
                                                    }
                                                } label: {
                                                    HStack {
                                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                            .foregroundStyle(isSelected ? XDialTheme.accent : .secondary)
                                                        Text(targetNames[memberID] ?? memberID)
                                                            .lineLimit(1)
                                                        Spacer()
                                                    }
                                                    .padding(8)
                                                    .background(
                                                        RoundedRectangle(cornerRadius: 8)
                                                            .fill(isSelected ? XDialTheme.accent.opacity(0.12) : Color.secondary.opacity(0.08))
                                                    )
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                    }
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
        let visibleRuleSets = filteredRuleSets
        let isFiltered = !ruleSetSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !ruleSetKindFilter.isEmpty
            || !ruleSetSourceFilter.isEmpty
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(isFiltered ? "规则集 (\(visibleRuleSets.count)/\(store.library.ruleSets.count))" : "规则集 (\(store.library.ruleSets.count))")
                        .font(.title2.bold())
                    Spacer()
                    Button {
                        editingRuleSet = .create
                    } label: {
                        Label("新建规则集", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }

                if !store.library.ruleSets.isEmpty {
                    HStack(spacing: 10) {
                        TextField("搜索规则集（名称、ID、URL）", text: $ruleSetSearchText)
                            .textFieldStyle(.roundedBorder)
                        Picker("类型", selection: $ruleSetKindFilter) {
                            Text("全部类型").tag("")
                            Text("内联 (inline)").tag(XDialConstants.ruleSetInline)
                            Text("远程 (remote)").tag(XDialConstants.ruleSetRemote)
                        }
                        .frame(maxWidth: 160)
                        Picker("来源", selection: $ruleSetSourceFilter) {
                            Text("全部来源").tag("")
                            Text("手动创建").tag("__manual__")
                            ForEach(store.library.sources) { source in
                                Text(source.name).tag(source.id)
                            }
                        }
                        .frame(maxWidth: 180)
                    }
                }

                if store.library.ruleSets.isEmpty {
                    ContentUnavailableView("暂无规则集", systemImage: "checklist")
                } else if visibleRuleSets.isEmpty {
                    ContentUnavailableView("没有匹配的规则集", systemImage: "magnifyingglass")
                } else {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(visibleRuleSets) { rs in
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
                                                rs.ipCIDRs.map { "CIDR \($0.count)" },
                                                rs.portRanges.map { "端口范围 \($0.count)" }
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
                                        requestDeleteRuleSet(rs)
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
            }
            .padding(20)
        }
    }

    // MARK: - 5. Diagnostics & Settings

    private var diagnosticsAndSettingsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupBox("路由与 DNS 归因分析 (Explain)") {
                    ExplainInspectorView(
                        scenarioName: store.activeScenario?.name ?? "默认",
                        onExplainAsync: { target in
                            try await store.explainAsync(target: target)
                        }
                    )
                    .padding(6)
                }

                GroupBox("通用网络设置") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                        GridRow {
                            Text("本地 HTTP / SOCKS5 混合端口").foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                Toggle("启用", isOn: $mixedPortEnabled)
                                    .onChange(of: mixedPortEnabled) { _, newValue in
                                        let currentlyEnabled = (store.library.settings.localMixedPort ?? 0) > 0
                                        guard didInitialSettingsSync, newValue != currentlyEnabled else { return }
                                        applyMixedPortSettings()
                                    }
                                TextField("7890", text: $mixedPortText)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 90)
                                    .disabled(!mixedPortEnabled)
                                    .onSubmit { applyMixedPortSettings() }
                                Button("应用") { applyMixedPortSettings() }
                                    .buttonStyle(.bordered)
                            }
                        }
                        GridRow {
                            Text("IPv6 策略").foregroundStyle(.secondary)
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
                                    .onSubmit { applyRemoteDNSSettings() }
                                TextField("/dns-query", text: $remoteDNSPath)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 140)
                                    .onSubmit { applyRemoteDNSSettings() }
                                Button("保存 DNS") { applyRemoteDNSSettings() }
                                    .buttonStyle(.bordered)
                            }
                        }
                        GridRow {
                            Text("登录时自动启动").foregroundStyle(.secondary)
                            Toggle("开机自启", isOn: Binding(
                                get: { store.library.settings.launchAtLogin ?? false },
                                set: { next in
                                    actionError = nil
                                    do {
                                        try LaunchAtLoginController.setEnabled(next)
                                        try store.updateSettings { $0.launchAtLogin = next }
                                    } catch {
                                        actionError = error.localizedDescription
                                    }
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
                                        actionError = nil
                                        do {
                                            try store.updateSettings { $0.updateChannel = next.rawValue }
                                        } catch {
                                            actionError = error.localizedDescription
                                        }
                                    }
                                )) {
                                    ForEach(UpdateChannel.allCases) { ch in
                                        Text(ch.displayName).tag(ch)
                                    }
                                }
                                .frame(maxWidth: 240)
                            }

                            Text("当前版本：\(BuildIdentity.versionDisplayString) · 身份：\(BuildIdentity.appBundleID)")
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

                            HStack(spacing: 10) {
                                Button(updateManager.isChecking ? "检查中..." : "检查更新") {
                                    Task {
                                        let ch = UpdateChannel.resolved(from: store.library.settings.updateChannel)
                                        await updateManager.checkForUpdates(channel: ch)
                                    }
                                }
                                .disabled(updateManager.isChecking)

                                if let decision = updateManager.lastDecision,
                                   let downloadURL = decision.actionDownloadURL {
                                    Button(decision.isRollbackRequired ? "下载回退版本" : "下载新版本") {
                                        NSWorkspace.shared.open(downloadURL)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(decision.isRollbackRequired ? XDialTheme.failed : XDialTheme.accent)
                                }

                                #if DEBUG
                                Button("验证清单 JSON…") {
                                    manifestTestError = nil
                                    showManifestTester = true
                                }
                                #endif
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                WorkspaceLiveLogsCard(store: store)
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
                if let manifestTestError {
                    Text(manifestTestError)
                        .font(.callout)
                        .foregroundStyle(XDialTheme.failed)
                }
            }
            .padding()
            .navigationTitle("更新清单验证")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showManifestTester = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("评估") {
                        manifestTestError = nil
                        let ch = UpdateChannel.resolved(from: store.library.settings.updateChannel)
                        do {
                            _ = try updateManager.evaluateLocalManifestData(Data(manifestTestJSON.utf8), channel: ch)
                            showManifestTester = false
                        } catch {
                            manifestTestError = error.localizedDescription
                        }
                    }
                }
            }
        }
        .frame(width: 540, height: 420)
        .xdialOpaqueSheetSurface()
    }

    // MARK: - Helpers & Actions

    private var installLocationWarningBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 2) {
                Text(AppInstallLocationHelper.isTranslocated()
                    ? "当前正处于 macOS App Translocation 隔离路径运行"
                    : "当前未在 /Applications 应用程序目录运行")
                    .font(.callout.weight(.semibold))
                Text("macOS 要求应用位于 /Applications 才能激活和加载网络系统扩展。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(isRelocatingBundle ? "正在迁移..." : "移至应用程序文件夹并重启") {
                relocateBundleToApplications()
            }
            .buttonStyle(.borderedProminent)
            .tint(XDialTheme.connecting)
            .disabled(isRelocatingBundle)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(XDialTheme.connecting.opacity(0.12))
    }

    private func relocateBundleToApplications() {
        guard !isRelocatingBundle else { return }
        actionError = nil
        isRelocatingBundle = true
        Task { @MainActor in
            do {
                let targetURL = try await Task.detached(priority: .userInitiated) {
                    try AppInstallLocationHelper.installBundleToApplications()
                }.value
                await AppInstallLocationHelper.launchInstalledBundleAndTerminate(
                    at: targetURL,
                    beforeLaunchCleanup: onBeforeRelocateRelaunch
                )
            } catch {
                isRelocatingBundle = false
                actionError = error.localizedDescription
            }
        }
    }

    private var filteredLines: [XDialLine] {
        let query = lineSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.library.lines.filter { line in
            let matchesSource: Bool
            if lineSourceFilter.isEmpty {
                matchesSource = true
            } else if lineSourceFilter == "__manual__" {
                matchesSource = (line.sourceID ?? "").isEmpty
            } else {
                matchesSource = line.sourceID == lineSourceFilter
            }
            guard matchesSource else { return false }
            guard !query.isEmpty else { return true }
            return line.name.localizedCaseInsensitiveContains(query)
                || line.type.localizedCaseInsensitiveContains(query)
                || (line.server ?? "").localizedCaseInsensitiveContains(query)
                || line.id.localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredRuleSets: [XDialRuleSet] {
        let query = ruleSetSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.library.ruleSets.filter { rs in
            if !ruleSetKindFilter.isEmpty && rs.kind != ruleSetKindFilter {
                return false
            }
            if !ruleSetSourceFilter.isEmpty {
                if ruleSetSourceFilter == "__manual__" {
                    if !(rs.sourceID ?? "").isEmpty { return false }
                } else if rs.sourceID != ruleSetSourceFilter {
                    return false
                }
            }
            guard !query.isEmpty else { return true }
            return rs.name.localizedCaseInsensitiveContains(query)
                || rs.id.localizedCaseInsensitiveContains(query)
                || (rs.url ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    private func consumeDeepLinkIfNeeded() {
        guard let link = deepLink else { return }
        deepLink = nil
        selectedSection = .linesAndSources
        switch link {
        case .openConnectAuth:
            showOpenConnectSheet = true
        case .tailscale(let endpointTag):
            if let matched = store.tailscaleEndpoints.first(where: { $0.endpointTag == endpointTag })
                ?? store.tailscaleEndpoints.first {
                inspectingTailscale = matched
            } else if let auth = store.activeTailscaleAuthURL {
                inspectingTailscale = TailscaleRuntimeSnapshot(
                    endpointTag: auth.endpointTag,
                    backendState: "NeedsLogin",
                    authURL: auth.url.absoluteString
                )
            }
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

    private func syncSettingsFields(force: Bool = false) {
        let settings = store.library.settings
        if force || !didInitialSettingsSync || settings.localMixedPort != lastSyncedMixedPort {
            let port = settings.localMixedPort ?? 0
            mixedPortEnabled = port > 0
            mixedPortText = port > 0 ? String(port) : "7890"
            lastSyncedMixedPort = settings.localMixedPort
        }
        if force || !didInitialSettingsSync || settings.remoteDNSServer != lastSyncedRemoteDNSServer {
            remoteDNSServer = settings.remoteDNSServer ?? "1.1.1.1"
            lastSyncedRemoteDNSServer = settings.remoteDNSServer
        }
        if force || !didInitialSettingsSync || settings.remoteDNSPath != lastSyncedRemoteDNSPath {
            remoteDNSPath = settings.remoteDNSPath ?? "/dns-query"
            lastSyncedRemoteDNSPath = settings.remoteDNSPath
        }
        didInitialSettingsSync = true
    }

    private func commitScenarioName(_ scenario: XDialScenario) {
        let trimmed = scenarioNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != scenario.name else { return }
        var copy = scenario
        copy.name = trimmed
        saveScenarioQuietly(copy)
    }

    private func deleteSource(_ source: XDialSource) {
        actionError = nil
        do {
            try store.deleteSource(id: source.id, forceCascade: false)
            if lineSourceFilter == source.id { lineSourceFilter = "" }
            if ruleSetSourceFilter == source.id { ruleSetSourceFilter = "" }
        } catch {
            store.clearError()
            pendingCascadeDeleteSource = (source, error.localizedDescription)
        }
    }

    private func deleteGroup(_ id: String) {
        actionError = nil
        do {
            try store.deleteGroup(id: id)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func requestDeleteRuleSet(_ rs: XDialRuleSet) {
        actionError = nil
        let refs = store.library.referencesToRuleSet(rs.id)
        if !refs.isEmpty {
            pendingCascadeDeleteRuleSet = (rs, refs)
            return
        }
        do {
            try store.deleteRuleSet(id: rs.id)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func applyMixedPortSettings() {
        actionError = nil
        if mixedPortEnabled {
            let trimmed = mixedPortText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsedPort = UInt16(trimmed), parsedPort >= 1 else {
                actionError = "本地混合端口无效：请输入 1–65535 之间的整数"
                return
            }
            do {
                try store.updateSettings { settings in
                    settings.localMixedPort = parsedPort
                }
            } catch {
                actionError = error.localizedDescription
            }
        } else {
            do {
                try store.updateSettings { settings in
                    settings.localMixedPort = nil
                }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func applyRemoteDNSSettings() {
        actionError = nil
        let cleanServer = remoteDNSServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = remoteDNSPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServer.isEmpty else {
            actionError = "远端加密 DNS 服务器地址不能为空"
            return
        }
        do {
            try store.updateSettings { settings in
                settings.remoteDNSServer = cleanServer
                settings.remoteDNSPath = cleanPath.isEmpty ? "/dns-query" : cleanPath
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
        let scenario = XDialScenario(id: newID, name: clean, icon: nil, rules: [], finalLineID: XDialConstants.lineDirect)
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
        actionError = nil
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let fallbackName = url.deletingPathExtension().lastPathComponent
            let cleanName = fallbackName.isEmpty ? "本地导入" : fallbackName
            Task { @MainActor in
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer {
                            if accessed { url.stopAccessingSecurityScopedResource() }
                        }
                        return try Data(contentsOf: url)
                    }.value
                    _ = try await store.importSubscriptionAsync(
                        content: data,
                        name: cleanName,
                        sourceURL: nil
                    )
                } catch {
                    actionError = error.localizedDescription
                }
            }
        case .failure(let error):
            actionError = error.localizedDescription
        }
    }
}

private struct EndpointAuthBannersView: View {
    let store: AppStore
    let onOpenOpenConnectAuth: () -> Void
    let onOpenTailscaleAuth: (TailscaleRuntimeSnapshot) -> Void

    var body: some View {
        if let challenge = store.activeOpenConnectChallenge {
            HStack(spacing: 12) {
                Image(systemName: "key.fill")
                    .foregroundStyle(XDialTheme.connecting)
                VStack(alignment: .leading, spacing: 2) {
                    Text("OpenConnect 需要认证（\(store.library.displayName(forTargetID: challenge.endpointTag))）")
                        .font(.subheadline.weight(.semibold))
                    if !challenge.challenge.message.isEmpty {
                        Text(challenge.challenge.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button("立即认证", action: onOpenOpenConnectAuth)
                    .buttonStyle(.borderedProminent)
                    .tint(XDialTheme.connecting)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(XDialTheme.connecting.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(XDialTheme.connecting.opacity(0.4), lineWidth: 1)
            )
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }

        if let tsAuth = store.activeTailscaleAuthURL {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.key.fill")
                    .foregroundStyle(XDialTheme.connecting)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tailscale 需要登录授权（\(store.library.displayName(forTargetID: tsAuth.endpointTag))）")
                        .font(.subheadline.weight(.semibold))
                    Text("点击打开授权链接或扫描二维码完成设备接入")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("打开登录授权") {
                    let snapshot = store.tailscaleEndpoints.first(where: { $0.endpointTag == tsAuth.endpointTag })
                        ?? TailscaleRuntimeSnapshot(
                            endpointTag: tsAuth.endpointTag,
                            backendState: "NeedsLogin",
                            authURL: tsAuth.url.absoluteString
                        )
                    onOpenTailscaleAuth(snapshot)
                }
                .buttonStyle(.borderedProminent)
                .tint(XDialTheme.connecting)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(XDialTheme.connecting.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(XDialTheme.connecting.opacity(0.4), lineWidth: 1)
            )
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }
}

private struct WorkspaceLiveLogsCard: View {
    let store: AppStore

    @State private var logSearchText = ""
    @State private var minLogLevel: Int32 = 0

    var body: some View {
        let query = logSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let visibleLogs = Array(
            store.logs
                .filter { entry in
                    entry.level >= minLogLevel
                        && (query.isEmpty || entry.message.localizedCaseInsensitiveContains(query))
                }
                .suffix(120)
                .reversed()
        )

        return GroupBox("实时结构化运行日志") {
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
                    Button("复制全部") {
                        copyLogsToPasteboard(visibleLogs)
                    }
                    .disabled(visibleLogs.isEmpty)
                    Button("清空") {
                        store.commandStreams.clearLogs()
                    }
                }

                if visibleLogs.isEmpty {
                    Text("暂无匹配日志（连接隧道后将通过 Libbox 实时推送）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(visibleLogs) { entry in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(XDialTheme.formatLogTime(entry.timestamp))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Text(entry.message)
                                        .font(.caption.monospaced())
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contextMenu {
                                    Button("复制该行") {
                                        copyLogsToPasteboard([entry])
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 320)
                }
            }
            .padding(6)
        }
    }

    private func copyLogsToPasteboard(_ entries: [RuntimeLogEntry]) {
        let text = entries
            .map { "[\(XDialTheme.formatLogTime($0.timestamp))] \($0.message)" }
            .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
