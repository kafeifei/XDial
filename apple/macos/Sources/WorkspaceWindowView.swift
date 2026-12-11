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
    case tailscale(String)
}

public struct WorkspaceWindowView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    @Bindable var updateManager: UpdateReleaseManager
    let recovery: LibraryRecoveryModel
    /// Owns the OpenConnect authentication sheet: which endpoint it shows and when it comes up.
    let openConnectAuth: OpenConnectAuthPresenter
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
    @State private var pendingDeleteTarget: PendingDeleteTarget?
    /// A confirmed delete the store refused because of references a forced delete would resolve.
    @State private var forcedDeletionOffer: DeletionImpact?
    @State private var presentedWarningList: WarningListContent?
    @State private var showMigrationReport = false
    @State private var compileWarningsExpanded = false
    @State private var isRelocatingBundle = false
    @State private var actionError: String?
    @State private var launchAtLoginStatus: LaunchAtLoginStatus = .notRegistered
    @State private var launchAtLoginError: String?
    @AppStorage(AutoUpdateCheckPolicy.enabledDefaultsKey) private var autoCheckUpdates = true

    private let onBeforeRelocateRelaunch: (@MainActor () async -> Void)?

    private enum PendingDeleteTarget {
        case scenario(XDialScenario)
        /// A source, line, group or rule set, together with the store's preview of what deleting it does.
        case object(DeletionImpact)

        var title: String {
            switch self {
            case .scenario(let scenario):
                return "确认删除场景「\(scenario.name)」？"
            case .object(let impact):
                return "确认删除\(impact.kind.displayName)「\(impact.objectName)」？"
            }
        }

        var message: String {
            switch self {
            case .scenario:
                return "删除后将移除该场景及其分流规则配置，且无法恢复。"
            case .object(let impact):
                return WorkspaceWindowView.deletionConsequences(impact)
            }
        }

        var confirmTitle: String {
            switch self {
            case .scenario:
                return "删除"
            case .object(let impact):
                return WorkspaceWindowView.deletionConfirmTitle(impact)
            }
        }
    }

    /// A complete warning list shown in a sheet ("查看全部 N 条警告").
    private struct WarningListContent: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let warnings: [String]
        /// The list belongs to `AppStore.lastSubscriptionWarningReport`, which is cleared once it was read.
        let clearsSubscriptionReportOnClose: Bool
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
        recovery: LibraryRecoveryModel,
        openConnectAuth: OpenConnectAuthPresenter,
        deepLink: Binding<WorkspaceDeepLink?> = .constant(nil),
        onBeforeRelocateRelaunch: (@MainActor () async -> Void)? = nil
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.updateManager = updateManager
        self.recovery = recovery
        self.openConnectAuth = openConnectAuth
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
        // Until the library is loaded there is nothing real behind any of the tabs.
        .disabled(!store.isBootstrapped)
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

            if store.isBootstrapped {
                loadedLibraryBars
                detailContent
            } else {
                if let actionError {
                    alertBar(message: actionError, tint: XDialTheme.failed) {
                        self.actionError = nil
                    }
                }
                libraryUnavailableContent
            }
        }
        .background(XDialTheme.windowCanvas)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                LiveTrafficRateBadge(store: store, compact: true)
                connectionToolbarButton
            }
        }
    }

    /// Banners above the tab content. Only built once the library is loaded.
    @ViewBuilder
    private var loadedLibraryBars: some View {
        if let backupURL = recovery.backupURL {
            libraryBackupNoticeBar(backupURL)
        }

        if store.connectionPhase.isConnected && store.hasPendingRuntimeChanges {
            PendingRuntimeChangesBanner(
                compact: false,
                isApplying: store.isBusy,
                scenarioSwitch: store.pendingScenarioSwitch,
                errorMessage: store.pendingRuntimeChangesError
            ) {
                Task { await applyPendingChanges() }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }

        ConnectionAdvisoryView(
            store: store,
            compact: false,
            onReconnect: { Task { await connectFromAdvisory() } },
            onStopReconnecting: { Task { await store.disconnect() } }
        )

        EndpointAuthBannersView(
            store: store,
            onOpenOpenConnectAuth: { endpointTag in
                requestOpenConnectAuth(endpointTag: endpointTag)
            },
            onOpenTailscaleAuth: { snapshot in
                inspectingTailscale = snapshot
            }
        )

        if let summary = store.migrationSummary {
            migrationSummaryBar(summary)
        }

        if let err = actionError ?? store.lastError {
            alertBar(message: err, tint: XDialTheme.failed) {
                actionError = nil
                store.clearError()
            }
        } else if let notice = store.lastNotice, !isCoveredByMigrationBanner(notice) {
            alertBar(message: notice, tint: XDialTheme.connected) {
                store.clearNotice()
            }
        }

        if let report = store.lastSubscriptionWarningReport {
            subscriptionWarningBar(report)
        }
    }

    private var connectionToolbarButton: some View {
        let control = ConnectionControlState(store: store)
        return Button {
            Task { await toggleConnection() }
        } label: {
            Label(control.longTitle, systemImage: control.systemImage)
        }
        .tint(control.showsStopAction ? XDialTheme.failed : XDialTheme.accent)
        // Stopping (a tunnel, or a connect that is still in flight no matter who started it) is always
        // possible; only starting a new connection waits for the store and needs a loaded library.
        .disabled(control.isDisabled)
        .help(control.statusText)
    }

    /// Shown instead of every configuration tab until the library is loaded. The store only holds a
    /// placeholder library meanwhile, which must not be presented (or edited) as the user's configuration.
    @ViewBuilder
    private var libraryUnavailableContent: some View {
        if let failure = store.bootstrapFailure {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    GroupBox {
                        LibraryRecoveryPanel(failure: failure, recovery: recovery, compact: false)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // Still useful while recovering: the extension state, and an update that may carry the fix.
                    HStack(alignment: .top, spacing: 14) {
                        systemExtensionBox
                        updateBox
                    }
                }
                .padding(20)
            }
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在加载配置库…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func libraryBackupNoticeBar(_ backupURL: URL) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.checkmark")
                .foregroundStyle(XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 2) {
                Text("无法读取的配置库已备份，当前使用的是全新的配置库")
                    .font(.callout.weight(.semibold))
                Text(backupURL.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("在访达中显示") {
                recovery.revealBackupInFinder()
            }
            Button("关闭") {
                recovery.dismissBackupNotice()
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(XDialTheme.connecting.opacity(0.12))
    }

    private func migrationSummaryBar(_ summary: MigrationSummary) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "shippingbox")
                .foregroundStyle(summary.warnings.isEmpty ? XDialTheme.connected : XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 2) {
                Text("已从旧版配置库迁移：\(Self.migrationCounts(summary))")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(Self.migrationDetailLine(summary, date: store.migrationSummaryDate))
                    .font(.caption)
                    .foregroundStyle(summary.warnings.isEmpty ? Color.secondary : XDialTheme.connecting)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(summary.warnings.isEmpty ? "查看迁移报告" : "查看全部 \(summary.warnings.count) 条警告") {
                showMigrationReport = true
            }
            Button("知道了") {
                dismissMigrationSummary()
            }
            .buttonStyle(.borderless)
            .help("不再显示这份迁移报告")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background((summary.warnings.isEmpty ? XDialTheme.connected : XDialTheme.connecting).opacity(0.12))
    }

    /// Right after a migration the store also posts a one-time "已从旧版配置库迁移 …" notice. The banner
    /// says the same and more, so that notice is not shown next to it.
    private func isCoveredByMigrationBanner(_ notice: String) -> Bool {
        store.migrationSummary != nil && notice.hasPrefix(Self.migrationNoticePrefix)
    }

    private static let migrationNoticePrefix = "已从旧版配置库迁移"

    private func dismissMigrationSummary() {
        // The notice the banner stood in for must not surface now that the banner goes away.
        if let notice = store.lastNotice, isCoveredByMigrationBanner(notice) {
            store.clearNotice()
        }
        store.dismissMigrationSummary()
    }

    private static func migrationCounts(_ summary: MigrationSummary) -> String {
        var parts = ["\(summary.importedProfiles) 个配置", "\(summary.importedLines) 条线路"]
        if summary.importedRuleSets > 0 {
            parts.append("\(summary.importedRuleSets) 个规则集")
        }
        if summary.importedScenarios > 0 {
            parts.append("\(summary.importedScenarios) 个场景")
        }
        return parts.joined(separator: "、")
    }

    private static func migrationDetailLine(_ summary: MigrationSummary, date: Date?) -> String {
        let warningText = summary.warnings.isEmpty
            ? "没有警告"
            : "\(summary.warnings.count) 条警告或跳过项，建议看一下"
        guard let date else {
            return warningText
        }
        return "\(warningText) · 迁移于 \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    private func subscriptionWarningBar(_ report: SubscriptionWarningReport) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(XDialTheme.connecting)
            Text("订阅「\(report.sourceName)」\(Self.operationLabel(report.operation))时有 \(report.warnings.count) 条警告")
                .font(.callout)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("查看全部 \(report.warnings.count) 条警告") {
                presentedWarningList = WarningListContent(
                    title: "订阅警告",
                    subtitle: "「\(report.sourceName)」\(Self.operationLabel(report.operation))时产生，共 \(report.warnings.count) 条",
                    warnings: report.warnings,
                    clearsSubscriptionReportOnClose: true
                )
            }
            Button("关闭") {
                store.clearSubscriptionWarningReport()
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(XDialTheme.connecting.opacity(0.12))
    }

    private static func operationLabel(_ operation: SubscriptionWarningReport.Operation) -> String {
        switch operation {
        case .imported:
            return "导入"
        case .refreshed:
            return "刷新"
        case .autoUpdated:
            return "自动更新"
        }
    }

    private func applyLifecycleModifiers<Content: View>(to content: Content) -> some View {
        content
            .onAppear {
                syncSettingsFields(force: true)
                refreshLaunchAtLoginStatus()
                if selectedScenarioID == nil {
                    selectedScenarioID = store.activeScenarioID
                }
                scenarioNameDraft = currentEditingScenario?.name ?? ""
                if newRuleSetID.isEmpty {
                    newRuleSetID = store.library.ruleSets.first?.id ?? ""
                }
                consumeDeepLinkIfNeeded()
            }
            .onChange(of: store.isBootstrapped) { _, loaded in
                // The placeholder library was just replaced by the real one (launch, or a recovery action):
                // re-seed everything that was derived from it.
                guard loaded else { return }
                syncSettingsFields(force: true)
                selectedScenarioID = store.activeScenarioID
                scenarioNameDraft = currentEditingScenario?.name ?? ""
                newRuleSetID = store.library.ruleSets.first?.id ?? ""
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
                // Leaving a tab discards drafts that were typed but never applied.
                syncSettingsFields(force: true)
                scenarioNameDraft = currentEditingScenario?.name ?? ""
                launchAtLoginError = nil
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                // The user may have flipped the login item in System Settings while we were in the background.
                refreshLaunchAtLoginStatus()
            }
            .onChange(of: currentEditingScenario?.id) { _, _ in
                scenarioNameDraft = currentEditingScenario?.name ?? ""
            }
            .onChange(of: deepLink) { _, _ in
                consumeDeepLinkIfNeeded()
            }
    }

    /// The manual "去认证" entry points (banner, endpoint card): ends a postponement and shows the sheet
    /// even if it was shown before.
    private func requestOpenConnectAuth(endpointTag: String) {
        actionError = nil
        if openConnectAuth.presentManually(endpointTag: endpointTag) == .nothingPending {
            actionError = "「\(store.library.displayName(forTargetID: endpointTag))」当前没有待处理的 OpenConnect 认证"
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
            .sheet(item: $presentedWarningList) { content in
                WarningListSheet(
                    title: content.title,
                    subtitle: content.subtitle,
                    warnings: content.warnings,
                    acknowledgeTitle: nil,
                    onAcknowledge: nil,
                    onClose: {
                        if content.clearsSubscriptionReportOnClose {
                            store.clearSubscriptionWarningReport()
                        }
                    }
                )
            }
            .sheet(isPresented: $showMigrationReport) {
                migrationReportSheet
            }
    }

    /// The sheet follows the endpoint's live challenge, so the next step of a multi-step login replaces
    /// the form in place. Once the challenge is gone the presenter takes the sheet down.
    @ViewBuilder
    private func openConnectAuthSheet(for target: OpenConnectAuthPresenter.Target) -> some View {
        let endpointTag = target.endpointTag
        if let challenge = store.openConnectEndpoints.first(where: { $0.endpointTag == endpointTag })?.authChallenge {
            OpenConnectAuthSheet(
                endpointTag: endpointTag,
                challenge: challenge,
                onSubmitForm: { values in
                    try await store.submitOpenConnectForm(
                        endpointTag: endpointTag,
                        challengeID: challenge.id,
                        values: values
                    )
                },
                onSubmitBrowserAuth: { finalURL, cookies, headers in
                    try await store.submitOpenConnectBrowserResult(
                        endpointTag: endpointTag,
                        challengeID: challenge.id,
                        finalURL: finalURL,
                        cookies: cookies,
                        headers: headers
                    )
                },
                onCancel: {
                    try await store.cancelOpenConnectAuth(
                        endpointTag: endpointTag,
                        challengeID: challenge.id
                    )
                }
            )
        }
    }

    @ViewBuilder
    private var migrationReportSheet: some View {
        if let summary = store.migrationSummary {
            WarningListSheet(
                title: "旧版配置库迁移报告",
                subtitle: "迁移了 \(Self.migrationCounts(summary))。\(Self.migrationDetailLine(summary, date: store.migrationSummaryDate))。",
                warnings: summary.warnings,
                emptyText: "迁移过程没有产生警告，也没有跳过任何内容。",
                acknowledgeTitle: "知道了",
                onAcknowledge: {
                    showMigrationReport = false
                    dismissMigrationSummary()
                },
                onClose: nil
            )
        }
    }

    private func applyEndpointSheets<Content: View>(to content: Content) -> some View {
        // SwiftUI evaluates the sheet binding outside this view's body; reading the target here is what
        // makes the view follow the presenter.
        _ = openConnectAuth.target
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
            .sheet(item: openConnectAuth.sheetBinding) { target in
                openConnectAuthSheet(for: target)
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
                forcedDeletionOffer.map { "「\($0.objectName)」仍被引用" } ?? "仍被引用",
                isPresented: Binding(
                    get: { forcedDeletionOffer != nil },
                    set: { if !$0 { forcedDeletionOffer = nil } }
                ),
                presenting: forcedDeletionOffer
            ) { impact in
                Button("取消", role: .cancel) {
                    forcedDeletionOffer = nil
                }
                Button(Self.deletionConfirmTitle(impact), role: .destructive) {
                    forcedDeletionOffer = nil
                    performDeletion(impact, force: true)
                }
            } message: { impact in
                Text(Self.deletionConsequences(impact))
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
                Button(target.confirmTitle, role: .destructive) {
                    pendingDeleteTarget = nil
                    switch target {
                    case .scenario(let scenario):
                        deleteScenario(scenario.id)
                    case .object(let impact):
                        // Forced only when the dialog said so, i.e. the preview already listed the references.
                        performDeletion(impact, force: impact.requiresForce)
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
        let control = ConnectionControlState(store: store)
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 6) {
                Circle()
                    .fill(control.statusColor)
                    .frame(width: 8, height: 8)
                Text(control.statusText)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                    .help(control.statusText)
            }
            if let reason = store.automaticReconnectStoppedReason, !reason.isEmpty {
                Text("已停止自动重连")
                    .font(.caption2)
                    .foregroundStyle(XDialTheme.failed)
                    .lineLimit(1)
                    .help("已停止自动重连：\(reason)")
            }
            if store.isCommandStreamUnavailable {
                Text("实时状态暂不可用")
                    .font(.caption2)
                    .foregroundStyle(XDialTheme.connecting)
                    .lineLimit(1)
                    .help("实时状态暂不可用（流量、节点与认证提示可能不更新）")
            }
            if store.isBootstrapped {
                // While connected the tunnel may still be running another scenario than the selected one.
                Text(store.appliedScenario?.name ?? store.activeScenario?.name ?? "未选择场景")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !store.lastCompileWarnings.isEmpty {
                    Button {
                        selectedSection = .diagnostics
                        compileWarningsExpanded = true
                    } label: {
                        Label("配置编译警告 \(store.lastCompileWarnings.count) 条", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(XDialTheme.connecting)
                    }
                    .buttonStyle(.plain)
                    .help("在“诊断与通用”里查看全部编译警告")
                }
            }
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

                    if !store.connectionPhase.isActive && scenario.id != store.activeScenarioID {
                        Button("设为当前场景") {
                            selectScenarioOnly(scenario.id)
                        }
                        .help("只选中，不建立连接；下次连接时使用这个场景")
                    }

                    let primary = scenarioPrimaryAction(for: scenario)
                    Button {
                        Task { await activateAndSwitchScenario(scenario.id) }
                    } label: {
                        Label(primary.title, systemImage: primary.systemImage)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy || !primary.isActionable)
                    .help(primary.help)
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

    private struct ScenarioPrimaryAction {
        let title: String
        let systemImage: String
        let help: String
        let isActionable: Bool
    }

    /// Every actionable variant ends up in `AppStore.connect(scenarioID:)`, which (re)loads the whole tunnel,
    /// so the wording here has to say "connect" or "reload" rather than a vague "apply".
    private func scenarioPrimaryAction(for scenario: XDialScenario) -> ScenarioPrimaryAction {
        let phase = store.connectionPhase
        guard phase.isActive else {
            return ScenarioPrimaryAction(
                title: "连接此场景",
                systemImage: "play.fill",
                help: "设为当前场景并建立隧道",
                isActionable: true
            )
        }
        let runningScenarioID = store.appliedScenarioID ?? store.activeScenarioID
        if phase.isConnected && scenario.id == runningScenarioID {
            if store.hasPendingRuntimeChanges {
                return ScenarioPrimaryAction(
                    title: "重载以应用变更",
                    systemImage: "arrow.triangle.2.circlepath",
                    help: "用最新配置重载整条隧道，现有连接会短暂中断",
                    isActionable: true
                )
            }
            return ScenarioPrimaryAction(
                title: "已连接此场景",
                systemImage: "checkmark.circle.fill",
                help: "隧道正在运行这个场景",
                isActionable: false
            )
        }
        if phase.isConnected && scenario.id == store.activeScenarioID {
            // Selected as the current scenario, but the tunnel is still running another one.
            return ScenarioPrimaryAction(
                title: "重载并切到此场景",
                systemImage: "arrow.triangle.2.circlepath",
                help: "已选中但尚未生效；点击会重载整条隧道，现有连接会短暂中断",
                isActionable: true
            )
        }
        return ScenarioPrimaryAction(
            title: "立即切换到此场景",
            systemImage: "bolt.fill",
            help: "立即重载整条隧道并切到这个场景，现有连接会短暂中断",
            isActionable: true
        )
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
                                        if let error = oc.error, !error.isEmpty {
                                            Text(error)
                                                .font(.caption)
                                                .foregroundStyle(XDialTheme.failed)
                                                .lineLimit(2)
                                                .help(error)
                                        }
                                        if !oc.ipv4.isEmpty {
                                            Text("IP: \(oc.ipv4.joined(separator: ", "))")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    openConnectAuthControls(for: oc)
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
                                        if let exitNodeText = tailscaleExitNodeText(for: ts) {
                                            Text(exitNodeText)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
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
                                        sourceAutoUpdateLines(source)
                                        if let warnings = source.importWarnings, !warnings.isEmpty {
                                            sourceWarningsLine(source, warnings: warnings)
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
                                        requestDeletion(store.sourceDeletionImpact(sourceID: source.id))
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
                                            requestDeletion(store.lineDeletionImpact(lineID: line.id))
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
                                        requestDeletion(store.groupDeletionImpact(groupID: group.id))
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
                                            let summary = inlineRuleSetSummary(rs)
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
                                        requestDeletion(store.ruleSetDeletionImpact(ruleSetID: rs.id))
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
                compileWarningsBox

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
                            VStack(alignment: .leading, spacing: 4) {
                                Picker("IPv6 策略", selection: Binding(
                                    get: { store.library.settings.normalizedIPv6Mode },
                                    set: { next in
                                        // A legacy `prefer_ipv4` reads as "自动" (it compiles identically) and is
                                        // only rewritten when the user really picks the other option.
                                        guard next != store.library.settings.normalizedIPv6Mode else { return }
                                        actionError = nil
                                        do {
                                            try store.updateSettings { $0.normalizedIPv6Mode = next }
                                        } catch {
                                            actionError = error.localizedDescription
                                        }
                                    }
                                )) {
                                    ForEach(XDialIPv6Mode.selectableModes) { mode in
                                        Text(mode.displayName).tag(mode)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 240)
                                Text(store.library.settings.normalizedIPv6Mode.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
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
                            launchAtLoginControl
                        }
                    }
                    .padding(6)
                }

                HStack(alignment: .top, spacing: 14) {
                    systemExtensionBox
                    updateBox
                }

                WorkspaceLiveLogsCard(store: store)
            }
            .padding(20)
        }
    }

    /// Warnings of the most recent successful compile; the configuration works, but something in it was
    /// adjusted or ignored.
    @ViewBuilder
    private var compileWarningsBox: some View {
        let warnings = store.lastCompileWarnings
        if !warnings.isEmpty {
            GroupBox {
                DisclosureGroup(isExpanded: $compileWarningsExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•")
                                    .foregroundStyle(.secondary)
                                Text(warning)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    Label("配置编译警告 \(warnings.count) 条", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(XDialTheme.connecting)
                }
                .padding(6)
            }
        }
    }

    private var systemExtensionBox: some View {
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
                    .help("向 macOS 提交系统扩展激活请求；首次安装或扩展有新版本时需要")
                    Button("刷新状态") {
                        Task { await extensionInstaller.refreshStatus() }
                    }
                    .help("只查询当前状态，不提交激活请求")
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
    }

    private var updateBox: some View {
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
                    // The channel is stored in the library; without one it can neither be read nor changed.
                    .disabled(!store.isBootstrapped)
                }
                if !store.isBootstrapped {
                    Text("配置库未加载，暂按默认通道检查更新。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("当前版本：\(BuildIdentity.versionDisplayString) · 身份：\(BuildIdentity.appBundleID)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("自动检查更新", isOn: $autoCheckUpdates)
                    .disabled(BuildIdentity.isDevelopmentIdentity)
                    .onChange(of: autoCheckUpdates) { _, isOn in
                        guard isOn, updateManager.lastCheckedAt == nil else { return }
                        Task {
                            let ch = UpdateChannel.resolved(from: store.library.settings.updateChannel)
                            await updateManager.checkForUpdates(channel: ch)
                        }
                    }
                Text(BuildIdentity.isDevelopmentIdentity
                    ? "Debug 身份不检查正式版更新源。"
                    : "启动后及之后每 24 小时检查一次；发现新版本只提示，不会自动下载或安装。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let checkedAt = updateManager.lastCheckedAt {
                    Text("上次检查：\(checkedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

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
            reportConnectFailure(error)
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

    // MARK: - Deletion

    /// Entry point of every delete button for sources, lines, groups and rule sets. `impact` is the store's
    /// own preview, so the dialog describes exactly what the delete will do.
    private func requestDeletion(_ impact: DeletionImpact) {
        actionError = nil
        guard impact.exists else {
            actionError = "\(impact.kind.displayName)「\(impact.objectName)」已经不存在"
            return
        }
        if impact.isBlocked && !impact.requiresForce {
            // Nothing to confirm: the store would refuse and there is no forced variant (lines, groups).
            actionError = impact.blockedMessage
            return
        }
        pendingDeleteTarget = .object(impact)
    }

    /// Runs a confirmed delete. `force` is set only when the confirmation itself announced a forced delete.
    /// When the store still refuses (the library changed since the preview), a forced delete is offered only
    /// if the store says one would resolve it; any other failure is shown as the error it is.
    private func performDeletion(_ impact: DeletionImpact, force: Bool) {
        actionError = nil
        do {
            switch impact.kind {
            case .source:
                try store.deleteSource(id: impact.objectID, forceCascade: force)
                if lineSourceFilter == impact.objectID { lineSourceFilter = "" }
                if ruleSetSourceFilter == impact.objectID { ruleSetSourceFilter = "" }
            case .line:
                try store.deleteLine(id: impact.objectID)
            case .group:
                try store.deleteGroup(id: impact.objectID)
            case .ruleSet:
                try store.deleteRuleSet(id: impact.objectID, removeReferencingRules: force)
            case .scenario:
                try store.deleteScenario(id: impact.objectID)
                selectedScenarioID = store.activeScenarioID
            }
        } catch {
            if AppStoreError.isDeletionRequiringForce(error),
               let blocked = AppStoreError.blockedDeletionImpact(from: error) {
                // The follow-up dialog explains the refusal; the store's error bar would only repeat it.
                store.clearError()
                forcedDeletionOffer = blocked
            } else {
                actionError = error.localizedDescription
            }
        }
    }

    /// Dialog text for a delete, built from the store's preview. When the delete has to be forced it names
    /// what still references the object and lists what forcing rewrites.
    fileprivate nonisolated static func deletionConsequences(_ impact: DeletionImpact) -> String {
        var paragraphs: [String] = []
        if impact.requiresForce {
            let references = impact.blockingReferences.joined(separator: "、")
            paragraphs.append("它仍被 \(references) 引用。继续删除会连同这些引用一起处理：")
        }
        let details = impact.summaryLines
        if !details.isEmpty {
            paragraphs.append(details.map { "• \($0)" }.joined(separator: "\n"))
        } else if !impact.requiresForce {
            paragraphs.append("只删除它本身，不影响其它配置。")
        }
        paragraphs.append("删除后无法恢复。")
        return paragraphs.joined(separator: "\n\n")
    }

    fileprivate nonisolated static func deletionConfirmTitle(_ impact: DeletionImpact) -> String {
        guard impact.requiresForce else {
            return "删除"
        }
        return impact.kind == .ruleSet ? "移除规则并删除" : "强制删除并清理引用"
    }

    // MARK: - Source Rows

    /// Automatic-update schedule and its last failure, for sources that have one.
    @ViewBuilder
    private func sourceAutoUpdateLines(_ source: XDialSource) -> some View {
        let status = SourceAutoUpdateStatus(source: source, store: store)
        if let schedule = status.scheduleText {
            Text(schedule)
                .font(.caption2)
                .foregroundStyle(status.isScheduleProblem ? XDialTheme.connecting : .secondary)
                .lineLimit(1)
        }
        if let failure = status.failureText {
            Text(failure)
                .font(.caption2)
                .foregroundStyle(XDialTheme.failed)
                .lineLimit(2)
                .help(failure)
        }
    }

    /// Warnings recorded on the source by its last import / refresh: a short preview plus the full list.
    private func sourceWarningsLine(_ source: XDialSource, warnings: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("提示：\(WarningListFormatter.summary(warnings) ?? "")")
                .font(.caption2)
                .foregroundStyle(XDialTheme.connecting)
                .lineLimit(2)
            if warnings.count > 2 {
                Button("查看全部 \(warnings.count) 条") {
                    presentedWarningList = WarningListContent(
                        title: "订阅警告",
                        subtitle: "「\(source.name)」最近一次导入或刷新时记录，共 \(warnings.count) 条",
                        warnings: warnings,
                        clearsSubscriptionReportOnClose: false
                    )
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
        }
    }

    /// Authentication state of a live OpenConnect endpoint, with "去认证" whenever the user has to act.
    @ViewBuilder
    private func openConnectAuthControls(for endpoint: OpenConnectRuntimeSnapshot) -> some View {
        let endpointTag = endpoint.endpointTag
        if store.isOpenConnectAuthDeferred(endpointTag: endpointTag) {
            // Stays this way between the gateway's repeated challenges too: none of them pops up by
            // itself until the user asks for it here.
            Text("已暂缓认证")
                .font(.caption.weight(.medium))
                .foregroundStyle(XDialTheme.connecting)
                .help("认证窗口被关掉了。在点“去认证”之前不会再自动弹出，这条线路也不会连上。")
            Button("去认证") {
                requestOpenConnectAuth(endpointTag: endpointTag)
            }
            .buttonStyle(.borderedProminent)
        } else if endpoint.authChallenge != nil {
            Text("等待认证")
                .font(.caption.weight(.medium))
                .foregroundStyle(XDialTheme.connecting)
            Button("去认证") {
                requestOpenConnectAuth(endpointTag: endpointTag)
            }
            .buttonStyle(.borderedProminent)
        } else if openConnectAuth.isAwaitingChallenge(endpointTag: endpointTag) {
            Text("等待网关重新发起认证，到时会自动弹出…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// The exit node of a live Tailscale endpoint. The library stores an IP or host name, so the peer it
    /// designates is looked up with the shared matcher instead of comparing IDs.
    private func tailscaleExitNodeText(for snapshot: TailscaleRuntimeSnapshot) -> String? {
        let stored = store.library.lines
            .first { $0.id == snapshot.endpointTag }?
            .tailscale?.exitNode?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let running = snapshot.exitNode ?? snapshot.peers.first { $0.isExitNode }
        if let running {
            let name = running.hostName.isEmpty ? running.dnsName : running.hostName
            if !stored.isEmpty, !running.matchesStoredExitNode(stored) {
                return "出口节点：\(name)（与已保存的 \(stored) 不一致，重载后生效）"
            }
            return "出口节点：\(name)"
        }
        guard !stored.isEmpty else {
            return nil
        }
        if let configured = snapshot.peer(matchingStoredExitNode: stored) {
            let name = configured.hostName.isEmpty ? configured.dnsName : configured.hostName
            return "出口节点：\(name)（已保存，尚未生效）"
        }
        return "出口节点：\(stored)（当前 Tailnet 里没有匹配的节点）"
    }

    private func inlineRuleSetSummary(_ rs: XDialRuleSet) -> String {
        let counts: [(label: String, count: Int)] = [
            ("域名", rs.domains?.count ?? 0),
            ("后缀", rs.domainSuffixes?.count ?? 0),
            ("关键词", rs.domainKeywords?.count ?? 0),
            ("正则", rs.domainRegexes?.count ?? 0),
            ("CIDR", rs.ipCIDRs?.count ?? 0),
            ("端口", rs.ports?.count ?? 0),
            ("端口范围", rs.portRanges?.count ?? 0)
        ]
        return counts
            .filter { $0.count > 0 }
            .map { "\($0.label) \($0.count)" }
            .joined(separator: " · ")
    }

    // MARK: - Launch at Login

    /// Shows the real `SMAppService` state rather than a remembered flag, so a login item switched off
    /// in System Settings is reflected here.
    @ViewBuilder
    private var launchAtLoginControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("开机自启", isOn: Binding(
                    get: { launchAtLoginStatus == .enabled || launchAtLoginStatus == .requiresApproval },
                    set: { next in setLaunchAtLogin(next) }
                ))
                .labelsHidden()
                if launchAtLoginStatus == .requiresApproval || launchAtLoginError != nil {
                    Button("打开登录项设置") {
                        LaunchAtLoginController.openLoginItemsSettings()
                    }
                }
            }
            if launchAtLoginStatus == .requiresApproval {
                Text("已登记，但还需要在“系统设置 → 通用 → 登录项与扩展”里允许 \(BuildIdentity.tunnelDisplayName)，否则登录时不会启动。")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.connecting)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let launchAtLoginError {
                Text(launchAtLoginError)
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func refreshLaunchAtLoginStatus() {
        let current = LaunchAtLoginController.status
        if launchAtLoginStatus != current {
            launchAtLoginStatus = current
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        actionError = nil
        launchAtLoginError = nil
        do {
            try LaunchAtLoginController.setEnabled(enabled)
        } catch {
            launchAtLoginError = "\(enabled ? "登记" : "取消")登录项失败：\(error.localizedDescription)"
        }
        refreshLaunchAtLoginStatus()
        // Keep the library's copy in line with what the system reports; the toggle itself never reads it.
        let effective = launchAtLoginStatus == .enabled || launchAtLoginStatus == .requiresApproval
        if (store.library.settings.launchAtLogin ?? false) != effective {
            do {
                try store.updateSettings { $0.launchAtLogin = effective }
            } catch {
                actionError = error.localizedDescription
            }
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

    /// Connect-type requests end with `connectCancelledByDisconnect` when the user stops them on purpose
    /// (the "取消" button, or disconnecting from the menu bar); that is not an error worth showing.
    private func reportConnectFailure(_ error: Error) {
        guard !AppStoreError.isUserCancellation(error) else { return }
        actionError = error.localizedDescription
    }

    private func toggleConnection() async {
        actionError = nil
        do {
            // Stops the tunnel or whatever connect is in flight (no matter who started it); connects otherwise.
            try await store.toggleConnection()
        } catch {
            reportConnectFailure(error)
        }
    }

    /// "重新连接" after automatic reconnection gave up.
    private func connectFromAdvisory() async {
        actionError = nil
        do {
            try await store.connect()
        } catch {
            reportConnectFailure(error)
        }
    }

    private func selectScenarioOnly(_ scenarioID: String) {
        actionError = nil
        do {
            try store.selectScenario(scenarioID)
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
            reportConnectFailure(error)
        }
    }

    private func createScenario() {
        let clean = newScenarioName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        // The ID is derived from the name and guaranteed free; `createScenario` still refuses a taken one
        // (`AppStoreError.objectIDConflict`) rather than replacing an existing scenario.
        let newID = store.suggestedObjectID(basedOn: clean, kind: .scenario)
        let scenario = XDialScenario(id: newID, name: clean, icon: nil, rules: [], finalLineID: XDialConstants.lineDirect)
        do {
            try store.createScenario(scenario)
            selectedScenarioID = newID
            showNewScenarioPopover = false
        } catch {
            // The popover would cover the error bar, so close it.
            showNewScenarioPopover = false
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
                        sourceURL: nil,
                        activateAfterImport: true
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
    let onOpenOpenConnectAuth: (String) -> Void
    let onOpenTailscaleAuth: (TailscaleRuntimeSnapshot) -> Void

    var body: some View {
        // One banner per endpoint that needs the user: a challenge is pending, or its authentication was
        // put off (which holds between the gateway's repeated challenges as well).
        ForEach(store.openConnectEndpoints) { endpoint in
            let isDeferred = store.isOpenConnectAuthDeferred(endpointTag: endpoint.endpointTag)
            if isDeferred || endpoint.authChallenge != nil {
                openConnectBanner(endpoint, isDeferred: isDeferred)
            }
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

    private func openConnectBanner(_ endpoint: OpenConnectRuntimeSnapshot, isDeferred: Bool) -> some View {
        let name = store.library.displayName(forTargetID: endpoint.endpointTag)
        let message = endpoint.authChallenge?.message ?? ""
        return HStack(spacing: 12) {
            Image(systemName: isDeferred ? "pause.circle.fill" : "key.fill")
                .foregroundStyle(XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 2) {
                Text(isDeferred ? "OpenConnect 已暂缓认证（\(name)）" : "OpenConnect 需要认证（\(name)）")
                    .font(.subheadline.weight(.semibold))
                if isDeferred {
                    Text("认证窗口被关掉了，这条线路在完成认证前不会连上")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button("去认证") {
                onOpenOpenConnectAuth(endpoint.endpointTag)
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

private struct WorkspaceLiveLogsCard: View {
    let store: AppStore

    @State private var logSearchText = ""
    @State private var levelFilter: LogLevelFilter = .all

    /// sing-box log levels: panic=0, fatal=1, error=2, warn=3, info=4, debug=5, trace=6 —
    /// the smaller the number, the more severe. "警告及以上" therefore keeps `level <= 3`.
    private enum LogLevelFilter: String, CaseIterable, Identifiable {
        case all
        case info
        case warn
        case error

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all:
                return "全部"
            case .info:
                return "信息及以上"
            case .warn:
                return "警告及以上"
            case .error:
                return "仅错误"
            }
        }

        /// Highest (least severe) sing-box level still shown.
        var maxLevel: Int32 {
            switch self {
            case .all:
                return Int32.max
            case .info:
                return 4
            case .warn:
                return 3
            case .error:
                return 2
            }
        }
    }

    private static func levelTint(_ level: Int32) -> Color {
        if level <= 2 {
            return XDialTheme.failed
        }
        if level == 3 {
            return XDialTheme.connecting
        }
        return .primary
    }

    var body: some View {
        let query = logSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxLevel = levelFilter.maxLevel
        let visibleLogs = Array(
            store.logs
                .filter { entry in
                    entry.level <= maxLevel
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
                    Picker("级别", selection: $levelFilter) {
                        ForEach(LogLevelFilter.allCases) { filter in
                            Text(filter.title).tag(filter)
                        }
                    }
                    .frame(width: 150)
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
                                        .foregroundStyle(Self.levelTint(entry.level))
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

/// Complete, copyable list of warnings (subscription import / refresh, legacy migration report).
private struct WarningListSheet: View {
    let title: String
    let subtitle: String
    let warnings: [String]
    var emptyText = "没有警告。"
    /// Extra confirming action ("知道了" for the migration report); `nil` leaves only "关闭".
    let acknowledgeTitle: String?
    let onAcknowledge: (() -> Void)?
    /// Runs when the sheet goes away, however it was dismissed.
    let onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if warnings.isEmpty {
                    Text(emptyText)
                        .font(.callout)
                    Spacer(minLength: 0)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(warnings.enumerated()), id: \.offset) { index, warning in
                                HStack(alignment: .top, spacing: 8) {
                                    Text("\(index + 1).")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 32, alignment: .trailing)
                                    Text(warning)
                                        .font(.callout)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .automatic) {
                    Button("复制全部") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(warnings.joined(separator: "\n"), forType: .string)
                    }
                    .disabled(warnings.isEmpty)
                }
                if let acknowledgeTitle, let onAcknowledge {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(acknowledgeTitle) {
                            onAcknowledge()
                            dismiss()
                        }
                    }
                }
            }
        }
        .frame(width: 560, height: 440)
        .xdialOpaqueSheetSurface()
        .onDisappear {
            onClose?()
        }
    }
}
