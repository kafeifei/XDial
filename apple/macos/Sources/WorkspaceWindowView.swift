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
            return "来源与线路"
        case .groups:
            return "线路组"
        case .ruleSets:
            return "规则集"
        case .diagnostics:
            return "诊断与设置"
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
    case diagnostics
}

public struct WorkspaceWindowView: View {
    @Bindable var store: AppStore
    @Bindable var extensionInstaller: SystemExtensionInstaller
    @Bindable var updateManager: UpdateReleaseManager
    let recovery: LibraryRecoveryModel
    let prompts: MacPromptCenter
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
    @State private var showAddRulePopover = false
    @State private var newScenarioName = ""
    /// Why the name typed in the new-scenario popover cannot be used (shared scenario rules).
    @State private var newScenarioProblem: String?
    @State private var showNewScenarioPopover = false
    /// The new-scenario popover is on its way out (created, or cancelled): "创建" (or Return) during its
    /// closing animation must not create the scenario a second time.
    @State private var isClosingNewScenarioPopover = false
    /// A delete waiting for its confirmation, with the store's preview of what it does.
    @State private var pendingDeleteTarget: DeletionImpact?
    /// A confirmed delete the store refused because of references a forced delete would resolve.
    @State private var forcedDeletionOffer: DeletionImpact?
    @State private var presentedWarningList: WarningListContent?
    @State private var showMigrationReport = false
    @State private var compileWarningsExpanded = false
    /// The folded system extension / command line section of the diagnostics page.
    @State private var systemStatusExpanded = false
    @State private var actionError: String?
    @State private var launchAtLoginStatus: LaunchAtLoginStatus = .notRegistered
    @State private var launchAtLoginError: String?
    @State private var showDeactivateExtensionConfirm = false
    @State private var showRollbackConfirm = false
    @State private var showRollbackReady = false
    /// The tunnel is being taken down ahead of a deactivation the user just confirmed.
    @State private var isPreparingExtensionDeactivation = false
    @AppStorage(AutoUpdateCheckPolicy.enabledDefaultsKey) private var autoCheckUpdates = true

