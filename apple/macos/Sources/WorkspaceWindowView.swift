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
    /// The line list (where lines that need their password again are marked).
    case lines
}

public struct WorkspaceWindowView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    @Bindable var updateManager: UpdateReleaseManager
    let recovery: LibraryRecoveryModel
    /// Owns the OpenConnect authentication sheet: which endpoint it shows and when it comes up.
    let openConnectAuth: OpenConnectAuthPresenter
    /// Whether the control socket (what the `xdial` command line talks to) is listening.
    let controlService: ControlServiceStatus
    @Binding private var deepLink: WorkspaceDeepLink?

    @State private var selectedSection: WorkspaceSection = .scenarios
    @State private var selectedScenarioID: String?
    @State private var scenarioNameDraft = ""
    @State private var showSubscriptionImport = false
    @State private var showFileImporter = false
    /// A file read for "导入文件" whose name lands in a source that is already there: asked about first.
    @State private var pendingFileImport: FileImportCollision?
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
    /// Empty means "use the default" and is stored as `nil` (the same meaning on all three platforms).
    @State private var remoteDNSServer = ""
    @State private var remoteDNSPath = ""
    /// Why the remote DNS typed above was not saved (shared rule), shown under the fields.
    @State private var remoteDNSProblem: String?
    /// Why the mixed port typed above was not saved (shared port rule), shown next to the field.
    @State private var mixedPortProblem: String?
    @State private var lastSyncedMixedPort: UInt16?
    @State private var lastSyncedRemoteDNSServer: String?
    @State private var lastSyncedRemoteDNSPath: String?
    @State private var didInitialSettingsSync = false
    @State private var newRuleSetID = ""
    @State private var newRuleTargetID = XDialConstants.lineDirect
    @State private var newRuleInvert = false
    @State private var newScenarioName = ""
    /// Why the name typed in the new-scenario popover cannot be used (shared scenario rules).
    @State private var newScenarioProblem: String?
    @State private var showNewScenarioPopover = false
    /// The new-scenario popover is on its way out (created, or cancelled): "创建" (or Return) during its
    /// closing animation must not create the scenario a second time.
    @State private var isClosingNewScenarioPopover = false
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
    @State private var showDeactivateExtensionConfirm = false
    /// The tunnel is being taken down ahead of a deactivation the user just confirmed.
    @State private var isPreparingExtensionDeactivation = false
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

        /// The scenarios that go away with this delete (a source takes the scenario its import created).
        var removedScenarioIDs: Set<String> {
            switch self {
            case .scenario(let scenario):
                return [scenario.id]
            case .object(let impact):
                return WorkspaceWindowView.removedScenarioIDs(impact)
            }
        }
    }

    /// A complete warning list shown in a sheet ("查看全部 N 条警告"), or the notes of an import
    /// ("查看 N 条提示"), which use the same list.
    private struct WarningListContent: Identifiable {
        /// What closing the sheet marks as read in the store.
        enum ReadReport {
            case none
            /// The source's report the sheet showed: only those warnings are dismissed
            /// (`AppStore.clearSubscriptionWarningReport(_:)`); what an automatic update added meanwhile,
            /// and the other sources' reports, stay.
            case subscriptionWarnings(SubscriptionWarningReport)
            /// `AppStore.lastSubscriptionNotes`.
            case subscriptionNotes
        }

        let id = UUID()
        let title: String
        let subtitle: String
        let warnings: [String]
        let clearsOnClose: ReadReport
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
        controlService: ControlServiceStatus,
        deepLink: Binding<WorkspaceDeepLink?> = .constant(nil),
        onBeforeRelocateRelaunch: (@MainActor () async -> Void)? = nil
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.updateManager = updateManager
        self.recovery = recovery
        self.openConnectAuth = openConnectAuth
        self.controlService = controlService
        self._deepLink = deepLink
        self.onBeforeRelocateRelaunch = onBeforeRelocateRelaunch
    }

    public var body: some View {
        let withLifecycle = applyLifecycleModifiers(to: splitLayoutContent)
        let withEditorSheets = applyEditorSheets(to: withLifecycle)
        let withAuthSheets = applyEndpointSheets(to: withEditorSheets)
        let withDialogs = applyDialogsAndImporter(to: withAuthSheets)
        return applyPresentationReporting(to: withDialogs)
    }

    /// A sheet, alert, dialog or panel of this window other than the OpenConnect authentication sheet is
    /// up. The window shows one at a time, so the authentication sheet waits for it.
    private var isPresentingOtherModal: Bool {
        showSubscriptionImport
            || showFileImporter
            || pendingFileImport != nil
            || editingSource != nil
            || editingLine != nil
            || editingGroup != nil
            || editingRuleSet != nil
            || inspectingTailscale != nil
            || showManifestTester
            || pendingDeleteTarget != nil
            || forcedDeletionOffer != nil
            || presentedWarningList != nil
            || showMigrationReport
            || showDeactivateExtensionConfirm
    }

    /// Keeps the authentication presenter informed, so that it neither asks for its sheet while another
    /// one has the window (SwiftUI would drop the request) nor counts a challenge as shown before it is.
    private func applyPresentationReporting<Content: View>(to content: Content) -> some View {
        content
            .onChange(of: isPresentingOtherModal, initial: true) { _, isPresenting in
                openConnectAuth.workspacePresentationDidChange(isPresentingOther: isPresenting)
            }
            .onDisappear {
                // The window is gone, and whatever it was presenting with it.
                openConnectAuth.workspacePresentationDidChange(isPresentingOther: false)
            }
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
        .onChange(of: controlService.unacknowledgedFailureReason, initial: true) { _, _ in
            announceControlServiceFailureIfNeeded()
        }
        .onChange(of: store.isBootstrapped) { _, _ in
            announceControlServiceFailureIfNeeded()
        }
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

        if let followUp = recovery.credentialResetFollowUp {
            credentialResetNoticeBar(followUp)
        }

        if store.connectionPhase.isConnected && store.hasPendingRuntimeChanges {
            PendingRuntimeChangesBanner(
                compact: false,
                // Only a connect-type request is "applying"; a subscription refresh keeps the store busy too.
                isApplying: store.isConnectInFlight,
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

        // Kept apart from the warnings: what the import did, nothing to fix.
        if let notes = store.lastSubscriptionNotes, !notes.notes.isEmpty {
            subscriptionNotesBar(notes)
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
        // possible. Starting a new connection waits for the store and needs a loaded library, and while
        // the tunnel is on its way down ("正在断开…") there is nothing to press.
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
                    // `xdial reload` is the command-line way out of this state; it needs the socket.
                    controlServiceBox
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

    /// Stays until closed or until every line has its secrets again; follows the lines still missing one.
    private func credentialResetNoticeBar(_ followUp: CredentialResetFollowUp) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "key.slash")
                .foregroundStyle(XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 2) {
                Text(followUp.title)
                    .font(.callout.weight(.semibold))
                // No `fixedSize(vertical:)`: the split view sizes its columns with a near-zero width, where
                // a fixed-height text stands one character per line and pushed the window's content
                // ~1,300 points tall (sidebar blank, everything shifted up).
                Text(followUp.detail)
                    .font(.caption)
                Text(followUp.backupNote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
            Spacer(minLength: 8)
            if selectedSection != .linesAndSources {
                Button("查看线路") {
                    selectedSection = .linesAndSources
                }
                .help(followUp.viewLinesHelp)
            }
            Button("关闭") {
                recovery.dismissCredentialResetFollowUp()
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
                Text("已从旧版配置库迁移：\(summary.countsDescription)")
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

    private static let migrationNoticePrefix = MigrationSummary.migrationNoticePrefix

    private func dismissMigrationSummary() {
        // The notice the banner stood in for must not surface now that the banner goes away.
        if let notice = store.lastNotice, isCoveredByMigrationBanner(notice) {
            store.clearNotice()
        }
        store.dismissMigrationSummary()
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

    /// The newest source's warnings (`AppStore.subscriptionWarningReports` keeps one report per source);
    /// closing it, or its list, dismisses what it showed, and the next source's report takes its place.
    private func subscriptionWarningBar(_ report: SubscriptionWarningReport) -> some View {
        let otherSources = store.subscriptionWarningReports.count - 1
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(XDialTheme.connecting)
            Text("\(sourceNoun(report.sourceID))「\(report.sourceName)」\(Self.operationLabel(report.operation))时有 \(report.warnings.count) 条警告")
                .font(.callout)
                .lineLimit(1)
            if otherSources > 0 {
                Text("另有 \(otherSources) 个来源有警告")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help("关闭这一份后，接着显示下一个来源的警告")
            }
            Spacer(minLength: 8)
            Button("查看全部 \(report.warnings.count) 条警告") {
                presentedWarningList = WarningListContent(
                    title: "\(sourceNoun(report.sourceID))警告",
                    subtitle: "「\(report.sourceName)」\(Self.operationLabel(report.operation))时产生，共 \(report.warnings.count) 条",
                    warnings: report.warnings,
                    clearsOnClose: .subscriptionWarnings(report)
                )
            }
            Button("关闭") {
                store.clearSubscriptionWarningReport(report)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(XDialTheme.connecting.opacity(0.12))
    }

    /// Neutral, unlike the warning bar: the notes only say what the import / refresh did.
    private func subscriptionNotesBar(_ report: SubscriptionNotesReport) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text("\(sourceNoun(report.sourceID))「\(report.sourceName)」\(Self.operationLabel(report.operation))时有 \(report.notes.count) 条提示")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("查看 \(report.notes.count) 条提示") {
                presentSubscriptionNotes(report)
            }
            Button("关闭") {
                store.clearSubscriptionNotes()
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.08))
    }

    private func presentSubscriptionNotes(_ report: SubscriptionNotesReport) {
        presentedWarningList = WarningListContent(
            title: "\(sourceNoun(report.sourceID))提示",
            subtitle: "「\(report.sourceName)」\(Self.operationLabel(report.operation))时记录，共 \(report.notes.count) 条。只是说明这次做了什么，不需要处理。",
            warnings: report.notes,
            clearsOnClose: .subscriptionNotes
        )
    }

    /// "订阅" for a source with a link; "来源" for one imported from a file or text, which no refresh reaches.
    private func sourceNoun(_ sourceID: String) -> String {
        store.library.sources.first(where: { $0.id == sourceID })?.url?.isEmpty == false ? "订阅" : "来源"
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
            // A scenario chosen elsewhere (the first import, the menu bar) is the one the page shows.
            .onChange(of: store.activeScenarioID) { _, activeID in
                selectedScenarioID = activeID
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
            actionError = "「\(store.endpointLineName(endpointTag))」当前没有待处理的 OpenConnect 认证"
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
                        switch content.clearsOnClose {
                        case .none:
                            break
                        case .subscriptionWarnings(let report):
                            store.clearSubscriptionWarningReport(report)
                        case .subscriptionNotes:
                            store.clearSubscriptionNotes()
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
                subtitle: "迁移了 \(summary.countsDescription)\(summary.importedSecrets > 0 ? "，\(summary.importedSecrets) 份密码、密钥等凭据已存入钥匙串" : "")。\(Self.migrationDetailLine(summary, date: store.migrationSummaryDate))。",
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
                    lineName: store.endpointLineName(snapshot.endpointTag),
                    onSelectExitNode: { stableID in
                        try await store.setTailscaleExitNode(endpointTag: snapshot.endpointTag, stableID: stableID)
                    },
                    onLogout: {
                        try await store.tailscaleLogout(endpointTag: snapshot.endpointTag)
                    }
                )
            }
            .sheet(item: openConnectAuth.sheetBinding) { target in
                // The container is there whatever the challenge is doing, so "the sheet is on screen" is
                // reported exactly when it is. Only then does the challenge count as presented.
                ZStack {
                    openConnectAuthSheet(for: target)
                }
                .onAppear {
                    openConnectAuth.sheetDidAppear(endpointTag: target.endpointTag)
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
                Text(withRunningScenarioNote(Self.deletionConsequences(impact), removing: Self.removedScenarioIDs(impact)))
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
                Text(withRunningScenarioNote(withLineRefreshNote(target.message, for: target), removing: target.removedScenarioIDs))
            }
            .confirmationDialog(
                "确认停用系统扩展？",
                isPresented: $showDeactivateExtensionConfirm,
                titleVisibility: .visible
            ) {
                Button(isTunnelUpOrComingUp ? "断开并停用" : "停用", role: .destructive) {
                    Task { await deactivateSystemExtension() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(deactivateExtensionWarning)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.yaml, .plainText, .json],
                allowsMultipleSelection: false
            ) { result in
                handleImportedFile(result)
            }
            .confirmationDialog(
                pendingFileImport?.title ?? "导入文件",
                isPresented: Binding(
                    get: { pendingFileImport != nil },
                    set: { if !$0 { pendingFileImport = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingFileImport
            ) { collision in
                // Replaces that source's lines with the file's (what the note says).
                Button(collision.updateTitle, role: .destructive) {
                    pendingFileImport = nil
                    importFileContent(collision.data, fileName: collision.fileName, as: collision.importName, updatingExisting: true)
                }
                // Checked again before importing: a name that got taken meanwhile is asked about as well.
                Button(collision.separateTitle) {
                    pendingFileImport = nil
                    importFileContent(collision.data, fileName: collision.fileName, as: collision.separateName)
                }
                Button("取消", role: .cancel) {
                    pendingFileImport = nil
                }
            } message: { collision in
                // The dialog offers "另建为…" itself: no advice to rename here.
                Text(collision.existing.consequence)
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
                    .help("实时状态暂不可用（流量、线路组状态与认证提示可能不更新）")
            }
            if store.isBootstrapped {
                // While connected the tunnel may still be running another scenario than the selected one,
                // possibly one deleted since (the shared name then says "（已删除）").
                Text(store.runningScenarioDisplayName ?? store.activeScenario?.name ?? "未选择场景")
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
            // The build number stays on the diagnostics page.
            Text("版本：v\(BuildIdentity.appMarketingVersion)\(BuildIdentity.isDevelopmentIdentity ? " · Debug" : "")")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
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
        let exits = ExitAvailabilityTable(library: store.library)
        return HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("场景列表")
                        .font(.headline)
                    Spacer()
                    Button {
                        newScenarioName = ""
                        newScenarioProblem = nil
                        isClosingNewScenarioPopover = false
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
                                .onChange(of: newScenarioName) { _, _ in
                                    newScenarioProblem = nil
                                }
                            if let newScenarioProblem {
                                Text(newScenarioProblem)
                                    .font(.caption)
                                    .foregroundStyle(XDialTheme.failed)
                                    .frame(width: 220, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack {
                                Spacer()
                                Button("取消") { closeNewScenarioPopover() }
                                    .disabled(isClosingNewScenarioPopover)
                                Button("创建") {
                                    createScenario()
                                }
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.defaultAction)
                                .disabled(isClosingNewScenarioPopover)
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
                            HStack(spacing: 6) {
                                Text(scenario.name)
                                    .font(.body.weight(scenario.id == store.activeScenarioID ? .semibold : .regular))
                                // Connected, the dot on the right tells it; as on the menu bar's cards.
                                if scenario.id == store.activeScenarioID && !store.connectionPhase.isConnected {
                                    Text("当前")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(XDialTheme.accent.opacity(0.15), in: Capsule())
                                        .foregroundStyle(XDialTheme.accent)
                                }
                            }
                            Text("兜底出口：\(targetNames[scenario.finalLineID] ?? "已删除的出口")")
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
                scenarioDetailEditor(scenario, ruleSetNames: ruleSetNames, exits: exits)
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

    private func scenarioDetailEditor(
        _ scenario: XDialScenario,
        ruleSetNames: [String: String],
        exits: ExitAvailabilityTable
    ) -> some View {
        let ruleIndexByID = Dictionary(uniqueKeysWithValues: scenario.rules.enumerated().map { ($0.element.id, $0.offset) })
        let primary = scenarioPrimaryAction(for: scenario)
        // The shared scenario rules on the scenario as saved: what stops it from connecting, all in one place.
        let scenarioProblems = XDialEditorValidation.problems(for: scenario, in: store.library)
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(scenario.name)
                                .font(.title2.bold())
                                .help("场景 ID：\(scenario.id)")
                            Text(scenario.ruleCountSummary)
                                .font(.caption)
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

                        Button {
                            Task { await activateAndSwitchScenario(scenario.id) }
                        } label: {
                            Label(primary.title, systemImage: primary.systemImage)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.isBusy || !primary.isActionable)
                        .help(primary.help)
                    }
                    // What pressing the button costs, in plain sight rather than only in its tooltip.
                    if let caption = primary.caption {
                        Text(caption)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !scenarioProblems.isEmpty {
                    scenarioProblemsBox(scenarioProblems)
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
                                }
                            }
                        }
                        GridRow {
                            Text("图标").foregroundStyle(.secondary)
                            Picker("图标", selection: Binding(
                                get: { ScenarioIconCatalog.pickerSelectionKey(for: scenario.icon) },
                                set: { nextKey in
                                    editScenarioQuietly(scenario.id) { current in
                                        current.icon = nextKey.isEmpty ? nil : nextKey
                                        return true
                                    }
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
                            Text("兜底出口").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Picker("兜底出口", selection: Binding(
                                    get: { scenario.finalLineID },
                                    set: { nextTarget in
                                        guard nextTarget != scenario.finalLineID,
                                              !rejectsUnavailableExit(nextTarget, exits: exits) else { return }
                                        editScenarioQuietly(scenario.id) { current in
                                            current.finalLineID = nextTarget
                                            return true
                                        }
                                    }
                                )) {
                                    targetOptions(exits: exits, selected: scenario.finalLineID)
                                }
                                .labelsHidden()
                                staleExitBadge(scenario.finalLineID, exits: exits)
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("有序分流规则（自上而下匹配，DNS 与路由同源生成）") {
                    VStack(alignment: .leading, spacing: 10) {
                        if scenario.rules.isEmpty {
                            Text("当前场景没有绑定规则，所有流量与 DNS 均走兜底出口。")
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
                                            ruleSetNames: ruleSetNames,
                                            exits: exits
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

                        let newRuleSetPicker = Picker("规则集", selection: $newRuleSetID) {
                            if filteredRuleSetsForScenarioPicker.isEmpty {
                                Text("无匹配规则集").tag("")
                            }
                            ForEach(filteredRuleSetsForScenarioPicker) { rs in
                                Text(rs.name).tag(rs.id)
                            }
                        }
                        .help(ruleSetNames[newRuleSetID] ?? "")
                        .frame(maxWidth: .infinity, alignment: .leading)

                        let newRuleExit = HStack(spacing: 10) {
                            // Same place as in the rows above: it says how the rule set is matched.
                            Toggle("反选", isOn: $newRuleInvert)
                                .toggleStyle(.checkbox)
                                .help(Self.invertHelp)

                            Image(systemName: "arrow.right")
                                .foregroundStyle(.secondary)

                            Picker("出口", selection: Binding(
                                get: { newRuleTargetID },
                                set: { nextTarget in
                                    guard nextTarget != newRuleTargetID,
                                          !rejectsUnavailableExit(nextTarget, exits: exits) else { return }
                                    newRuleTargetID = nextTarget
                                }
                            )) {
                                targetOptions(exits: exits, selected: newRuleTargetID, query: addRuleTargetSearchText)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            staleExitBadge(newRuleTargetID, exits: exits)
                        }

                        let addRuleButton = Button("添加规则") {
                            addRule(to: scenario)
                        }
                        .buttonStyle(.bordered)
                        .disabled(newRuleSetID.isEmpty || exits.reason(for: newRuleTargetID) != nil)

                        // Wraps like the rule rows above when the names do not fit on one line.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                newRuleSetPicker
                                newRuleExit
                                addRuleButton
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                newRuleSetPicker
                                HStack(spacing: 10) {
                                    newRuleExit
                                    addRuleButton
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

    private struct ScenarioPrimaryAction {
        let title: String
        let systemImage: String
        let help: String
        /// What pressing the button costs, shown under it.
        var caption: String? = nil
        let isActionable: Bool
    }

    private static let reloadCostCaption = "会重载整条隧道，现有连接会短暂中断"

    /// Every actionable variant ends up in `AppStore.connect(scenarioID:)`, which (re)loads the whole
    /// tunnel. The buttons are named as everywhere else ("立即应用", as on the pending-changes banner, and
    /// "立即切换到此场景"); that a reload interrupts existing connections is said in the caption under
    /// the button.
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
                    title: "立即应用",
                    systemImage: "arrow.triangle.2.circlepath",
                    help: "配置已保存，隧道还在用旧配置；点击后按最新配置重载",
                    caption: Self.reloadCostCaption,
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
                title: "立即切换到此场景",
                systemImage: "arrow.triangle.2.circlepath",
                help: "已选为当前场景，但隧道还在运行另一个场景；点击后切过来",
                caption: Self.reloadCostCaption,
                isActionable: true
            )
        }
        return ScenarioPrimaryAction(
            title: "立即切换到此场景",
            systemImage: "bolt.fill",
            help: "把这个场景设为当前场景并让隧道切过来",
            caption: Self.reloadCostCaption,
            isActionable: true
        )
    }

    private func scenarioRuleRow(
        scenario: XDialScenario,
        index: Int,
        rule: XDialScenarioRule,
        ruleSetNames: [String: String],
        exits: ExitAvailabilityTable
    ) -> some View {
        let ruleSetIsMissing = ruleSetNames[rule.ruleSetID] == nil
        let number = Text("#\(index + 1)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 26, alignment: .leading)

        let enabledToggle = Toggle("启用", isOn: Binding(
            get: { rule.isEnabled },
            set: { isOn in
                editScenarioRule(scenario.id, rule: rule, renderedAt: index) { rules, at in
                    rules[at].enabled = isOn
                }
            }
        ))
        .labelsHidden()
        .help("启用或停用这条规则")

        // Changed in place: the rule keeps its position, its exit and both switches.
        let ruleSetPicker = Picker("规则集", selection: Binding(
            get: { rule.ruleSetID },
            set: { nextRuleSetID in
                guard nextRuleSetID != rule.ruleSetID else { return }
                editScenarioRule(scenario.id, rule: rule, renderedAt: index) { rules, at in
                    rules[at].ruleSetID = nextRuleSetID
                }
            }
        )) {
            if ruleSetIsMissing {
                Text("已删除的规则集").tag(rule.ruleSetID)
            }
            ForEach(store.library.ruleSets) { ruleSet in
                Text(ruleSet.name).tag(ruleSet.id)
            }
        }
        .labelsHidden()
        .help(ruleSetNames[rule.ruleSetID] ?? "已删除的规则集")
        .frame(maxWidth: .infinity, alignment: .leading)

        let missingRuleSetBadge = Group {
            if ruleSetIsMissing {
                staleBadge(help: "这个规则集已删除，这条规则不会生效。请换一个规则集，或删除这条规则。")
            }
        }

        let invertToggle = Toggle("反选", isOn: Binding(
            get: { rule.invert == true },
            set: { isOn in
                editScenarioRule(scenario.id, rule: rule, renderedAt: index) { rules, at in
                    rules[at].invert = isOn ? true : nil
                }
            }
        ))
        .toggleStyle(.checkbox)
        .help(Self.invertHelp)

        let arrow = Image(systemName: "arrow.right")
            .font(.caption)
            .foregroundStyle(.secondary)

        let exitPicker = Picker("出口", selection: Binding(
            get: { rule.lineID },
            set: { newLineID in
                guard newLineID != rule.lineID,
                      !rejectsUnavailableExit(newLineID, exits: exits) else { return }
                editScenarioRule(scenario.id, rule: rule, renderedAt: index) { rules, at in
                    rules[at].lineID = newLineID
                }
            }
        )) {
            targetOptions(exits: exits, selected: rule.lineID)
        }
        .labelsHidden()
        .help(exitTitle(rule.lineID))
        .frame(maxWidth: .infinity, alignment: .leading)

        let moveAndDelete = HStack(spacing: 10) {
            Button {
                moveRule(rule, renderedAt: index, inScenario: scenario.id, direction: -1)
            } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)

            Button {
                moveRule(rule, renderedAt: index, inScenario: scenario.id, direction: 1)
            } label: {
                Image(systemName: "arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(index >= scenario.rules.count - 1)

            Button(role: .destructive) {
                // Removing a rule can only take problems away (and renumber the rest).
                editScenarioRule(scenario.id, rule: rule, renderedAt: index, isGated: false) { rules, at in
                    rules.remove(at: at)
                }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }

        // One line when the pickers can show their whole names. Otherwise (imported rule sets of a source
        // share its name as a prefix, "Lab · …", and narrow pickers cut off what follows) the exit goes to
        // a second line and the rule set picker has the first to itself.
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                number
                enabledToggle
                ruleSetPicker
                missingRuleSetBadge
                invertToggle
                arrow
                exitPicker
                staleExitBadge(rule.lineID, exits: exits)
                moveAndDelete
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    number
                    enabledToggle
                    ruleSetPicker
                    missingRuleSetBadge
                    moveAndDelete
                }
                HStack(spacing: 10) {
                    invertToggle
                    arrow
                    exitPicker
                    staleExitBadge(rule.lineID, exits: exits)
                }
                .padding(.leading, 36)
            }
        }
        .padding(.vertical, 4)
    }

    private static let invertHelp = "反选：不在这个规则集里的流量走右边的出口"

    /// Everything the shared scenario rules find wrong with the scenario as it is saved: these stop it
    /// from connecting. Each exit picker also marks its own stale value.
    private func scenarioProblemsBox(_ problems: [XDialEditorProblem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                problems.count == 1 ? "这个场景有 1 处问题，修好之前连不上：" : "这个场景有 \(problems.count) 处问题，修好之前连不上：",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.callout.weight(.semibold))
            .foregroundStyle(XDialTheme.failed)
            ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                Text("• \(problem.message)")
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(XDialTheme.failed.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    /// The exits a rule or the fallback can point at, optionally narrowed by a search text.
    ///
    /// Disabled lines and groups without a usable member are listed, labelled and greyed out, and cannot
    /// be picked. The value that is selected right now always stays in the list and readable, marked
    /// "已失效" when it is one of those or no longer exists at all.
    @ViewBuilder
    private func targetOptions(
        exits: ExitAvailabilityTable,
        selected selectedID: String,
        query rawQuery: String = ""
    ) -> some View {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selectedID.isEmpty, !exits.exists(selectedID) {
            Text("已删除的出口").tag(selectedID)
        }
        let directName = XDialConstants.lineTypeDisplayName(XDialConstants.lineDirect)
        let blockName = XDialConstants.lineTypeDisplayName(XDialConstants.lineBlock)
        let matchesDirect = query.isEmpty
            || "\(directName) direct".localizedCaseInsensitiveContains(query)
            || selectedID == XDialConstants.lineDirect
        let matchesBlock = query.isEmpty
            || "\(blockName) block".localizedCaseInsensitiveContains(query)
            || selectedID == XDialConstants.lineBlock
        if matchesDirect {
            Text(directName).tag(XDialConstants.lineDirect)
        }
        if matchesBlock {
            Text(blockName).tag(XDialConstants.lineBlock)
        }
        ForEach(store.library.groups.filter {
            query.isEmpty || $0.id == selectedID || $0.name.localizedCaseInsensitiveContains(query)
        }) { group in
            exitOption("组：\(group.name)", id: group.id, exits: exits, selectedID: selectedID)
        }
        ForEach(store.library.lines.filter {
            query.isEmpty
                || $0.id == selectedID
                || $0.name.localizedCaseInsensitiveContains(query)
                || $0.typeDisplayName.localizedCaseInsensitiveContains(query)
                || ($0.server ?? "").localizedCaseInsensitiveContains(query)
        }) { line in
            exitOption("线：\(line.name)", id: line.id, exits: exits, selectedID: selectedID)
        }
    }

    /// An exit as the pickers list it, for their hover text.
    private func exitTitle(_ id: String) -> String {
        if id == XDialConstants.lineDirect || id == XDialConstants.lineBlock {
            return XDialConstants.lineTypeDisplayName(id)
        }
        if let group = store.library.groups.first(where: { $0.id == id }) {
            return "组：\(group.name)"
        }
        if let line = store.library.lines.first(where: { $0.id == id }) {
            return "线：\(line.name)"
        }
        return "已删除的出口"
    }

    /// One exit; whether it can be picked is the shared `exitAvailability`.
    private func exitOption(_ title: String, id: String, exits: ExitAvailabilityTable, selectedID: String) -> some View {
        Text(exits.optionTitle(title, id: id, selectedID: selectedID))
            .tag(id)
            // Not offered as a new choice. The current value stays what it is until the user changes it.
            .selectionDisabled(exits.reason(for: id) != nil && id != selectedID)
    }

    /// Backstop behind the greyed-out options: an exit that cannot carry traffic is never saved, even
    /// if a menu let the click through. Says why and returns `true` when `targetID` is refused.
    private func rejectsUnavailableExit(_ targetID: String, exits: ExitAvailabilityTable) -> Bool {
        guard let reason = exits.reason(for: targetID) else { return false }
        guard let name = store.library.knownTargetName(targetID) else {
            actionError = "这个出口已删除，不能选作出口"
            return true
        }
        actionError = "「\(name)」\(reason)，不能选作出口"
        return true
    }

    /// "已失效" next to an exit picker whose current value cannot carry traffic.
    @ViewBuilder
    private func staleExitBadge(_ targetID: String, exits: ExitAvailabilityTable) -> some View {
        if let reason = exits.reason(for: targetID) {
            staleBadge(help: store.library.knownTargetName(targetID).map {
                "「\($0)」\(reason)，现在不能承载流量。请修好它，或换一个出口。"
            } ?? "这个出口已删除，请重新选择。")
        }
    }

    private func staleBadge(help: String) -> some View {
        Text("已失效")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(XDialTheme.connecting)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(XDialTheme.connecting.opacity(0.14), in: Capsule())
            .fixedSize()
            .help(help)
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
                                        Text("OpenConnect · \(store.endpointLineName(oc.endpointTag))")
                                            .font(.headline)
                                        Text(oc.statusDescription)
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
                                        Text("Tailscale · \(store.endpointLineName(ts.endpointTag))")
                                            .font(.headline)
                                        Text(ts.statusDescription)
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
                                        if let notes = store.lastSubscriptionNotes, notes.sourceID == source.id,
                                           !notes.notes.isEmpty {
                                            sourceNotesLine(notes)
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
                // Lines whose password, key or token is not in the keychain (after the saved credentials
                // were reset, or removed behind the app's back): they cannot connect until it is entered.
                let missingCredentialLineIDs = Set(store.linesMissingCredentials.map(\.id))
                // Rows of lines sharing a name say where each comes from.
                let sharedLineNames = Set(Dictionary(grouping: store.library.lines, by: \.name).filter { $0.value.count > 1 }.keys)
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
                                                Text(line.typeDisplayName)
                                                    .font(.caption2.weight(.semibold))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.secondary.opacity(0.12), in: Capsule())
                                                if sharedLineNames.contains(line.name) {
                                                    Text(store.library.sources.first(where: { $0.id == line.sourceID })?.name ?? "手动创建")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                }
                                                if !line.isEnabled {
                                                    Text("已停用")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                                if missingCredentialLineIDs.contains(line.id) {
                                                    Label("需重新填写密码", systemImage: "key.slash")
                                                        .font(.caption2.weight(.semibold))
                                                        .foregroundStyle(XDialTheme.connecting)
                                                        .help("这条线路保存过的密码、密钥或令牌已不在钥匙串里，填好之前连不上。点“编辑”重新填写。")
                                                }
                                            }
                                            if let server = line.server {
                                                if let hopping = line.hysteria2PortHopping {
                                                    // The line's own port takes no part in connecting.
                                                    Text("\(server) · 跳跃端口 \(hopping.portsText)")
                                                        .font(.caption.monospaced())
                                                        .foregroundStyle(.secondary)
                                                        .help(hopping.summary)
                                                } else {
                                                    Text(line.serverPort.map { "\(server):\($0)" } ?? server)
                                                        .font(.caption.monospaced())
                                                        .foregroundStyle(.secondary)
                                                }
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
        let exits = ExitAvailabilityTable(library: store.library)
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
                                                .help("线路组 ID：\(group.id)")
                                            Text(group.modeDisplayName)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(XDialTheme.accent.opacity(0.12), in: Capsule())
                                                .foregroundStyle(XDialTheme.accent)
                                        }
                                        if let reason = exits.reason(for: group.id) {
                                            Text("\(reason)：用它作出口的场景连不上")
                                                .font(.caption)
                                                .foregroundStyle(XDialTheme.connecting)
                                        }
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
                                                        actionError = SystemErrorText.describe(error)
                                                    }
                                                }
                                            } label: {
                                                HStack {
                                                    Image(systemName: runtime.selected == member.tag ? "checkmark.circle.fill" : "circle")
                                                        .foregroundStyle(runtime.selected == member.tag ? XDialTheme.accent : .secondary)
                                                    Text(targetNames[member.tag] ?? "已删除的线路")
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
                                    Text("成员数：\(effectiveMembers.count)\(group.followSourceID != nil ? "（含自动收录的来源线路）" : "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)

                                    if group.mode == XDialConstants.groupModeSelector && !effectiveMembers.isEmpty {
                                        let starting = Self.startingMember(
                                            of: group,
                                            members: effectiveMembers,
                                            exits: exits
                                        )
                                        Divider()
                                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 8)], spacing: 8) {
                                            ForEach(effectiveMembers, id: \.self) { memberID in
                                                let isSelected = starting.chosen == memberID
                                                let isDefault = starting.fallback == memberID
                                                // The shared exit judgement: a disabled line (the compiler
                                                // leaves it out, the store refuses to select it), a group
                                                // without a usable member, a member that is gone.
                                                let unavailableReason = exits.reason(for: memberID)
                                                Button {
                                                    Task {
                                                        do {
                                                            try await store.selectOutbound(groupTag: group.id, outboundTag: memberID)
                                                        } catch {
                                                            actionError = SystemErrorText.describe(error)
                                                        }
                                                    }
                                                } label: {
                                                    HStack {
                                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                            .foregroundStyle(isSelected ? XDialTheme.accent : .secondary)
                                                        Text(targetNames[memberID] ?? "已删除的成员")
                                                            .lineLimit(1)
                                                            .foregroundStyle(unavailableReason != nil ? .secondary : .primary)
                                                        Spacer()
                                                        if let unavailableReason {
                                                            Text(unavailableReason)
                                                                .font(.caption2)
                                                                .foregroundStyle(.secondary)
                                                        }
                                                        if isDefault {
                                                            Text("默认")
                                                                .font(.caption2.weight(.semibold))
                                                                .foregroundStyle(XDialTheme.accent)
                                                                .padding(.horizontal, 6)
                                                                .padding(.vertical, 2)
                                                                .background(XDialTheme.accent.opacity(0.12), in: Capsule())
                                                        }
                                                    }
                                                    .padding(8)
                                                    .background(
                                                        RoundedRectangle(cornerRadius: 8)
                                                            .fill(isSelected ? XDialTheme.accent.opacity(0.12) : Color.secondary.opacity(0.08))
                                                    )
                                                }
                                                .buttonStyle(.plain)
                                                .disabled(unavailableReason != nil)
                                                .help(Self.groupMemberHelp(isDefault: isDefault, unavailableReason: unavailableReason))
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
                        TextField("搜索规则集（名称、URL）", text: $ruleSetSearchText)
                            .textFieldStyle(.roundedBorder)
                        Picker("类型", selection: $ruleSetKindFilter) {
                            Text("全部类型").tag("")
                            Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetInline)).tag(XDialConstants.ruleSetInline)
                            Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetRemote)).tag(XDialConstants.ruleSetRemote)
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
                                            Text(rs.kindDisplayName)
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
                    VStack(alignment: .leading, spacing: 10) {
                        // The result view itself says when its answer is computed from the saved
                        // configuration rather than what the tunnel runs (`runtimeDivergenceNote`).
                        ExplainInspectorView(
                            scenarioName: store.activeScenario?.name ?? "未选择场景",
                            onExplainAsync: { target in
                                try await store.explainAsync(target: target)
                            }
                        )
                    }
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
                                    .onChange(of: mixedPortText) { _, _ in
                                        mixedPortProblem = nil
                                    }
                                Button("保存") { applyMixedPortSettings() }
                                    .buttonStyle(.bordered)
                                if let mixedPortProblem {
                                    Label(mixedPortProblem, systemImage: "exclamationmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(XDialTheme.failed)
                                }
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
                                            actionError = SystemErrorText.describe(error)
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
                            Text("远端加密 DNS（DoH）").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    TextField("服务器", text: $remoteDNSServer, prompt: Text("默认 1.1.1.1"))
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 170)
                                        .onSubmit { applyRemoteDNSSettings() }
                                    TextField("路径", text: $remoteDNSPath, prompt: Text("默认 /dns-query"))
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 140)
                                        .onSubmit { applyRemoteDNSSettings() }
                                    Button("保存") { applyRemoteDNSSettings() }
                                        .buttonStyle(.bordered)
                                }
                                if let remoteDNSProblem {
                                    Label(remoteDNSProblem, systemImage: "exclamationmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(XDialTheme.failed)
                                }
                                Text("留空即用默认（1.1.1.1 与 /dns-query）。服务器可填主机名、IP、host:port 或 https:// 地址。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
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

                controlServiceBox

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
                        .help("扩展 ID：\(BuildIdentity.tunnelBundleID)")
                    Spacer()
                }
                Text(extensionInstaller.statusDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let outcome = extensionInstaller.lastDeactivationOutcome,
                   outcome.message != extensionInstaller.statusDetail {
                    // The status above has moved on with a refresh; how the deactivation ended stays readable.
                    Text(outcome.message)
                        .font(.caption)
                        .foregroundStyle(outcome.isFailure ? XDialTheme.failed : XDialTheme.connecting)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !extensionInstaller.state.isReady {
                    Text("扩展 ID：\(BuildIdentity.tunnelBundleID)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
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
                    // Works without a loaded library too (it is offered next to the recovery panel): it
                    // only needs the tunnel down, which `disconnect()` does in every state.
                    Button(isExtensionDeactivationRunning ? "正在停用…" : "停用…") {
                        showDeactivateExtensionConfirm = true
                    }
                    .disabled(isExtensionDeactivationRunning)
                    .help("先断开隧道，再向 macOS 提交停用请求；之后连接需要重新激活并在系统设置中批准")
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
                            guard next != UpdateChannel.resolved(from: store.library.settings.updateChannel) else { return }
                            actionError = nil
                            do {
                                try store.updateSettings { $0.updateChannel = next.rawValue }
                            } catch {
                                actionError = SystemErrorText.describe(error)
                                return
                            }
                            // "已是最新", a download offer or an error on record describe the previous
                            // channel: drop them and ask the new one right away.
                            Task { await updateManager.checkAfterChannelChange(to: next) }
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

                Text("当前版本：\(BuildIdentity.versionDisplayString)")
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
                || line.typeDisplayName.localizedCaseInsensitiveContains(query)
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
        case .lines:
            break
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
            remoteDNSServer = settings.remoteDNSServer ?? ""
            lastSyncedRemoteDNSServer = settings.remoteDNSServer
        }
        if force || !didInitialSettingsSync || settings.remoteDNSPath != lastSyncedRemoteDNSPath {
            remoteDNSPath = settings.remoteDNSPath ?? ""
            lastSyncedRemoteDNSPath = settings.remoteDNSPath
        }
        didInitialSettingsSync = true
    }

    private func commitScenarioName(_ scenario: XDialScenario) {
        let trimmed = scenarioNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != scenario.name else { return }
        // An empty name is refused by the shared scenario rules (`editScenarioQuietly`).
        editScenarioQuietly(scenario.id) { current in
            current.name = trimmed
            return true
        }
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
                actionError = SystemErrorText.describe(error)
            }
        }
    }

    /// Dialog text for a delete, built from the store's preview. When the delete has to be forced it names
    /// what still references the object and lists what forcing rewrites.
    /// `irreversible: false` for a line its source adds back (`withLineRefreshNote` says so instead).
    fileprivate nonisolated static func deletionConsequences(_ impact: DeletionImpact, irreversible: Bool = true) -> String {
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
        if irreversible {
            paragraphs.append("删除后无法恢复。")
        }
        return paragraphs.joined(separator: "\n\n")
    }

    fileprivate nonisolated static func removedScenarioIDs(_ impact: DeletionImpact) -> Set<String> {
        Set(impact.removedScenarios.map(\.id))
    }

    /// `message`; for a line its source's next refresh (or same-name import) adds back while the
    /// subscription still has it, the consequences without "删除后无法恢复" and a sentence saying it comes
    /// back (`XDialLineRefresh.deletionNote`).
    private func withLineRefreshNote(_ message: String, for target: PendingDeleteTarget) -> String {
        guard case .object(let impact) = target, impact.kind == .line,
              let line = store.library.lines.first(where: { $0.id == impact.objectID }),
              let note = XDialLineRefresh.deletionNote(for: line, in: store.library) else {
            return message
        }
        return Self.deletionConsequences(impact, irreversible: false) + "\n\n" + note + "。"
    }

    /// `message` plus a sentence when the delete takes away the scenario the tunnel is running. Deleting
    /// it neither stops nor switches the tunnel: it keeps running that scenario (an automatic reload
    /// re-applies it as well) until "立即应用" switches to the scenario selected after the delete (the
    /// first remaining one, when the selected one goes too), or until the next connect.
    private func withRunningScenarioNote(_ message: String, removing scenarioIDs: Set<String>) -> String {
        guard store.connectionPhase.isConnected,
              let runningID = store.appliedScenarioID,
              scenarioIDs.contains(runningID) else {
            return message
        }
        let next = scenarioIDs.contains(store.activeScenarioID)
            ? store.library.scenarios.first(where: { !scenarioIDs.contains($0.id) })
            : store.activeScenario
        let target = next.map { "「\($0.name)」" } ?? "另一个场景"
        return message + "\n\n这是正在运行的场景：删除后隧道仍按它运行，点「立即应用」（或重新连接）才会切到\(target)。"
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
    /// The warnings the source keeps from its last import / refresh (`importWarnings`: warnings only).
    private func sourceWarningsLine(_ source: XDialSource, warnings: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("警告：\(WarningListFormatter.summary(warnings) ?? "")")
                .font(.caption2)
                .foregroundStyle(XDialTheme.connecting)
                .lineLimit(2)
            if warnings.count > 2 {
                Button("查看全部 \(warnings.count) 条") {
                    presentedWarningList = WarningListContent(
                        title: "\(sourceNoun(source.id))警告",
                        subtitle: "「\(source.name)」最近一次\(source.url?.isEmpty == false ? "导入或刷新" : "导入")时记录，共 \(warnings.count) 条",
                        warnings: warnings,
                        clearsOnClose: .none
                    )
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
        }
    }

    /// The notes of this source's latest import / refresh, while the store still has them unread.
    /// Neutral: not warnings, and never counted with them.
    private func sourceNotesLine(_ report: SubscriptionNotesReport) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("提示：\(report.notes.prefix(2).joined(separator: "；"))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Button(report.notes.count > 2 ? "查看全部 \(report.notes.count) 条提示" : "查看提示") {
                presentSubscriptionNotes(report)
            }
            .buttonStyle(.link)
            .font(.caption2)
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
                return "出口节点：\(name)（与已保存的 \(stored) 不一致，应用后生效）"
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

    /// Reads and writes `SMAppService` and nothing else: the system is the only record of the login
    /// item, so one switched off in System Settings is reflected here and no second copy can disagree.
    @ViewBuilder
    private var launchAtLoginControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("登录时自动启动", isOn: Binding(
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
            launchAtLoginError = "\(enabled ? "登记" : "取消")登录项失败：\(SystemErrorText.describe(error))"
        }
        refreshLaunchAtLoginStatus()
    }

    private func applyMixedPortSettings() {
        actionError = nil
        mixedPortProblem = nil
        if mixedPortEnabled {
            // The shared port rule; the message is shown next to the field.
            guard let parsedPort = XDialEditorValidation.parsePort(mixedPortText) else {
                mixedPortProblem = XDialEditorValidation.portProblem(mixedPortText, label: "本地混合端口")
                return
            }
            do {
                try store.updateSettings { settings in
                    settings.localMixedPort = parsedPort
                }
            } catch {
                actionError = SystemErrorText.describe(error)
            }
        } else {
            do {
                try store.updateSettings { settings in
                    settings.localMixedPort = nil
                }
            } catch {
                actionError = SystemErrorText.describe(error)
            }
        }
    }

    private func applyRemoteDNSSettings() {
        actionError = nil
        remoteDNSProblem = nil
        // The shared rule, the same on all three platforms: empty means "use the default" and is stored
        // as `nil`; otherwise a host name, an IP, `host:port` or an `https://` URL.
        switch XDialEditorValidation.normalizedRemoteDNS(server: remoteDNSServer, path: remoteDNSPath) {
        case .failure(let problem):
            // Shown under the two fields.
            remoteDNSProblem = problem.message
        case .success(let setting):
            do {
                try store.updateSettings { settings in
                    settings.remoteDNSServer = setting.server
                    settings.remoteDNSPath = setting.path
                }
                // Show what was stored: a pasted URL is taken apart, a default is left out.
                remoteDNSServer = setting.server ?? ""
                remoteDNSPath = setting.path ?? ""
            } catch {
                actionError = SystemErrorText.describe(error)
            }
        }
    }

    // MARK: - System Extension Deactivation

    /// A tunnel is up, coming up, going down, or automatic reconnection is armed. All of it has to stop
    /// before the extension goes: the extension is what runs the tunnel, and a connect left running would
    /// ask macOS to activate it again right away.
    private var isTunnelUpOrComingUp: Bool {
        store.connectionPhase.isActive
            || store.isDisconnecting
            // A stop the system is carrying out on its own (not through `disconnect()`) counts too.
            || store.connectionPhase == .disconnecting
            || store.isConnectInFlight
            || store.isAutomaticReconnectScheduled
    }

    private var isExtensionDeactivationRunning: Bool {
        isPreparingExtensionDeactivation || extensionInstaller.state == .deactivating
    }

    private var deactivateExtensionWarning: String {
        let consequence = isTunnelUpOrComingUp
            ? "隧道会断开，之后连接需要重新激活并在系统设置中批准。"
            : "停用后，之后连接需要重新激活并在系统设置中批准。"
        return consequence + "\n\n下次打开 \(BuildIdentity.tunnelDisplayName) 时也会自动重新申请激活。"
    }

    /// Runs after the user confirmed. How it ended shows in the extension card
    /// (`SystemExtensionInstaller.lastDeactivationOutcome`): deactivated, effective after a restart, or
    /// why it failed.
    private func deactivateSystemExtension() async {
        guard !isExtensionDeactivationRunning else { return }
        isPreparingExtensionDeactivation = true
        defer { isPreparingExtensionDeactivation = false }
        actionError = nil
        if isTunnelUpOrComingUp {
            await store.disconnect()
        }
        extensionInstaller.deactivateExtension()
    }

    // MARK: - Control Service

    /// The control socket did not come up, so the `xdial` command line cannot reach this app. Announced
    /// once through the store's error channel (the same bar as every other error here) instead of a banner
    /// of its own; the reason and "重试" stay on the diagnostics page (`controlServiceBox`), which is also
    /// what shows while the library is not loaded. Handing it over acknowledges it, so the menu bar stops
    /// pointing here; a failed retry is announced again.
    private func announceControlServiceFailureIfNeeded() {
        guard store.isBootstrapped, let reason = controlService.unacknowledgedFailureReason else { return }
        store.postError("命令行控制接口没有启动，xdial 命令连不上本应用：\(reason)。可在“诊断与通用”里重试。")
        controlService.acknowledgeFailure()
    }

    private var controlServiceBox: some View {
        let label: String
        let tint: Color
        switch controlService.state {
        case .notStarted:
            label = "未启动"
            tint = .secondary
        case .listening:
            label = "监听中"
            tint = XDialTheme.connected
        case .failed:
            label = "启动失败"
            tint = XDialTheme.failed
        }
        return GroupBox("命令行控制接口（xdial）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(tint)
                        .frame(width: 8, height: 8)
                    Text("状态：\(label)")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    if controlService.failureReason != nil {
                        Button("重试") {
                            controlService.start()
                        }
                    }
                }
                if let reason = controlService.failureReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(XDialTheme.failed)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("监听没有起来时，终端里的 xdial status、connect 等命令会报告“宿主未运行”；离线命令不受影响。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Socket：\(controlService.socketPath)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Group Defaults

    private static func groupMemberHelp(isDefault: Bool, unavailableReason: String?) -> String {
        if let unavailableReason {
            return "\(unavailableReason)，现在不能选它"
        }
        if isDefault {
            return "没有手动选择时，连接后用首个可用成员，也就是它（菜单栏里显示为“自动（首个成员）”）。点一下可改为固定用它。"
        }
        return "点一下，连接后固定用这个成员"
    }

    /// What a selector group starts with when the tunnel comes up: the saved choice while it can still be
    /// used, otherwise the first usable member (the compiler leaves out disabled lines; a member group
    /// without a usable member, or one that is gone, keeps the scenario from starting at all). The
    /// latter is what the menu bar calls "自动（首个成员）". "Usable" is the shared exit judgement.
    private static func startingMember(
        of group: XDialLineGroup,
        members: [String],
        exits: ExitAvailabilityTable
    ) -> (chosen: String?, fallback: String?) {
        let usable = members.filter { exits.reason(for: $0) == nil }
        if let selected = group.selected, usable.contains(selected) {
            return (selected, nil)
        }
        return (nil, usable.first)
    }

    /// Connect-type requests end with `connectCancelledByDisconnect` when the user stops them on purpose
    /// (the "取消" button, or disconnecting from the menu bar); that is not an error worth showing.
    private func reportConnectFailure(_ error: Error) {
        guard !AppStoreError.isUserCancellation(error) else { return }
        actionError = SystemErrorText.describe(error)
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
            actionError = SystemErrorText.describe(error)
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
        // Created already and closing: the same name would make a second scenario.
        guard !isClosingNewScenarioPopover else { return }
        let clean = newScenarioName.trimmingCharacters(in: .whitespacesAndNewlines)
        // The ID is derived from the name and guaranteed free; `createScenario` still refuses a taken one
        // (`AppStoreError.objectIDConflict`) rather than replacing an existing scenario.
        let newID = store.suggestedObjectID(basedOn: clean, kind: .scenario)
        let scenario = XDialScenario(id: newID, name: clean, icon: nil, rules: [], finalLineID: XDialConstants.lineDirect)
        let problems = XDialEditorValidation.problems(for: scenario, in: store.library, isNew: true)
        guard problems.isEmpty else {
            // Shown in the popover itself, next to the name.
            newScenarioProblem = problems.summary
            return
        }
        do {
            try store.createScenario(scenario)
            selectedScenarioID = newID
            closeNewScenarioPopover()
        } catch {
            // The popover would cover the error bar, so close it.
            closeNewScenarioPopover()
            actionError = SystemErrorText.describe(error)
        }
    }

    private func closeNewScenarioPopover() {
        isClosingNewScenarioPopover = true
        showNewScenarioPopover = false
    }

    private func deleteScenario(_ id: String) {
        do {
            try store.deleteScenario(id: id)
            selectedScenarioID = store.activeScenarioID
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    static let scenarioChangedElsewhereMessage = "场景已在别处更新，请重试"

    /// Saves an inline edit of a scenario. The edit is made on the scenario as the library holds it at
    /// the moment of saving, not on the copy the view was drawn from, so whatever changed meanwhile (the
    /// command line, a subscription update, an edit that has not redrawn this view yet) is kept and only
    /// what `edit` touches changes. `edit` returns `false` when what it was meant for cannot be found
    /// any more; nothing is saved then.
    ///
    /// The result is checked with the shared scenario rules against the scenario as saved now: an edit
    /// that adds a problem the scenario did not have (a disabled exit, a second OpenConnect line, an
    /// empty name...) is refused with the shared message. Problems it already had do not block unrelated
    /// edits, so a scenario can be repaired one step at a time. `isGated: false` is for edits that can
    /// only reorder or remove problems (moving or deleting a rule).
    private func editScenarioQuietly(
        _ scenarioID: String,
        isGated: Bool = true,
        _ edit: (inout XDialScenario) -> Bool
    ) {
        let library = store.library
        guard let current = library.scenarios.first(where: { $0.id == scenarioID }) else {
            actionError = "这个场景已被删除"
            return
        }
        var scenario = current
        guard edit(&scenario) else {
            actionError = Self.scenarioChangedElsewhereMessage
            return
        }
        guard scenario != current else { return }
        if isGated {
            let before = Set(XDialEditorValidation.problems(for: current, in: library).map(\.message))
            let added = XDialEditorValidation.problems(for: scenario, in: library)
                .filter { !before.contains($0.message) }
            guard !added.isEmpty else {
                saveScenario(scenario)
                return
            }
            actionError = added.summary
            return
        }
        saveScenario(scenario)
    }

    private func saveScenario(_ scenario: XDialScenario) {
        do {
            try store.upsertScenario(scenario)
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    /// Edits the one rule a row was drawn for, found again in the scenario as saved now
    /// (`ScenarioRuleLocator`); `edit` gets the current rule list and that rule's index in it.
    private func editScenarioRule(
        _ scenarioID: String,
        rule: XDialScenarioRule,
        renderedAt index: Int,
        isGated: Bool = true,
        _ edit: @escaping (inout [XDialScenarioRule], Int) -> Void
    ) {
        editScenarioQuietly(scenarioID, isGated: isGated) { current in
            guard let at = ScenarioRuleLocator.index(of: rule, renderedAt: index, in: current.rules) else {
                return false
            }
            edit(&current.rules, at)
            return true
        }
    }

    private func addRule(to scenario: XDialScenario) {
        guard !newRuleSetID.isEmpty else { return }
        let rule = XDialScenarioRule(
            ruleSetID: newRuleSetID,
            lineID: newRuleTargetID,
            enabled: true,
            invert: newRuleInvert ? true : nil
        )
        editScenarioQuietly(scenario.id) { current in
            current.rules.append(rule)
            return true
        }
    }

    /// Moves a rule one place up or down among the rules the scenario holds now. The neighbour it swaps
    /// with is whatever is next to it now; at either end there is nothing to do.
    private func moveRule(_ rule: XDialScenarioRule, renderedAt index: Int, inScenario scenarioID: String, direction: Int) {
        // Only renumbers what is already wrong ("第 2 条规则" becomes "第 3 条规则").
        editScenarioRule(scenarioID, rule: rule, renderedAt: index, isGated: false) { rules, at in
            let destination = at + direction
            guard rules.indices.contains(destination) else { return }
            rules.swapAt(at, destination)
        }
    }

    private func refreshSource(_ sourceID: String) async {
        actionError = nil
        do {
            _ = try await store.refreshSubscription(sourceID: sourceID)
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    private func handleImportedFile(_ result: Result<[URL], Error>) {
        actionError = nil
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let importName = Self.fileImportName(for: url)
            Task { @MainActor in
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer {
                            if accessed { url.stopAccessingSecurityScopedResource() }
                        }
                        return try Data(contentsOf: url)
                    }.value
                    importFileContent(data, fileName: url.lastPathComponent, as: importName)
                } catch {
                    actionError = error.localizedDescription
                }
            }
        case .failure(let error):
            actionError = error.localizedDescription
        }
    }

    /// Imports a file's content under `importName`, unless that name lands in a source the library already
    /// has (`XDialImportCopy.existingSource`, checked against the library as it is now): when the import
    /// would update that source (replace its lines) the user is asked first (`pendingFileImport`); when it
    /// would make another source of the same name, it takes an unused name instead. `updatingExisting`:
    /// the user chose to update it.
    private func importFileContent(_ data: Data, fileName: String, as importName: String, updatingExisting: Bool = false) {
        actionError = nil
        if !updatingExisting,
           let existing = XDialImportCopy.existingSource(forImportNamed: importName, url: nil, in: store.library) {
            let separateName = XDialImportCopy.unusedSourceName(base: importName, in: store.library)
            guard existing.updatesSource else {
                // It would make a second source of that name (one with a link has it): an automatic name
                // keeps clear of every source's.
                importFileContent(data, fileName: fileName, as: separateName)
                return
            }
            pendingFileImport = FileImportCollision(
                data: data,
                fileName: fileName,
                importName: importName,
                existing: existing,
                separateName: separateName
            )
            return
        }
        Task { @MainActor in
            do {
                _ = try await store.importSubscriptionAsync(
                    content: data,
                    name: importName,
                    sourceURL: nil,
                    activateAfterImport: true
                )
            } catch {
                actionError = SystemErrorText.describe(error)
            }
        }
    }

    /// The source name "导入文件" imports `url` under, exactly as handed to the import (which trims it):
    /// the file's name without its extension, trimmed; "本地导入" when nothing is left.
    fileprivate nonisolated static func fileImportName(for url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "本地导入" : name
    }

    /// A file "导入文件" read whose import name lands in an existing source, and the two ways on. The way
    /// to a new source is a name no source has and whose ID none has (`unusedSourceName`).
    fileprivate struct FileImportCollision {
        let data: Data
        /// The file's name as picked ("config.yaml"), for the dialog's title.
        let fileName: String
        /// The name the import uses (`fileImportName`).
        let importName: String
        /// The source it lands in, and what importing into it does (`note`).
        let existing: XDialImportCopy.ExistingSourceImport
        /// A name that makes a new source instead.
        let separateName: String

        var title: String { "导入文件「\(fileName)」" }
        var updateTitle: String { "更新「\(existing.source.name)」" }
        var separateTitle: String { "另建为「\(separateName)」" }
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
                    Text("Tailscale 需要登录授权（\(store.endpointLineName(tsAuth.endpointTag))）")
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
        let name = store.endpointLineName(endpoint.endpointTag)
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

/// Finds again, in the rules a scenario holds now, the rule a row was drawn for.
enum ScenarioRuleLocator {
    /// The rule's index in `rules`, `nil` when it cannot be told apart for sure (then nothing is saved and
    /// the user is asked to try again on the redrawn list).
    ///
    /// A rule's `id` is kept in memory only, so it identifies the rule as long as the library was not
    /// read again (an edit made in this app keeps it). After a reload (a subscription update, a change on
    /// disk) every rule has a new `id`; the rule is then the one with the same rule set, exit and switches,
    /// if there is exactly one, or, among several identical ones, the one still in the drawn position.
    static func index(of rule: XDialScenarioRule, renderedAt index: Int, in rules: [XDialScenarioRule]) -> Int? {
        if let sameRule = rules.firstIndex(where: { $0.id == rule.id }) {
            return sameRule
        }
        let identical = rules.indices.filter { rules[$0] == rule }
        if identical.count == 1 {
            return identical[0]
        }
        return identical.contains(index) ? index : nil
    }
}

extension AppStore {
    /// The name of the line behind an OpenConnect / Tailscale endpoint, for anything the user reads: the
    /// `lineName` the store fills into the endpoint snapshots, else the line in the library. The endpoint
    /// tag (the line ID) is never shown; an endpoint whose line is gone gets a generic name.
    func endpointLineName(_ endpointTag: String) -> String {
        if let name = openConnectEndpoints.first(where: { $0.endpointTag == endpointTag })?.lineName
            ?? tailscaleEndpoints.first(where: { $0.endpointTag == endpointTag })?.lineName {
            return name
        }
        if let line = library.lines.first(where: { $0.id == endpointTag }) {
            return line.name
        }
        return "已删除的线路"
    }
}