    /// A source's warnings, or the notes of its last import (`XDialCopy.warningsListTitle` / `notesTitle`).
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
        prompts: MacPromptCenter,
        openConnectAuth: OpenConnectAuthPresenter,
        controlService: ControlServiceStatus,
        deepLink: Binding<WorkspaceDeepLink?> = .constant(nil)
    ) {
        self.store = store
        self.extensionInstaller = extensionInstaller
        self.updateManager = updateManager
        self.recovery = recovery
        self.prompts = prompts
        self.openConnectAuth = openConnectAuth
        self.controlService = controlService
        self._deepLink = deepLink
    }

    public var body: some View {
        let withLifecycle = applyLifecycleModifiers(to: splitLayoutContent)
        let withEditorSheets = applyEditorSheets(to: withLifecycle)
        let withAuthSheets = applyEndpointSheets(to: withEditorSheets)
        let withDialogs = applyDialogsAndImporter(to: withAuthSheets)
        return applyPresentationReporting(to: withDialogs)
            .confirmationDialog("准备退回旧版？", isPresented: $showRollbackConfirm, titleVisibility: .visible) {
                Button("断开并移除新版网络服务", role: .destructive) {
                    Task { await prepareForRollback() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("请先备好旧版安装包。两版配置都会保留，旧版只读取升级前的配置。")
            }
            .alert("可以覆盖安装旧版了", isPresented: $showRollbackReady) {
                Button("退出 XDial") {
                    MacHostTerminationPolicy.shared.markExplicitQuitRequested()
                    NSApp.terminate(nil)
                }
                Button("稍后退出", role: .cancel) {}
            } message: {
                Text("退出后，把旧版 XDial.app 拖到「应用程序」并选择「替换」。请勿直接双击下载目录中的旧版。")
            }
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
            || showRollbackConfirm || showRollbackReady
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
        // Until the library is loaded there is nothing real behind any of the tabs. A disabled sidebar
        // list looks the same as an enabled one, so it is dimmed as well.
        .disabled(!store.isBootstrapped)
        .opacity(store.isBootstrapped ? 1 : 0.4)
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
            PromptSlot(
                center: prompts,
                prompts: prompts.prompts(on: selectedSection == .linesAndSources ? .lines : .all, localError: actionError),
                perform: performPrompt,
                dismiss: { prompts.dismiss($0, localError: actionError) { actionError = nil } }
            )
            if store.isBootstrapped {
                detailContent
            } else {
                libraryUnavailableContent
            }
        }
        .background(XDialTheme.windowCanvas)
        .overlay(alignment: .bottom) {
            if store.isBootstrapped {
                NoticeToast(store: store, isCovered: isCoveredByMigrationBanner)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                LiveTrafficRateBadge(store: store, compact: true)
                connectionToolbarButton
            }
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
                    // Still useful while recovering: an update that may carry the fix, the extension state,
                    // and the socket `xdial reload` (the command-line way out of this state) needs.
                    GroupBox("更新") {
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                            updateGridRows
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    systemStatusBox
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

    /// Right after a migration the store also posts a one-time "已从旧版配置库迁移 …" notice. The banner
    /// slot says the same, so that notice is not shown as well.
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

    private func presentSubscriptionNotes(_ report: SubscriptionNotesReport) {
        presentedWarningList = WarningListContent(
            title: XDialCopy.notesTitle(sourceName: report.sourceName),
            warnings: report.notes,
            clearsOnClose: .subscriptionNotes
        )
    }

    /// What a prompt's button does here (`MacPromptCenter`).
    private func performPrompt(_ prompt: XDialPrompt) {
        switch prompt.action {
        case .applyChanges:
            Task { await applyPendingChanges() }
        case .reconnect:
            Task { await connectFromAdvisory() }
        case .stopReconnecting:
            Task { await store.disconnect() }
        case .viewLines:
            selectedSection = .linesAndSources
        case .viewMigrationReport:
            showMigrationReport = true
        case .authenticate(let endpointTag):
            requestOpenConnectAuth(endpointTag: endpointTag)
        case .openLogin(let endpointTag, let url):
            inspectingTailscale = store.tailscaleEndpoints.first(where: { $0.endpointTag == endpointTag })
                ?? TailscaleRuntimeSnapshot(endpointTag: endpointTag, backendState: "NeedsLogin", authURL: url.absoluteString)
        case .viewWarnings(let sourceID):
            if let report = store.subscriptionWarningReports.first(where: { $0.sourceID == sourceID }) {
                presentedWarningList = WarningListContent(
                    title: XDialCopy.warningsListTitle(sourceName: report.sourceName),
                    warnings: report.warnings,
                    clearsOnClose: .subscriptionWarnings(report)
                )
            }
        case .custom(MacPromptCenter.revealBackup, _):
            recovery.revealBackupInFinder()
        case .custom, nil:
            // The command line interface (unfolded there while it fails) or the update.
            selectedSection = .diagnostics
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
                title: "旧版配置迁移报告",
                subtitle: "迁移了 \(summary.countsDescription)"
                    + (summary.importedSecrets > 0 ? "，含 \(summary.importedSecrets) 份密码" : "")
                    + (store.migrationSummaryDate.map { " · \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""),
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
                forcedDeletionOffer?.confirmationTitle ?? "",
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
                if let message = impact.confirmationMessage {
                    Text(message)
                }
            }
            .confirmationDialog(
                pendingDeleteTarget?.confirmationTitle ?? "",
                isPresented: Binding(
                    get: { pendingDeleteTarget != nil },
                    set: { if !$0 { pendingDeleteTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteTarget
            ) { impact in
                Button(Self.deletionConfirmTitle(impact), role: .destructive) {
                    pendingDeleteTarget = nil
                    // Forced only when the dialog said so, i.e. the preview already listed the references.
                    performDeletion(impact, force: impact.requiresForce)
                }
                Button("取消", role: .cancel) {
                    pendingDeleteTarget = nil
                }
            } message: { impact in
                if let message = impact.confirmationMessage {
                    Text(message)
                }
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
            } message: { _ in
                // The dialog offers "另建为…" itself: no advice to rename here.
                Text("更新会还原你对其中线路的修改")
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
                        Label("编译警告 \(store.lastCompileWarnings.count) 条", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(XDialTheme.connecting)
                    }
                    .buttonStyle(.plain)
                    .help("在“诊断与设置”里查看全部编译警告")
                }
            }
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
        // The shared scenario rules on the scenario as saved: what stops it from connecting, all in one place.
        let scenarioProblems = XDialEditorValidation.problems(for: scenario, in: store.library)
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                scenarioHeader(scenario)

                if !scenarioProblems.isEmpty {
                    scenarioProblemsBox(scenarioProblems)
                }

                GroupBox("场景") {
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
                            exitPicker(scenario.finalLineID, exits: exits) { nextTarget in
                                editScenarioQuietly(scenario.id) { current in
                                    current.finalLineID = nextTarget
                                    return true
                                }
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("规则（按顺序匹配）") {
                    VStack(alignment: .leading, spacing: 4) {
                        if scenario.rules.isEmpty {
                            Text("没有规则，全部走兜底出口")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 2) {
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
                        addRuleButton(scenario, exits: exits)
                    }
                    .padding(6)
                }
            }
            .padding(20)
        }
    }

    /// Name and rule count, the "⋯" menu and the one button the scenario's state calls for.
    private func scenarioHeader(_ scenario: XDialScenario) -> some View {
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
            MoreActionsMenu {
                // Only picks it for the next connection; while connected, the button next to this menu switches.
                Button("设为当前场景") {
                    selectScenarioOnly(scenario.id)
                }
                .disabled(store.connectionPhase.isActive || scenario.id == store.activeScenarioID)
                Divider()
                Button("删除…", role: .destructive) {
                    pendingDeleteTarget = store.scenarioDeletionImpact(scenarioID: scenario.id)
                }
                .disabled(store.library.scenarios.count <= 1)
            }
            if let primary = scenarioPrimaryAction(for: scenario) {
                Button {
                    Task { await activateAndSwitchScenario(scenario.id) }
                } label: {
                    Label(primary.title, systemImage: primary.systemImage)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isBusy)
                .help(primary.help)
            }
        }
    }

    private struct ScenarioPrimaryAction {
        let title: String
        let systemImage: String
        let help: String
    }

    /// Not connected: "连接". Connected (or connecting) and looking at the scenario that runs: no button,
    /// the toolbar and the sidebar say it runs, and the pending-changes banner has "立即应用". Any other
    /// scenario: "切换到此场景". Both end up in `AppStore.connect(scenarioID:)` / `switchScenario`.
    private func scenarioPrimaryAction(for scenario: XDialScenario) -> ScenarioPrimaryAction? {
        guard store.connectionPhase.isActive else {
            return ScenarioPrimaryAction(title: "连接", systemImage: "play.fill", help: "设为当前场景并连接")
        }
        let runningScenarioID = store.appliedScenarioID ?? store.activeScenarioID
        guard scenario.id != runningScenarioID else {
            return nil
        }
        return ScenarioPrimaryAction(title: "切换到此场景", systemImage: "arrow.triangle.2.circlepath", help: "网络会短暂中断")
    }

    /// One rule on one line: number, on/off, rule set, exit, and "⋯" (also the right-click menu) for the rest.
    private func scenarioRuleRow(
        scenario: XDialScenario,
        index: Int,
        rule: XDialScenarioRule,
        ruleSetNames: [String: String],
        exits: ExitAvailabilityTable
    ) -> some View {
        let ruleSetIsMissing = ruleSetNames[rule.ruleSetID] == nil
        return HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 16, alignment: .trailing)

            Toggle("启用", isOn: Binding(
                get: { rule.isEnabled },
                set: { isOn in
                    editScenarioRule(scenario.id, rule: rule, renderedAt: index) { rules, at in
                        rules[at].enabled = isOn
                    }
                }
            ))
            .labelsHidden()
            .help("启用或停用这条规则")

            HStack(spacing: 4) {
                if ruleSetIsMissing {
                    staleMark(help: "这个规则集已删除，这条规则不会生效")
                }
                if rule.invert == true {
                    Text("反选")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .fixedSize()
                        .help(Self.invertHelp)
                }
                // Changed in place: the rule keeps its position, its exit and both switches.
                FittingPicker {
                    Picker("规则集", selection: Binding(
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
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.secondary)

            exitPicker(rule.lineID, exits: exits) { newLineID in
                editScenarioRule(scenario.id, rule: rule, renderedAt: index) { rules, at in
                    rules[at].lineID = newLineID
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            MoreActionsMenu {
                ruleMenuItems(scenario: scenario, index: index, rule: rule)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .contextMenu {
            ruleMenuItems(scenario: scenario, index: index, rule: rule)
        }
    }

    @ViewBuilder
    private func ruleMenuItems(scenario: XDialScenario, index: Int, rule: XDialScenarioRule) -> some View {
        // Moving and deleting only reorder or remove problems (and renumber the rest).
        Button("上移") {
            moveRule(rule, renderedAt: index, inScenario: scenario.id, direction: -1)
        }
        .disabled(index == 0)
        Button("下移") {
            moveRule(rule, renderedAt: index, inScenario: scenario.id, direction: 1)
        }
        .disabled(index >= scenario.rules.count - 1)
        Toggle("反选", isOn: Binding(
            get: { rule.invert == true },
            set: { isOn in
                editScenarioRule(scenario.id, rule: rule, renderedAt: index) { rules, at in
                    rules[at].invert = isOn ? true : nil
                }
            }
        ))
        Divider()
        Button("删除", role: .destructive) {
            editScenarioRule(scenario.id, rule: rule, renderedAt: index, isGated: false) { rules, at in
                rules.remove(at: at)
            }
        }
    }

    /// "＋ 添加规则" under the rules; the rule set and the exit are picked in a popover. A new rule is
    /// added at the end, not inverted (the row's menu does that).
    private func addRuleButton(_ scenario: XDialScenario, exits: ExitAvailabilityTable) -> some View {
        Button {
            addRuleSetSearchText = ""
            addRuleTargetSearchText = ""
            if !store.library.ruleSets.contains(where: { $0.id == newRuleSetID }) {
                newRuleSetID = store.library.ruleSets.first?.id ?? ""
            }
            showAddRulePopover = true
        } label: {
            Label("添加规则", systemImage: "plus")
        }
        .buttonStyle(.borderless)
        .padding(.top, 4)
        .popover(isPresented: $showAddRulePopover, arrowEdge: .bottom) {
            addRulePopover(scenario, exits: exits)
        }
    }

    private func addRulePopover(_ scenario: XDialScenario, exits: ExitAvailabilityTable) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("添加规则")
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                if store.library.ruleSets.count > 15 {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        TextField("筛选…", text: $addRuleSetSearchText)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                GridRow {
                    Text("规则集").foregroundStyle(.secondary)
                    Picker("规则集", selection: $newRuleSetID) {
                        if filteredRuleSetsForScenarioPicker.isEmpty {
                            Text("无匹配规则集").tag("")
                        }
                        ForEach(filteredRuleSetsForScenarioPicker) { rs in
                            Text(rs.name).tag(rs.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if store.library.lines.count + store.library.groups.count > 15 {
                    // Set apart from the rule set above: it filters the exits below.
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        TextField("筛选…", text: $addRuleTargetSearchText)
                            .textFieldStyle(.roundedBorder)
                    }
                    .padding(.top, 10)
                }
                GridRow {
                    Text("出口").foregroundStyle(.secondary)
                    exitPicker(newRuleTargetID, exits: exits, query: addRuleTargetSearchText) { nextTarget in
                        newRuleTargetID = nextTarget
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                Spacer()
                Button("取消") { showAddRulePopover = false }
                Button("添加") {
                    // A second press while the popover closes must not add the rule twice.
                    guard showAddRulePopover else { return }
                    showAddRulePopover = false
                    addRule(to: scenario)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(newRuleSetID.isEmpty || exits.reason(for: newRuleTargetID) != nil)
            }
        }
        .padding()
        .frame(width: 320)
    }

    private static let invertHelp = "不在这个规则集里的流量走右边的出口"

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

    /// The exits a rule or the fallback can point at, optionally narrowed by a search text: 直连, 阻断,
    /// then the groups and the lines, each in a section.
    ///
    /// Disabled lines and groups without a usable member are listed, labelled and greyed out, and cannot
    /// be picked. The value that is selected right now always stays in the list, by its name only (the
    /// ⚠ in front of the picker says what is wrong with it).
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
        if query.isEmpty || "\(directName) direct".localizedCaseInsensitiveContains(query) || selectedID == XDialConstants.lineDirect {
            Text(directName).tag(XDialConstants.lineDirect)
        }
        if query.isEmpty || "\(blockName) block".localizedCaseInsensitiveContains(query) || selectedID == XDialConstants.lineBlock {
            Text(blockName).tag(XDialConstants.lineBlock)
        }
        let groups = store.library.groups.filter {
            query.isEmpty || $0.id == selectedID || $0.name.localizedCaseInsensitiveContains(query)
        }
        if !groups.isEmpty {
            Section("线路组") {
                ForEach(groups) { group in
                    exitOption(group.name, id: group.id, exits: exits, selectedID: selectedID)
                }
            }
        }
        let lines = store.library.lines.filter {
            query.isEmpty
                || $0.id == selectedID
                || $0.name.localizedCaseInsensitiveContains(query)
                || $0.typeDisplayName.localizedCaseInsensitiveContains(query)
                || ($0.server ?? "").localizedCaseInsensitiveContains(query)
        }
        if !lines.isEmpty {
            Section("线路") {
                ForEach(lines) { line in
                    exitOption(line.name, id: line.id, exits: exits, selectedID: selectedID)
                }
            }
        }
    }

    /// An exit as the pickers list it, for their hover text (a group and a line may share a name).
    private func exitTitle(_ id: String) -> String {
        if id == XDialConstants.lineDirect || id == XDialConstants.lineBlock {
            return XDialConstants.lineTypeDisplayName(id)
        }
        if let group = store.library.groups.first(where: { $0.id == id }) {
            return "线路组：\(group.name)"
        }
        if let line = store.library.lines.first(where: { $0.id == id }) {
            return "线路：\(line.name)"
        }
        return "已删除的出口"
    }

    /// One exit; whether it can be picked is the shared `exitAvailability`. The other unusable ones say why.
    private func exitOption(_ title: String, id: String, exits: ExitAvailabilityTable, selectedID: String) -> some View {
        let reason = id == selectedID ? nil : exits.reason(for: id)
        return Text(reason.map { "\(title)（\($0)）" } ?? title)
            .tag(id)
            // Not offered as a new choice. The current value stays what it is until the user changes it.
            .selectionDisabled(reason != nil)
    }

    /// An exit picker, with an orange ⚠ in front while its value cannot carry traffic. `onPick` gets a
    /// different exit that can.
    private func exitPicker(
        _ selectedID: String,
        exits: ExitAvailabilityTable,
        query: String = "",
        onPick: @escaping (String) -> Void
    ) -> some View {
        HStack(spacing: 4) {
            if let reason = exits.reason(for: selectedID) {
                staleMark(help: store.library.knownTargetName(selectedID).map {
                    "「\($0)」\(reason)，现在不能承载流量"
                } ?? "这个出口已删除")
            }
            FittingPicker {
                Picker("出口", selection: Binding(
                    get: { selectedID },
                    set: { nextTarget in
                        guard nextTarget != selectedID, !rejectsUnavailableExit(nextTarget, exits: exits) else { return }
                        onPick(nextTarget)
                    }
                )) {
                    targetOptions(exits: exits, selected: selectedID, query: query)
                }
                .labelsHidden()
                .help(exitTitle(selectedID))
            }
        }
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

    /// ⚠ in front of a value that no longer works; the hover text says why.
    private func staleMark(help: String) -> some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(XDialTheme.connecting)
            .help(help)
            .accessibilityLabel(help)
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

                GroupBox {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("来源")
                                .font(.headline)
                            Spacer()
                            Menu("导入") {
                                Button("订阅链接或文本…") {
                                    showSubscriptionImport = true
                                }
                                Button("从文件…") {
                                    showFileImporter = true
                                }
                                .disabled(store.isBusy)
                            }
                            .fixedSize()
                        }
                        .padding(.bottom, 4)

                        if store.library.sources.isEmpty {
                            Text("还没有来源")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            ForEach(store.library.sources) { source in
                                sourceRow(source)
                            }
                        }
                    }
                    .padding(6)
                }

                let visibleLines = filteredLines
                // Lines whose password, key or token is not in the keychain (after the saved credentials
                // were reset, or removed behind the app's back): they cannot connect until it is entered.
                let missingCredentialLineIDs = Set(store.linesMissingCredentials.map(\.id))
                // Rows of lines sharing a name say where each comes from.
                let sharedLineNames = Set(Dictionary(grouping: store.library.lines, by: \.name).filter { $0.value.count > 1 }.keys)
                GroupBox {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            let isFiltered = !lineSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !lineSourceFilter.isEmpty
                            Text(isFiltered ? "线路 (\(visibleLines.count)/\(store.library.lines.count))" : "线路 (\(store.library.lines.count))")
                                .font(.headline)
                            Spacer()
                            Button {
                                editingLine = .create
                            } label: {
                                Label("新建", systemImage: "plus")
                            }
                        }

                        if !store.library.lines.isEmpty {
                            HStack(spacing: 10) {
                                TextField("搜索线路", text: $lineSearchText)
                                    .textFieldStyle(.roundedBorder)
                                Picker("来源", selection: $lineSourceFilter) {
                                    Text("全部").tag("")
                                    Text("手动创建").tag("__manual__")
                                    ForEach(store.library.sources) { source in
                                        Text(source.name).tag(source.id)
                                    }
                                }
                                .fixedSize()
                            }
                            .padding(.vertical, 4)
                        }

                        if store.library.lines.isEmpty {
                            Text("还没有线路")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else if visibleLines.isEmpty {
                            Text("没有匹配的线路")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(visibleLines) { line in
                                    lineRow(
                                        line,
                                        missingCredential: missingCredentialLineIDs.contains(line.id),
                                        showsSource: sharedLineNames.contains(line.name)
                                    )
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

    /// A source: name, ⚠ N for the warnings its last import or refresh left, its link and, for a
    /// subscription, how long ago it was updated (the full time and the automatic-update plan on hover).
    private func sourceRow(_ source: XDialSource) -> some View {
        let hasLink = source.url?.isEmpty == false
        let warnings = source.importWarnings ?? []
        let notes = store.lastSubscriptionNotes.flatMap { $0.sourceID == source.id && !$0.notes.isEmpty ? $0 : nil }
        let autoUpdate = SourceAutoUpdateStatus(source: source, store: store)
        return EditableRow(name: source.name, onEdit: { editingSource = source }) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.body.weight(.medium))
                        if !warnings.isEmpty {
                            Button {
                                presentSourceWarnings(source, warnings: warnings)
                            } label: {
                                Label("\(warnings.count)", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(XDialTheme.connecting)
                            }
                            .buttonStyle(.plain)
                            .help("\(warnings.count) 条警告，点开查看")
                        }
                        if let failure = autoUpdate.failureText {
                            stateBadge("更新失败", tint: XDialTheme.connecting)
                                .help(failure)
                        }
                    }
                    if let url = source.url, !url.isEmpty {
                        Text(url)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if hasLink, let timestamp = source.updatedAt, timestamp > 0 {
                    let updated = Date(timeIntervalSince1970: TimeInterval(timestamp))
                    RelativeTimeText(date: updated)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(([updated.formatted(date: .abbreviated, time: .shortened)] + [autoUpdate.scheduleText].compactMap { $0 })
                            .joined(separator: "\n"))
                }
            }
        } accessory: {
            if hasLink {
                Button("刷新") {
                    Task { await refreshSource(source.id) }
                }
                .disabled(store.isBusy)
            }
        } menuItems: {
            if hasLink {
                Button("刷新") {
                    Task { await refreshSource(source.id) }
                }
                .disabled(store.isBusy)
            }
            Button("编辑…") {
                editingSource = source
            }
            if !warnings.isEmpty {
                Button("查看警告") {
                    presentSourceWarnings(source, warnings: warnings)
                }
            }
            // Only this source's latest notes are kept (in memory).
            if let notes {
                Button("查看导入说明") {
                    presentSubscriptionNotes(notes)
                }
            }
            Divider()
            Button("删除…", role: .destructive) {
                requestDeletion(store.sourceDeletionImpact(sourceID: source.id))
            }
        }
    }

    /// The warnings a source keeps from its last import / refresh (`importWarnings`: warnings only).
    private func presentSourceWarnings(_ source: XDialSource, warnings: [String]) {
        presentedWarningList = WarningListContent(
            title: XDialCopy.warningsListTitle(sourceName: source.name),
            warnings: warnings,
            clearsOnClose: .none
        )
    }

    private func lineRow(_ line: XDialLine, missingCredential: Bool, showsSource: Bool) -> some View {
        EditableRow(name: line.name, onEdit: { editingLine = .edit(line) }) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(line.name)
                        .font(.body.weight(.medium))
                    stateBadge(line.typeDisplayName, tint: .secondary)
                    if showsSource {
                        Text(store.library.sources.first(where: { $0.id == line.sourceID })?.name ?? "手动创建")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !line.isEnabled {
                        Text("已停用")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if missingCredential {
                        Label("需重填密码", systemImage: "key.slash")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(XDialTheme.connecting)
                            .help("点开填写")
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
        } menuItems: {
            Button("编辑…") {
                editingLine = .edit(line)
            }
            Divider()
            Button("删除…", role: .destructive) {
                requestDeletion(store.lineDeletionImpact(lineID: line.id))
            }
        }
    }

    /// A small capsule: a line's protocol, a group's mode, "已失效", "更新失败".
    private func stateBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint == .secondary ? Color.primary : tint)
            .fixedSize()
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
                        Label("新建", systemImage: "plus")
                    }
                }

                if store.library.groups.isEmpty {
                    ContentUnavailableView("还没有线路组", systemImage: "square.stack.3d.up")
                } else {
                    ForEach(store.library.groups) { group in
                        let runtime = store.runtimeGroups.first(where: { $0.tag == group.id })
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                groupTitleRow(group, isLive: runtime != nil, exits: exits)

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
                                } else if group.mode == XDialConstants.groupModeSelector {
                                    let effectiveMembers = store.library.effectiveGroupMembers(group)
                                    if !effectiveMembers.isEmpty {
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
                            .padding(2)
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    /// The title line of a group's card: clicked, it opens the editor (the member chips below select).
    /// An automatic-test group says how many members it has; a selector's chips list them.
    private func groupTitleRow(_ group: XDialLineGroup, isLive: Bool, exits: ExitAvailabilityTable) -> some View {
        let mode = group.mode == XDialConstants.groupModeURLTest
            ? "\(group.modeDisplayName) · \(store.library.effectiveGroupMembers(group).count) 条"
            : group.modeDisplayName
        let followed = group.followSourceID.flatMap { id in store.library.sources.first(where: { $0.id == id }) }
        return EditableRow(name: group.name, onEdit: { editingGroup = .edit(group) }) {
            HStack(spacing: 6) {
                Text(group.name)
                    .font(.headline)
                stateBadge(mode, tint: XDialTheme.accent)
                if let reason = exits.reason(for: group.id) {
                    stateBadge("已失效", tint: XDialTheme.connecting)
                        .help("\(reason)：用它作出口的场景连不上")
                }
            }
            .help(followed.map { "自动收录「\($0.name)」的线路" } ?? "")
        } accessory: {
            if isLive {
                Button("测速") {
                    urlTest(group)
                }
            }
        } menuItems: {
            Button("编辑…") {
                editingGroup = .edit(group)
            }
            if isLive {
                Button("测速") {
                    urlTest(group)
                }
            }
            Divider()
            Button("删除…", role: .destructive) {
                requestDeletion(store.groupDeletionImpact(groupID: group.id))
            }
        }
    }

    private func urlTest(_ group: XDialLineGroup) {
        Task {
            do {
                try await store.triggerURLTest(groupTag: group.id)
            } catch {
                actionError = SystemErrorText.describe(error)
            }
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
                        Label("新建", systemImage: "plus")
                    }
                }

                if !store.library.ruleSets.isEmpty {
                    HStack(spacing: 10) {
                        TextField("搜索规则集", text: $ruleSetSearchText)
                            .textFieldStyle(.roundedBorder)
                        Picker("类型", selection: $ruleSetKindFilter) {
                            Text("全部").tag("")
                            Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetInline)).tag(XDialConstants.ruleSetInline)
                            Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetRemote)).tag(XDialConstants.ruleSetRemote)
                        }
                        .fixedSize()
                        Picker("来源", selection: $ruleSetSourceFilter) {
                            Text("全部").tag("")
                            Text("手动创建").tag("__manual__")
                            ForEach(store.library.sources) { source in
                                Text(source.name).tag(source.id)
                            }
                        }
                        .fixedSize()
                    }
                }

                if store.library.ruleSets.isEmpty {
                    ContentUnavailableView("还没有规则集", systemImage: "checklist")
                } else if visibleRuleSets.isEmpty {
                    ContentUnavailableView("没有匹配的规则集", systemImage: "magnifyingglass")
                } else {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(visibleRuleSets) { rs in
                            GroupBox {
                                EditableRow(name: rs.name, onEdit: { editingRuleSet = .edit(rs) }) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(rs.name)
                                                .font(.headline)
                                            stateBadge(rs.kindDisplayName, tint: .secondary)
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
                                } menuItems: {
                                    Button("编辑…") {
                                        editingRuleSet = .edit(rs)
                                    }
                                    Divider()
                                    Button("删除…", role: .destructive) {
                                        requestDeletion(store.ruleSetDeletionImpact(ruleSetID: rs.id))
                                    }
                                }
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

                GroupBox(ExplainInspectorView.title) {
                    // The result view itself says when its answer is computed from the saved
                    // configuration rather than what the tunnel runs (`runtimeDivergenceNote`).
                    ExplainInspectorView(
                        scenarioName: store.activeScenario?.name ?? "未选择场景",
                        onExplainAsync: { target in
                            try await store.explainAsync(target: target)
                        }
                    )
                    .padding(6)
                }

                GroupBox("通用") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                        GridRow {
                            Text("本机代理端口").foregroundStyle(.secondary)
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
                            .help("HTTP 与 SOCKS5 共用这个端口")
                        }
                        GridRow {
                            Text("IPv6").foregroundStyle(.secondary)
                            Picker("IPv6", selection: Binding(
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
                            .fixedSize()
                            .help("自动：有公网 IPv6 时启用，否则只走 IPv4")
                        }
                        GridRow {
                            Text("远端 DNS").foregroundStyle(.secondary)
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
                                    // Squeezed by the two fixed-width fields once the page scrolls otherwise ("…").
                                    Button("保存") { applyRemoteDNSSettings() }
                                        .buttonStyle(.bordered)
                                        .fixedSize()
                                }
                                .help("加密 DNS（DoH）。服务器可填主机名、IP、host:port 或 https:// 地址，留空用默认值")
                                if let remoteDNSProblem {
                                    Label(remoteDNSProblem, systemImage: "exclamationmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(XDialTheme.failed)
                                }
                            }
                        }
                        GridRow {
                            Text("登录时自动启动").foregroundStyle(.secondary)
                            launchAtLoginControl
                        }
                        updateGridRows
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                systemStatusBox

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
                    Label("编译警告 \(warnings.count) 条", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(XDialTheme.connecting)
                }
                .padding(6)
            }
        }
    }

    /// The system extension and the command line interface: one summary line while both work, unfolded
    /// (and orange) as soon as one of them does not.
    private var systemStatusBox: some View {
        let isAbnormal = !extensionInstaller.state.isReady || controlService.failureReason != nil
        return GroupBox {
            DisclosureGroup(isExpanded: $systemStatusExpanded) {
                VStack(alignment: .leading, spacing: 14) {
                    systemExtensionDetails
                    Divider()
                    controlServiceDetails
                }
                .padding(.top, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text("系统扩展：\(extensionInstaller.state.summaryLabel) · 命令行接口：\(controlServiceStateLabel)")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(isAbnormal ? XDialTheme.connecting : .primary)
            }
            .padding(6)
        }
        .onChange(of: isAbnormal, initial: true) { _, abnormal in
            if abnormal {
                systemStatusExpanded = true
            }
        }
    }

    @ViewBuilder
    private var systemExtensionDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(extensionInstaller.statusDetail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let outcome = extensionInstaller.lastDeactivationOutcome,
               outcome.message != extensionInstaller.statusDetail {
                // The status above has moved on with a refresh; how the deactivation ended stays readable.
                Text(outcome.message)
                    .font(.caption)
                    .foregroundStyle(outcome.isFailure ? XDialTheme.failed : XDialTheme.connecting)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("扩展 ID：\(BuildIdentity.tunnelBundleID)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack {
                let activate = Button("激活 / 更新扩展") {
                    Task { await extensionInstaller.explicitlyActivate() }
                }
                .help("向 macOS 提交系统扩展激活请求；首次安装或扩展有新版本时需要")
                // Only asks for attention when the extension is not working.
                if extensionInstaller.state.isReady {
                    activate
                } else {
                    activate.buttonStyle(.borderedProminent)
                }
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
                .help("先断开连接，再向 macOS 提交停用请求；之后连接需要重新激活并在系统设置中批准")
                if !BuildIdentity.isDevelopmentIdentity {
                    Button(extensionInstaller.isPreparingRollback ? "正在准备…" : "准备退回旧版…") {
                        showRollbackConfirm = true
                    }
                    .disabled(isExtensionDeactivationRunning)
                }
            }
            .disabled(extensionInstaller.isPreparingRollback)
            HStack {
                if extensionInstaller.needsApprovalHint {
                    Button("打开系统设置") {
                        extensionInstaller.openPrivacySecuritySettings()
                    }
                }
            }
        }
    }

    /// The update channel, automatic checks and the version, as rows of a `Grid`. The answer of a check
    /// is shown when the user asked for it, or when there is something to download.
    @ViewBuilder
    private var updateGridRows: some View {
        GridRow {
            Text("更新通道").foregroundStyle(.secondary)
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
            .labelsHidden()
            .fixedSize()
            // The channel is stored in the library; without one it can neither be read nor changed.
            .disabled(!store.isBootstrapped)
            .help(store.isBootstrapped ? "" : "配置库未加载，暂按默认通道检查更新")
        }
        GridRow {
            Text("自动检查更新").foregroundStyle(.secondary)
            Toggle("自动检查更新", isOn: $autoCheckUpdates)
                .labelsHidden()
                .disabled(BuildIdentity.isDevelopmentIdentity)
                .help(BuildIdentity.isDevelopmentIdentity ? "Debug 版不检查正式版更新" : "每 24 小时检查，只提示不自动安装")
                .onChange(of: autoCheckUpdates) { _, isOn in
                    guard isOn, updateManager.lastCheckedAt == nil else { return }
                    Task {
                        let ch = UpdateChannel.resolved(from: store.library.settings.updateChannel)
                        await updateManager.checkForUpdates(channel: ch)
                    }
                }
        }
        GridRow {
            Text("版本").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(BuildIdentity.versionDisplayString)
                        .textSelection(.enabled)
                    Button(updateManager.isChecking ? "检查中…" : "检查更新") {
                        Task {
                            let ch = UpdateChannel.resolved(from: store.library.settings.updateChannel)
                            await updateManager.checkForUpdates(channel: ch, userInitiated: true)
                        }
                    }
                    .disabled(updateManager.isChecking)
                    .help(updateManager.lastCheckedAt.map { "上次检查：\($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")
                    #if DEBUG
                    Button("验证清单 JSON…") {
                        manifestTestError = nil
                        showManifestTester = true
                    }
                    #endif
                }
                if let decision = updateManager.lastDecision,
                   decision.requiresAction || updateManager.lastCheckWasUserInitiated {
                    HStack(spacing: 10) {
                        Text(decision.statusSummary)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(decision.isRollbackRequired ? XDialTheme.failed : .primary)
                        if let downloadURL = decision.actionDownloadURL {
                            Button(decision.isRollbackRequired ? "下载回退版本" : "下载") {
                                NSWorkspace.shared.open(downloadURL)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(decision.isRollbackRequired ? XDialTheme.failed : XDialTheme.accent)
                        }
                    }
                }
                if let checkError = updateManager.checkError {
                    Text("检查失败：\(checkError)")
                        .font(.caption)
                        .foregroundStyle(XDialTheme.failed)
                }
            }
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
        selectedSection = link == .diagnostics ? .diagnostics : .linesAndSources
        switch link {
        case .lines, .diagnostics:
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
        pendingDeleteTarget = impact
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

    fileprivate nonisolated static func deletionConfirmTitle(_ impact: DeletionImpact) -> String {
        guard impact.requiresForce else {
            return "删除"
        }
        return impact.kind == .ruleSet ? "移除规则并删除" : "强制删除并清理引用"
    }

    // MARK: - Endpoints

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
            ("IP 段", rs.ipCIDRs?.count ?? 0),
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

    private func prepareForRollback() async {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        defer {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        }
        actionError = nil
        do {
            try await extensionInstaller.prepareForRollback(store: store)
            showRollbackReady = true
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    // MARK: - Control Service

    private var controlServiceStateLabel: String {
        switch controlService.state {
        case .notStarted:
            return "未启动"
        case .listening:
            return "监听中"
        case .failed:
            return "启动失败"
        }
    }

    private var controlServiceDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("命令行接口（xdial）：\(controlServiceStateLabel)")
                    .font(.callout)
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
            invert: nil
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
        /// The file's name as picked ("config.yaml").
        let fileName: String
        /// The name the import uses (`fileImportName`).
        let importName: String
        /// The source it lands in, and what importing into it does (`note`).
        let existing: XDialImportCopy.ExistingSourceImport
        /// A name that makes a new source instead.
        let separateName: String

        var title: String { "已有来源「\(existing.source.name)」" }
        var updateTitle: String { "更新「\(existing.source.name)」" }
        var separateTitle: String { "另建为「\(separateName)」" }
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

        return GroupBox("运行日志") {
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
                    Text(store.logs.isEmpty ? "连接后显示日志" : "没有匹配的日志")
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

/// Complete, copyable list of warnings (subscription import / refresh, legacy migration report) or of
/// an import's notes. As tall as its list, from 200 to 480 points.
private struct WarningListSheet: View {
    let title: String
    /// Only the migration report has one (what was migrated, and when).
    var subtitle: String?
    let warnings: [String]
    var emptyText = "没有警告。"
    /// Extra confirming action ("知道了" for the migration report); `nil` leaves only "关闭".
    let acknowledgeTitle: String?
    let onAcknowledge: (() -> Void)?
    /// Runs when the sheet goes away, however it was dismissed.
    let onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if warnings.isEmpty {
                        Text(emptyText)
                            .font(.callout)
                    }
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
                .padding()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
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
        // The list plus the toolbar.
        .frame(width: 560, height: min(max(contentHeight + 60, 200), 480))
        .xdialOpaqueSheetSurface()
        .onDisappear {
            onClose?()
        }
    }
}

/// A pop-up as wide as its current value, so that the columns of a rule list line up the same way every
/// time (a stretched menu picker sizes itself differently from one layout pass to the next); stretched
/// to the space there is, and truncated, only when the value does not fit.
private struct FittingPicker<P: View>: View {
    @ViewBuilder let picker: () -> P

    var body: some View {
        ViewThatFits(in: .horizontal) {
            picker()
                .fixedSize()
            picker()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "⋯" at the end of a row: its less frequent actions, the same items as its right-click menu.
private struct MoreActionsMenu<Items: View>: View {
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu {
            items()
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多操作")
        .accessibilityLabel("更多操作")
    }
}

/// A list row that opens its editor when clicked anywhere on it: highlighted under the pointer and read
/// by VoiceOver as "编辑 <name>". `accessory` (a refresh button) and "⋯" sit at its end; the menu's items
/// are its right-click menu as well. Buttons inside `content` (a warning badge) keep their own action.
private struct EditableRow<Content: View, Accessory: View, MenuItems: View>: View {
    let name: String
    let onEdit: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let accessory: () -> Accessory
    @ViewBuilder let menuItems: () -> MenuItems
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onEdit) {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("编辑 \(name)")
            accessory()
            MoreActionsMenu(items: menuItems)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu(menuItems: menuItems)
    }
}

extension EditableRow where Accessory == EmptyView {
    init(
        name: String,
        onEdit: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder menuItems: @escaping () -> MenuItems
    ) {
        self.init(name: name, onEdit: onEdit, content: content, accessory: { EmptyView() }, menuItems: menuItems)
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
