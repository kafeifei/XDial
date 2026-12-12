import SwiftUI
import os

public struct TVRootView: View {
    @Bindable var store: AppStore

    @State private var selectedTab: TVTab = .dashboard
    /// 根层所有 sheet 共用一个入口，避免多个 `.sheet` 同时置位时互相顶掉。
    @State private var activeSheet: TVRootSheet?
    /// 根层所有确认 / 详情弹窗共用一个入口，理由同上。
    @State private var pendingDialog: TVRootDialog?
    /// 当前弹窗收起后要接着弹的下一个（普通删除被配置库拒绝后的「强制删除」确认）。
    @State private var queuedDialog: TVRootDialog?
    /// 弹窗收起动画期间 `pendingDialog` 已清空，标题沿用上一次的，避免闪成空白。
    @State private var lastDialogTitle = ""
    /// 最近一次提交成功的「端点 + 挑战」：提交后等网关回应时关掉表单，不算「暂缓认证」。
    @State private var submittedOpenConnectChallengeKey: String?
    /// 用户点了表单里的「取消」、表单还没收起的这段时间里定格的那一步。
    /// 取消的收尾（含暂缓）由 store 负责；定格是为了表单不在这几百毫秒里跳去显示别的端点的挑战。
    @State private var cancellingOpenConnectAuth: (endpointTag: String, challenge: OpenConnectAuthChallengeSnapshot)?
    /// 认证表单的内容此刻在屏幕上的份数（onAppear 加一、onDisappear 减一），大于 0 即表单真的显示着。
    /// 用计数而不是布尔值：表单内容换分支、或收起后紧接着重弹时，「新的出现」和「旧的消失」谁先谁后都不会算错。
    @State private var openConnectAuthSheetAppearCount = 0
    /// 自动弹出认证表单之后的核对任务，见 `verifyOpenConnectAuthSheetAppears()`。
    @State private var openConnectAuthPresentationCheck: Task<Void, Never>?

    /// 本页操作失败的原因（切换 Tab 时清掉），进横幅槽。成功提示不在这里：一律走 `store.postNotice`，显示在底部浮层。
    @State private var actionError: String?
    /// 横幅槽的提醒（共享的 `XDialPromptList`）。整个 App 一份：它记着本次运行里关掉了哪些。
    /// 「N 条线路需要重新填写密码」由数据触发（有缺密码的线路就出现），不再跟着凭据重置走。
    @State private var promptList: XDialPromptList
    /// 导入页填的内容放在根层：按返回键退出导入页再进来，内容还在。
    @State private var importDraft = TVImportDraft()

    enum TVTab: Hashable {
        case dashboard
        case configuration
        case diagnostics
    }

    public init(store: AppStore) {
        self.store = store
        _promptList = State(initialValue: XDialPromptList(store: store))
    }

    public var body: some View {
        if store.isBootstrapped, store.bootstrapFailure == nil {
            mainTabs
        } else {
            // 配置库还没加载成功：`store.library` 只是占位的默认库，
            // 连接、场景切换和所有编辑 / 导入入口都不能露出来。
            TVLibraryGateView(store: store)
        }
    }

    private var mainTabs: some View {
        // 编辑器（场景、线路）整页推入这个导航栈，不用 `.sheet`：tvOS 27 上在弹窗里按返回键会直接关掉整个弹窗，
        // SwiftUI 收不到（`onExitCommand`、`interactiveDismissDisabled` 都不起作用），选择页退不回表单，「放弃修改？」也拦不住。
        NavigationStack {
            TabView(selection: $selectedTab) {
                TVDashboardTabView(
                    store: store,
                    activeSheet: $activeSheet,
                    pendingDialog: $pendingDialog,
                    actionError: $actionError,
                    promptSlot: promptSlot(on: .tvConnection)
                )
                .tabItem {
                    Label("连接", systemImage: "dial.high.fill")
                }
                .tag(TVTab.dashboard)

                TVConfigurationTabView(
                    store: store,
                    activeSheet: $activeSheet,
                    pendingDialog: $pendingDialog,
                    actionError: $actionError,
                    promptSlot: promptSlot(on: .tvConfiguration)
                )
                .tabItem {
                    Label("配置", systemImage: "slider.horizontal.3")
                }
                .tag(TVTab.configuration)

                TVDiagnosticsTabView(
                    store: store,
                    activeSheet: $activeSheet,
                    actionError: $actionError,
                    promptSlot: promptSlot(on: .tvDiagnostics)
                )
                .tabItem {
                    Label("诊断与设置", systemImage: "stethoscope")
                }
                .tag(TVTab.diagnostics)
            }
            .navigationDestination(item: editorPageBinding) { page in
                sheetContent(for: page.sheet)
            }
        }
        // 成功提示：挂在导航栈外层，编辑页里也看得到。不可聚焦、不抢焦点，4 秒后自己消失。
        .overlay(alignment: .bottom) {
            TVNoticeOverlay(store: store)
        }
        .onAppear {
            presentPendingOpenConnectChallengeIfNeeded()
        }
        .onChange(of: selectedTab) { _, _ in
            actionError = nil
        }
        .onChange(of: pendingOpenConnectChallengeKeys) { _, keys in
            if !keys.isEmpty {
                presentPendingOpenConnectChallengeIfNeeded()
            } else if case .openConnectAuth = activeSheet {
                activeSheet = nil
            }
        }
        .onChange(of: pendingDialog == nil) { _, isIdle in
            if isIdle {
                if let next = queuedDialog {
                    queuedDialog = nil
                    pendingDialog = next
                } else {
                    presentPendingOpenConnectChallengeIfNeeded()
                }
            } else if let dialog = pendingDialog {
                lastDialogTitle = dialogTitle(for: dialog)
            }
        }
        .sheet(item: sheetBinding, onDismiss: sheetDismissed) { sheet in
            sheetContent(for: sheet)
                .tvSheetFrame()
        }
        .alert(
            pendingDialog.map { dialogTitle(for: $0) } ?? lastDialogTitle,
            isPresented: Binding(
                get: { pendingDialog != nil },
                set: { if !$0 { pendingDialog = nil } }
            ),
            presenting: pendingDialog
        ) { dialog in
            dialogActions(for: dialog)
        } message: { dialog in
            if let message = dialogMessage(for: dialog) {
                Text(message)
            }
        }
    }

    // MARK: Prompts

    private func promptSlot(on page: XDialPromptList.Page) -> TVPromptSlot {
        TVPromptSlot(
            store: store,
            promptList: promptList,
            page: page,
            actionError: $actionError,
            onAction: handlePromptAction,
            onShowAll: { activeSheet = .prompts(page) }
        )
    }

    /// 横幅槽和「另有 N 条」清单里的按钮。从清单里点的：清单先收起（要开的清单、表单直接顶替它）。
    private func handlePromptAction(_ action: XDialPrompt.Action) {
        if case .prompts = activeSheet {
            activeSheet = nil
        }
        switch action {
        case .applyChanges:
            Task { await applyPendingChanges() }
        case .reconnect:
            Task { await reloadTunnel() }
        case .stopReconnecting:
            Task { await store.disconnect() }
        case .viewLines:
            // 「配置」页上每条缺密码的线路和来源都带 🔑 标记。
            selectedTab = .configuration
        case .viewWarnings(let sourceID):
            if let report = store.subscriptionWarningReports.first(where: { $0.sourceID == sourceID }) {
                activeSheet = .warnings(.subscriptionReport(report))
            }
        case .viewMigrationReport:
            if let summary = store.migrationSummary {
                activeSheet = .warnings(.migration(summary, date: store.migrationSummaryDate))
            }
        case .authenticate(let endpointTag):
            store.clearOpenConnectAuthPresentation(endpointTag: endpointTag)
            activeSheet = .openConnectAuth(endpointTag: endpointTag)
        case .openLogin(let endpointTag, _):
            if let snapshot = store.tailscaleEndpoints.first(where: { $0.endpointTag == endpointTag }) {
                activeSheet = .tailscale(snapshot)
            }
        case .custom:
            break
        }
    }

    private func applyPendingChanges() async {
        actionError = nil
        do {
            try await store.applyPendingChanges()
        } catch {
            // 应用途中被用户主动断开不算错误。
            guard !AppStoreError.isUserCancellation(error) else { return }
            actionError = SystemErrorText.describe(error)
        }
    }

    // MARK: Sheets

    /// `.sheet` 用的绑定（编辑器不在这里，见 `editorPageBinding`）。只有表单「自己被关掉」（遥控器返回键 / Menu 键，
    /// 或表单内部调用 dismiss）时，SwiftUI 才会经由它写入 nil；代码里直接给 `activeSheet` 赋值不走这里。
    /// 借此认出「用户把认证表单直接关掉了」。
    private var sheetBinding: Binding<TVRootSheet?> {
        Binding(
            get: { activeSheet.flatMap { $0.isEditor ? nil : $0 } },
            set: { newValue in
                if newValue == nil, case .openConnectAuth(let preferredTag) = activeSheet {
                    openConnectAuthSheetClosedByUser(preferredTag: preferredTag)
                }
                activeSheet = newValue
            }
        )
    }

    /// 整页推入的编辑器。按返回键退出、或编辑器自己 `dismiss()` 时，SwiftUI 经由它写入 nil。
    private var editorPageBinding: Binding<TVEditorPage?> {
        Binding(
            get: { activeSheet.flatMap { $0.isEditor ? TVEditorPage(sheet: $0) : nil } },
            set: { newValue in
                guard newValue == nil, activeSheet?.isEditor == true else { return }
                activeSheet = nil
                sheetDismissed()
            }
        )
    }

    private func sheetDismissed() {
        cancellingOpenConnectAuth = nil
        presentPendingOpenConnectChallengeIfNeeded()
    }

    /// 认证表单被用户关掉、而不是因为认证完成被收起。没作答就关 = 「先不认证」：
    /// 告诉 store 暂缓这个端点，之后网关重发的新挑战都不再自动弹，直到用户点「去认证」。
    private func openConnectAuthSheetClosedByUser(preferredTag: String?) {
        // 点的是「取消」：store 在取消时已经把该端点记为暂缓，这里不用再管。
        guard cancellingOpenConnectAuth == nil,
              let shown = resolveOpenConnectChallenge(preferredTag: preferredTag) else {
            return
        }
        // 这一步已经提交、正在等网关回应：用户只是不想盯着等，下一步挑战来了照常自动弹。
        // 网关若已带着错误把同一步退回来（比如密码不对），那就又是一道没作答的题，按暂缓处理。
        let isAwaitingAnswer = openConnectChallengeKey(shown.endpointTag, shown.challenge.id) == submittedOpenConnectChallengeKey
            && (shown.challenge.error ?? "").isEmpty
        guard !isAwaitingAnswer else {
            return
        }
        store.deferOpenConnectAuth(endpointTag: shown.endpointTag)
    }

    private func openConnectChallengeKey(_ endpointTag: String, _ challengeID: String) -> String {
        "\(endpointTag)\u{1F}\(challengeID)"
    }

    /// 端点所属线路的名称。端点还在运行就用共享层填好的 `lineName`；端点已停（弹窗还开着）时再到库里找线路。
    private func openConnectEndpointName(_ endpointTag: String) -> String {
        if let endpoint = store.openConnectEndpoints.first(where: { $0.endpointTag == endpointTag }) {
            return tvEndpointLineName(endpoint.lineName)
        }
        return tvEndpointLineName(store.library.lines.first(where: { $0.id == endpointTag })?.name)
    }

    @ViewBuilder
    private func sheetContent(for sheet: TVRootSheet) -> some View {
        switch sheet {
        case .openConnectAuth(let preferredTag):
            openConnectAuthContent(preferredTag: preferredTag)
        case .tailscale(let snapshot):
            TailscaleStatusSheet(
                initialSnapshot: snapshot,
                liveSnapshot: {
                    store.tailscaleEndpoints.first(where: { $0.endpointTag == snapshot.endpointTag })
                },
                lineName: snapshot.lineName,
                onSelectExitNode: { stableID in
                    try await store.setTailscaleExitNode(endpointTag: snapshot.endpointTag, stableID: stableID)
                },
                onLogout: {
                    try await store.tailscaleLogout(endpointTag: snapshot.endpointTag)
                }
            )
        case .editScenario(let scenario):
            TVScenarioEditorSheet(store: store, initialScenario: scenario)
        case .newScenario:
            TVNewScenarioSheet(store: store)
        case .line(let target):
            switch target {
            case .create(let preset):
                TVNewLineSheet(store: store, preset: preset, editingLine: nil)
            case .edit(let line):
                TVNewLineSheet(store: store, preset: nil, editingLine: line)
            }
        case .importSource:
            TVImportPage(store: store, draft: $importDraft)
        case .warnings(let list):
            TVWarningListSheet(
                list: list,
                onConfirm: { warningListConfirmed(list) },
                onClose: { warningListClosed(list) }
            )
        case .prompts(let page):
            TVPromptListSheet(
                store: store,
                promptList: promptList,
                page: page,
                actionError: $actionError,
                onAction: handlePromptAction
            )
        }
    }

    /// 点了清单里的「关闭」。旧库迁移报告只有点它才算看过并永久收起；
    /// 按遥控器返回键退出的话入口还在，下次还能看。
    private func warningListConfirmed(_ list: TVWarningList) {
        if case .migration = list.origin {
            store.dismissMigrationSummary()
        }
    }

    /// 清单关闭（点按钮或按返回键都算）。订阅警告看过就清：只清这份清单里列出的那几条（共享的
    /// `clearSubscriptionWarningReport(report)`），期间自动更新新加的、别的来源的警告都留着，横幅接着显示下一份。
    private func warningListClosed(_ list: TVWarningList) {
        if case .subscriptionNotes(let report) = list.origin, store.lastSubscriptionNotes == report {
            store.clearSubscriptionNotes()
        }
        if case .subscriptionReport(let report) = list.origin {
            store.clearSubscriptionWarningReport(report)
        }
    }

    private func openConnectAuthContent(preferredTag: String?) -> some View {
        Group {
            if let target = resolveOpenConnectChallenge(preferredTag: preferredTag) {
                let challengeKey = openConnectChallengeKey(target.endpointTag, target.challenge.id)
                OpenConnectAuthSheet(
                    endpointTag: target.endpointTag,
                    challenge: target.challenge,
                    onSubmitForm: { values in
                        try await store.submitOpenConnectForm(
                            endpointTag: target.endpointTag,
                            challengeID: target.challenge.id,
                            values: values
                        )
                        submittedOpenConnectChallengeKey = challengeKey
                    },
                    onSubmitBrowserAuth: { finalURL, cookies, headers in
                        try await store.submitOpenConnectBrowserResult(
                            endpointTag: target.endpointTag,
                            challengeID: target.challenge.id,
                            finalURL: finalURL,
                            cookies: cookies,
                            headers: headers
                        )
                        submittedOpenConnectChallengeKey = challengeKey
                    },
                    onCancel: {
                        cancellingOpenConnectAuth = target
                        try await store.cancelOpenConnectAuth(
                            endpointTag: target.endpointTag,
                            challengeID: target.challenge.id
                        )
                    }
                )
                // 「已弹过」只在这里记，也就是表单真的显示出来之后（`.task` 随视图出现才运行）：
                // 光把 `activeSheet` 置位不算，那一下可能根本没弹出来。
                // 凡是在表单里露过面的挑战都记：否则刚提交完、或表单中途换了一步之后一关表单，
                // 同一步又会被当成「还没弹过」立刻弹回来。只在表单确实开着时记：收起动画期间才到的新挑战
                //（多步认证的下一步）用户并没看到，必须留给下一次自动弹出，不能在这里吞掉。
                .task(id: challengeKey) {
                    guard case .openConnectAuth = activeSheet else { return }
                    store.markOpenConnectAuthPresented(
                        endpointTag: target.endpointTag,
                        challengeID: target.challenge.id
                    )
                }
            } else {
                VStack(spacing: 24) {
                    Text("当前没有待处理的 OpenConnect 认证")
                        .font(.title3.weight(.semibold))
                    Button("关闭") {
                        activeSheet = nil
                    }
                }
                .padding(60)
            }
        }
        .onAppear {
            openConnectAuthSheetAppearCount += 1
            openConnectAuthPresentationCheck?.cancel()
            openConnectAuthPresentationCheck = nil
        }
        .onDisappear {
            openConnectAuthSheetAppearCount = max(0, openConnectAuthSheetAppearCount - 1)
        }
    }

    private func resolveOpenConnectChallenge(
        preferredTag: String?
    ) -> (endpointTag: String, challenge: OpenConnectAuthChallengeSnapshot)? {
        if let cancelling = cancellingOpenConnectAuth {
            return cancelling
        }
        if let preferredTag,
           let endpoint = store.openConnectEndpoints.first(where: { $0.endpointTag == preferredTag }),
           let challenge = endpoint.authChallenge {
            return (endpoint.endpointTag, challenge)
        }
        return store.activeOpenConnectChallenge
    }

    /// 所有待认证端点的「端点 + 挑战」标识；任何一项变化都重新判断要不要弹认证表单。
    private var pendingOpenConnectChallengeKeys: [String] {
        store.openConnectEndpoints.compactMap { endpoint in
            endpoint.authChallenge.map { openConnectChallengeKey(endpoint.endpointTag, $0.id) }
        }
    }

    /// 有该自动弹的认证挑战时弹一次。该不该弹由 store 统一判断：同一步只弹一次，
    /// 用户暂缓了的端点（点过取消，或直接关掉表单）一律不弹，只能从首页状态卡「去认证」进入。
    /// 若用户正开着别的 sheet / 弹窗就先不打断，等其关闭后再弹。
    /// 这里只负责「要求弹出」，不记「已弹过」：那要等表单真的显示出来（见 `openConnectAuthContent`）。
    private func presentPendingOpenConnectChallengeIfNeeded() {
        guard activeSheet == nil, pendingDialog == nil, queuedDialog == nil else {
            return
        }
        for endpoint in store.openConnectEndpoints {
            guard let challenge = endpoint.authChallenge,
                  store.shouldAutoPresentOpenConnectAuth(
                      endpointTag: endpoint.endpointTag,
                      challengeID: challenge.id
                  ) else {
                continue
            }
            activeSheet = .openConnectAuth(endpointTag: endpoint.endpointTag)
            verifyOpenConnectAuthSheetAppears()
            return
        }
    }

    /// 置位 `activeSheet` 不等于表单一定出现：当时系统全屏键盘开着、或另一张表单还在收起，
    /// 这次弹出可能被系统丢掉，而 `activeSheet` 一直占着位置，之后就再也不会自动弹。
    /// 所以过一会儿核对一次：表单还没出现就撤回这次请求，稍后重弹，直到它出现或已经不需要弹。
    private func verifyOpenConnectAuthSheetAppears() {
        openConnectAuthPresentationCheck?.cancel()
        openConnectAuthPresentationCheck = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            // 两个条件都成立才认定「没弹出来」：表单内容不在屏幕上，而且这一步至今没被记为「已弹过」
            //（表单只要显示过就会记）。任何一个不成立都不动，绝不去关一张正显示着的表单。
            guard !Task.isCancelled,
                  openConnectAuthSheetAppearCount == 0,
                  case .openConnectAuth(let preferredTag) = activeSheet,
                  let target = resolveOpenConnectChallenge(preferredTag: preferredTag),
                  store.shouldAutoPresentOpenConnectAuth(
                      endpointTag: target.endpointTag,
                      challengeID: target.challenge.id
                  ) else {
                return
            }
            // 直接赋值不经过 `sheetBinding`，不会被当成「用户关掉了表单」而记成暂缓。
            activeSheet = nil
            // 先让界面回到「没有表单」的状态，再重新要求弹出。
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            presentPendingOpenConnectChallengeIfNeeded()
        }
    }

    // MARK: Dialogs

    /// 删除来源的标题和正文都由共享的 `DeletionImpact` 给出（三端同一说法），电视不再自己拼。
    private func dialogTitle(for dialog: TVRootDialog) -> String {
        switch dialog {
        case .deleteSource(_, let impact, _):
            return impact.confirmationTitle
        case .openConnectDetail(let endpointTag):
            return "OpenConnect · \(openConnectEndpointName(endpointTag))"
        }
    }

    private func dialogMessage(for dialog: TVRootDialog) -> String? {
        switch dialog {
        case .deleteSource(_, let impact, _):
            return impact.confirmationMessage
        case .openConnectDetail(let endpointTag):
            guard let endpoint = store.openConnectEndpoints.first(where: { $0.endpointTag == endpointTag }) else {
                return "该端点当前不在运行（隧道已断开，或当前场景不再使用它）。"
            }
            return tvOpenConnectDetailText(endpoint)
        }
    }

    @ViewBuilder
    private func dialogActions(for dialog: TVRootDialog) -> some View {
        switch dialog {
        case .deleteSource(let source, let impact, let force):
            if force {
                Button("强制删除", role: .destructive) {
                    deleteSourceConfirmed(source, shownImpact: impact, force: true)
                }
                Button("取消", role: .cancel) {}
            } else if impact.isBlocked {
                // 被引用且没有强制删除这条路：只能先去解除引用。
                Button("好", role: .cancel) {}
            } else {
                Button("删除", role: .destructive) {
                    deleteSourceConfirmed(source, shownImpact: impact, force: false)
                }
                Button("取消", role: .cancel) {}
            }
        case .openConnectDetail(let endpointTag):
            let endpoint = store.openConnectEndpoints.first(where: { $0.endpointTag == endpointTag })
            if endpoint?.authChallenge != nil {
                Button("去认证") {
                    // 用户主动要认证：结束暂缓、清掉「已弹过」的记录后直接弹。
                    store.clearOpenConnectAuthPresentation(endpointTag: endpointTag)
                    // 弹窗收起后再出 sheet，避免两个模态同时抢占。
                    Task { @MainActor in
                        activeSheet = .openConnectAuth(endpointTag: endpointTag)
                    }
                }
            } else if endpoint?.state == TVOpenConnectState.error {
                Button("重新连接") {
                    Task { await reloadTunnel() }
                }
            }
            Button("关闭", role: .cancel) {}
        }
    }

    private func deleteSourceConfirmed(_ source: XDialSource, shownImpact: DeletionImpact, force: Bool) {
        actionError = nil
        if force, store.sourceDeletionImpact(sourceID: source.id) != shownImpact {
            // 强制删除会直接改写引用：确认弹窗停留期间影响范围变了，就不能拿用户没看过的范围去删。
            actionError = "「\(source.name)」的引用刚刚变了，请重新删除"
            return
        }
        do {
            try store.deleteSource(id: source.id, forceCascade: force)
        } catch {
            if !force,
               AppStoreError.isDeletionRequiringForce(error),
               let impact = AppStoreError.blockedDeletionImpact(from: error) {
                // 普通删除被拒绝，但可以强制：不擅自升级，把会被改写的引用列出来再问一次。
                // 原因已写进接下来的确认弹窗，不再另外留一条错误横幅。
                store.clearError()
                presentDialogAfterCurrent(.deleteSource(source, impact: impact, force: true))
            } else {
                actionError = SystemErrorText.describe(error)
            }
        }
    }

    /// 在当前弹窗收起之后接着弹下一个（两个弹窗不能叠着出）。
    private func presentDialogAfterCurrent(_ dialog: TVRootDialog) {
        if pendingDialog == nil {
            pendingDialog = dialog
        } else {
            queuedDialog = dialog
        }
    }

    /// OpenConnect 端点出错后的「重新连接」。配置没变时 `connect()` 不会重启引擎，
    /// 所以这里必须用强制重启的 `reconnect()`。
    private func reloadTunnel() async {
        actionError = nil
        do {
            try await store.reconnect()
        } catch {
            guard !AppStoreError.isUserCancellation(error) else { return }
            actionError = SystemErrorText.describe(error)
        }
    }
}

// MARK: - Library Gate (loading & bootstrap recovery)

/// 配置库还没加载成功时的全屏界面：加载中显示进度，加载失败时给出原因与恢复办法。
/// 标题、主按钮的后果、各确认框都用共享的 `LibraryRecoveryCopy`（与 Mac 恢复页同一说法）。
private struct TVLibraryGateView: View {
    let store: AppStore

    @State private var isWorking = false
    /// 正在确认的恢复操作（三个都不可撤销）；为 nil 时确认框收起。
    @State private var confirmingAction: LibraryRecoveryCopy.Action?
    /// 确认框收起动画期间 `confirmingAction` 已清空，标题沿用这一份。
    @State private var lastConfirmingAction: LibraryRecoveryCopy.Action = .resetCredentials
    @State private var recoveryError: String?
    @State private var attemptNote: String?

    var body: some View {
        if let failure = store.bootstrapFailure {
            failureContent(failure)
        } else {
            VStack(spacing: 28) {
                ProgressView()
                Text("正在加载配置库…")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func failureContent(_ failure: BootstrapFailure) -> some View {
        VStack(alignment: .leading, spacing: 30) {
            HStack(spacing: 22) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 60))
                    .foregroundStyle(XDialTheme.failed)
                Text(LibraryRecoveryCopy.title(for: failure))
                    .font(.largeTitle.bold())
            }

            Text(LibraryRecoveryCopy.consequence(for: failure))
                .font(.title3)

            recoveryButtons(failure)
                .focusSection()

            if store.connectionPhase.isActive {
                runningTunnelRow
                    .focusSection()
            }

            if let recoveryError {
                Label(recoveryError, systemImage: "xmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(XDialTheme.failed)
            } else if let attemptNote {
                Label(attemptNote, systemImage: "info.circle.fill")
                    .font(.callout)
                    .foregroundStyle(XDialTheme.connecting)
            }

            // 原因是诊断信息：灰色小字，放在最下面。
            VStack(alignment: .leading, spacing: 6) {
                Text("原因：\(failure.message)")
                    .lineLimit(4)
                if failure.kind == .libraryUnreadable,
                   !FileManager.default.fileExists(atPath: BuildIdentity.libraryFileURL.path) {
                    // 读不出来的是钥匙串里的那份备份：文件本身确实被系统清掉了（它只能放在缓存目录）。
                    Text("配置库文件已被系统清理")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(80)
        .frame(maxWidth: 1500, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(
            (confirmingAction ?? lastConfirmingAction).confirmationTitle,
            isPresented: Binding(
                get: { confirmingAction != nil },
                set: { if !$0 { confirmingAction = nil } }
            ),
            presenting: confirmingAction
        ) { action in
            Button(action.buttonTitle, role: .destructive) {
                Task { await run(action) }
            }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action.confirmationMessage)
        }
    }

    private func recoveryButtons(_ failure: BootstrapFailure) -> some View {
        HStack(spacing: 24) {
            if failure.canRetry {
                Button {
                    Task { await retry() }
                } label: {
                    Label(isWorking ? "正在处理…" : "重试", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
            }
            ForEach(LibraryRecoveryCopy.actions(for: failure), id: \.self) { action in
                Button(action.buttonTitle) {
                    lastConfirmingAction = action
                    confirmingAction = action
                }
                .buttonStyle(.bordered)
            }
        }
        .disabled(isWorking)
    }

    /// 加载失败时隧道可能还在跑（上次启动留下的会话）：让它看得见、停得掉。
    private var runningTunnelRow: some View {
        HStack(spacing: 20) {
            Image(systemName: "bolt.horizontal.circle.fill")
                .font(.title2)
                .foregroundStyle(XDialTheme.phaseColor(store.connectionPhase))
            Text("仍在用之前的配置连接")
                .font(.headline)
            Spacer(minLength: 12)
            Button(store.isDisconnecting ? "正在断开…" : "断开") {
                Task { await store.disconnect() }
            }
            .buttonStyle(.bordered)
            .disabled(store.isDisconnecting)
        }
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func retry() async {
        guard !isWorking else { return }
        isWorking = true
        recoveryError = nil
        attemptNote = nil
        await store.retryBootstrap()
        isWorking = false
        if store.bootstrapFailure != nil {
            attemptNote = LibraryRecoveryCopy.retryFailed
        }
    }

    private func run(_ action: LibraryRecoveryCopy.Action) async {
        guard !isWorking else { return }
        isWorking = true
        recoveryError = nil
        attemptNote = nil
        do {
            switch action {
            case .resetCredentials:
                // 返回的备份条目名只记在系统日志里（共享层），不给用户看。成功后配置库接着加载、本页消失；
                // 缺密码的线路由横幅槽的「N 条线路需要重新填写密码」接着提醒（由数据触发）。
                _ = try await store.resetUnreadableCredentials()
            case .skipLegacyMigration:
                try await store.skipLegacyMigrationAndStartFresh()
            case .backupAndReset:
                // 电视上用户打不开备份所在的目录，文件名只记进系统日志；共享层带文件名的默认通知换成电视的说法。
                if let backupURL = try await store.backupUnreadableLibraryAndReset() {
                    Self.libraryLog.notice("Unreadable library set aside at \(backupURL.path, privacy: .public)")
                    if store.isBootstrapped {
                        store.postNotice("已备份并重置配置库")
                    }
                }
            }
            if store.bootstrapFailure != nil {
                attemptNote = LibraryRecoveryCopy.actionDidNotLoad
            }
        } catch {
            recoveryError = SystemErrorText.describe(error)
        }
        isWorking = false
    }

    private static let libraryLog = Logger(subsystem: BuildIdentity.appBundleID, category: "library")
}

// MARK: - Root Sheet & Dialog Routing

private enum TVRootSheet: Identifiable {
    /// `endpointTag` 为用户从状态卡点进来的端点；为空或该端点已无挑战时退回第一个待认证端点。
    case openConnectAuth(endpointTag: String?)
    case tailscale(TailscaleRuntimeSnapshot)
    case editScenario(XDialScenario)
    case newScenario
    case line(TVLineSheetTarget)
    case importSource
    case warnings(TVWarningList)
    /// 横幅槽「另有 N 条」打开的全部提醒（这个 Tab 的）。
    case prompts(XDialPromptList.Page)

    var id: String {
        switch self {
        case .openConnectAuth:
            // 固定 ID：同一张认证表单内部按 challenge.id 切换下一步，不重复弹出。
            return "openconnect-auth"
        case .tailscale(let snapshot):
            return "tailscale-\(snapshot.endpointTag)"
        case .editScenario(let scenario):
            return "scenario-\(scenario.id)"
        case .newScenario:
            return "scenario-new"
        case .line(let target):
            return "line-\(target.id)"
        case .importSource:
            return "import"
        case .warnings(let list):
            return "warnings-\(list.id)"
        case .prompts:
            return "prompts"
        }
    }

    /// 编辑器和导入页整页推入根层的导航栈，其余的用 `.sheet`。
    var isEditor: Bool {
        switch self {
        case .editScenario, .newScenario, .line, .importSource:
            return true
        case .openConnectAuth, .tailscale, .warnings, .prompts:
            return false
        }
    }
}

/// `navigationDestination(item:)` 要的 Hashable 包装：同一个 `id` 就是同一页。
private struct TVEditorPage: Hashable {
    let sheet: TVRootSheet

    static func == (lhs: TVEditorPage, rhs: TVEditorPage) -> Bool {
        lhs.sheet.id == rhs.sheet.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(sheet.id)
    }
}

private enum TVRootDialog {
    /// `impact` 是弹窗里展示给用户的删除影响；`force` 为 true 时确认即强制删除。
    case deleteSource(XDialSource, impact: DeletionImpact, force: Bool)
    case openConnectDetail(endpointTag: String)
}

// MARK: - Warning Lists

/// 一份要完整展示的警告清单（订阅导入 / 刷新、旧库迁移、配置编译）。
/// 打开时就把内容定格，之后 store 里换了新一轮警告也不影响正在看的这份。
private struct TVWarningList {
    enum Origin {
        case migration
        case subscriptionReport(SubscriptionWarningReport)
        /// 订阅导入 / 刷新的「提示」（只是说明做了什么，不是警告，见 `AppStore.lastSubscriptionNotes`）。
        case subscriptionNotes(SubscriptionNotesReport)
        case sourceImport
        case compile
    }

    let id: String
    let origin: Origin
    let title: String
    /// 清单上方的一行数据（只有迁移报告有：迁了多少、什么时候）；其余清单不写副标题。
    var summary: String?
    let warnings: [String]
    /// 清单为空时的说明（目前只有旧库迁移会出现「没有跳过任何内容」）。
    var emptyText = "没有警告。"

    static func migration(_ summary: MigrationSummary, date: Date?) -> TVWarningList {
        // 数量的说法用共享的 `countsDescription`（来源、线路、线路组、规则集、场景），三端一致。
        var parts = [summary.countsDescription]
        if summary.importedSecrets > 0 {
            parts.append("\(summary.importedSecrets) 项密码与密钥已迁移")
        }
        if let date {
            parts.append("迁移于 \(date.formatted(date: .abbreviated, time: .shortened))")
        }
        let skipped = summary.warnings.isEmpty
            ? "所有内容都已迁移。"
            : "以下 \(summary.warnings.count) 项未能迁移或有调整："
        return TVWarningList(
            id: "migration",
            origin: .migration,
            title: "旧版配置迁移报告",
            summary: "\(MigrationSummary.migrationNoticePrefix)：\(parts.joined(separator: "；"))。\(skipped)",
            warnings: summary.warnings,
            emptyText: "没有被跳过的内容。"
        )
    }

    /// 从横幅打开和从来源打开是同一份内容、同一个标题。
    static func subscriptionReport(_ report: SubscriptionWarningReport) -> TVWarningList {
        TVWarningList(
            id: "subscription-\(report.sourceID)",
            origin: .subscriptionReport(report),
            title: XDialCopy.warningsListTitle(sourceName: report.sourceName),
            warnings: report.warnings
        )
    }

    static func subscriptionNotes(_ report: SubscriptionNotesReport) -> TVWarningList {
        TVWarningList(
            id: "subscription-notes-\(report.sourceID)",
            origin: .subscriptionNotes(report),
            title: XDialCopy.notesTitle(sourceName: report.sourceName),
            warnings: report.notes,
            emptyText: "没有导入说明。"
        )
    }

    static func sourceImport(_ source: XDialSource, warnings: [String]) -> TVWarningList {
        TVWarningList(
            id: "source-\(source.id)",
            origin: .sourceImport,
            title: XDialCopy.warningsListTitle(sourceName: source.name),
            warnings: warnings
        )
    }

    static func compile(_ warnings: [String]) -> TVWarningList {
        TVWarningList(id: "compile", origin: .compile, title: "编译警告", warnings: warnings)
    }
}

/// 警告清单的全屏展示。每条警告都能被遥控器焦点选中，长清单靠移动焦点滚动。
private struct TVWarningListSheet: View {
    let list: TVWarningList
    /// 点了确认按钮（随后清单关闭）。
    let onConfirm: () -> Void
    /// 清单关闭后的收尾（无论是点按钮还是按遥控器返回键）。
    let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 24) {
                        if let summary = list.summary {
                            Text(summary)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Button("关闭") {
                            onConfirm()
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.bottom, 12)
                    .focusSection()

                    if list.warnings.isEmpty {
                        Text(list.emptyText)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(list.warnings.enumerated()), id: \.offset) { index, warning in
                            TVWarningRow(index: index + 1, text: warning)
                        }
                    }
                }
                .padding(.horizontal, 60)
                .padding(.vertical, 32)
            }
            .navigationTitle(list.title)
        }
        .onDisappear(perform: onClose)
    }
}

private struct TVWarningRow: View {
    let index: Int
    let text: String
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Text("\(index)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 56, alignment: .trailing)
            Text(text)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isFocused ? Color.white.opacity(0.12) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isFocused ? Color.white.opacity(0.6) : Color.clear, lineWidth: 2)
        )
        .focusable()
        .focused($isFocused)
    }
}

// MARK: - OpenConnect Status Helpers

/// sing-box `adapter.OpenConnectState*` 的取值。只用来决定颜色和「重载隧道重试」，
/// 显示给用户的状态文字一律用共享的 `OpenConnectRuntimeSnapshot.statusDescription`。
private enum TVOpenConnectState {
    static let connected = "connected"
    static let error = "error"
}

/// 运行端点（OpenConnect / Tailscale）所属线路的名称，用共享层按端点填好的 `lineName`。
/// 线路已不在配置库里时（刚删掉、隧道还没重载）给一句说明，不把内部端点标识露给用户。
private func tvEndpointLineName(_ lineName: String?) -> String {
    let name = (lineName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? "已不在配置库中的线路" : name
}

private func tvOpenConnectStateColor(_ endpoint: OpenConnectRuntimeSnapshot) -> Color {
    switch endpoint.state {
    case TVOpenConnectState.connected:
        return XDialTheme.connected
    case TVOpenConnectState.error:
        return XDialTheme.failed
    default:
        return XDialTheme.connecting
    }
}

/// 端点自身的错误优先，其次是认证挑战里服务端返回的错误（如密码错误）。
private func tvOpenConnectLatestError(_ endpoint: OpenConnectRuntimeSnapshot) -> String? {
    if let error = endpoint.error, !error.isEmpty {
        return error
    }
    if let error = endpoint.authChallenge?.error, !error.isEmpty {
        return error
    }
    return nil
}

private func tvOpenConnectDetailText(_ endpoint: OpenConnectRuntimeSnapshot) -> String {
    var lines = ["状态：\(endpoint.statusDescription)"]
    if let error = tvOpenConnectLatestError(endpoint) {
        lines.append("最近错误：\(error)")
    }
    if let challenge = endpoint.authChallenge {
        let hint = challenge.message.isEmpty ? challenge.banner : challenge.message
        lines.append(hint.isEmpty ? "网关正在等待认证。" : "认证提示：\(hint)")
    }
    if !endpoint.ipv4.isEmpty || !endpoint.ipv6.isEmpty {
        lines.append("隧道地址：\((endpoint.ipv4 + endpoint.ipv6).joined(separator: "、"))")
    }
    if !endpoint.dns.isEmpty {
        lines.append("DNS：\(endpoint.dns.joined(separator: "、"))")
    }
    if endpoint.mtu > 0 {
        lines.append("MTU：\(endpoint.mtu)")
    }
    if endpoint.connectedSince > 0 {
        // 上游以 Unix 秒给出隧道建立时间。
        let since = Date(timeIntervalSince1970: TimeInterval(endpoint.connectedSince))
        lines.append("连接建立于 \(since.formatted(date: .abbreviated, time: .shortened))")
    }
    return lines.joined(separator: "\n")
}

// MARK: - Prompt Slot & Notice Overlay

/// 横幅槽：Tab 内容顶部、滚动区之上的一行提醒，不随页面滚走（电视上的操作常在页面下方，失败提示不能滚出屏幕）。
/// 提醒的组装、排序、文案和各 Tab 的取舍都由共享的 `XDialPromptList` 决定，这里只负责渲染。没有提醒就不占位。
///
/// 各 Tab 用 `ScrollView { … }.tvPromptSlot(promptSlot)` 挂它，不能在 VStack 里叠在 ScrollView 上面：
/// tvOS 只认页面第一次布局时贴着顶边的滚动区，往下滚时据它收起 Tab 栏。槽在上面占着位置时滚动区不贴顶边，
/// 这一页之后怎么滚 Tab 栏都不收起、压住标题，提醒关掉了也不会改过来（§8 第 9 条，虚拟机里复现确认：
/// 进页面时有提醒，加 600pt 空白滚到底 Tab 栏照样不收；进页面后才出现的提醒不影响）。
private struct TVPromptSlot: View {
    let store: AppStore
    let promptList: XDialPromptList
    let page: XDialPromptList.Page
    @Binding var actionError: String?
    let onAction: (XDialPrompt.Action) -> Void
    let onShowAll: () -> Void

    var body: some View {
        let prompts = tvPrompts(store: store, list: promptList, page: page, actionError: actionError)
        if let prompt = prompts.first {
            TVPromptRow(
                prompt: prompt,
                isApplying: store.isConnectInFlight,
                moreTitle: XDialPromptList.moreTitle(prompts.count - 1),
                onAction: onAction,
                onMore: onShowAll,
                onClose: { tvClosePrompt(prompt, store: store, list: promptList, actionError: $actionError) }
            )
            .padding(.horizontal, 48)
            .padding(.top, 20)
            .padding(.bottom, 8)
            .focusSection()
        }
    }
}

private extension View {
    /// 把横幅槽钉在这个滚动区顶上，见 `TVPromptSlot`。
    func tvPromptSlot(_ slot: TVPromptSlot) -> some View {
        modifier(TVPromptSlotInset(slot: slot))
    }
}

/// 横幅槽用 `safeAreaInset` 挂在滚动区上：滚动区仍贴着顶边（Tab 栏据它收起），内容从槽下面开始。
/// 有提醒时再把滚到槽上方的内容遮掉：Tab 栏收起后那一块空着，不让页面内容从槽上面露出来，
/// 看上去和槽叠在滚动区上面时一样。没有提醒时不遮，内容照常滚到 Tab 栏底下。
private struct TVPromptSlotInset: ViewModifier {
    let slot: TVPromptSlot
    /// 槽的下沿在屏幕上的位置；槽里没有提醒（高度为 0）时为 nil。
    @State private var slotBottom: CGFloat?

    func body(content: Content) -> some View {
        content
            // 滚动区自己的边框从槽下面开始，但内容不裁剪、会画到上面去：遮罩铺满整屏，从屏幕顶上遮到槽的下沿。
            .mask(alignment: .top) {
                GeometryReader { proxy in
                    let top = proxy.frame(in: .global).minY
                    VStack(spacing: 0) {
                        Color.clear.frame(height: slotBottom.map { max(0, $0 - top) } ?? 0)
                        Rectangle()
                    }
                }
                .ignoresSafeArea()
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                slot.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    slotBottom = frame.height < 1 ? nil : frame.maxY
                }
            }
    }
}

/// 本页操作失败（`actionError`）在横幅槽里的那一条。
private let tvActionErrorPromptID = "tv-action-error"

/// 这个 Tab 的提醒，排好序。本页操作失败的原因（`actionError`）也是一条错误，它在时不再显示 store 的错误
///（多半是同一件事）。错误的原文换成电视上做得到的说法（`tvAdaptedCoreErrorText`）。连接页主卡片已经写着
/// 「已停止自动重连：原因」，同一句错误不再进横幅槽。
@MainActor
private func tvPrompts(store: AppStore, list: XDialPromptList, page: XDialPromptList.Page, actionError: String?) -> [XDialPrompt] {
    var extra: [XDialPrompt] = []
    let ownError = (actionError ?? "").tvTrimmed
    if !ownError.isEmpty {
        extra.append(XDialPrompt(
            id: tvActionErrorPromptID,
            rank: .error,
            level: .error,
            systemImage: "exclamationmark.octagon.fill",
            text: tvAdaptedCoreErrorText(ownError, library: store.library)
        ))
    }
    let reconnectReason = (store.automaticReconnectStoppedReason ?? "").tvTrimmed
    return list.prompts(on: page, adding: extra).compactMap { prompt in
        guard prompt.rank == .error, prompt.id != tvActionErrorPromptID else {
            return prompt
        }
        if !ownError.isEmpty || (page == .tvConnection && !reconnectReason.isEmpty && prompt.text.contains(reconnectReason)) {
            return nil
        }
        return XDialPrompt(
            id: prompt.id, rank: prompt.rank, level: prompt.level, systemImage: prompt.systemImage,
            text: tvAdaptedCoreErrorText(prompt.text, library: store.library), detail: prompt.detail,
            action: prompt.action, isDismissible: prompt.isDismissible, fingerprint: prompt.fingerprint
        )
    }
}

/// 「关闭」：本页的操作错误连同 store 里的错误一起清掉；其余交给共享的 `dismiss`（错误、订阅警告、迁移报告在 store 里
/// 清掉，别的本次运行里不再出现，直到内容变了）。
@MainActor
private func tvClosePrompt(_ prompt: XDialPrompt, store: AppStore, list: XDialPromptList, actionError: Binding<String?>) {
    if prompt.id == tvActionErrorPromptID {
        actionError.wrappedValue = nil
        store.clearError()
    } else {
        list.dismiss(prompt)
    }
}

/// 一条提醒：`[图标] 一句话 [动作] [另有 N 条] [关闭]`。`showsDetail`：清单里在第二行写 `detail`。
private struct TVPromptRow: View {
    let prompt: XDialPrompt
    let isApplying: Bool
    var moreTitle: String?
    let onAction: (XDialPrompt.Action) -> Void
    var onMore: (() -> Void)?
    let onClose: () -> Void
    var showsDetail = false

    var body: some View {
        let tint = prompt.level == .error ? XDialTheme.failed : XDialTheme.connecting
        HStack(spacing: 16) {
            Image(systemName: prompt.systemImage)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(prompt.text)
                    .font(.callout)
                    .lineLimit(showsDetail ? nil : 2)
                if showsDetail, let detail = prompt.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            if let action = prompt.action {
                let applying = action == .applyChanges && isApplying
                Button(applying ? "应用中…" : action.title) {
                    onAction(action)
                }
                .buttonStyle(.bordered)
                .disabled(applying)
            }
            if let moreTitle, let onMore {
                Button(moreTitle, action: onMore)
                    .buttonStyle(.bordered)
            }
            if prompt.isDismissible {
                Button("关闭", action: onClose)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        // 页面内容从槽底下滚过：先垫一层毛玻璃，再叠颜色。
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// 「另有 N 条」打开的清单：这个 Tab 的全部提醒，每条一行，各带自己的按钮。提醒都处理完了就收起。
private struct TVPromptListSheet: View {
    let store: AppStore
    let promptList: XDialPromptList
    let page: XDialPromptList.Page
    @Binding var actionError: String?
    let onAction: (XDialPrompt.Action) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let prompts = tvPrompts(store: store, list: promptList, page: page, actionError: actionError)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("提醒（\(prompts.count)）")
                    .font(.title2.weight(.semibold))
                    .padding(.bottom, 8)
                ForEach(prompts) { prompt in
                    TVPromptRow(
                        prompt: prompt,
                        isApplying: store.isConnectInFlight,
                        onAction: onAction,
                        onClose: { tvClosePrompt(prompt, store: store, list: promptList, actionError: $actionError) },
                        showsDetail: true
                    )
                    .focusSection()
                }
            }
            .padding(.horizontal, 60)
            .padding(.vertical, 40)
        }
        .onChange(of: prompts.isEmpty) { _, isEmpty in
            if isEmpty {
                dismiss()
            }
        }
    }
}

/// 成功提示的底部浮层（`store.lastNotice`）：同一时刻只有一条，新的顶掉旧的；4 秒后自己消失。
/// 不可聚焦、不放按钮，不抢遥控器焦点；出现时播报给 VoiceOver。
private struct TVNoticeOverlay: View {
    let store: AppStore

    /// 迁移完成时 store 发的「已从旧版配置库迁移…」：横幅槽的「已从旧版迁移」说的是同一件事，不再弹。
    private var visibleNotice: String? {
        guard let notice = store.lastNotice?.tvTrimmed, !notice.isEmpty else {
            return nil
        }
        if store.migrationSummary != nil, notice.hasPrefix(MigrationSummary.migrationNoticePrefix) {
            return nil
        }
        return notice
    }

    var body: some View {
        if let notice = visibleNotice {
            Label(notice, systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.semibold))
                .lineLimit(2)
                .padding(.horizontal, 30)
                .padding(.vertical, 16)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 48)
                .allowsHitTesting(false)
                .task(id: notice) {
                    AccessibilityNotification.Announcement(notice).post()
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled, store.lastNotice?.tvTrimmed == notice else { return }
                    store.clearNotice()
                }
        }
    }
}

// MARK: - Display Names
//
// 线路类型、线路组模式、来源类型、端点状态的中文叫法都用共享层的映射（`XDialConstants.*DisplayName`、
// `typeDisplayName` / `modeDisplayName` / `kindDisplayName` / `statusDescription`），这里不再各写一份。

/// 这次导入真正交给 store 的来源名称和订阅地址。「导入」按钮和名称框下方的提示用同一份，提示说的就是导入会做的。
/// - 订阅地址（URL 导入）：去掉首尾空白、过了共享的格式检查才算；空的或格式不对时导入不会发生，返回 nil。
///   文本导入没有地址（去向只看名称）。
/// - 名称：填了就用填的（去掉首尾空白）。没填时 URL 导入若会更新已有来源（同一订阅地址等，共享的
///   `XDialImportCopy.existingSource` 判定），沿用它的名称、不改名；否则用地址的主机名，和已有来源重名时由名称框下方的
///   提示说明。文本导入自动起一个没有来源用过的名字（共享的 `XDialImportCopy.unusedSourceName`：「导入订阅」
///  「导入订阅 2」…）。不能按来源个数编号：删过来源后会和已有来源同名，导入就落进那个来源、整批替换它的线路。
private func tvImportTarget(
    isURLImport: Bool,
    typedName: String,
    urlInput: String,
    in library: XDialLibrary
) -> (name: String, url: String?)? {
    let name = typedName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isURLImport else {
        return (name.isEmpty ? XDialImportCopy.unusedSourceName(base: "导入订阅", in: library) : name, nil)
    }
    let url = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !url.isEmpty, XDialEditorValidation.httpURLProblem(url, label: "订阅地址") == nil else {
        return nil
    }
    if !name.isEmpty {
        return (name, url)
    }
    // 名称留空、链接落到已有来源（同一订阅地址等）：沿用它的名称，不改名。
    if let existing = XDialImportCopy.existingSource(forImportNamed: "", url: url, in: library), existing.updatesSource {
        return (existing.source.name, url)
    }
    if let host = URL(string: url)?.host, !host.isEmpty {
        return (host, url)
    }
    return (XDialImportCopy.unusedSourceName(base: "导入订阅", in: library), url)
}

// MARK: - 1. Dashboard Tab

private struct TVDashboardTabView: View {
    let store: AppStore
    @Binding var activeSheet: TVRootSheet?
    @Binding var pendingDialog: TVRootDialog?
    @Binding var actionError: String?
    /// 横幅槽（`.tvConnection`）：认证、自动重连、实时状态不进槽，留在下面的主卡片和端点卡片里。
    let promptSlot: TVPromptSlot

    var body: some View {
        let targetNames = store.library.targetDisplayNameMap()
        return ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                heroBanner

                // OpenConnect 端点状态常驻：认证表单关掉后从这里重新进入，也能看到卡在哪一步。
                if !store.openConnectEndpoints.isEmpty {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(store.openConnectEndpoints) { endpoint in
                            openConnectStatusCard(endpoint)
                        }
                    }
                    .focusSection()
                }

                if !store.tailscaleEndpoints.isEmpty {
                    ForEach(store.tailscaleEndpoints) { ts in
                        if ts.authURL != nil {
                            tailscaleLargeQRCodeCard(ts)
                        } else {
                            tailscaleConnectedStatusCard(ts)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 18) {
                    Text("场景")
                        .font(.title3.weight(.semibold))

                    // 卡片要一行放下图标、名称和标记（见 `tvScenarioCardContent`），不能再窄。
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 24)], spacing: 24) {
                        ForEach(store.library.scenarios) { scenario in
                            let isSelected = scenario.id == store.activeScenarioID
                            Button {
                                Task { await handleScenarioTap(scenario, isSelected: isSelected) }
                            } label: {
                                tvScenarioCardContent(scenario, isSelected: isSelected)
                            }
                            .buttonStyle(.card)
                        }
                    }
                }
                .focusSection()

                // Groups & Latency
                let scenarioGroups = store.activeScenarioReferencedGroups
                if !store.runtimeGroups.isEmpty || !scenarioGroups.isEmpty {
                    tvGroupsSection(targetNames: targetNames, scenarioGroups: scenarioGroups)
                        .focusSection()
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
        }
        .tvPromptSlot(promptSlot)
    }

    // MARK: Hero

    /// 主按钮处于「停止」形态：隧道在线 / 正在起，或者有一次连接、重载正在进行（含自动重连和排队中的请求）。
    /// 与 `store.toggleConnection()` 的判定一致：此时点下去是断开或取消。
    private var primaryButtonStops: Bool {
        store.connectionPhase.isActive || store.isConnectInFlight
    }

    /// 断开进行中，而且后面还排着一次连接（断开时又点了连接、自动重连、切场景等）。
    /// 这次排着的连接要能取消：主按钮此时是「取消连接」，与 macOS 一致。
    private var isConnectQueuedBehindDisconnect: Bool {
        store.isDisconnecting && store.isConnectInFlight
    }

    /// 断开进行中、后面没有排着连接：没有可按的，主按钮写明在断开并禁用（共享层给了上界，不会一直卡在这里）。
    private var isWaitingForDisconnect: Bool {
        store.isDisconnecting && !store.isConnectInFlight
    }

    private var primaryButtonTitle: String {
        if isConnectQueuedBehindDisconnect {
            return "取消连接"
        }
        if isWaitingForDisconnect {
            return "正在断开…"
        }
        guard primaryButtonStops else {
            return "连接"
        }
        switch store.connectionPhase {
        case .connected, .reasserting:
            return "断开"
        case .connecting, .disconnected, .disconnecting, .failed:
            return "取消连接"
        }
    }

    private var primaryButtonIcon: String {
        if isWaitingForDisconnect {
            return "hourglass"
        }
        return primaryButtonStops || isConnectQueuedBehindDisconnect ? "stop.fill" : "play.fill"
    }

    /// 没在连接、但自动重连已经排上了（在等延迟、等网络或等唤醒）。
    private var isWaitingForAutomaticReconnect: Bool {
        !primaryButtonStops && store.isAutomaticReconnectScheduled
    }

    /// 状态文案：隧道自身的阶段之外，还要说清「正在准备 / 重载」和「等待自动重连」。
    private var heroStatusLabel: String {
        let phase = store.connectionPhase
        if store.isDisconnecting {
            // 排着的那次连接会在隧道停下后开始。
            return store.isConnectInFlight ? "正在断开，随后重新连接…" : "正在断开…"
        }
        if store.isConnectInFlight {
            if phase.isConnected {
                return "正在重新连接…"
            }
            if !phase.isActive {
                return "正在准备连接…"
            }
            return phase.localizedLabel
        }
        if isWaitingForAutomaticReconnect {
            if case .failed = phase {
                return "连接失败，等待自动重连…"
            }
            return "连接已断开，等待自动重连…"
        }
        return phase.localizedLabel
    }

    private var heroStatusColor: Color {
        if store.isDisconnecting
            || isWaitingForAutomaticReconnect
            || (store.isConnectInFlight && !store.connectionPhase.isActive) {
            return XDialTheme.connecting
        }
        return XDialTheme.phaseColor(store.connectionPhase)
    }

    private var heroBanner: some View {
        let phaseColor = heroStatusColor
        // 已连接时标题写隧道实际在跑的场景（共享层给名字，场景已被删除时写「…（已删除）」，不退回选中的场景）；
        // 它和选中的场景不一样时，顶部横幅会说明待切换。未连接时写选中的场景。
        let scenarioName = store.runningScenarioDisplayName ?? store.activeScenario?.name ?? "未选择场景"
        return VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 28) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(phaseColor)
                            .frame(width: 14, height: 14)
                        Text(heroStatusLabel)
                            .font(.headline)
                            .foregroundStyle(phaseColor)
                    }

                    Text(scenarioName)
                        .font(.largeTitle.bold())

                    LiveTrafficRateBadge(store: store, compact: false)
                }

                Spacer()

                if isWaitingForAutomaticReconnect {
                    Button("停止自动重连") {
                        Task { await store.disconnect() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isDisconnecting)
                }

                Button {
                    // 断开中又排上了连接时，共享层的 `toggleConnection()` 同样是断开并作废排着的连接（与 macOS 一致）。
                    Task { await togglePrimaryConnection() }
                } label: {
                    Label(primaryButtonTitle, systemImage: primaryButtonIcon)
                        .font(.headline)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(primaryButtonStops || store.isDisconnecting ? XDialTheme.failed : XDialTheme.accent)
                // 「停止」形态必须随时可点（断开，或取消正在进行 / 排着的连接）；只有「未连接且忙」和「正在断开、后面没排连接」才禁用。
                .disabled(isWaitingForDisconnect || (!store.isDisconnecting && !primaryButtonStops && store.isBusy))
            }

            if let reason = store.automaticReconnectStoppedReason {
                reconnectStoppedRow(reason: reason)
            }

            if store.isCommandStreamUnavailable {
                Label("实时状态暂不可用", systemImage: "antenna.radiowaves.left.and.right.slash")
                    .font(.callout)
                    .foregroundStyle(XDialTheme.connecting)
            }
        }
        .padding(28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(phaseColor.opacity(0.45), lineWidth: 2)
        )
        .focusSection()
    }

    /// 自动重连已经放弃：写明原因，并给一个明确的「重新连接」。
    private func reconnectStoppedRow(reason: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: "exclamationmark.arrow.circlepath")
                .font(.title3)
                .foregroundStyle(XDialTheme.failed)
            Text("已停止自动重连：\(reason)")
                .font(.callout)
                .foregroundStyle(XDialTheme.failed)
            Spacer(minLength: 12)
            Button("重新连接") {
                Task { await reconnectAfterAutomaticStop() }
            }
            .buttonStyle(.bordered)
            .disabled(store.isConnectInFlight || store.isDisconnecting)
        }
        .padding(18)
        .background(XDialTheme.failed.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func openConnectStatusCard(_ endpoint: OpenConnectRuntimeSnapshot) -> some View {
        let displayName = tvEndpointLineName(endpoint.lineName)
        let hasChallenge = endpoint.authChallenge != nil
        // 用户点过「取消」或直接关掉了表单：这个端点的认证不会再自动弹出，只能从这里继续。
        let isDeferred = store.isOpenConnectAuthDeferred(endpointTag: endpoint.endpointTag)
        let wantsAuth = hasChallenge || isDeferred
        let tint = isDeferred ? XDialTheme.connecting : tvOpenConnectStateColor(endpoint)
        let addressSuffix = endpoint.ipv4.first.map { " · IP \($0)" } ?? ""
        return Button {
            if wantsAuth {
                resumeOpenConnectAuth(endpoint, displayName: displayName)
            } else {
                pendingDialog = .openConnectDetail(endpointTag: endpoint.endpointTag)
            }
        } label: {
            HStack(spacing: 18) {
                Image(systemName: isDeferred ? "pause.circle.fill" : (hasChallenge ? "key.fill" : "lock.shield"))
                    .font(.title2)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("OpenConnect · \(displayName)")
                        .font(.headline)
                    Text(isDeferred ? "已暂缓认证" : "\(endpoint.statusDescription)\(addressSuffix)")
                        .font(.callout)
                        .foregroundStyle(tint)
                    // 暂缓时状态行已写「已暂缓认证」，右边是「去认证」，不再多说。
                    if !isDeferred, let error = tvOpenConnectLatestError(endpoint) {
                        Text("最近错误：\(error)")
                            .font(.callout)
                            .foregroundStyle(XDialTheme.failed)
                            .lineLimit(2)
                    } else if !isDeferred, let challenge = endpoint.authChallenge, !challenge.message.isEmpty {
                        Text(challenge.message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                if wantsAuth {
                    // 「去认证」是这张卡的主要操作，做成醒目的实心标签。
                    Text("去认证")
                        .font(.callout.weight(.bold))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .background(XDialTheme.accent, in: Capsule())
                        .foregroundStyle(.white)
                } else {
                    Text("查看详情")
                        .font(.callout.weight(.semibold))
                }
            }
            .padding(22)
        }
        .buttonStyle(.card)
    }

    /// 用户主动点「去认证」：结束暂缓、清掉「已弹过」的记录，然后直接弹表单。
    private func resumeOpenConnectAuth(_ endpoint: OpenConnectRuntimeSnapshot, displayName: String) {
        actionError = nil
        store.clearOpenConnectAuthPresentation(endpointTag: endpoint.endpointTag)
        if endpoint.authChallenge != nil {
            activeSheet = .openConnectAuth(endpointTag: endpoint.endpointTag)
        } else {
            // 取消之后网关要隔一阵才重新发起认证：此刻没有可填的表单，等它发来就会自动弹出。
            store.postNotice("网关下次发起认证时会自动弹出「\(displayName)」的认证")
        }
    }

    /// 场景卡只放图标、名称和标记，一行；规则数和兜底出口在「配置」页的场景行里。
    private func tvScenarioCardContent(_ scenario: XDialScenario, isSelected: Bool) -> some View {
        // 「当前 / 运行中 / 待应用」怎么判断、叫什么，三端共用 `ScenarioMark`。
        let mark = ScenarioMark(
            scenarioID: scenario.id,
            isSelected: isSelected,
            appliedScenarioID: store.appliedScenarioID,
            phase: store.connectionPhase
        )
        let isHighlighted = isSelected || mark == .running
        let activeColor: Color = {
            switch mark {
            case .running: return XDialTheme.connected
            case .pending: return XDialTheme.connecting
            case .current, nil:
                guard isSelected else { return Color.secondary }
                return store.connectionPhase.isActive ? XDialTheme.phaseColor(store.connectionPhase) : XDialTheme.accent
            }
        }()
        // 一行放下图标、名称和标记：「默认直连」+「运行中」在 380pt 宽的卡片里刚好放下，更长的名称先缩小再截断。
        return HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(activeColor.opacity(isHighlighted ? 0.2 : 0.1))
                    .frame(width: 54, height: 54)
                Image(systemName: ScenarioIconCatalog.symbolName(for: scenario))
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(isHighlighted ? activeColor : .primary)
            }

            Text(scenario.name)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .layoutPriority(1)
            if let mark {
                Text(mark.title)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(activeColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(activeColor)
                    .fixedSize()
            }

            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tailscaleConnectedStatusCard(_ snapshot: TailscaleRuntimeSnapshot) -> some View {
        let displayName = tvEndpointLineName(snapshot.lineName)
        // 状态文字用共享的中文映射（引擎给的 `stateText` 常是英文原值，如 Running）。
        let statusLine = snapshot.statusDescription
        let ipSuffix = (snapshot.selfPeer?.tailscaleIPs.first).map { " · IP \($0)" } ?? ""
        let exitSuffix = snapshot.exitNode.map { " · 出口节点 \($0.hostName)" } ?? ""
        let tint = XDialConstants.isTailscaleBackendRunning(snapshot.backendState) ? XDialTheme.connected : XDialTheme.connecting
        return Button {
            activeSheet = .tailscale(snapshot)
        } label: {
            HStack(spacing: 18) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.title2)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tailscale · \(displayName)")
                        .font(.headline)
                    Text("\(statusLine)\(ipSuffix)\(exitSuffix)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("详情")
                    .font(.callout.weight(.semibold))
            }
            .padding(22)
        }
        .buttonStyle(.card)
        .focusSection()
    }

    private func tailscaleLargeQRCodeCard(_ snapshot: TailscaleRuntimeSnapshot) -> some View {
        let displayName = tvEndpointLineName(snapshot.lineName)
        return HStack(spacing: 32) {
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
                Text("用手机扫码登录「\(displayName)」")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let authURL = snapshot.authURL {
                    Text(authURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Button("详情") {
                    activeSheet = .tailscale(snapshot)
                }
                .buttonStyle(.bordered)
            }
            Spacer()
        }
        .padding(26)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .focusSection()
    }

    private func tvGroupsSection(targetNames: [String: String], scenarioGroups: [XDialLineGroup]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("线路组")
                .font(.title3.weight(.semibold))

            if !store.runtimeGroups.isEmpty {
                ForEach(store.runtimeGroups) { group in
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            // 运行时出站的 `type` 与配置库里的 `mode` 取值相同。
                            tvGroupTitle(targetNames[group.tag] ?? "已删除的线路组", mode: group.type, memberCount: group.members.count)
                            Spacer()
                            if store.connectionPhase.isConnected {
                                Button {
                                    Task { await runURLTest(groupTag: group.tag) }
                                } label: {
                                    Label("测速", systemImage: "bolt.horizontal")
                                }
                                .buttonStyle(.bordered)
                            }
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 18)], spacing: 18) {
                            ForEach(group.members) { member in
                                memberCard(
                                    groupTag: group.tag,
                                    memberID: member.tag,
                                    name: targetNames[member.tag],
                                    isSelected: group.selected == member.tag,
                                    selectable: group.selectable,
                                    delayMS: member.urlTestDelayMS
                                )
                                .disabled(!group.selectable)
                            }
                        }
                    }
                    .padding(22)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            } else {
                ForEach(scenarioGroups) { group in
                    let members = store.library.effectiveGroupMembers(group)
                    let isSelector = group.mode == XDialConstants.groupModeSelector
                    let effectiveSelected = (group.selected?.isEmpty == false) ? group.selected : members.first

                    if isSelector && !members.isEmpty {
                        // 未连接时也能预选手动选择组的线路。
                        VStack(alignment: .leading, spacing: 16) {
                            tvGroupTitle(group.name, mode: group.mode, memberCount: members.count)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 18)], spacing: 18) {
                                ForEach(members, id: \.self) { memberID in
                                    memberCard(
                                        groupTag: group.id,
                                        memberID: memberID,
                                        name: targetNames[memberID],
                                        isSelected: effectiveSelected == memberID,
                                        selectable: true,
                                        delayMS: nil
                                    )
                                }
                            }
                        }
                        .padding(22)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    } else {
                        TVOfflineGroupCard(
                            group: group,
                            members: members,
                            isSelector: isSelector,
                            targetNames: targetNames
                        )
                    }
                }
            }
        }
    }

    /// 线路组里的一个成员，按下即选用。能不能选由共享层 `exitAvailability` 判定（隧道里还在的成员，可能已在库里
    /// 被停用或删除）：不能选的照常列出、置灰，只写原因；选中的那个失效了写「已失效」。焦点仍能停上去，按下不做任何事。
    private func memberCard(
        groupTag: String,
        memberID: String,
        name: String?,
        isSelected: Bool,
        selectable: Bool,
        delayMS: Int32?
    ) -> some View {
        let availability = store.library.exitAvailability(forTargetID: memberID)
        return Button {
            guard availability.isAvailable else { return }
            Task { await selectGroupMember(groupTag: groupTag, outboundTag: memberID) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? XDialTheme.accent : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name ?? "已删除的成员")
                        .lineLimit(1)
                    if selectable, let reason = availability.reason {
                        Text(isSelected ? "已失效" : reason)
                            .font(.caption)
                            .foregroundStyle(isSelected ? XDialTheme.connecting : .secondary)
                    }
                }
                .opacity(!selectable || availability.isAvailable ? 1 : 0.55)
                Spacer()
                if let delayMS {
                    LineLatencyBadge(delayMS: delayMS)
                }
            }
            .padding(18)
        }
        .buttonStyle(.card)
    }

    private func togglePrimaryConnection() async {
        actionError = nil
        do {
            try await store.toggleConnection()
        } catch {
            // 连接途中被用户自己断开 / 取消，不当成错误显示。
            guard !AppStoreError.isUserCancellation(error) else { return }
            actionError = SystemErrorText.describe(error)
        }
    }

    /// 自动重连放弃后的「重新连接」。隧道此时可能还挂着半死不活的会话，
    /// 用强制重启引擎的 `reconnect()`，确保这一下真的重新拨号。
    private func reconnectAfterAutomaticStop() async {
        actionError = nil
        do {
            try await store.reconnect()
        } catch {
            guard !AppStoreError.isUserCancellation(error) else { return }
            actionError = SystemErrorText.describe(error)
        }
    }

    /// 未连接时只是改选中的场景。连接中按别的场景卡直接切过去（与 Mac 菜单栏一致）：网络会断一下，
    /// 按错了再按回来就行，不弹确认。
    private func handleScenarioTap(_ scenario: XDialScenario, isSelected: Bool) async {
        actionError = nil
        let runningScenarioID = store.appliedScenarioID ?? store.activeScenarioID
        if store.connectionPhase.isActive, scenario.id != runningScenarioID {
            do {
                // 隧道在切换途中断开了的话，`switchScenario` 只改选中的场景。
                try await store.switchScenario(scenario.id)
            } catch {
                guard !AppStoreError.isUserCancellation(error) else { return }
                actionError = SystemErrorText.describe(error)
            }
            return
        }
        // 没连接；或者点的正是隧道在跑的场景（选中的若是另一个，就是把「待应用」的切换撤回来）。
        // 两种情况都只改选中的场景，不动隧道。
        guard !isSelected else { return }
        do {
            try store.selectScenario(scenario.id)
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    private func selectGroupMember(groupTag: String, outboundTag: String) async {
        actionError = nil
        do {
            try await store.selectOutbound(groupTag: groupTag, outboundTag: outboundTag)
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    private func runURLTest(groupTag: String) async {
        actionError = nil
        do {
            try await store.triggerURLTest(groupTag: groupTag)
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }
}

/// 线路组卡片的标题行：名称 + 灰字模式。自动测速组再写成员数；手动选择组下面列着成员卡片，不再写。
private func tvGroupTitle(_ name: String, mode: String, memberCount: Int) -> some View {
    let modeName = XDialConstants.groupModeDisplayName(mode)
    return HStack(alignment: .firstTextBaseline, spacing: 12) {
        Text(name)
            .font(.headline)
        Text(mode == XDialConstants.groupModeURLTest ? "\(modeName) · \(memberCount) 条" : modeName)
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

private struct TVOfflineGroupCard: View {
    let group: XDialLineGroup
    let members: [String]
    let isSelector: Bool
    let targetNames: [String: String]
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            tvGroupTitle(group.name, mode: group.mode, memberCount: members.count)

            if isSelector {
                Text("该线路组暂无可用成员")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if !members.isEmpty {
                let previewNames = members.prefix(6).map { targetNames[$0] ?? "已删除的成员" }
                Text(previewNames.joined(separator: " · ") + (members.count > 6 ? " · 等 \(members.count) 个成员" : ""))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        // 和上下的选线卡片一样占满整行：只占左半边时，从右边的成员往下按找不到它，焦点卡住、页面滚不下去。
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(isFocused ? Color.white.opacity(0.65) : Color.clear, lineWidth: 3)
        )
        .focusable()
        .focused($isFocused)
    }
}

// MARK: - 2. Configuration Tab

private struct TVConfigurationTabView: View {
    let store: AppStore
    @Binding var activeSheet: TVRootSheet?
    @Binding var pendingDialog: TVRootDialog?
    @Binding var actionError: String?
    /// 横幅槽（`.tvConfiguration`）：缺密码那条不带「查看」，这一页的行上都有 🔑 标记。
    let promptSlot: TVPromptSlot

    /// 来源行按确认键弹出的操作菜单（来源没有编辑页）。
    @State private var sourceMenuTarget: XDialSource?
    /// 菜单收起动画期间 `sourceMenuTarget` 已清空，标题沿用这一份，不闪成空白。
    @State private var sourceMenuTitle = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                sourcesSection
                    .focusSection()

                scenariosSection
                    .focusSection()

                manualLinesSection
                    .focusSection()
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
        }
        .tvPromptSlot(promptSlot)
        .confirmationDialog(
            sourceMenuTitle,
            isPresented: Binding(
                get: { sourceMenuTarget != nil },
                set: { if !$0 { sourceMenuTarget = nil } }
            ),
            titleVisibility: .visible,
            presenting: sourceMenuTarget
        ) { source in
            sourceActions(for: source)
        } message: { source in
            if let message = tvSourceMenuMessage(
                autoUpdateFailure: store.subscriptionAutoUpdateFailure(sourceID: source.id),
                missing: store.linesMissingCredentials.filter { $0.sourceID == source.id },
                in: store.library
            ) {
                Text(message)
            }
        }
    }

    /// 这个来源最近一次导入 / 刷新的导入说明（store 只留最近一份）。
    private func recentNotes(for source: XDialSource) -> SubscriptionNotesReport? {
        guard let report = store.lastSubscriptionNotes, report.sourceID == source.id, !report.notes.isEmpty else {
            return nil
        }
        return report
    }

    private var sourcesSection: some View {
        let lineCountBySourceID = store.library.lines.reduce(into: [String: Int]()) { acc, line in
            if let sid = line.sourceID, !sid.isEmpty {
                acc[sid, default: 0] += 1
            }
        }
        let missingCountBySourceID = store.linesMissingCredentials.reduce(into: [String: Int]()) { acc, line in
            if let sid = line.sourceID, !sid.isEmpty {
                acc[sid, default: 0] += 1
            }
        }
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("来源 (\(store.library.sources.count))")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    activeSheet = .importSource
                } label: {
                    Label("导入", systemImage: "plus")
                }
                .buttonStyle(.bordered)
            }

            if store.library.sources.isEmpty {
                Text("还没有来源")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.library.sources) { source in
                    Button {
                        sourceMenuTitle = source.name
                        sourceMenuTarget = source
                    } label: {
                        sourceRow(
                            source,
                            lineCount: lineCountBySourceID[source.id] ?? 0,
                            missingCount: missingCountBySourceID[source.id] ?? 0
                        )
                    }
                    .buttonStyle(.card)
                }
            }
        }
    }

    /// 来源一行：名称、线路数和状态标记；订阅再加一行链接、右边写多久前更新的。详情都在按下去的操作菜单里。
    private func sourceRow(_ source: XDialSource, lineCount: Int, missingCount: Int) -> some View {
        let url = (source.url ?? "").tvTrimmed
        let warningCount = source.importWarnings?.count ?? 0
        let autoUpdateFailed = !(store.subscriptionAutoUpdateErrors[source.id] ?? "").isEmpty
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 14) {
                    Text(source.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text("\(lineCount) 条线路")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if warningCount > 0 {
                        tvTag("\(warningCount)", systemImage: "exclamationmark.triangle.fill", tint: XDialTheme.connecting)
                    }
                    if missingCount > 0 {
                        tvTag("\(missingCount)", systemImage: "key.slash", tint: XDialTheme.connecting)
                    }
                    if autoUpdateFailed {
                        tvTag("更新失败", tint: XDialTheme.connecting)
                    }
                }
                if !url.isEmpty {
                    Text(url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            // 只有订阅才写时间：文本来源不会自己变。
            if !url.isEmpty, let updatedAt = source.updatedAt, updatedAt > 0 {
                RelativeTimeText(date: Date(timeIntervalSince1970: TimeInterval(updatedAt)))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 来源的操作菜单：主操作在前，「删除」倒数第二，「取消」最后。菜单收起后才弹下一个，免得两个弹窗抢位置。
    @ViewBuilder
    private func sourceActions(for source: XDialSource) -> some View {
        if !(source.url ?? "").tvTrimmed.isEmpty {
            Button("刷新") {
                Task { await refreshSource(source) }
            }
            .disabled(store.isBusy)
        }
        if let warnings = source.importWarnings, !warnings.isEmpty {
            Button("查看 \(warnings.count) 条警告") {
                Task { @MainActor in
                    activeSheet = .warnings(.sourceImport(source, warnings: warnings))
                }
            }
        }
        if let notes = recentNotes(for: source) {
            Button("查看导入说明") {
                Task { @MainActor in
                    activeSheet = .warnings(.subscriptionNotes(notes))
                }
            }
        }
        Button("删除…", role: .destructive) {
            Task { @MainActor in
                requestSourceDeletion(source)
            }
        }
        .disabled(store.isBusy)
        Button("取消", role: .cancel) {}
    }

    private var scenariosSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("场景 (\(store.library.scenarios.count))")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    activeSheet = .newScenario
                } label: {
                    Label("新建", systemImage: "plus")
                }
                .buttonStyle(.bordered)
            }

            ForEach(store.library.scenarios) { scenario in
                // 和连接页的场景卡同一套标记（共享的 `ScenarioMark`）：连上后选中的和在跑的不是同一个时，
                // 在跑的写「运行中」，选中的写「待应用」。
                let mark = ScenarioMark(
                    scenarioID: scenario.id,
                    isSelected: scenario.id == store.activeScenarioID,
                    appliedScenarioID: store.appliedScenarioID,
                    phase: store.connectionPhase
                )
                Button {
                    activeSheet = .editScenario(scenario)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(scenario.name)
                                .font(.headline)
                            if let mark {
                                tvTag(mark.title, tint: mark == .running ? XDialTheme.connected
                                    : mark == .pending ? XDialTheme.connecting : XDialTheme.accent)
                            }
                        }
                        Text("兜底出口 \(tvExitTitle(scenario.finalLineID, in: store.library, markingUnavailable: true)) · \(scenario.ruleCountSummary)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.card)
            }
        }
    }

    /// 电视上当手动线路编辑的那些（`tvTreatsAsManual`）；带来源的线路算在来源那一行里。
    private var manualLinesSection: some View {
        let manualLines = store.library.lines.filter { tvTreatsAsManual($0, in: store.library) }
        let missingCredentialIDs = Set(store.linesMissingCredentials.map(\.id))

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Text("手动线路 (\(manualLines.count))")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    activeSheet = .line(.create(.tailscale))
                } label: {
                    Label("Tailscale", systemImage: "plus")
                }
                .buttonStyle(.bordered)

                Button {
                    activeSheet = .line(.create(.openconnect))
                } label: {
                    Label("新建", systemImage: "plus")
                }
                .buttonStyle(.bordered)
            }

            if manualLines.isEmpty {
                Text("还没有手动线路")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(manualLines) { line in
                    Button {
                        activeSheet = .line(.edit(line))
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 10) {
                                Text(line.name)
                                    .font(.headline)
                                if missingCredentialIDs.contains(line.id) {
                                    // 引用的密码不在了（凭据被重置过）：补上之前连不上。办法在编辑页对应的输入框下面。
                                    tvTag("需重填密码", systemImage: "key.slash", tint: XDialTheme.connecting)
                                }
                            }
                            Text(lineSubtitle(for: line))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.card)
                }
            }
        }
    }

    /// 会连带删什么、改什么、需不需要强制，都由共享层的删除影响预览给出；这里只负责摆给用户确认。
    private func requestSourceDeletion(_ source: XDialSource) {
        actionError = nil
        let impact = store.sourceDeletionImpact(sourceID: source.id)
        pendingDialog = .deleteSource(source, impact: impact, force: impact.requiresForce)
    }

    private func refreshSource(_ source: XDialSource) async {
        actionError = nil
        do {
            _ = try await store.refreshSubscription(sourceID: source.id)
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    /// 线路副标题：协议用共享的显示名（VLESS、SOCKS5 …），不直接显示 `type` 的原始取值。
    private func lineSubtitle(for line: XDialLine) -> String {
        let typeTitle = line.typeDisplayName
        if line.type == XDialConstants.lineTypeTailscale {
            var details = [typeTitle]
            if let hostname = line.tailscale?.hostname, !hostname.isEmpty {
                details.append("主机名 \(hostname)")
            }
            if let controlURL = line.tailscale?.controlURL, !controlURL.isEmpty {
                details.append(controlURL)
            }
            return details.joined(separator: " · ")
        }
        if let server = line.server, !server.isEmpty {
            // 启用了端口跳跃的 Hysteria2 只连跳跃端口，「端口」一栏的端口不参与连接，不显示它。
            if let hopping = line.hysteria2PortHopping {
                return "\(typeTitle) · \(server) · 跳跃端口 \(hopping.portsText)"
            }
            if let port = line.serverPort, port > 0 {
                return "\(typeTitle) · \(server):\(port)"
            }
            return "\(typeTitle) · \(server)"
        }
        return typeTitle
    }
}

/// 行里的小标记：已停用、需重填密码、⚠ 3、当前……状态用标记，不用句子。
private func tvTag(_ text: String, systemImage: String? = nil, tint: Color) -> some View {
    Group {
        if let systemImage {
            Label(text, systemImage: systemImage)
        } else {
            Text(text)
        }
    }
    .font(.caption.weight(.semibold))
    .padding(.horizontal, 8)
    .padding(.vertical, 2)
    .background(tint.opacity(0.16), in: Capsule())
    .foregroundStyle(tint)
    .fixedSize()
}

/// 来源操作菜单的正文：最近一次自动更新失败优先（共享的 `subscriptionAutoUpdateFailure`，句子自带来源名），
/// 其次是缺密码的线路怎么取回（共享的 `LineRemedy.credentialMessage`，同一来源的线路办法都一样，按来源说一次）。
/// 都没有就不写正文。
private func tvSourceMenuMessage(autoUpdateFailure: String?, missing: [XDialLine], in library: XDialLibrary) -> String? {
    if let failure = autoUpdateFailure?.tvTrimmed, !failure.isEmpty {
        return failure
    }
    guard let line = missing.first else { return nil }
    return XDialEditorInputs.remedy(for: line, in: library, on: .tv).credentialMessage
}

// MARK: - Import Page

/// 导入页填的内容。放在根层（`TVRootView.importDraft`）：按返回键退出导入页再进来，内容还在。
private struct TVImportDraft {
    var mode: TVImportMode = .url
    var name = ""
    var url = ""
    var text = ""
    var linesOnly = false
}

private enum TVImportMode: String, CaseIterable, Identifiable {
    case url = "订阅链接"
    // tvOS 的系统键盘只有单行输入，多行的 Clash YAML / Surge 配置贴进来会丢换行，
    // 所以文本方式只承诺单行内容（线路 URI、Base64 订阅）。
    case text = "粘贴文本"

    var id: String { rawValue }
}

/// 「＋ 导入」推入的导入页（和编辑页同一个导航栈）。导入成功后退回「配置」。
private struct TVImportPage: View {
    let store: AppStore
    @Binding var draft: TVImportDraft
    @Environment(\.dismiss) private var dismiss

    /// 订阅链接格式不对（共享层 `httpURLProblem` 的说法），显示在链接框下方；改了链接就收掉。
    @State private var urlProblem: String?
    /// 导入失败的原因。导入页盖住了各 Tab 顶部的横幅，所以写在「导入」按钮下面。
    @State private var errorMessage: String?

    var body: some View {
        let isURLImport = draft.mode == .url
        let payload = (isURLImport ? draft.url : draft.text).tvTrimmed
        // 这次导入会落进已有来源（同名、同一订阅链接等）时，导入前说清楚。名称和链接就是「导入」会交出去的那份。
        let existing = tvImportTarget(
            isURLImport: isURLImport,
            typedName: draft.name,
            urlInput: draft.url,
            in: store.library
        ).flatMap { XDialImportCopy.existingSource(forImportNamed: $0.name, url: $0.url, in: store.library) }
        return Form {
            Section {
                Picker("导入方式", selection: $draft.mode) {
                    ForEach(TVImportMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                TVLabeledField("来源名称", text: $draft.name, prompt: "留空自动命名")

                if isURLImport {
                    TVLabeledField("订阅链接", text: $draft.url, prompt: "https://…", keyboard: .URL)
                        .autocorrectionDisabled()
                    if let urlProblem {
                        TVFormFeedbackRow(message: urlProblem)
                    }
                } else {
                    TVLabeledField("内容", text: $draft.text, prompt: "线路链接或 Base64，多条用空格隔开")
                        .autocorrectionDisabled()
                }

                Toggle("仅导入线路", isOn: $draft.linesOnly)
                if draft.linesOnly {
                    // 三端同一句（共享的 `XDialImportCopy`），名称框里填了什么就带上什么；空着写「来源名」。
                    Text(XDialImportCopy.linesOnlyNote(sourceName: draft.name, in: store.library))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            // 按需出现的两句固定在「导入」下面，不推动上面的输入框。
            Section {
                Button(store.isBusy ? "导入中…" : "导入") {
                    Task { await importSource() }
                }
                .disabled(store.isBusy || payload.isEmpty)
                if let errorMessage {
                    TVFormFeedbackRow(message: errorMessage)
                }
                if let existing {
                    TVFormFeedbackRow(message: existing.note, style: .note)
                }
            }
        }
        .navigationTitle("导入")
        .onChange(of: draft.url) { _, _ in
            urlProblem = nil
        }
    }

    /// 单行输入框里用空白隔开的多条线路 URI 还原成每行一条（解析器按行切分）。
    /// 只在每一段都是 URI 时才动，避免误伤名称里带空格的单条 URI 或 Base64 内容。
    private func normalizedTextPayload(_ raw: String) -> String {
        let tokens = raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline }).map(String.init)
        guard tokens.count > 1, tokens.allSatisfy({ $0.contains("://") }) else {
            return raw
        }
        return tokens.joined(separator: "\n")
    }

    private func importSource() async {
        // 连按「导入」时第二次按下排在第一次之后：那时导入已在进行（按钮还没来得及变灰），不再导入一次。
        guard !store.isBusy else { return }
        errorMessage = nil
        let isURLImport = draft.mode == .url
        let trimmedPayload = (isURLImport ? draft.url : draft.text).tvTrimmed
        guard !trimmedPayload.isEmpty else { return }

        let cleanPayload: String
        if isURLImport {
            // 订阅链接的格式规则用共享层那一套，和其余两端、来源编辑器的说法一致。
            if let problem = XDialEditorValidation.httpURLProblem(trimmedPayload, label: "订阅地址") {
                urlProblem = problem
                return
            }
            urlProblem = nil
            cleanPayload = trimmedPayload
        } else {
            cleanPayload = normalizedTextPayload(trimmedPayload)
        }

        // 名称和链接与「导入」下方的提示（`existingSource`）用同一份：提示说的就是这次导入会做的。
        guard let target = tvImportTarget(
            isURLImport: isURLImport,
            typedName: draft.name,
            urlInput: draft.url,
            in: store.library
        ) else { return }

        do {
            // 导入后要不要启用导入结果由共享层统一决定（只有库里还只是没改过的默认场景时才启用），界面不再自己判断。
            if let url = target.url {
                try await store.importSubscription(
                    fromURL: url,
                    name: target.name,
                    linesOnly: draft.linesOnly,
                    activateAfterImport: true
                )
            } else {
                try await store.importSubscriptionAsync(
                    content: Data(cleanPayload.utf8),
                    name: target.name,
                    sourceURL: nil,
                    linesOnly: draft.linesOnly,
                    activateAfterImport: true
                )
            }
            draft = TVImportDraft(mode: draft.mode)
            dismiss()
        } catch {
            errorMessage = SystemErrorText.describe(error)
        }
    }
}

// MARK: - 3. Diagnostics & Settings Tab

private struct TVDiagnosticsTabView: View {
    let store: AppStore
    @Binding var activeSheet: TVRootSheet?
    @Binding var actionError: String?
    /// 横幅槽（`.tvDiagnostics`）：错误、改动尚未生效（保存 DNS 后要应用）、配置没有备份。
    let promptSlot: TVPromptSlot

    /// 两个输入框留空 = 使用默认值：配置库里存 nil，由编译器取默认，不把字面值写进去。
    @State private var remoteDNSServer = ""
    @State private var remoteDNSPath = ""
    /// 上一次点「保存」时共享层报的格式问题，显示在对应输入框下方；改了输入就收掉。
    @State private var remoteDNSProblem: XDialEditorProblem?

    /// 编译器（`normalizeRemoteDoHEndpoint`）在未填写时使用的默认值，只用于占位提示。
    private static let defaultDNSServer = "1.1.1.1"
    private static let defaultDNSPath = "/dns-query"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    // 结论（规则命中 / 内置规则 / 兜底出口 / 不确定）和「按已保存配置计算、尚未应用」的说明
                    // 都由共享的归因视图给出，电视端不另写一份。
                    Text(ExplainInspectorView.title)
                        .font(.title3.weight(.semibold))
                    ExplainInspectorView(
                        scenarioName: store.activeScenario?.name ?? "未选择场景",
                        onExplainAsync: { target in
                            try await store.explainAsync(target: target)
                        }
                    )
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .focusSection()

                settingsCard
                    .focusSection()

                if !store.lastCompileWarnings.isEmpty {
                    compileWarningsRow(store.lastCompileWarnings)
                        .focusSection()
                }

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
            .onChange(of: remoteDNSServer) { _, _ in
                remoteDNSProblem = nil
            }
            .onChange(of: remoteDNSPath) { _, _ in
                remoteDNSProblem = nil
            }
        }
        .tvPromptSlot(promptSlot)
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("通用")
                .font(.title3.weight(.semibold))

            HStack(spacing: 20) {
                Text("IPv6")
                    .font(.headline)
                Spacer()
                // 档位与名称用共享层的 `XDialIPv6Mode`，三端口径一致；选项名本身已说清楚。
                Picker("IPv6", selection: Binding(
                    get: { store.library.settings.normalizedIPv6Mode },
                    set: { next in
                        // 旧值 prefer_ipv4 读作「自动」；选的档位没变就不保存，不平白改写存储。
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
                .pickerStyle(.segmented)
                .frame(maxWidth: 620)
            }

            Divider()

            Text("远端 DNS")
                .font(.headline)

            VStack(alignment: .leading, spacing: 14) {
                TVLabeledField("DNS 服务器", text: $remoteDNSServer, prompt: "默认 \(Self.defaultDNSServer)", keyboard: .URL)
                    .autocorrectionDisabled()
                if let remoteDNSProblem, remoteDNSProblem.field == .remoteDNSServer {
                    TVFormFeedbackRow(message: remoteDNSProblem.message)
                }
                TVLabeledField("DNS 路径", text: $remoteDNSPath, prompt: "默认 \(Self.defaultDNSPath)")
                    .autocorrectionDisabled()
                if let remoteDNSProblem, remoteDNSProblem.field != .remoteDNSServer {
                    TVFormFeedbackRow(message: remoteDNSProblem.message)
                }
                HStack {
                    Spacer()
                    Button("保存") {
                        saveRemoteDNSSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(remoteDNSUnchanged)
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
            if let backup = libraryBackupStatus {
                HStack {
                    Text("配置库备份").foregroundStyle(.secondary)
                    Spacer()
                    Text(backup.text)
                        .foregroundStyle(backup.isFailure ? XDialTheme.failed : Color.primary)
                }
            }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// 钥匙串里那份配置库备份的状态。Apple TV 的配置库文件只能放在可能被系统清理的缓存目录，
    /// 每次保存后会镜像一份到钥匙串，文件被清掉时启动会自动恢复。不做镜像的平台返回 nil。
    /// 备份失败的原因在页面顶部的常驻警告里。
    private var libraryBackupStatus: (text: String, isFailure: Bool)? {
        switch store.libraryKeychainMirrorStatus {
        case .notApplicable:
            return nil
        case .pending:
            return ("尚未备份", false)
        case .upToDate:
            return ("已备份", false)
        case .failed:
            return ("备份失败", true)
        }
    }

    /// 最近一次成功编译留下的警告：配置能用，但有些部分可能没按预期生效。只在有警告时出现。
    private func compileWarningsRow(_ warnings: [String]) -> some View {
        HStack(spacing: 18) {
            Label("编译警告 \(warnings.count) 条", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(XDialTheme.connecting)
            Spacer(minLength: 12)
            Button("查看") {
                activeSheet = .warnings(.compile(warnings))
            }
            .buttonStyle(.bordered)
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// 输入框显示配置库里实际存的值；没存（使用默认）就留空，默认值由占位提示说明。
    private func syncDNSFieldsFromStore() {
        remoteDNSServer = (store.library.settings.remoteDNSServer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        remoteDNSPath = (store.library.settings.remoteDNSPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 库里现存的值，按同一规则归一化：「/dns-query」与留空这类等价写法不算改动。
    private var storedRemoteDNS: XDialRemoteDNSSetting {
        let settings = store.library.settings
        return (try? XDialEditorValidation.normalizedRemoteDNS(
            server: settings.remoteDNSServer ?? "",
            path: settings.remoteDNSPath ?? ""
        ).get()) ?? XDialRemoteDNSSetting(server: settings.remoteDNSServer, path: settings.remoteDNSPath)
    }

    /// 输入和库里存的一样，没有可保存的：「保存」置灰。填得不对时照常可点，点了把问题标在输入框下面。
    private var remoteDNSUnchanged: Bool {
        guard case .success(let next) = XDialEditorValidation.normalizedRemoteDNS(server: remoteDNSServer, path: remoteDNSPath) else {
            return false
        }
        return next == storedRemoteDNS
    }

    /// 留空 = 默认、格式要求、`https://` 地址怎么拆，全部按共享层的 `normalizedRemoteDNS`；这里只负责摆结果。
    /// 隧道在线时保存后要不要应用，由顶部的「改动尚未生效」横幅说。
    private func saveRemoteDNSSettings() {
        actionError = nil
        remoteDNSProblem = nil
        let next: XDialRemoteDNSSetting
        switch XDialEditorValidation.normalizedRemoteDNS(server: remoteDNSServer, path: remoteDNSPath) {
        case .failure(let problem):
            remoteDNSProblem = problem
            return
        case .success(let setting):
            next = setting
        }
        guard next != storedRemoteDNS else { return }
        do {
            try store.updateSettings { settings in
                settings.remoteDNSServer = next.server
                settings.remoteDNSPath = next.path
            }
            remoteDNSServer = next.server ?? ""
            remoteDNSPath = next.path ?? ""
            store.postNotice("已保存")
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }
}

// MARK: - Supporting tvOS Sheets & Pickers

/// 电视端的对象 ID 都是自动生成的，用户没法自己换一个；撞上已有对象时请他重试（会重新生成）。
private let tvObjectIDConflictMessage = "保存时刚好和已有的对象冲突，没有保存任何内容。请再点一次重试。"

/// 电视上做不到的事。三台设备的配置库互不同步，所以只说「本机不能」，不指去别的设备；办法只写电视上做得到的。
private let tvCannotEnableLine = "本机不能启用线路"
private let tvCannotEditGroup = "本机不能编辑线路组"

/// 共享校验里给出的办法，有几条在电视上做不到：电视端不能启用 / 停用线路、不能编辑线路组、不能改前置代理和
/// 规则集的下载出口，规则也只能「更换出口」、停用或移除，不能改规则集。按共享层原文的结尾认出这几句，换成电视上
/// 能照做的说法（场景里换一个出口、选中规则更换出口 / 停用 / 移除）。共享层改了措辞、这里认不出时，原文照常显示
/// （意思仍然对，只是办法里有一项电视上做不到）。前半句（哪里出了问题）一律保留共享原文。
private let tvProblemRemedyRewrites: [(suffix: String, replacement: String)] = [
    // 兜底出口「X」已停用
    ("，请启用它或换一个出口", "，请换一个兜底出口（\(tvCannotEnableLine)）"),
    // 第 N 条规则的出口「X」已停用
    ("，请启用它、换一个出口或停用这条规则", "，请选中这条规则「更换出口」或停用它（\(tvCannotEnableLine)）"),
    // 线路组「X」没有可用的成员。它可能是场景直接用的出口，也可能经前置代理、别的线路组或规则集下载才用到：
    // 知道是哪个场景时按场景的实际走法点名（`tvAdaptedScenarioProblems`），这里是不知道时的说法，不点名具体出口。
    ("，请给它添加线路或换一个出口", "，请把经过它出站的兜底出口或规则换一个出口，或停用相关规则（\(tvCannotEditGroup)）"),
    // 第 N 条规则的规则集「R」用来下载的出口「X」已停用
    ("，请启用它或换一个下载出口", "，请选中这条规则停用或移除它（\(tvCannotEnableLine)，也不能更换下载出口）"),
    // 线路的前置代理「X」已停用（线路编辑器；保存按钮旁另有本机能做的补救）
    ("，请启用它或去掉前置代理", "（\(tvCannotEnableLine)，也不能更换或去掉前置代理）"),
    // 线路的前置代理已被删除（线路编辑器）。整库校验报错里 Go 的「不能是「阻断」」「引用的线路或线路组…不存在」
    // 也是这个结尾，在 `tvAdaptedCoreErrorText` 里改写。
    ("，请去掉前置代理", "（本机不能更换或去掉前置代理）"),
    // 第 N 条规则的规则集已不存在：电视上不能给规则换规则集
    ("的规则集已不存在，请重新选择或删除这条规则", "的规则集已被删除，请选中这条规则把它删除"),
    // 第 N 条规则的出口已不存在
    ("的出口已不存在，请重新选择", "的出口已被删除，请选中这条规则「更换出口」或把它删除")
]

/// 共享校验报的问题换成电视端能照着做的说法。规则本身（能不能存）完全由共享层决定，这里只改措辞：
/// - 新对象的 ID 由电视端自动生成，用户没法「换一个」，冲突时请他重试；
/// - 办法里含电视上做不到的事（启用线路、编辑线路组、改前置代理 / 下载出口、给规则换规则集）的，换成做得到的办法
///  （见 `tvProblemRemedyRewrites`）；
/// - 线路「A」的前置代理「B」已停用（场景用到了 A）：电视上能做的是把经过 A 出站的出口换掉；
/// - 其余含「请启用它」的（共享层新加的说法）保留原文，注明本机不能启用线路，用户照其余办法做。
/// 场景的问题用 `tvAdaptedScenarioProblems`，能说准是哪个出口。
private func tvAdaptedProblems(_ problems: [XDialEditorProblem]) -> [XDialEditorProblem] {
    problems.map { problem in
        if problem.field == .objectID {
            return XDialEditorProblem(.objectID, tvObjectIDConflictMessage)
        }
        for rewrite in tvProblemRemedyRewrites where problem.message.hasSuffix(rewrite.suffix) {
            let head = String(problem.message.dropLast(rewrite.suffix.count))
            return XDialEditorProblem(problem.field, head + rewrite.replacement, isLostSecret: problem.isLostSecret)
        }
        if let (head, owner) = tvDetourOwnerProblem(problem.message) {
            return XDialEditorProblem(
                problem.field,
                head + "，请把经过「\(owner)」出站的兜底出口或规则换一个出口，或停用相关规则（\(tvCannotEnableLine)，也不能去掉前置代理）",
                isLostSecret: problem.isLostSecret
            )
        }
        if problem.message.contains("，请启用它") {
            return XDialEditorProblem(problem.field, problem.message + "（\(tvCannotEnableLine)）", isLostSecret: problem.isLostSecret)
        }
        return problem
    }
}

/// 「线路「A」的前置代理「B」已停用，请启用它或去掉「A」的前置代理」拆成前半句和 A；不是这句时为 nil。
private func tvDetourOwnerProblem(_ message: String) -> (head: String, owner: String)? {
    let suffix = "」的前置代理"
    guard message.hasSuffix(suffix),
          let range = message.range(of: "，请启用它或去掉「", options: .backwards) else {
        return nil
    }
    let ownerEnd = message.index(message.endIndex, offsetBy: -suffix.count)
    guard range.upperBound <= ownerEnd else {
        return nil
    }
    return (String(message[..<range.lowerBound]), String(message[range.upperBound..<ownerEnd]))
}

/// 「线路组「G」没有可用的成员，请给它添加线路或换一个出口」拆成前半句和 G；不是这句时为 nil。
private func tvEmptyGroupProblem(_ message: String) -> (head: String, group: String)? {
    let prefix = "线路组「"
    let suffix = "」没有可用的成员，请给它添加线路或换一个出口"
    guard message.hasPrefix(prefix), message.hasSuffix(suffix), message.count > prefix.count + suffix.count else {
        return nil
    }
    let head = String(message.dropLast("，请给它添加线路或换一个出口".count))
    return (head, String(message.dropFirst(prefix.count).dropLast(suffix.count)))
}

/// 场景的问题换成电视上的说法（`tvAdaptedProblems`），并把「线路组「G」没有可用的成员」「线路「A」的前置代理「B」
/// 已停用」两句的办法说准：场景可能直接拿 G / A 当出口，也可能经前置代理、别的线路组或规则集下载才用到它们，
/// 按场景实际的走法点名兜底出口和第几条规则（`tvExitAdvice`）。对不上（名称找不到等）时用不点名的说法。
private func tvAdaptedScenarioProblems(
    _ problems: [XDialEditorProblem],
    scenario: XDialScenario,
    in library: XDialLibrary
) -> [XDialEditorProblem] {
    problems.map { problem in
        if let (head, groupName) = tvEmptyGroupProblem(problem.message),
           let advice = tvExitAdvice(reaching: Set(library.groups.filter { $0.name == groupName }.map(\.id)),
                                     subject: "它", scenario: scenario, in: library) {
            return XDialEditorProblem(problem.field, head + "，" + advice + "（\(tvCannotEditGroup)）", isLostSecret: problem.isLostSecret)
        }
        if let (head, owner) = tvDetourOwnerProblem(problem.message),
           let advice = tvExitAdvice(reaching: Set(library.lines.filter { $0.name == owner }.map(\.id)),
                                     subject: "「\(owner)」", scenario: scenario, in: library) {
            return XDialEditorProblem(problem.field, head + "，" + advice + "（\(tvCannotEnableLine)，也不能去掉前置代理）", isLostSecret: problem.isLostSecret)
        }
        return tvAdaptedProblems([problem])[0]
    }
}

/// 场景里经过 `targets`（线路或线路组的 ID）出站的地方，各自在电视上怎么换掉：
/// - 兜底出口：「换一个兜底出口」；
/// - 规则的出口：「选中第 N 条规则「更换出口」或停用它」；
/// - 规则的规则集经它下载：「选中第 N 条规则停用或移除它」（电视上不能换下载出口）。
/// 不是直接用、而是经前置代理或别的线路组用到的，先说一句经过了 `subject`。走法与共享的场景校验一致：沿线路的前置代理、
/// 线路组的成员（含嵌套，跳过停用的成员）找，停用的线路不再往下走，只看启用的规则。一处也没找到时为 nil。
private func tvExitAdvice(
    reaching targets: Set<String>,
    subject: String,
    scenario: XDialScenario,
    in library: XDialLibrary
) -> String? {
    guard !targets.isEmpty else { return nil }
    let lineByID = Dictionary(library.lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let groupByID = Dictionary(library.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let ruleSetByID = Dictionary(library.ruleSets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    /// nil：碰不到；true：就是它；false：经别的线路或线路组碰到。
    func reach(from start: String) -> Bool? {
        if targets.contains(start) { return true }
        var visited: Set<String> = []
        var pending = [start]
        while let id = pending.popLast() {
            guard !id.isEmpty, visited.insert(id).inserted else { continue }
            if targets.contains(id) { return false }
            if let line = lineByID[id] {
                if line.isEnabled, let detour = line.detourTargetID {
                    pending.append(detour)
                }
            } else if let group = groupByID[id] {
                for member in library.effectiveGroupMembers(group) where lineByID[member]?.isEnabled != false {
                    pending.append(member)
                }
            }
        }
        return nil
    }
    func rules(_ numbers: [Int]) -> String {
        "第 " + numbers.map(String.init).joined(separator: "、") + " 条规则"
    }
    func them(_ numbers: [Int]) -> String { numbers.count == 1 ? "它" : "它们" }
    func these(_ numbers: [Int]) -> String { numbers.count == 1 ? "这条规则" : "这些规则" }

    var advice: [String] = []
    let finalID = scenario.finalLineID.isEmpty ? XDialConstants.lineDirect : scenario.finalLineID
    switch reach(from: finalID) {
    case true?: advice.append("请换一个兜底出口")
    case false?: advice.append("兜底出口经前置代理或别的线路组用到了\(subject)，请换一个兜底出口")
    case nil: break
    }
    var direct: [Int] = []
    var indirect: [Int] = []
    var downloads: [Int] = []
    for (index, rule) in scenario.rules.enumerated() where rule.isEnabled {
        switch reach(from: rule.lineID) {
        case true?: direct.append(index + 1)
        case false?: indirect.append(index + 1)
        case nil: break
        }
        if let ruleSet = ruleSetByID[rule.ruleSetID], ruleSet.kind == XDialConstants.ruleSetRemote,
           let detour = ruleSet.downloadDetour?.trimmingCharacters(in: .whitespacesAndNewlines), !detour.isEmpty,
           reach(from: detour) != nil {
            downloads.append(index + 1)
        }
    }
    if !direct.isEmpty {
        advice.append("请选中\(rules(direct))「更换出口」或停用\(them(direct))")
    }
    if !indirect.isEmpty {
        advice.append("\(rules(indirect))的出口经前置代理或别的线路组用到了\(subject)，请选中\(these(indirect))「更换出口」或停用\(them(indirect))")
    }
    if !downloads.isEmpty {
        advice.append("\(rules(downloads))的规则集要经过\(subject)下载，请选中\(these(downloads))停用或移除\(them(downloads))")
    }
    return advice.isEmpty ? nil : advice.joined(separator: "；")
}

/// 整库校验的报错（Go 核心的原话经共享 `CoreErrorHumanizer` 写成人话，一行一个问题）里，前置代理的问题说
/// 「…，请去掉前置代理」（「不能是「阻断」」「引用的线路或线路组…不存在」），电视上做不到。以它结尾的每一行换成
/// 本机能做的：认得出是哪条线路（「线路「A」的前置代理：…」，名称在库里唯一）就接上它的补救（共享的
/// `XDialEditorInputs.remedy(on: .tv)`），否则只注明本机做不到。其余文字原样。
private func tvAdaptedCoreErrorText(_ text: String, library: XDialLibrary) -> String {
    let suffix = "，请去掉前置代理"
    guard text.contains(suffix) else { return text }
    return text.components(separatedBy: "\n").map { row in
        guard row.hasSuffix(suffix) else { return row }
        let head = String(row.dropLast(suffix.count))
        if let marker = head.range(of: "」的前置代理：", options: .backwards),
           let open = head[..<marker.lowerBound].range(of: "线路「", options: .backwards) {
            let name = String(head[open.upperBound..<marker.lowerBound])
            let named = library.lines.filter { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == name }
            if named.count == 1, let line = named.first {
                let remedy = XDialEditorInputs.remedy(for: line, in: library, on: .tv)
                return head + "（本机不能去掉前置代理，\(remedy.message)）"
            }
        }
        return head + "（本机不能去掉前置代理）"
    }.joined(separator: "\n")
}

/// 电视上当作手动线路的：没有来源，或来源已经不在库里（线路还在）。只有它们在电视上有「编辑」「删除」按钮；
/// 共享的 `XDialEditorInputs.remedy(on: .tv)` 对它们给的也是「删除这条线路后重新添加或导入」，口径一致。
private func tvTreatsAsManual(_ line: XDialLine, in library: XDialLibrary) -> Bool {
    let sourceID = (line.sourceID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return sourceID.isEmpty || !library.sources.contains { $0.id == sourceID }
}

private enum TVQuickLinePreset: String, Identifiable {
    case tailscale
    case openconnect

    var id: String { rawValue }
}

private enum TVLineSheetTarget: Identifiable {
    case create(TVQuickLinePreset)
    case edit(XDialLine)

    var id: String {
        switch self {
        case .create(let preset):
            return "create-\(preset.rawValue)"
        case .edit(let line):
            return "edit-\(line.id)"
        }
    }
}

private extension String {
    var tvTrimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var tvNilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

// MARK: - Exit Picker

/// 出口的显示名。`markingUnavailable` 时，共享层判定不可用的出口（已停用、没有可用成员）
/// 在名字后面标上「已失效：原因」，用在显示「当前选的是谁」的地方。
/// 库里已经没有的出口一律叫「已删除的出口」，不把内部 ID 露给用户。
private func tvExitTitle(_ targetID: String, in library: XDialLibrary, markingUnavailable: Bool = false) -> String {
    guard tvTargetExists(targetID, in: library) else {
        return targetID.isEmpty ? "未设置的出口" : "已删除的出口"
    }
    let name = library.displayName(forTargetID: targetID)
    guard markingUnavailable, let reason = library.exitAvailability(forTargetID: targetID).reason else {
        return name
    }
    return "\(name)（已失效：\(reason)）"
}

/// `targetID` 是不是库里还在的出口（直连 / 阻断、线路、线路组）。
private func tvTargetExists(_ targetID: String, in library: XDialLibrary) -> Bool {
    targetID == XDialConstants.lineDirect
        || targetID == XDialConstants.lineBlock
        || library.lines.contains(where: { $0.id == targetID })
        || library.groups.contains(where: { $0.id == targetID })
}

/// 表单里的一行「出口」：显示当前选的出口，点进去是出口选择页。
/// 不用系统 Picker：它没法把个别选项置灰并写原因。
private struct TVExitPickerRow: View {
    let title: String
    let store: AppStore
    @Binding var selection: String

    var body: some View {
        NavigationLink {
            TVExitPickerPage(title: title, store: store, selection: selection) { picked in
                selection = picked
            }
        } label: {
            LabeledContent(title, value: tvExitTitle(selection, in: store.library, markingUnavailable: true))
        }
    }
}

/// 出口选择页：直连 / 阻断、线路组、线路。能不能选一律由共享层的 `exitAvailability` 判定（三端同一口径）：
/// 不可选的照常列出、置灰并写明原因，按下不生效；当前选中的若已失效，照常打勾并标「已失效」。
/// 选中后先交给 `onSelect`、再返回上一页。
private struct TVExitPickerPage: View {
    let title: String
    let store: AppStore
    /// 当前选中的出口（打勾用）。
    let selection: String
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let library = store.library
        let selectionExists = tvTargetExists(selection, in: library)
        List {
            if !selectionExists {
                // 选中的对象已经不在库里，下面的列表里找不到它：单独列出来，让用户看得出要重选。
                Section("当前选择") {
                    row(id: selection, name: tvExitTitle(selection, in: library), library: library)
                }
            }
            Section("内置") {
                row(id: XDialConstants.lineDirect, name: "直连", library: library)
                row(id: XDialConstants.lineBlock, name: "阻断", library: library)
            }
            if !library.groups.isEmpty {
                Section("线路组") {
                    ForEach(library.groups) { group in
                        row(id: group.id, name: group.name, detail: group.modeDisplayName, library: library)
                    }
                }
            }
            if !library.lines.isEmpty {
                Section("线路") {
                    ForEach(library.lines) { line in
                        row(id: line.id, name: line.name, detail: line.typeDisplayName, library: library)
                    }
                }
            }
        }
        .navigationTitle(title)
    }

    private func row(id: String, name: String, detail: String? = nil, library: XDialLibrary) -> some View {
        let availability = library.exitAvailability(forTargetID: id)
        let isSelected = id == selection
        return Button {
            // 不可选的项也能拿到焦点（好让用户读到原因），按下不做任何事。
            guard availability.isAvailable else { return }
            if id != selection {
                onSelect(id)
            }
            dismiss()
        } label: {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name)
                    if let reason = availability.reason {
                        Text(isSelected ? "已失效：\(reason)，请换一个" : "\(reason)，不能选")
                            .font(.caption)
                            .foregroundStyle(isSelected ? XDialTheme.failed : .secondary)
                    } else if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .opacity(availability.isAvailable ? 1 : 0.55)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(availability.isAvailable ? XDialTheme.accent : XDialTheme.failed)
                }
            }
        }
    }
}

/// 表单里的一行单选：显示当前选项，点进去是选项页（选中后返回）。
/// 不用系统 `Picker(.navigationLink)`：tvOS 27 上它推入的选项页是空白的。
private struct TVOptionPickerRow: View {
    let title: String
    let options: [(id: String, name: String)]
    @Binding var selection: String

    var body: some View {
        NavigationLink {
            TVOptionPickerPage(title: title, options: options, selection: $selection)
        } label: {
            LabeledContent(title, value: options.first(where: { $0.id == selection })?.name ?? "")
        }
    }
}

private struct TVOptionPickerPage: View {
    let title: String
    let options: [(id: String, name: String)]
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            ForEach(options, id: \.id) { option in
                Button {
                    if option.id != selection {
                        selection = option.id
                    }
                    dismiss()
                } label: {
                    HStack(spacing: 16) {
                        Text(option.name)
                        Spacer()
                        if option.id == selection {
                            Image(systemName: "checkmark")
                                .foregroundStyle(XDialTheme.accent)
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
    }
}

// MARK: - Form Helpers

/// 表单里的删除按钮文字。系统给 `.destructive` 表单行的红字在获得焦点（白底）时会褪成淡粉色、几乎看不清，
/// 获得焦点时换成深红，白底上也读得清。
private struct TVDestructiveRowLabel: View {
    let title: String
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Text(title)
            .foregroundStyle(isFocused ? Color(red: 0.72, green: 0.07, blue: 0.07) : .red)
    }
}

/// 一行文本输入：左边是字段名，输入框靠右。标签和占位文字照共享层的对照表（接入清单 10.3），与 iOS 一致：
/// 标签只写名字，「可选」、默认值写在占位文字里。标签只是文字、拿不到焦点：整行仍只有输入框一个焦点，按下照旧弹全屏键盘。
private struct TVLabeledField: View {
    let label: String
    @Binding var text: String
    let prompt: String
    let isSecure: Bool
    let keyboard: UIKeyboardType
    @FocusState private var isFocused: Bool

    init(_ label: String, text: Binding<String>, prompt: String = "", isSecure: Bool = false, keyboard: UIKeyboardType = .default) {
        self.label = label
        _text = text
        self.prompt = prompt
        self.isSecure = isSecure
        self.keyboard = keyboard
    }

    var body: some View {
        HStack(spacing: 32) {
            Text(label)
                .frame(width: 210, alignment: .leading)
            Group {
                if isSecure {
                    SecureField(label, text: $text, prompt: shownPrompt)
                } else {
                    TextField(label, text: $text, prompt: shownPrompt)
                }
            }
            .tvInputFont()
            .keyboardType(keyboard)
            .focused($isFocused)
        }
    }

    /// 全屏键盘顶上的标题就是占位文字：输入框拿到焦点（要按下去打字）时换成「字段名（说明）」，
    /// 打字时也看得出在填哪一项。没拿到焦点时照对照表，只写说明或空着。
    private var shownPrompt: Text {
        guard isFocused else { return Text(prompt) }
        return Text(prompt.isEmpty ? label : "\(label)（\(prompt)）")
    }
}

/// 表单里紧挨着操作按钮显示的一行反馈：报错、保存成功，或一句提醒。
private struct TVFormFeedbackRow: View {
    enum Style {
        case error
        case success
        case note
    }

    let message: String
    var style: Style = .error
    /// 换掉按 `style` 给的图标（缺凭据用 `key.slash`，和线路行上的「需重填密码」标记一样）。
    var systemImage: String? = nil

    var body: some View {
        Label(message, systemImage: systemImage ?? symbol)
            .font(.callout)
            .foregroundStyle(tint)
    }

    private var symbol: String {
        switch style {
        case .error:
            return "exclamationmark.triangle.fill"
        case .success:
            return "checkmark.circle.fill"
        case .note:
            return "info.circle.fill"
        }
    }

    private var tint: Color {
        switch style {
        case .error:
            return XDialTheme.failed
        case .success:
            return XDialTheme.connected
        case .note:
            return XDialTheme.connecting
        }
    }
}

/// 共享校验报的问题里属于 `fields` 的那几条，逐条显示在对应输入项下方。
@ViewBuilder
private func tvProblemRows(_ problems: [XDialEditorProblem], fields: Set<XDialEditorProblem.Field>) -> some View {
    ForEach(problems.filter { fields.contains($0.field) }) { problem in
        TVFormFeedbackRow(message: problem.message)
    }
}

/// 不属于 `fields` 的其余问题（没有专门输入框的，统一放在保存按钮旁）。
@ViewBuilder
private func tvProblemRows(_ problems: [XDialEditorProblem], excluding fields: Set<XDialEditorProblem.Field>) -> some View {
    ForEach(problems.filter { !fields.contains($0.field) }) { problem in
        TVFormFeedbackRow(message: problem.message)
    }
}

private extension View {
    /// 表单里有未保存的改动时拦住遥控器的返回键 / Menu 键：不直接关表单，交给调用方弹「放弃修改？」。
    /// 没有改动时不拦，系统照常退回上一页。要挂在表单页自己的内容上：
    /// 这样在「协议」「兜底出口」这类选择页按返回键仍然是回到表单，不会被拦。
    /// 只对整页推入的编辑器有效（见 `TVRootView.mainTabs`）：tvOS 27 的 `.sheet` 里收不到返回键。
    func tvInterceptsExit(when hasUnsavedChanges: Bool, perform action: @escaping () -> Void) -> some View {
        onExitCommand(perform: hasUnsavedChanges ? action : nil)
    }

    /// 输入框一律显式给字号。tvOS 27 上不给的话，用全屏键盘输入过的框回到表单时字号会乱（多数缩成很小，个别变大）；
    /// 只在外层给也不行，得挂在输入框自己身上。
    func tvInputFont() -> some View {
        font(.body)
    }

    /// tvOS 27 上 `.sheet` 是按内容收窄的小卡片（约 620 宽，标题、长句都被截断），`presentationSizing` 不起作用：
    /// 给内容定个尺寸。更早的版本不动。
    @ViewBuilder
    func tvSheetFrame() -> some View {
        if #available(tvOS 26.0, *) {
            frame(width: 1600, height: 880)
        } else {
            self
        }
    }

    /// 「放弃修改？」确认，只有标题。按返回键等同「继续编辑」。
    func tvDiscardChangesAlert(
        isPresented: Binding<Bool>,
        onDiscard: @escaping () -> Void
    ) -> some View {
        alert("放弃修改？", isPresented: isPresented) {
            Button("放弃修改", role: .destructive, action: onDiscard)
            Button("继续编辑", role: .cancel) {}
        }
    }
}

private struct TVNewScenarioSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var finalLineID = XDialConstants.lineDirect
    @State private var setAsActive = true
    /// 点过「创建」之后才显示校验问题，此后随输入实时更新。
    @State private var showsProblems = false
    /// 保存本身失败的原因（校验通过后 store 仍拒绝）。
    @State private var errorMessage: String?
    @State private var showDiscardConfirm = false
    /// 已经建好（或确认放弃）、表单正在收起：创建与取消都不再响应，连按不会再建一个同名场景。
    @State private var isClosing = false

    /// 填过任何一项就算有未保存的内容：退出前先确认，免得用遥控器敲的名称白敲。正在收起时不算。
    private var hasUnsavedChanges: Bool {
        guard !isClosing else { return false }
        return !name.tvTrimmed.isEmpty || finalLineID != XDialConstants.lineDirect || !setAsActive
    }

    /// 将要创建的场景。ID 由共享层按名称生成，会避开已有场景。
    private func draftScenario() -> XDialScenario {
        let cleanName = name.tvTrimmed
        return XDialScenario(
            id: store.library.uniqueID(basedOn: cleanName, kind: .scenario),
            name: cleanName,
            icon: nil,
            finalLineID: finalLineID
        )
    }

    private func problems(for scenario: XDialScenario) -> [XDialEditorProblem] {
        tvAdaptedScenarioProblems(XDialEditorValidation.problems(for: scenario, in: store.library, isNew: true),
                                   scenario: scenario, in: store.library)
    }

    var body: some View {
        // 建好之后、收起之前，库里已经有了这个场景：不再校验，免得闪出「名称重复」之类的问题。
        let shownProblems = showsProblems && !isClosing ? problems(for: draftScenario()) : []
        // 整页推入根层的导航栈（见 `TVRootView.mainTabs`），这里不再套 NavigationStack。
        return Group {
            Form {
                Section {
                    TVLabeledField("名称", text: $name)
                    tvProblemRows(shownProblems, fields: [.name, .objectID])
                    TVExitPickerRow(title: "兜底出口", store: store, selection: $finalLineID)
                    tvProblemRows(shownProblems, fields: [.finalTarget])
                    Toggle("创建后设为当前场景", isOn: $setAsActive)
                }

                // 顶栏不放按钮，返回键就是取消；报错紧贴在「创建」上方。
                Section {
                    tvProblemRows(shownProblems, excluding: [.name, .objectID, .finalTarget])
                    if let errorMessage {
                        TVFormFeedbackRow(message: tvAdaptedCoreErrorText(errorMessage, library: store.library))
                    }
                    Button("创建") { createScenario() }
                        .disabled(isClosing)
                }
            }
            .navigationTitle("新建场景")
            .tvInterceptsExit(when: hasUnsavedChanges) { showDiscardConfirm = true }
        }
        .tvDiscardChangesAlert(isPresented: $showDiscardConfirm) {
            close()
        }
    }

    /// 收起表单；从这一刻起创建与取消都不再响应。
    private func close() {
        isClosing = true
        dismiss()
    }

    private func createScenario() {
        // 已经建好、正在收起：关闭动画期间连按「创建」不会再建一个。
        guard !isClosing else { return }
        errorMessage = nil
        showsProblems = true
        let scenario = draftScenario()
        // 能不能建由共享校验决定（名称、兜底出口是否可用……），问题已按输入项显示在表单里。
        guard problems(for: scenario).isEmpty else {
            return
        }
        do {
            // `createScenario` 只新建：ID 万一已被占用会报错，绝不会覆盖已有场景。
            try store.createScenario(scenario)
        } catch let error as AppStoreError {
            if case .objectIDConflict = error {
                errorMessage = tvObjectIDConflictMessage
            } else {
                errorMessage = SystemErrorText.describe(error)
            }
            return
        } catch {
            errorMessage = SystemErrorText.describe(error)
            return
        }
        if setAsActive {
            // 场景已经建好：选中失败也照常关闭（留在表单里再点一次会重复创建），原因由 store 记入错误横幅。
            try? store.selectScenario(scenario.id)
        }
        close()
    }
}

private struct TVLiveLogsCard: View {
    let store: AppStore
    @FocusState private var isLogsContainerFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            logsListContainer
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var headerRow: some View {
        HStack {
            Text("运行日志")
                .font(.title3.weight(.semibold))
            Spacer()
            Button("清空") {
                store.commandStreams.clearLogs()
            }
            .buttonStyle(.bordered)
        }
    }

    private var logsListContainer: some View {
        let recentEntries = Array(store.logs.suffix(40).reversed())
        let fillColor: Color = isLogsContainerFocused ? Color.white.opacity(0.08) : Color.clear
        let strokeColor: Color = isLogsContainerFocused ? Color.white.opacity(0.6) : Color.clear

        return VStack(alignment: .leading, spacing: 6) {
            if recentEntries.isEmpty {
                Text(store.connectionPhase.isActive ? "还没有日志" : "连接后显示日志")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(recentEntries) { entry in
                    TVLogRowView(text: "[\(XDialTheme.formatLogTime(entry.timestamp))] \(entry.message)")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(fillColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: 2)
        )
        .focusable()
        .focused($isLogsContainerFocused)
    }
}

private struct TVLogRowView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
    }
}

/// 场景编辑页：改了就存（同 Mac 的场景页）。兜底出口选完就存，名称在全屏键盘里按「完成」就存，按返回键离开时
/// 还没存的名称也会存；规则的每个操作都立即保存。没有「保存」按钮，也就没有「放弃修改？」。
private struct TVScenarioEditorSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    /// 打开页面时的场景。库里找不到它时（刚被删除、页面正在收起）用它兜底显示。
    private let initialScenario: XDialScenario
    /// 名称输入框的内容；和库里的现值不同就是还没存。
    @State private var draftName: String
    @State private var newRuleSetID: String
    @State private var newRuleTargetID = XDialConstants.lineDirect
    /// 「删除场景」确认框展示的删除影响（共享层的预览）；为 nil 时确认框收起。
    @State private var deletionImpact: DeletionImpact?
    /// 确认框收起动画期间 `deletionImpact` 已清空，标题沿用这一份。
    @State private var deletionTitle = ""
    @State private var ruleActionTarget: XDialScenarioRule?
    /// 正在为它更换出口的规则（出口选择页开着）。
    @State private var retargetingRule: XDialScenarioRule?
    @State private var feedback: Feedback?
    /// 已经删除、页面正在收起：不再保存，也不再拦返回键。
    @State private var isClosing = false

    /// 没存成的原因写在引发它的那一项旁边，而不是统一堆在页面最底下。
    private enum FeedbackPlace: Equatable {
        case name
        case finalLine
        case rule(String)
        case addRule
        case delete
    }

    private struct Feedback {
        let place: FeedbackPlace
        let message: String
    }

    init(store: AppStore, initialScenario: XDialScenario) {
        self.store = store
        self.initialScenario = initialScenario
        self._draftName = State(initialValue: initialScenario.name)
        self._newRuleSetID = State(initialValue: store.library.ruleSets.first?.id ?? "")
    }

    /// 配置库里这个场景的现值。页面显示的都是它，每次改动也都在它上面改。
    private var storedScenario: XDialScenario {
        store.library.scenarios.first(where: { $0.id == initialScenario.id }) ?? initialScenario
    }

    /// 名称框里有还没存的改动。正在收起时不算（不再拦返回键）。
    private var hasPendingName: Bool {
        guard !isClosing else { return false }
        return draftName.tvTrimmed != storedScenario.name.tvTrimmed
    }

    var body: some View {
        let scenario = storedScenario
        let ruleSetNames = store.library.ruleSetNameMap()
        let targetNames = store.library.targetDisplayNameMap()
        // 整页推入根层的导航栈（见 `TVRootView.mainTabs`），这里不再套 NavigationStack。
        return Group {
            Form {
                Section {
                    TVLabeledField("名称", text: $draftName)
                        .onSubmit { commitName() }
                    feedbackRow(at: .name)
                    TVExitPickerRow(title: "兜底出口", store: store, selection: Binding(
                        get: { storedScenario.finalLineID },
                        set: { commitFinal($0) }
                    ))
                    feedbackRow(at: .finalLine)
                }

                Section {
                    if scenario.rules.isEmpty {
                        Text("没有规则，全部走兜底出口")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(scenario.rules.enumerated()), id: \.element.id) { index, rule in
                            let availability = store.library.exitAvailability(forTargetID: rule.lineID)
                            Button {
                                ruleActionTarget = rule
                            } label: {
                                ruleRow(
                                    index: index,
                                    rule: rule,
                                    ruleSetName: ruleSetNames[rule.ruleSetID],
                                    targetName: targetNames[rule.lineID],
                                    targetUnavailable: availability.reason != nil || targetNames[rule.lineID] == nil,
                                    saveError: saveError(forRuleID: rule.id)
                                )
                            }
                        }
                    }
                } header: {
                    Text("规则（按顺序匹配）")
                }

                Section("添加规则") {
                    if !store.library.ruleSets.isEmpty {
                        TVOptionPickerRow(
                            title: "规则集",
                            options: store.library.ruleSets.map { ($0.id, $0.name) },
                            selection: $newRuleSetID
                        )
                        TVExitPickerRow(title: "出口", store: store, selection: $newRuleTargetID)
                        feedbackRow(at: .addRule)
                        Button("添加") {
                            addRule()
                        }
                    } else {
                        Text("还没有规则集")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                if store.library.scenarios.count > 1 {
                    Section {
                        feedbackRow(at: .delete)
                        Button(role: .destructive) {
                            let impact = store.scenarioDeletionImpact(scenarioID: initialScenario.id)
                            deletionTitle = impact.confirmationTitle
                            deletionImpact = impact
                        } label: {
                            TVDestructiveRowLabel(title: "删除场景")
                        }
                    }
                }
            }
            .navigationTitle(scenario.name.isEmpty ? "编辑场景" : scenario.name)
            .confirmationDialog(
                ruleActionTitle(ruleSetNames: ruleSetNames),
                isPresented: Binding(
                    get: { ruleActionTarget != nil },
                    set: { if !$0 { ruleActionTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: ruleActionTarget
            ) { rule in
                ruleActions(for: rule)
            }
            .navigationDestination(isPresented: Binding(
                get: { retargetingRule != nil },
                set: { if !$0 { retargetingRule = nil } }
            )) {
                if let rule = retargetingRule {
                    // 选中即保存，和其余规则操作一样只改这条规则。
                    TVExitPickerPage(title: "更换出口", store: store, selection: rule.lineID) { picked in
                        retargetRule(id: rule.id, to: picked)
                    }
                }
            }
            .onChange(of: storedScenario.name) { previous, current in
                // 别处改了名称、这里没动过名称框：跟着现值走。
                if draftName.tvTrimmed == previous.tvTrimmed {
                    draftName = current
                }
            }
            .onChange(of: draftName) { _, _ in
                if feedback?.place == .name {
                    feedback = nil
                }
            }
            // 离开前把还没存的名称存上；存不了（空、重名）就留在这里，原因写在名称下面。
            .tvInterceptsExit(when: hasPendingName) {
                if commitName() {
                    close()
                }
            }
        }
        // 标题和正文由共享的 `DeletionImpact` 给出：会一起删掉几条规则、正在运行时连接会继续用它。
        .alert(
            deletionImpact?.confirmationTitle ?? deletionTitle,
            isPresented: Binding(
                get: { deletionImpact != nil },
                set: { if !$0 { deletionImpact = nil } }
            ),
            presenting: deletionImpact
        ) { _ in
            Button("删除", role: .destructive) {
                do {
                    try store.deleteScenario(id: initialScenario.id)
                    close()
                } catch {
                    feedback = Feedback(place: .delete, message: SystemErrorText.describe(error))
                }
            }
            Button("取消", role: .cancel) {}
        } message: { impact in
            if let message = impact.confirmationMessage {
                Text(message)
            }
        }
    }

    /// 收起页面。从这一刻起不再保存，也不再拦返回键（删除后库里已没有这个场景）。
    private func close() {
        isClosing = true
        dismiss()
    }

    @ViewBuilder
    private func feedbackRow(at place: FeedbackPlace) -> some View {
        if let feedback, feedback.place == place {
            TVFormFeedbackRow(message: tvAdaptedCoreErrorText(feedback.message, library: store.library))
        }
    }

    private func saveError(forRuleID id: String) -> String? {
        guard let feedback, feedback.place == .rule(id) else { return nil }
        return feedback.message
    }

    /// 一条规则一行：序号、规则集、标记，右边是出口。出口失效时前面加 ⚠。
    private func ruleRow(
        index: Int,
        rule: XDialScenarioRule,
        ruleSetName: String?,
        targetName: String?,
        targetUnavailable: Bool,
        saveError: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 16) {
                Text("\(index + 1)")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, alignment: .trailing)
                Text((ruleSetName ?? "已删除的规则集") + (rule.invert == true ? "（取反）" : ""))
                    .lineLimit(1)
                if !rule.isEnabled {
                    tvTag("已停用", tint: .secondary)
                }
                Spacer(minLength: 12)
                if targetUnavailable {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(XDialTheme.connecting)
                }
                Text("→ \(targetName ?? "已删除的出口")")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            if let saveError {
                // 刚才对这条规则的操作没存成：就写在这一行上，焦点回来时正好看得到。
                Text("刚才的操作没有保存：\(saveError)")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
            }
        }
        .opacity(rule.isEnabled ? 1 : 0.55)
    }

    private func ruleActionTitle(ruleSetNames: [String: String]) -> String {
        guard let rule = ruleActionTarget,
              let index = storedScenario.rules.firstIndex(where: { $0.id == rule.id }) else {
            return "规则操作"
        }
        return "第 \(index + 1) 条 · \(ruleSetNames[rule.ruleSetID] ?? "已删除的规则集")"
    }

    @ViewBuilder
    private func ruleActions(for rule: XDialScenarioRule) -> some View {
        let rules = storedScenario.rules
        let index = rules.firstIndex(where: { $0.id == rule.id }) ?? 0
        let lastIndex = rules.count - 1
        if index > 0 {
            Button("上移") { moveRule(id: rule.id, to: index - 1) }
            if index > 1 {
                Button("移到最前") { moveRule(id: rule.id, to: 0) }
            }
        }
        if index < lastIndex {
            Button("下移") { moveRule(id: rule.id, to: index + 1) }
            if index < lastIndex - 1 {
                Button("移到最后") { moveRule(id: rule.id, to: lastIndex) }
            }
        }
        Button("更换出口…") {
            // 等这个操作框收起后再推出出口选择页。
            Task { @MainActor in
                retargetingRule = rule
            }
        }
        Button(rule.isEnabled ? "停用" : "启用") {
            setRuleEnabled(id: rule.id, enabled: !rule.isEnabled)
        }
        Button("删除", role: .destructive) {
            removeRule(id: rule.id)
        }
        Button("取消", role: .cancel) {}
    }

    /// 名称框的内容存进库里。没有改动、或存好了返回 true；存不了时原因写在名称下面，返回 false。
    /// 场景已经不在库里（比如订阅自动更新时被拿掉了）也返回 true：没东西可存，不能把人困在这一页。
    @discardableResult
    private func commitName() -> Bool {
        guard !isClosing, store.library.scenarios.contains(where: { $0.id == initialScenario.id }) else { return true }
        let cleanName = draftName.tvTrimmed
        guard cleanName != storedScenario.name.tvTrimmed else {
            return true
        }
        guard save(reportAt: .name, { $0.name = cleanName }) else {
            return false
        }
        draftName = cleanName
        return true
    }

    private func commitFinal(_ targetID: String) {
        save(reportAt: .finalLine) { $0.finalLineID = targetID }
    }

    private func addRule() {
        let rsID = newRuleSetID.isEmpty ? (store.library.ruleSets.first?.id ?? "") : newRuleSetID
        guard !rsID.isEmpty else { return }
        let targetID = newRuleTargetID
        save(reportAt: .addRule) { scenario in
            scenario.rules.append(XDialScenarioRule(ruleSetID: rsID, lineID: targetID, enabled: true))
        }
    }

    private func removeRule(id: String) {
        save(reportAt: .rule(id)) { scenario in
            scenario.rules.removeAll { $0.id == id }
        }
    }

    private func moveRule(id: String, to destination: Int) {
        save(reportAt: .rule(id)) { scenario in
            guard let source = scenario.rules.firstIndex(where: { $0.id == id }),
                  scenario.rules.indices.contains(destination),
                  source != destination else {
                return
            }
            let rule = scenario.rules.remove(at: source)
            scenario.rules.insert(rule, at: destination)
        }
    }

    private func retargetRule(id: String, to targetID: String) {
        save(reportAt: .rule(id)) { scenario in
            guard let index = scenario.rules.firstIndex(where: { $0.id == id }) else { return }
            scenario.rules[index].lineID = targetID
        }
    }

    private func setRuleEnabled(id: String, enabled: Bool) {
        save(reportAt: .rule(id)) { scenario in
            guard let index = scenario.rules.firstIndex(where: { $0.id == id }) else { return }
            // 启用是缺省状态：写回 nil，不给原本没有该字段的规则平白加字段。
            scenario.rules[index].enabled = enabled ? nil : false
        }
    }

    /// 改一项、立即保存（`tvScenarioEdit`：只改这一项，只拦这一改新带出来的问题）。没存成时原因写在 `place`。
    @discardableResult
    private func save(reportAt place: FeedbackPlace, _ edit: (inout XDialScenario) -> Void) -> Bool {
        guard !isClosing else { return false }
        feedback = nil
        let outcome = tvScenarioEdit(initialScenario.id, in: store.library, edit)
        if let problem = outcome.problem {
            feedback = Feedback(place: place, message: problem)
            return false
        }
        guard let scenario = outcome.save else {
            return true
        }
        do {
            try store.upsertScenario(scenario)
            return true
        } catch {
            feedback = Feedback(place: place, message: SystemErrorText.describe(error))
            return false
        }
    }
}

/// 场景编辑页「改了就存」的一次改动（同 Mac 的 `editScenarioQuietly`）：在库里这个场景的现值上只改这一项，
/// 别处对其他项的改动不会被盖掉，所以不需要冲突确认。只拦这一改新带出来的问题：场景原来就有的问题（比如另一条
/// 规则的出口已停用）不挡改名、换兜底出口或调规则顺序。问题用电视上的说法（`tvAdaptedScenarioProblems`）。
/// `save` 是要存的场景，没有变化时为 nil；`problem` 是存不了的原因。
private func tvScenarioEdit(
    _ scenarioID: String,
    in library: XDialLibrary,
    _ edit: (inout XDialScenario) -> Void
) -> (save: XDialScenario?, problem: String?) {
    guard let current = library.scenarios.first(where: { $0.id == scenarioID }) else {
        return (nil, "这个场景已经不在配置库里了，无法保存。")
    }
    var scenario = current
    edit(&scenario)
    guard scenario != current else {
        return (nil, nil)
    }
    let before = Set(XDialEditorValidation.problems(for: current, in: library).map(\.message))
    let added = XDialEditorValidation.problems(for: scenario, in: library).filter { !before.contains($0.message) }
    guard added.isEmpty else {
        return (nil, tvAdaptedScenarioProblems(added, scenario: scenario, in: library).summary)
    }
    return (scenario, nil)
}

// MARK: - Line Editor

/// 各协议对 TLS 的读取方式，与 `core/compiler/compile.go` 保持一致。
private enum TVLineTLSMode {
    /// 编译器不读 TLS（shadowsocks / ssh / socks / tailscale / wireguard）：不显示，也不动已有数据。
    case none
    /// TLS 可开可关（vless / vmess / trojan / http）。
    case optional
    /// 编译器强制开启 TLS（hysteria2 / tuic / anytls）：只给 SNI 与跳过校验。
    case forced
    /// OpenConnect 只读 insecure / server_name / certificate_pem。
    case openConnect
}

/// 电视端线路编辑器的界面形态：能编哪些协议、各显示哪些输入框。
/// 「填得对不对、能不能存」不在这里判断，一律交给共享的 `XDialEditorValidation`；端口预填也用共享那一套。
private enum TVLineTraits {
    /// tvOS 编辑器能完整编辑的线路类型。显示名用共享的 `lineTypeDisplayName`。
    /// 清单在共享层（`XDialEditorInputs.tvEditableLineTypes`，和「哪台设备能改」的判断同一份）。
    static let editableTypes: [String] = XDialEditorInputs.tvEditableLineTypes

    static func isEditable(_ type: String) -> Bool {
        editableTypes.contains(type)
    }

    static func tlsMode(for type: String) -> TVLineTLSMode {
        switch type {
        case XDialConstants.lineTypeVLESS,
             XDialConstants.lineTypeVMess,
             XDialConstants.lineTypeTrojan,
             XDialConstants.lineTypeHTTP:
            return .optional
        case XDialConstants.lineTypeHysteria2,
             XDialConstants.lineTypeTUIC,
             XDialConstants.lineTypeAnyTLS:
            return .forced
        case XDialConstants.lineTypeOpenConnect:
            return .openConnect
        default:
            return .none
        }
    }

    static func usesUUID(_ type: String) -> Bool {
        type == XDialConstants.lineTypeVLESS
            || type == XDialConstants.lineTypeVMess
            || type == XDialConstants.lineTypeTUIC
    }

    static func usesUsername(_ type: String) -> Bool {
        type == XDialConstants.lineTypeOpenConnect
            || type == XDialConstants.lineTypeSOCKS
            || type == XDialConstants.lineTypeHTTP
            || type == XDialConstants.lineTypeSSH
    }

    /// VLESS / VMess 只认 UUID；其余代理与 OpenConnect 都读 `credential_ref` 里的密码。
    static func usesPassword(_ type: String) -> Bool {
        type != XDialConstants.lineTypeVLESS
            && type != XDialConstants.lineTypeVMess
            && type != XDialConstants.lineTypeTailscale
            && type != XDialConstants.lineTypeWireGuard
    }

    /// 这条 SSH 线路是不是用私钥登录（只可能是从别处导入的）：凭据里存的是 PEM 私钥
    ///（与编译器、共享校验同一个判据 `looksLikeSSHPrivateKey`），或者附加参数里直接给了 sing-box 的私钥字段。
    static func sshUsesPrivateKey(_ line: XDialLine, credentials: [String: String]) -> Bool {
        guard line.type == XDialConstants.lineTypeSSH else { return false }
        if let ref = line.credentialRef?.tvTrimmed, let stored = credentials[ref], XDialEditorValidation.looksLikeSSHPrivateKey(stored) {
            return true
        }
        return line.extra?["private_key"] != nil || line.extra?["private_key_path"] != nil
    }

    /// 内网用途的线路，通常只承接内网流量，不当兜底出口。
    static func isIntranet(_ type: String) -> Bool {
        type == XDialConstants.lineTypeTailscale
            || type == XDialConstants.lineTypeOpenConnect
            || type == XDialConstants.lineTypeWireGuard
    }

    /// 新建线路时「启用 TLS」开关的默认值（仅对 TLS 可选的协议有意义）。
    static func defaultTLSEnabled(for type: String) -> Bool {
        type == XDialConstants.lineTypeVLESS || type == XDialConstants.lineTypeTrojan
    }

    /// 已有线路的 TLS 是否实际生效：与 `buildTLS` 对缺省值的解释一致（nil 即未启用）。
    static func compiledTLSEnabled(_ tls: XDialTLSOptions?) -> Bool {
        tls?.enabled == true || tls?.reality?.enabled == true
    }

    // MARK: 换协议时带走什么（与 iOS、macOS 编辑器同一口径）

    /// 一个协议读的是哪一种 TLS：代理的 TLS（SNI、指纹……）、OpenConnect 的网关证书，或者不读。
    /// 两种之间互不沿用。
    enum TLSFamily {
        case proxy
        case openConnect
        case none
    }

    static func tlsFamily(_ type: String) -> TLSFamily {
        switch tlsMode(for: type) {
        case .optional, .forced:
            return .proxy
        case .openConnect:
            return .openConnect
        case .none:
            return .none
        }
    }

    /// 只有 Trojan / VMess / VLESS 读传输层。
    static func supportsTransport(_ type: String) -> Bool {
        type == XDialConstants.lineTypeTrojan
            || type == XDialConstants.lineTypeVMess
            || type == XDialConstants.lineTypeVLESS
    }

    /// Shadowsocks 和读传输层的协议读多路复用。
    static func readsMultiplex(_ type: String) -> Bool {
        type == XDialConstants.lineTypeShadowsocks || supportsTransport(type)
    }

    /// uTLS 指纹与 REALITY 只用于基于 TCP 的 TLS，QUIC 协议（Hysteria2、TUIC）不读。
    static func supportsUTLS(_ type: String) -> Bool {
        type != XDialConstants.lineTypeHysteria2 && type != XDialConstants.lineTypeTUIC
    }

    static func carriesTLS(from storedType: String, to nextType: String) -> Bool {
        tlsFamily(storedType) == .proxy && tlsFamily(nextType) == .proxy
    }

    static func carriesTransport(from storedType: String, to nextType: String) -> Bool {
        supportsTransport(storedType) && supportsTransport(nextType)
    }

    static func carriesMultiplex(from storedType: String, to nextType: String) -> Bool {
        readsMultiplex(storedType) && readsMultiplex(nextType)
    }

    /// 已保存的线路换成 `nextType` 后的起点：只带走与协议无关的部分（ID、名称、来源、启用状态、前置代理），
    /// 外加新协议同样读的 TLS、传输层、多路复用。其余旧协议的专属参数（含 `extra` 里的其他键，它会原样并进
    /// 引擎配置、换了协议会被拒绝）一律不带。
    static func carriedLine(from stored: XDialLine, to nextType: String) -> XDialLine {
        var line = XDialLine(
            id: stored.id,
            name: stored.name,
            sourceID: stored.sourceID,
            type: nextType,
            enabled: stored.enabled
        )
        if let detour = stored.extra?["detour"] {
            line.extra = ["detour": detour]
        }
        if carriesMultiplex(from: stored.type, to: nextType) {
            line.multiplex = stored.multiplex
        }
        if carriesTLS(from: stored.type, to: nextType) {
            var tls = stored.tls
            if !supportsUTLS(nextType) {
                tls?.utlsFingerprint = nil
                tls?.reality = nil
            }
            line.tls = tls
        }
        if carriesTransport(from: stored.type, to: nextType) {
            line.transport = stored.transport
        }
        return line
    }

    /// 已保存的线路换成 `nextType` 后，保存时会被清掉的设置（显示名）；没有就是空的。
    static func droppedSettings(from stored: XDialLine, to nextType: String) -> [String] {
        guard stored.type != nextType else { return [] }
        var dropped: [String] = []
        if let tls = stored.tls {
            if !carriesTLS(from: stored.type, to: nextType) {
                dropped.append(tlsFamily(stored.type) == .openConnect ? "网关证书" : "TLS")
            } else if !supportsUTLS(nextType) {
                if tls.reality != nil {
                    dropped.append("REALITY")
                }
                if !(tls.utlsFingerprint ?? "").isEmpty {
                    dropped.append("uTLS 指纹")
                }
            }
        }
        if stored.transport != nil, !carriesTransport(from: stored.type, to: nextType) {
            dropped.append("传输层")
        }
        if stored.multiplex != nil, !carriesMultiplex(from: stored.type, to: nextType) {
            dropped.append("多路复用")
        }
        // 旧协议专属、电视端又没有输入框的参数：表单在换协议前说过它们「原样保留」，换了就不再保留，也要说出来。
        if !(stored.flow ?? "").isEmpty {
            dropped.append("flow")
        }
        if !(stored.obfsType ?? "").isEmpty || stored.obfsPasswordRef != nil {
            dropped.append("混淆（含混淆密码）")
        }
        if !(stored.plugin ?? "").isEmpty {
            dropped.append("插件")
        }
        if !(stored.openconnect?.authGroup ?? "").isEmpty {
            dropped.append("认证组")
        }
        if !(stored.openconnect?.domains ?? []).isEmpty || !(stored.tailscale?.domains ?? []).isEmpty {
            dropped.append("内网域名后缀")
        }
        if !(stored.tailscale?.exitNode ?? "").isEmpty {
            dropped.append("出口节点")
        }
        return dropped
    }

    /// 换协议时「启用 TLS」开关的取值：强制 TLS 的协议总是开；原线路读代理 TLS 时沿用它实际生效的状态
    ///（TLS 设置会一起带过去）；否则用新协议的默认值。
    static func initialTLSEnabled(stored: XDialLine?, type: String) -> Bool {
        if tlsMode(for: type) == .forced {
            return true
        }
        if let stored {
            switch tlsMode(for: stored.type) {
            case .forced:
                return true
            case .optional:
                return compiledTLSEnabled(stored.tls)
            case .none, .openConnect:
                break
            }
        }
        return defaultTLSEnabled(for: type)
    }
}

private struct TVNewLineSheet: View {
    @Bindable var store: AppStore
    /// 编辑的起点：打开表单时的线路；点「载入最新值」后换成库里那时的现值（相当于重新打开，只保留用户改过的输入）。
    /// 三方合并的 original、哪些凭据丢了、协议换没换都以它为准。新建时为 nil。
    @State private var editingLine: XDialLine?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var lineType: String
    @State private var server: String
    @State private var portText: String
    @State private var username: String
    // 凭据类输入按含义各用一份，互不串用；换协议时一律清空（见 `handleTypeChange`）。
    @State private var uuid: String
    /// 密码（Shadowsocks / Trojan / OpenConnect / SSH …）。Tailscale 的 Auth Key 不放这里。
    @State private var secret: String
    @State private var tailscaleAuthKey: String
    @State private var ocCookieInput: String
    @State private var ocTOTPInput: String
    @State private var ssMethod: String
    @State private var tlsEnabled: Bool
    @State private var tlsServerName: String
    @State private var tlsInsecure: Bool
    /// SNI / 跳过证书校验两个输入框眼下描述的是哪一种 TLS（代理 TLS 或 OpenConnect 网关证书）。
    /// 选到不读 TLS 的协议时保持不变，切过去再切回来不丢已填的内容。
    @State private var tlsInputsFamily: TVLineTraits.TLSFamily
    @State private var tailscaleHostname: String
    @State private var tailscaleControlURL: String
    @State private var tailscaleAcceptRoutes: Bool
    @State private var useAsFinal: Bool
    @State private var useAsFinalTouched = false
    /// 打开表单时，原线路各凭据引用在钥匙串里的值（没有值的不放），也就是各凭据框当时显示的内容。
    /// 保存时交给共享的三方合并（`XDialEditorMerge.lineUpdate`）认出哪些凭据框没动过：没动过的不写不删，
    /// 库里的值和引用原样保留（钥匙串里已经没有值的也一样）。放在 State 里，表单重建时不会被换成新值。
    @State private var openedSecrets: [String: String]
    /// 用户对哪些丢失了值的凭据点了「不再使用」（引用名）。保存时作为 `clearedReferences` 交给共享合并：
    /// 这条线路不再引用它们。只对共享规则允许不填的凭据提供（见 `LostSecret.canGiveUp`），可撤销；
    /// 同一栏又填了新值时以新值为准（共享层保证）。换协议时清空（与 macOS 一致）：旧协议的凭据保存时本来就会清掉。
    @State private var clearedSecretRefs: Set<String> = []
    /// 点过「保存」之后才显示校验问题，此后随输入实时更新（改对了就消失）。
    @State private var showsProblems = false
    /// 保存本身失败的原因：校验已通过，但 store 拒绝了（ID 冲突、写入失败……）。
    @State private var errorMessage: String?
    /// 服务器栏里的「主机:端口」刚被拆开时的说明；服务器栏一改就不再显示。
    @State private var serverSplitNote: (server: String, text: String)?
    /// 起点线路在表单上显示成的样子（打开时各输入项的值；载入最新值后换成那时的现值）。
    /// 输入项与它相同就是「没改动」；与它不同就是有未保存的改动。
    @State private var shownInputs: FormInputs
    /// 「设为兜底出口」开关打开表单时的值。
    @State private var initialUseAsFinal: Bool
    @State private var showDiscardConfirm = false
    /// 「载入最新值」正在把协议换成库里的现值：这次协议变化不当作用户换协议处理（见 `loadLatest`）。
    @State private var isLoadingLatest = false
    /// 上一次「载入最新值」要告诉用户的话（库里换了协议，用户填过的凭据没有带过去）。
    @State private var reloadNotice: String?
    /// 用户刚换了协议、框里填着的凭据因此被清掉时的一句提示（见 `handleTypeChange`）；没清掉东西时为 nil。
    @State private var secretClearedNotice: String?
    /// 「删除线路」确认框展示的删除影响（共享层的预览）；为 nil 时确认框收起。标题、正文都由它给出：
    /// 「删除线路「X」？」，被场景用着时「不能删除「X」」+ 谁在用（只有「好」）。
    @State private var deletionImpact: DeletionImpact?
    /// 确认框收起动画期间 `deletionImpact` 已清空，标题沿用这一份。
    @State private var deletionTitle = ""
    /// 已经保存成功（或确认放弃）、表单正在收起：保存与取消都不再响应，也不再显示「已在别处更新」。
    @State private var isClosing = false
    @FocusState private var focusedControl: FocusTarget?

    private enum FocusTarget: Hashable {
        case bottomSave
    }

    /// 表单末尾那个「保存」所在行；保存失败时滚到这里（问题就列在它正上方）。
    private static let saveRowID = "tv-line-save-row"

    /// 一条已有线路保存着的凭据，按它们在编辑器里各自对应的输入框拆开。
    private struct StoredSecrets {
        var uuid = ""
        var password = ""
        var tailscaleAuthKey = ""
        var cookie = ""
        var totp = ""
    }

    /// 当前输入拼出的「编辑后的线路」（三方合并之前）。
    private struct LineDraft {
        var line: XDialLine
        /// 各凭据框现在的值（引用名 → 值），键是 `line` 上的引用名。清空了的框不在这里，对应引用也从 `line` 上摘掉。
        /// 编辑时作为 `editedSecrets` 交给 `XDialEditorMerge.lineUpdate`，新建时就是 `createLine` 要写的全部凭据。
        var secrets: [String: String]
        /// 纯输入层面的问题（端口栏里不是数字）。其余一切规则都交给共享校验。
        var inputProblems: [XDialEditorProblem]
    }

    /// 这次保存实际要写的：线路连同凭据（共享的 `XDialLineEdit`），以及纯输入层面的问题。
    private struct LineSave {
        var edit: XDialLineEdit
        var inputProblems: [XDialEditorProblem]
        /// 库里这条线路的类型（或 SSH 认证方式）在别处变了、用户没改类型：不能保存，先「载入最新值」。
        /// 它也在 `inputProblems` 里（照常拦下保存）；单独留一份是为了不把它当成「电视端改不了」。
        var typeChangedElsewhere: XDialEditorProblem? = nil
    }

    /// 表单上各输入项的取值（兜底出口开关、「不再使用」除外）。
    private struct FormInputs: Equatable {
        var name = ""
        var lineType = ""
        var server = ""
        var portText = ""
        var username = ""
        var uuid = ""
        var secret = ""
        var tailscaleAuthKey = ""
        var ocCookieInput = ""
        var ocTOTPInput = ""
        var ssMethod = "aes-256-gcm"
        var tlsEnabled = false
        var tlsServerName = ""
        var tlsInsecure = false
        var tailscaleHostname = ""
        var tailscaleControlURL = ""
        var tailscaleAcceptRoutes = false

        /// 凭据框和 `other` 有不一样的。
        func credentialsDiffer(from other: FormInputs) -> Bool {
            uuid != other.uuid || secret != other.secret || tailscaleAuthKey != other.tailscaleAuthKey
                || ocCookieInput != other.ocCookieInput || ocTOTPInput != other.ocTOTPInput
        }

        /// 凭据框全部换成 `source` 的值（改过的也换）。
        func withCredentials(of source: FormInputs) -> FormInputs {
            var result = self
            result.uuid = source.uuid
            result.secret = source.secret
            result.tailscaleAuthKey = source.tailscaleAuthKey
            result.ocCookieInput = source.ocCookieInput
            result.ocTOTPInput = source.ocTOTPInput
            return result
        }

        /// 没改动的项（与 `shown` 相同）换成 `latest` 的值，改过的保留。
        func refreshingUntouched(shown: FormInputs, latest: FormInputs) -> FormInputs {
            let textFields: [WritableKeyPath<FormInputs, String>] = [
                \.name, \.lineType, \.server, \.portText, \.username, \.uuid, \.secret, \.tailscaleAuthKey,
                \.ocCookieInput, \.ocTOTPInput, \.ssMethod, \.tlsServerName, \.tailscaleHostname, \.tailscaleControlURL,
            ]
            let switchFields: [WritableKeyPath<FormInputs, Bool>] = [
                \.tlsEnabled, \.tlsInsecure, \.tailscaleAcceptRoutes,
            ]
            var result = self
            for field in textFields where self[keyPath: field] == shown[keyPath: field] {
                result[keyPath: field] = latest[keyPath: field]
            }
            for field in switchFields where self[keyPath: field] == shown[keyPath: field] {
                result[keyPath: field] = latest[keyPath: field]
            }
            return result
        }
    }

    /// 一条已保存的线路在表单上显示成什么（打开表单、载入最新值都用这一套）。`secrets` 是它各引用在钥匙串里的值。
    private static func inputs(of line: XDialLine, secrets: [String: String]) -> FormInputs {
        let stored = storedSecrets(of: line, in: secrets)
        return FormInputs(
            name: line.name,
            lineType: line.type,
            server: line.server ?? "",
            portText: line.serverPort.map(String.init) ?? "",
            username: line.username ?? "",
            uuid: stored.uuid,
            secret: stored.password,
            tailscaleAuthKey: stored.tailscaleAuthKey,
            ocCookieInput: stored.cookie,
            ocTOTPInput: stored.totp,
            ssMethod: line.method?.tvNilIfEmpty ?? "aes-256-gcm",
            // 缺省值按编译器的解释取：nil 一律视为未开启，不当成 true。
            tlsEnabled: TVLineTraits.compiledTLSEnabled(line.tls),
            tlsServerName: line.tls?.serverName ?? "",
            tlsInsecure: line.tls?.insecure ?? false,
            tailscaleHostname: line.tailscale?.hostname ?? "",
            tailscaleControlURL: line.tailscale?.controlURL ?? "",
            tailscaleAcceptRoutes: line.tailscale?.acceptRoutes ?? false
        )
    }

    /// 表单现在各输入项的值。
    private var formInputs: FormInputs {
        FormInputs(
            name: name, lineType: lineType, server: server, portText: portText, username: username,
            uuid: uuid, secret: secret, tailscaleAuthKey: tailscaleAuthKey,
            ocCookieInput: ocCookieInput, ocTOTPInput: ocTOTPInput, ssMethod: ssMethod,
            tlsEnabled: tlsEnabled, tlsServerName: tlsServerName, tlsInsecure: tlsInsecure,
            tailscaleHostname: tailscaleHostname, tailscaleControlURL: tailscaleControlURL,
            tailscaleAcceptRoutes: tailscaleAcceptRoutes
        )
    }

    /// 按引用名（去首尾空白，与 `credentialRefs`、共享合并同一写法）取凭据。
    private static func secret(_ ref: String?, in credentials: [String: String]) -> String {
        guard let ref = ref?.tvTrimmed, !ref.isEmpty else { return "" }
        return credentials[ref] ?? ""
    }

    private static func storedSecrets(of line: XDialLine, in credentials: [String: String]) -> StoredSecrets {
        var result = StoredSecrets()
        let storedCred = secret(line.credentialRef, in: credentials)
        let plainUUID = (line.uuid ?? "").tvTrimmed
        switch line.type {
        case XDialConstants.lineTypeTailscale:
            result.tailscaleAuthKey = secret(line.tailscale?.authKeyRef, in: credentials)
        case XDialConstants.lineTypeVLESS, XDialConstants.lineTypeVMess:
            result.uuid = plainUUID.isEmpty ? storedCred : plainUUID
        case XDialConstants.lineTypeTUIC:
            // 与编译器一致：有明文 uuid 时凭据是密码；否则凭据就是 UUID、没有密码。
            if plainUUID.isEmpty {
                result.uuid = storedCred
            } else {
                result.uuid = plainUUID
                result.password = storedCred
            }
        case XDialConstants.lineTypeSSH:
            // 私钥不进密码框：电视端改不了它，保存时原样保留。
            result.password = TVLineTraits.sshUsesPrivateKey(line, credentials: credentials) ? "" : storedCred
        default:
            result.password = storedCred
        }
        result.cookie = secret(line.openconnect?.cookieRef, in: credentials)
        result.totp = secret(line.openconnect?.totpCredentialRef, in: credentials)
        return result
    }

    init(
        store: AppStore,
        preset: TVQuickLinePreset?,
        editingLine: XDialLine? = nil
    ) {
        self.store = store
        self._editingLine = State(initialValue: editingLine)
        let initial: FormInputs
        let initialUseAsFinal: Bool
        if let line = editingLine {
            let opened = XDialEditorReload.storedSecrets(of: line, in: store.credentials)
            self._openedSecrets = State(initialValue: opened)
            initial = Self.inputs(of: line, secrets: opened)
            // 开关反映真实状态：当前选中场景的兜底出口是不是这条线路。
            initialUseAsFinal = store.activeScenario?.finalLineID == line.id
        } else {
            self._openedSecrets = State(initialValue: [:])
            let initialType: String
            switch preset ?? .openconnect {
            case .tailscale:
                initialType = XDialConstants.lineTypeTailscale
            case .openconnect:
                initialType = XDialConstants.lineTypeOpenConnect
            }
            initial = FormInputs(
                name: initialType == XDialConstants.lineTypeTailscale ? "Tailscale" : "",
                lineType: initialType,
                // 只是预填，不是兜底：端口留空保存时共享校验会报错，不会悄悄取某个值。
                portText: XDialEditorValidation.defaultPortText(forLineType: initialType),
                tlsEnabled: TVLineTraits.defaultTLSEnabled(for: initialType),
                tailscaleAcceptRoutes: true
            )
            initialUseAsFinal = Self.defaultUseAsFinal(type: initialType, store: store)
        }
        self._shownInputs = State(initialValue: initial)
        self._name = State(initialValue: initial.name)
        self._lineType = State(initialValue: initial.lineType)
        self._server = State(initialValue: initial.server)
        self._portText = State(initialValue: initial.portText)
        self._username = State(initialValue: initial.username)
        self._uuid = State(initialValue: initial.uuid)
        self._secret = State(initialValue: initial.secret)
        self._tailscaleAuthKey = State(initialValue: initial.tailscaleAuthKey)
        self._ocCookieInput = State(initialValue: initial.ocCookieInput)
        self._ocTOTPInput = State(initialValue: initial.ocTOTPInput)
        self._ssMethod = State(initialValue: initial.ssMethod)
        self._tlsEnabled = State(initialValue: initial.tlsEnabled)
        self._tlsServerName = State(initialValue: initial.tlsServerName)
        self._tlsInsecure = State(initialValue: initial.tlsInsecure)
        self._tlsInputsFamily = State(initialValue: TVLineTraits.tlsFamily(initial.lineType))
        self._tailscaleHostname = State(initialValue: initial.tailscaleHostname)
        self._tailscaleControlURL = State(initialValue: initial.tailscaleControlURL)
        self._tailscaleAcceptRoutes = State(initialValue: initial.tailscaleAcceptRoutes)
        self._useAsFinal = State(initialValue: initialUseAsFinal)
        self._initialUseAsFinal = State(initialValue: initialUseAsFinal)
    }

    /// 新建线路是否默认设为兜底：内网线路不设；代理线路也只在当前兜底还是直连时才默认接管，
    /// 不去顶掉用户已经选好的出口。
    private static func defaultUseAsFinal(type: String, store: AppStore) -> Bool {
        guard !TVLineTraits.isIntranet(type) else { return false }
        return store.activeScenario?.finalLineID == XDialConstants.lineDirect
    }

    private var isTailscale: Bool {
        lineType == XDialConstants.lineTypeTailscale
    }

    private var isOpenConnect: Bool {
        lineType == XDialConstants.lineTypeOpenConnect
    }

    /// tvOS 编辑器不认识的类型（如 WireGuard）只允许改名，其余配置原样保留。
    private var isTypeEditable: Bool {
        guard let editingLine else { return true }
        return TVLineTraits.isEditable(editingLine.type)
    }

    /// 正在编辑一条用私钥登录的 SSH 线路。电视端的单行键盘输不了多行私钥，所以它的凭据一概不动：
    /// 不显示密码框，协议也锁住（换了协议私钥就没了，而电视上填不回来）。
    /// 只在表单仍是这条线路的协议时成立：用户已在本页换成别的协议，之后别处才把 SSH 改成私钥登录并被载入的，
    /// 表单照常是用户选的协议（选择器和密码框都在）。
    private var editsPrivateKeySSH: Bool {
        guard let editingLine, editingLine.type == lineType else { return false }
        return TVLineTraits.sshUsesPrivateKey(editingLine, credentials: openedSecrets)
    }

    /// 一份引用还在、钥匙串里却已经没有值的凭据（凭据重置、钥匙串条目丢失之后），打开表单时它的框是空的。
    /// 框一直空着，保存时共享合并会保留引用，共享校验要求重新填写；可以不填的凭据还能选「不再使用」。
    private struct LostSecret {
        let ref: String
        /// 叫法，用在「保存后不再使用之前的\(label)」里。
        let label: String
        /// 对应输入框现在的内容；填了值就以新值为准，不再显示说明。
        let fieldText: String
        /// 共享校验允许这份凭据不填，才提供「不再使用」；必填的只能重新填写。
        let canGiveUp: Bool
        /// 不再使用它之后会怎样（接在说明后面）。
        var giveUpEffect: String? = nil
        /// 代替通用说明的话（SSH：电视上认不出它原来用的是密码还是私钥）。
        var explanation: String? = nil
        /// 主凭据丢的是 UUID（显示在 UUID 框下方），否则是密码（显示在密码框下方）。
        var inUUIDField = false

        var isShown: Bool {
            fieldText.tvTrimmed.isEmpty
        }
    }

    /// `ref` 是原线路上的引用、打开（或载入）时和现在钥匙串里都没有它的值、表单仍是原协议时返回它。
    /// 换了协议的话旧协议的凭据保存时本来就会清掉，不需要说明。编辑期间值又回到钥匙串里的（例如刷新写回），
    /// 不再算丢失：「已没有」「不再使用」都不显示，保存时也保留它（共享的 `clearedReferencesForMerge`），与 iOS 一致。
    private func lostSecretRef(_ ref: String?) -> String? {
        guard let editingLine, editingLine.type == lineType, isTypeEditable,
              let ref = ref?.tvTrimmed.tvNilIfEmpty, openedSecrets[ref] == nil,
              (store.credentials[ref] ?? "").isEmpty else {
            return nil
        }
        return ref
    }

    /// 主凭据（`credential_ref`）丢失：它对应哪个输入框、叫什么、能不能不填（与共享校验同一口径：
    /// Shadowsocks（加密方式 none 除外）、Trojan、AnyTLS 的密码与 VLESS / VMess / 只有 UUID 的 TUIC 的 UUID 必填）。
    private var lostMainSecret: LostSecret? {
        guard let editingLine, let ref = lostSecretRef(editingLine.credentialRef) else {
            return nil
        }
        let hasPlainUUID = !(editingLine.uuid ?? "").tvTrimmed.isEmpty
        switch lineType {
        case XDialConstants.lineTypeVLESS, XDialConstants.lineTypeVMess:
            // 线路上还有明文 UUID 时 UUID 框照常显示它，保存时由它补上凭据，不用说明。
            return hasPlainUUID ? nil : LostSecret(ref: ref, label: "UUID", fieldText: uuid, canGiveUp: false, inUUIDField: true)
        case XDialConstants.lineTypeTUIC:
            // 「UUID 明文 + 密码」丢的是密码（可选）；只有 UUID 的线路丢的就是 UUID 本身（必填）。
            return hasPlainUUID
                ? LostSecret(ref: ref, label: "密码", fieldText: secret, canGiveUp: true,
                             giveUpEffect: "这条线路改为只用 UUID 认证")
                : LostSecret(ref: ref, label: "UUID", fieldText: uuid, canGiveUp: false, inUUIDField: true)
        case XDialConstants.lineTypeShadowsocks:
            return LostSecret(ref: ref, label: "密码", fieldText: secret, canGiveUp: ssMethod == "none")
        case XDialConstants.lineTypeTrojan, XDialConstants.lineTypeAnyTLS:
            return LostSecret(ref: ref, label: "密码", fieldText: secret, canGiveUp: false)
        case XDialConstants.lineTypeSSH:
            // 附加参数里写明了私钥的线路不显示密码框（见 `editsPrivateKeySSH`），丢失的问题列在保存按钮旁。
            guard !editsPrivateKeySSH else { return nil }
            // 判断「用私钥」靠的正是丢掉的那份值，电视上认不出它原来用的是密码还是私钥，两种情况都说清楚。
            return LostSecret(
                ref: ref,
                label: "密码或私钥",
                fieldText: secret,
                canGiveUp: true,
                explanation: sshLostCredentialText
            )
        default:
            // Hysteria2、SOCKS5、HTTP、OpenConnect 的密码都可以不填。
            return LostSecret(ref: ref, label: "密码", fieldText: secret, canGiveUp: true)
        }
    }

    private var lostUUID: LostSecret? {
        lostMainSecret.flatMap { $0.inUUIDField ? $0 : nil }
    }

    private var lostPassword: LostSecret? {
        lostMainSecret.flatMap { $0.inUUIDField ? nil : $0 }
    }

    private var lostTailscaleAuthKey: LostSecret? {
        lostSecretRef(editingLine?.tailscale?.authKeyRef).map {
            LostSecret(ref: $0, label: "Auth Key", fieldText: tailscaleAuthKey, canGiveUp: true,
                       giveUpEffect: "连接时改为在电视上扫码登录")
        }
    }

    private var lostOpenConnectTOTP: LostSecret? {
        lostSecretRef(editingLine?.openconnect?.totpCredentialRef).map {
            LostSecret(ref: $0, label: "令牌密钥", fieldText: ocTOTPInput, canGiveUp: true,
                       giveUpEffect: editingLine?.openconnect?.tokenMode?.tvTrimmed.tvNilIfEmpty == nil
                           ? nil : "软件令牌一并关闭，不再自动填动态码")
        }
    }

    private var lostOpenConnectCookie: LostSecret? {
        lostSecretRef(editingLine?.openconnect?.cookieRef).map {
            LostSecret(ref: $0, label: "Cookie", fieldText: ocCookieInput, canGiveUp: true)
        }
    }

    /// 私钥 SSH 线路的凭据丢失后，电视上认不出它原来用私钥（依据就是丢掉的那份值），密码框照常显示；
    /// 这句话说明两种情况各该怎么办（私钥电视上填不了，写本机能做的补救）。输入框下方的说明与保存按钮旁的问题用同一句。
    private var sshLostCredentialText: String {
        let remedy = (currentLine ?? editingLine).map { XDialEditorInputs.remedy(for: $0, in: store.library, on: .tv) } ?? .deleteAndAddAgain
        return "请重新填写密码；原来用私钥登录的话，\(remedy.message)"
    }

    /// 正在编辑的线路在库里的现值；编辑期间被删掉了就是 nil（保存时会按表单内容重新创建）。
    private var currentLine: XDialLine? {
        guard let editingLine else { return nil }
        return store.library.lines.first(where: { $0.id == editingLine.id })
    }

    /// 编辑期间这条线路在别处被删掉了。
    private var isDeletedElsewhere: Bool {
        editingLine != nil && currentLine == nil
    }

    /// 各输入项当前的取值，只用来判断有没有未保存的改动。
    private var hasUnsavedChanges: Bool {
        // 已经存下（或确认放弃）、正在收起：不再拦退出键。
        guard !isClosing else { return false }
        return formInputs != shownInputs || useAsFinal != initialUseAsFinal || !clearedSecretRefs.isEmpty
    }

    /// 库里这条线路现在在表单上会显示成什么；新建或线路已被删除时为 nil。
    private var latestInputs: FormInputs? {
        guard let current = currentLine else { return nil }
        return Self.inputs(of: current, secrets: XDialEditorReload.storedSecrets(of: current, in: store.credentials))
    }

    /// 编辑期间库里这条线路在别处变了，而且变的是表单上显示的内容（逐项比较输入框会显示的值；电视上不显示
    /// WireGuard 的 Peer，不比较它们）。没改动的输入框不会自己刷新，但保存时跟随库里的现值：提示一句，
    /// 并给「载入最新值」。自己保存成功、表单正在收起时不算（库里刚存下的就是这张表单的内容）。
    /// 私钥登录的 SSH 线路：私钥不显示在表单上，它从钥匙串里丢了不会让哪个输入框的值变，但同样算更新——
    /// 否则表单一直锁在「私钥 SSH」、密码框不出现，用户没有路可走。载入后按「凭据丢失」处理（密码框 + 说明，
    /// 和刚打开一条丢了凭据的线路一样），不当成认证方式改了：共享的 `sshUsesPrivateKeyIfKnown` 对丢失的值给 nil。
    private var isUpdatedElsewhere: Bool {
        guard !isClosing, let latest = latestInputs else { return false }
        return latest != shownInputs || sshKeyLostSinceFilled
    }

    /// 私钥登录的 SSH 线路，表单填入时（打开或上次「载入最新值」）私钥还在、现在从钥匙串里丢了：表单仍锁在私钥方式、
    /// 没有密码框。点「载入最新值」后按凭据丢失处理，可以改填密码（见 `isUpdatedElsewhere`）。
    private var sshKeyLostSinceFilled: Bool {
        guard editsPrivateKeySSH, let current = currentLine, let editingLine else { return false }
        let keyWhenFilled = XDialEditorReload.sshUsesPrivateKeyIfKnown(editingLine, secrets: openedSecrets)
        let keyNow = XDialEditorReload.sshUsesPrivateKeyIfKnown(
            current, secrets: XDialEditorReload.storedSecrets(of: current, in: store.credentials)
        )
        return keyWhenFilled == true && keyNow == nil
    }

    /// 私钥中途丢失、还没点「载入最新值」就保存时，凭据那条问题的说法：先说载入后可以改填密码（电视上就能做到），
    /// 再说继续用私钥的话本机能做的补救。
    private var sshKeyLostReloadText: String {
        let remedy = (currentLine ?? editingLine).map { XDialEditorInputs.remedy(for: $0, in: store.library, on: .tv) } ?? .deleteAndAddAgain
        return "私钥已丢失，点「载入最新值」后可以改用密码登录；要继续用私钥，\(remedy.message)"
    }

    /// 「载入最新值」（规则三端一致，见共享的 `XDialEditorReload`）：没改动的输入框换成库里的现值，改过的保留；
    /// 起点换成现在的线路和凭据，相当于此刻重新打开表单再把改过的输入填回去，保存时只写这些改动。
    /// 协议跟着库里变了（或 SSH 认证方式变了）的话，那是别处的改动、不是用户换协议：凭据框一律取库里的新值，
    /// 用户为旧协议填的不带过去（改过的话在表单顶部给出共享层的提示）。用户在本页自己换过协议的，协议和为它
    /// 填写的凭据都保留，不套用这条（否则会出现界面是 SOCKS、框里却是 Shadowsocks 密码）。
    private func loadLatest() {
        guard let current = currentLine else { return }
        let latestSecrets = XDialEditorReload.storedSecrets(of: current, in: store.credentials)
        let latest = Self.inputs(of: current, secrets: latestSecrets)
        let userSwitchedProtocol = formInputs.lineType != shownInputs.lineType
        let outcome = XDialEditorReload.credentialOutcomeOfReload(
            base: editingLine,
            baseSecrets: openedSecrets,
            latest: current,
            latestSecrets: latestSecrets,
            credentialsWereEdited: formInputs.credentialsDiffer(from: shownInputs) || !clearedSecretRefs.isEmpty
        )
        // 凭据框跟随库里的值：只在协议跟着库里走（用户没换过）时。
        let credentialsFollowLibrary = outcome.credentialsFollowLibrary && !userSwitchedProtocol
        var form = formInputs.refreshingUntouched(shown: shownInputs, latest: latest)
        if credentialsFollowLibrary {
            form = form.withCredentials(of: latest)
        } else if userSwitchedProtocol && outcome.credentialsFollowLibrary {
            // 用户换了协议、库里也换了协议（或 SSH 认证方式）：库里那份凭据属于另一种协议，一个也不拿过来，
            // 框里保持用户为自己选的协议填写（或换协议时带过去）的内容。
            form = form.withCredentials(of: formInputs)
        }
        reloadNotice = credentialsFollowLibrary ? outcome.notice : nil
        editingLine = current
        openedSecrets = latestSecrets
        shownInputs = latest
        // 「不再使用」只留给现在仍然丢失、线路也还引用着的凭据（刷新后取回了的就不再放弃它）。
        clearedSecretRefs = credentialsFollowLibrary
            ? []
            : XDialEditorReload.clearedReferencesAfterReload(cleared: clearedSecretRefs, line: current, secrets: latestSecrets)
        if form.lineType != lineType {
            // 协议是跟着库里的现值换的，输入框已按现值填好：不再走「用户换协议」那套清空与预填。
            isLoadingLatest = true
            tlsInputsFamily = TVLineTraits.tlsFamily(form.lineType)
        }
        name = form.name
        lineType = form.lineType
        server = form.server
        portText = form.portText
        username = form.username
        uuid = form.uuid
        secret = form.secret
        tailscaleAuthKey = form.tailscaleAuthKey
        ocCookieInput = form.ocCookieInput
        ocTOTPInput = form.ocTOTPInput
        ssMethod = form.ssMethod
        tlsEnabled = form.tlsEnabled
        tlsServerName = form.tlsServerName
        tlsInsecure = form.tlsInsecure
        tailscaleHostname = form.tailscaleHostname
        tailscaleControlURL = form.tailscaleControlURL
        tailscaleAcceptRoutes = form.tailscaleAcceptRoutes
    }

    /// 保存时线路的起点：协议没换就是原线路；换了协议是从原线路带过来的部分（`TVLineTraits.carriedLine`）；
    /// 新建时没有。
    private var startingLine: XDialLine? {
        guard let editingLine else { return nil }
        return editingLine.type == lineType ? editingLine : TVLineTraits.carriedLine(from: editingLine, to: lineType)
    }

    /// 正在编辑的 Hysteria2 线路的端口跳跃（导入时带来的，电视上不改，保存时原样保留、跟随库里现值）。
    /// 启用时端口栏照常可改，但连接只用跳跃端口：在端口栏下方说明。
    private var portHopping: XDialPortHopping? {
        guard lineType == XDialConstants.lineTypeHysteria2, let base = currentLine ?? editingLine,
              base.type == lineType else {
            return nil
        }
        return base.hysteria2PortHopping
    }

    private var hasReality: Bool {
        startingLine?.tls?.reality?.enabled == true
    }

    /// 换了协议后保存会清掉的原有设置，写进「协议与名称」脚注，不让清理悄悄发生（与 iOS、macOS 一致）。
    private var droppedSettingsNote: String? {
        guard let editingLine, editingLine.type != lineType else { return nil }
        var notes: [String] = []
        let dropped = TVLineTraits.droppedSettings(from: editingLine, to: lineType)
        if !dropped.isEmpty {
            notes.append("换成\(XDialConstants.lineTypeDisplayName(lineType))后，这条线路原有的 \(dropped.joined(separator: "、")) 设置不再适用，保存后会清除。")
        }
        // `extra` 会原样并进引擎配置，只有前置代理与协议无关。叫法用共享的中文名，不露引擎的英文键名。
        let extraNames = editingLine.extraDisplayNames()
        if !extraNames.isEmpty {
            notes.append("原协议的附加参数（\(extraNames.joined(separator: "、"))）不适用于新协议，保存后会清除。")
        }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }

    private var effectiveTLSMode: TVLineTLSMode {
        let mode = TVLineTraits.tlsMode(for: lineType)
        // Reality 开着时编译器必然启用 TLS，开关没有意义。
        if mode == .optional && hasReality {
            return .forced
        }
        return mode
    }

    /// 密码能不能不填（不能不填的，占位文字空着），照共享校验规则：Trojan、AnyTLS 与 Shadowsocks（加密方式 none 除外）
    /// 必须有密码；Hysteria2、TUIC、SOCKS5、HTTP、SSH、OpenConnect 的密码都可以不填。填错了由共享校验说怎么改。
    private var passwordIsOptional: Bool {
        switch lineType {
        case XDialConstants.lineTypeShadowsocks:
            return ssMethod == "none"
        case XDialConstants.lineTypeTrojan, XDialConstants.lineTypeAnyTLS:
            return false
        default:
            return true
        }
    }

    // MARK: Problems

    /// 表单上有输入框（或选择项）对应的问题字段，问题直接标在那一项下方。不在其中的（REALITY、传输层、
    /// WireGuard 参数、私钥……）电视端改不了，列在保存按钮旁，并写本机能做的补救（`saveAreaRemedy`）。
    /// 清单在共享层（`XDialEditorInputs.tvLineFields`），与「哪台设备能改」的判断同一份。
    private var editableProblemFields: Set<XDialEditorProblem.Field> {
        XDialEditorInputs.tvLineFields(forType: lineType, sshUsesPrivateKey: editsPrivateKeySSH)
    }

    /// 已经点过保存时，当前输入要保存的内容（问题随输入实时更新）；还没点过保存时为 nil。
    private var shownSave: LineSave? {
        // 已经存下、正在收起：库里已有这条线路，不再校验（免得闪出「名称重复」之类的问题）。
        guard showsProblems, !isClosing else { return nil }
        return makeSave()
    }

    /// 这次保存要写什么。
    /// - 新建：表单拼出的线路和全部凭据。
    /// - 编辑：交给共享的三方合并 `XDialEditorMerge.lineUpdate`——用户在表单上改过的字段和凭据写到库里这条线路的
    ///   现值上；没改过的字段跟随库里（编辑期间别处改过的不会被打开时的旧值盖掉）；没动过的凭据框不写不删
    ///  （钥匙串里已经没有值、显示为空、仍为空的也一样，引用保留）；把显示过值的凭据框清空 = 删除这份凭据；
    ///   换了协议时只属于旧协议的字段和凭据一并清掉。钥匙串里已经没有值的凭据，用户点了「不再使用」的
    ///  （`clearedSecretRefs`）作为 `clearedReferences` 交给合并：这条线路不再引用它；同一栏又填了新值时以新值为准。
    /// - 编辑期间线路在别处被删掉了：另存为一条新的手动线路（三端统一，共享的 `XDialEditorMerge.lineCopy`）：
    ///   按名称推导一个没被占用的新 ID，用自己的引用名并复制凭据值（表单里的值优先，其次是打开时读到的值），
    ///   脱离原来的来源。不沿用原 ID 和原引用名：原引用若与别的线路共用，写回旧值会盖掉别人的密码。
    ///   打开时就已丢失、没动过也没选「不再使用」的凭据，副本保留它（新引用名、没有值），校验要求重填。
    private func makeSave() -> LineSave {
        let cleared = clearedSecretRefs
        guard let original = editingLine else {
            let draft = makeDraft(base: nil, cleared: [])
            return LineSave(
                edit: XDialLineEdit(line: draft.line, credentials: draft.secrets, isNew: true),
                inputProblems: draft.inputProblems
            )
        }
        let draft = makeDraft(base: original, cleared: cleared)
        guard let current = currentLine else {
            let newID = store.library.uniqueID(basedOn: draft.line.name, kind: .line)
            // 传入配置库：新线路的引用名会避开库里别的线路已经在用的名字，不会盖掉它们的密码。
            // 传入打开时的线路和「不再使用」的引用：打开时值已丢失、框没动、没选「不再使用」的凭据，
            // 副本照样挂上（新引用名、不写值），由共享校验要求重填，不会被悄悄去掉（与 `lineUpdate` 一致）。
            let edit = XDialEditorMerge.lineCopy(
                draft.line,
                editedSecrets: draft.secrets,
                fallbackSecrets: openedSecrets,
                newID: newID,
                in: store.library,
                original: original,
                clearedReferences: cleared
            )
            return LineSave(edit: edit, inputProblems: draft.inputProblems)
        }
        // 库里的类型（或 SSH 认证方式）在别处变了而用户没改类型：把用户的改动拼到另一种协议上会得到一条类型和
        // 内容对不上的线路（例如带着用户服务器的 SOCKS 线路配 Trojan 的密码），不合并，拦下并请用户先「载入最新值」。
        // 用户自己也改了类型的以用户为准；线路已被删除的走上面的另存。规则在共享层，三端一致。
        // 电视上没有 SSH 登录方式的选项（密码框里粘进私钥也会被拦下），表单的登录方式就是起点的：传 nil。
        let typeChanged = XDialEditorReload.typeChangedElsewhere(
            original: original,
            openedSecrets: openedSecrets,
            current: current,
            currentSecrets: XDialEditorReload.storedSecrets(of: current, in: store.credentials),
            edited: draft.line,
            editedUsesSSHPrivateKey: nil
        )
        // 编辑期间从钥匙串里丢了值的凭据：框里还显示着旧值，按「重新输入」写回（表单显示什么就存什么）；
        // 点过「不再使用」、又被刷新写回了的凭据不再放弃。两条规则都在共享层（`XDialEditorReload`）。
        var edit = XDialEditorMerge.lineUpdate(
            original: original,
            openedSecrets: XDialEditorReload.storedSecretsForMerge(
                opened: openedSecrets, currentLine: current, credentials: store.credentials
            ),
            edited: draft.line,
            editedSecrets: draft.secrets,
            current: current,
            clearedReferences: XDialEditorReload.clearedReferencesForMerge(
                cleared: cleared, currentLine: current, credentials: store.credentials
            )
        )
        // 来源已被删除、线路还在的，电视上当手动线路编辑（`tvTreatsAsManual`），存成手动线路：去掉指向已不存在来源的
        // 来源 ID（整库校验会以「引用了不存在的来源」拒绝整个配置库）。来源还在的（编辑期间又导入回来了）照旧保留。
        if edit.line.sourceID != nil, tvTreatsAsManual(edit.line, in: store.library) {
            edit.line.sourceID = nil
        }
        return LineSave(
            edit: edit,
            inputProblems: (typeChanged.map { [$0] } ?? []) + draft.inputProblems,
            typeChangedElsewhere: typeChanged
        )
    }

    /// 这次保存会遇到的全部问题：输入层面的在前，其余全部来自共享校验（对合并后真正要存的线路和凭据），规则三端一致。
    private func problems(for save: LineSave) -> [XDialEditorProblem] {
        let shared = XDialEditorValidation.problems(
            for: save.edit.line,
            credentials: save.edit.effectiveCredentials(over: store.credentials),
            in: store.library,
            isNew: save.edit.isNew
        )
        // 端口栏已经报了「不是数字」，共享层对同一栏的「请填写端口」就不再重复。
        let reportedFields = Set(save.inputProblems.map(\.field))
        let remaining = shared.filter { !reportedFields.contains($0.field) }
        return save.inputProblems + tvAdaptedProblems(remaining).map(adaptedForTV)
    }

    /// SSH 密码框里粘进了私钥：共享层照常拦下（单行输入保不住私钥的换行），但它给的办法是「切到私钥方式」，
    /// 电视端没有这个方式，换成电视上做得到的说法。拦不拦仍由共享层决定。
    private func adaptedForTV(_ problem: XDialEditorProblem) -> XDialEditorProblem {
        // 私钥 SSH 编辑期间私钥丢了、还没「载入最新值」：共享层说「请重新填写」，但表单锁在私钥方式、没有密码框。
        if problem.field == .secret,
           lineType == XDialConstants.lineTypeSSH,
           sshKeyLostSinceFilled,
           problem.isLostSecret {
            return XDialEditorProblem(.secret, sshKeyLostReloadText, isLostSecret: true)
        }
        // SSH 凭据丢失：共享层说「请重新填写密码或私钥」，电视上填不了私钥，换成两种情况各自的办法。
        if problem.field == .secret,
           lineType == XDialConstants.lineTypeSSH,
           let lost = lostMainSecret, lost.isShown, !clearedSecretRefs.contains(lost.ref),
           problem.isLostSecret {
            return XDialEditorProblem(.secret, sshLostCredentialText, isLostSecret: true)
        }
        if problem.field == .secret,
           lineType == XDialConstants.lineTypeSSH,
           !editsPrivateKeySSH,
           XDialEditorValidation.looksLikeSSHPrivateKey(secret) {
            return XDialEditorProblem(
                .secret,
                "SSH 密码框里填的是一段私钥：电视端不能填写私钥，单行输入也保不住私钥的换行。请改填密码；要用私钥登录，可以用「远程订阅链接」导入带私钥的 SSH 线路（Clash 或 Surge 配置）。"
            )
        }
        return problem
    }

    /// 电视端没有输入框的那些问题（REALITY、uTLS 指纹、混淆密码、Peer 的预共享密钥、插件、前置代理……）本机能做什么：
    /// 是否有输入框由共享的 `XDialEditorInputs.place` 判断，补救用共享的 `XDialEditorInputs.remedy`。三台设备的配置库
    /// 互不同步，不指去别的设备。电视上能编辑的都是手动添加的线路，补救就是「删除这条线路后重新添加或导入」。
    /// 新建的线路还没存过，没有这类补救可说（问题照常列出）。
    /// 保存按钮旁「本机能做什么」那一行：只看表单上没有输入项的问题。「请先载入最新值」（协议在别处变了）和私钥中途
    /// 丢失（载入后能改填密码，那条问题里已写了补救）在电视上就能处理，不算。
    private func saveAreaRemedy(for problems: [XDialEditorProblem], reloadFirst: XDialEditorProblem?) -> String? {
        let editableFields = editableProblemFields
        return elsewhereRemedy(for: problems.filter { problem in
            !editableFields.contains(problem.field) && problem != reloadFirst
                && !(problem.field == .secret && problem.message == sshKeyLostReloadText)
        })
    }

    private func elsewhereRemedy(for problems: [XDialEditorProblem]) -> String? {
        switch XDialEditorInputs.place(for: problems, lineType: lineType, on: .tv, sshUsesPrivateKey: editsPrivateKeySSH) {
        case .thisDevice:
            return nil
        case .notOnThisDevice:
            guard let line = currentLine ?? editingLine else { return nil }
            let remedy = XDialEditorInputs.remedy(for: line, in: store.library, on: .tv)
            // 全是「密码丢了」（`isLostSecret`）时，刷新 / 重新导入确实能取回，说得具体些；夹着别的问题就只说办法。
            return problems.allSatisfy(\.isLostSecret) ? remedy.credentialMessage : remedy.message
        }
    }

    // MARK: Body

    var body: some View {
        let save = shownSave
        let problems = save.map { self.problems(for: $0) } ?? []
        // 「请先载入最新值」在电视上就能做到（横幅里的按钮），不算「本机改不了」。
        let reloadFirst = save?.typeChangedElsewhere
        // 整页推入根层的导航栈（见 `TVRootView.mainTabs`），这里不再套 NavigationStack。
        return Group {
            ScrollViewReader { proxy in
                Form {
                    if isClosing {
                        // 已保存、正在收起：不再显示「已在别处删除 / 更新」。
                    } else if isDeletedElsewhere {
                        Section {
                            Label("这条线路已被删除，保存会另存为新线路", systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(XDialTheme.connecting)
                        }
                    } else if isUpdatedElsewhere {
                        // 没改动的项保存时跟随最新值；「载入最新值」把它们显示出来，改过的保留。
                        Section {
                            Label("已在别处更新", systemImage: "arrow.triangle.2.circlepath")
                                .font(.callout)
                                .foregroundStyle(XDialTheme.connecting)
                            Button("载入最新值") {
                                loadLatest()
                            }
                        }
                    }
                    if let reloadNotice, !isClosing {
                        Section {
                            TVFormFeedbackRow(message: reloadNotice, style: .note)
                        }
                    }
                    Section {
                        if isTypeEditable && !editsPrivateKeySSH {
                            TVOptionPickerRow(
                                title: "协议",
                                options: TVLineTraits.editableTypes.map { ($0, XDialConstants.lineTypeDisplayName($0)) },
                                selection: $lineType
                            )
                        } else {
                            LabeledContent("协议", value: XDialConstants.lineTypeDisplayName(lineType))
                            if editsPrivateKeySSH {
                                Text("私钥登录，电视上不能改协议")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("电视上只能改名称")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                if let line = currentLine ?? editingLine {
                                    Text(XDialEditorInputs.remedy(for: line, in: store.library, on: .tv).message)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        TVLabeledField("名称", text: $name)
                        tvProblemRows(problems, fields: [.name, .objectID, .type])
                        // 换协议的后果只在刚换了协议、而且真有东西被清掉时说。
                        if let secretClearedNotice {
                            TVFormFeedbackRow(message: secretClearedNotice, style: .note)
                        }
                        if let dropped = droppedSettingsNote {
                            TVFormFeedbackRow(message: dropped, style: .note)
                        }
                    } header: {
                        Text("协议与名称")
                    }

                    // 电视上不提供编辑的参数（传输层、REALITY、插件……）保存时原样保留，不用为此说什么。
                    if isTypeEditable {
                        if isTailscale {
                            tailscaleSection(problems)
                        } else {
                            serverSection(problems)
                            tlsSection
                        }
                    }

                    fallbackSection

                    // 「保存」只在表单末尾：填完最后一项往下按就到。顶栏不放按钮，返回键就是取消。
                    // 没存成的原因全部列在它正上方（各输入项下方也标着）。
                    Section {
                        if !problems.isEmpty {
                            ForEach(problems) { problem in
                                TVFormFeedbackRow(message: problem.message)
                            }
                            if let remedy = saveAreaRemedy(for: problems, reloadFirst: reloadFirst) {
                                TVFormFeedbackRow(message: remedy, style: .note)
                            }
                        }
                        if let errorMessage {
                            TVFormFeedbackRow(message: tvAdaptedCoreErrorText(errorMessage, library: store.library))
                        }
                        Button("保存") {
                            attemptSave(scrollingWith: proxy)
                        }
                        .disabled(isClosing)
                        .focused($focusedControl, equals: .bottomSave)
                        .id(Self.saveRowID)
                    }

                    // 手动线路没有别的删除入口：放在编辑页最底下。
                    if let editingLine, !isDeletedElsewhere {
                        Section {
                            Button(role: .destructive) {
                                let impact = store.lineDeletionImpact(lineID: editingLine.id)
                                deletionTitle = impact.confirmationTitle
                                deletionImpact = impact
                            } label: {
                                TVDestructiveRowLabel(title: "删除线路")
                            }
                            .disabled(isClosing)
                        }
                    }
                }
                .navigationTitle(editingLine != nil ? "编辑线路" : (isTailscale ? "添加 Tailscale" : "添加线路"))
                .onChange(of: lineType) { previousType, nextType in
                    if isLoadingLatest {
                        isLoadingLatest = false
                        secretClearedNotice = nil
                        return
                    }
                    // 用户自己换了协议：上一次「载入最新值」留下的「协议已在别处改为…」说的是之前的协议，收掉。
                    reloadNotice = nil
                    handleTypeChange(from: previousType, to: nextType)
                }
                .tvInterceptsExit(when: hasUnsavedChanges) { showDiscardConfirm = true }
            }
        }
        .tvDiscardChangesAlert(isPresented: $showDiscardConfirm) {
            close()
        }
        .alert(
            deletionImpact?.confirmationTitle ?? deletionTitle,
            isPresented: Binding(
                get: { deletionImpact != nil },
                set: { if !$0 { deletionImpact = nil } }
            ),
            presenting: deletionImpact
        ) { impact in
            if impact.isBlocked {
                // 线路没有强制删除：只能先在引用它的地方改用别的出口。
                Button("好", role: .cancel) {}
            } else {
                Button("删除", role: .destructive) {
                    deleteLine()
                }
                Button("取消", role: .cancel) {}
            }
        } message: { impact in
            if let message = impact.confirmationMessage {
                Text(message)
            }
        }
    }


    /// 删掉正在编辑的这条线路（连同它的凭据），随后收起编辑页。删除失败时原因写在「保存」上方。
    private func deleteLine() {
        guard !isClosing, let editingLine else { return }
        errorMessage = nil
        // 先进入「正在收起」：库里没了这条线路之后，页面不再显示「已被删除，保存会另存为新线路」。
        isClosing = true
        do {
            try store.deleteLine(id: editingLine.id)
        } catch {
            isClosing = false
            // 线路没有强制删除；被引用时错误信息里已写明是谁在用。
            errorMessage = SystemErrorText.describe(error)
            return
        }
        close()
    }

    /// 收起表单。从这一刻起保存与取消都不再响应（关闭动画期间连按不会再存一次），也不再显示「已在别处更新」。
    private func close() {
        isClosing = true
        dismiss()
    }

    /// 保存；没存成时把屏幕滚到表单末尾的问题列表处，并把焦点移到它正下方的保存按钮上。
    private func attemptSave(scrollingWith proxy: ScrollViewProxy) {
        guard !saveLine() else { return }
        withAnimation {
            proxy.scrollTo(Self.saveRowID, anchor: .bottom)
        }
        Task { @MainActor in
            // 等那一行滚进屏幕、真正摆出来之后，焦点才移得过去。
            try? await Task.sleep(for: .milliseconds(250))
            focusedControl = .bottomSave
        }
    }

    /// 凭据框下方：钥匙串里已没有它之前保存的值、框也还空着时说明情况；可以不填的凭据再给一个「不再使用」
    ///（保存时这条线路不再引用它），点过之后可以撤销。框里填了新值就不显示，以新值为准。
    /// 点过保存之后说明改用错误样式：这时它就是挡住保存的那个问题（同一件事不在下方重复列）。
    @ViewBuilder
    private func lostSecretRows(_ lost: LostSecret?) -> some View {
        if let lost, lost.isShown {
            if clearedSecretRefs.contains(lost.ref) {
                TVFormFeedbackRow(
                    message: "保存后不再使用之前的\(lost.label)" + (lost.giveUpEffect.map { "，\($0)" } ?? ""),
                    style: .note
                )
                Button("撤销") {
                    clearedSecretRefs.remove(lost.ref)
                }
            } else {
                // 和 Mac 同一个标记：紧挨着输入框，不再说是哪个凭据（表单末尾的问题清单里是共享的整句）。
                TVFormFeedbackRow(
                    message: lost.explanation ?? "需重新填写",
                    style: showsProblems ? .error : .note,
                    systemImage: lost.explanation == nil ? "key.slash" : nil
                )
                if lost.canGiveUp {
                    Button("不再使用") {
                        clearedSecretRefs.insert(lost.ref)
                    }
                }
            }
        }
    }

    /// 某个凭据框下方要列的共享校验问题：`lost` 的说明正显示着时，共享层「请重新填写…」那条（`isLostSecret`，
    /// 含 SSH 换过说法的那句）说的是同一件事，不再重复（表单末尾的问题清单照常列全）。
    private func fieldProblems(_ problems: [XDialEditorProblem], lost: LostSecret?) -> [XDialEditorProblem] {
        guard let lost, lost.isShown, !clearedSecretRefs.contains(lost.ref) else {
            return problems
        }
        return problems.filter { !$0.isLostSecret || $0.message == sshKeyLostReloadText }
    }

    private func tailscaleSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("Tailscale 配置") {
            TVLabeledField("设备主机名", text: $tailscaleHostname, prompt: "可选")
                .autocorrectionDisabled()
            TVLabeledField("Control URL", text: $tailscaleControlURL, prompt: "可选", keyboard: .URL)
                .autocorrectionDisabled()
            tvProblemRows(problems, fields: [.tailscaleControlURL])
            TVLabeledField("Auth Key", text: $tailscaleAuthKey, prompt: "可选", isSecure: true)
            lostSecretRows(lostTailscaleAuthKey)
            tvProblemRows(fieldProblems(problems, lost: lostTailscaleAuthKey), fields: [.tailscaleAuthKey])
            Toggle("接受子网路由", isOn: $tailscaleAcceptRoutes)
        }
    }

    private func serverSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("服务器与认证") {
            TVLabeledField(isOpenConnect ? "网关地址" : "服务器", text: $server)
                .autocorrectionDisabled()
                .onSubmit { splitPortOutOfServer() }
            if let note = serverSplitNote, note.server == server {
                TVFormFeedbackRow(message: note.text, style: .note)
            }
            tvProblemRows(problems, fields: [.server])
            TVLabeledField("端口", text: $portText, prompt: isOpenConnect ? "默认 443" : "", keyboard: .numberPad)
            if let hopping = portHopping {
                TVFormFeedbackRow(message: hopping.summary, style: .note)
            }
            tvProblemRows(problems, fields: [.port])

            if lineType == XDialConstants.lineTypeShadowsocks {
                // 可选的加密方式就是共享层认的那张表（引擎支持的全部）。
                TVOptionPickerRow(
                    title: "加密方式",
                    options: ((XDialEditorValidation.shadowsocksMethods.contains(ssMethod) ? [] : [ssMethod])
                        + XDialEditorValidation.shadowsocksMethods).map { ($0, $0) },
                    selection: $ssMethod
                )
                tvProblemRows(problems, fields: [.method])
            }

            if TVLineTraits.usesUsername(lineType) {
                TVLabeledField("用户名", text: $username, prompt: "可选")
                    .autocorrectionDisabled()
            }

            if TVLineTraits.usesUUID(lineType) {
                TVLabeledField("UUID", text: $uuid)
                    .autocorrectionDisabled()
                lostSecretRows(lostUUID)
                tvProblemRows(fieldProblems(problems, lost: lostUUID), fields: [.uuid])
            }

            // 用私钥登录的 SSH 线路不给密码框：它的凭据电视端不动。
            if TVLineTraits.usesPassword(lineType) && !editsPrivateKeySSH {
                TVLabeledField("密码", text: $secret, prompt: passwordIsOptional ? "可选" : "", isSecure: true)
                lostSecretRows(lostPassword)
                tvProblemRows(fieldProblems(problems, lost: lostPassword), fields: [.secret])
            }

            if isOpenConnect {
                TVLabeledField("令牌密钥", text: $ocTOTPInput, prompt: "可选", isSecure: true)
                    .autocorrectionDisabled()
                lostSecretRows(lostOpenConnectTOTP)
                tvProblemRows(fieldProblems(problems, lost: lostOpenConnectTOTP), fields: [.openConnectToken])
                TVLabeledField("Cookie", text: $ocCookieInput, prompt: "可选", isSecure: true)
                    .autocorrectionDisabled()
                lostSecretRows(lostOpenConnectCookie)
                tvProblemRows(fieldProblems(problems, lost: lostOpenConnectCookie), fields: [.openConnectCookie])
            }
        }
    }

    @ViewBuilder
    private var tlsSection: some View {
        switch effectiveTLSMode {
        case .none:
            EmptyView()
        case .optional:
            Section("TLS") {
                Toggle("启用 TLS", isOn: $tlsEnabled)
                if tlsEnabled {
                    tlsDetailFields
                }
            }
        case .forced:
            // 这类协议（或开着 REALITY）TLS 总是开启，没有开关，只写一行状态。
            Section("TLS") {
                LabeledContent("TLS", value: "已开启")
                tlsDetailFields
            }
        case .openConnect:
            Section("网关证书") {
                Toggle("跳过证书校验", isOn: $tlsInsecure)
                sniField
            }
        }
    }

    @ViewBuilder
    private var tlsDetailFields: some View {
        sniField
        Toggle("跳过证书校验", isOn: $tlsInsecure)
    }

    private var sniField: some View {
        TVLabeledField("SNI", text: $tlsServerName, prompt: "可选")
            .autocorrectionDisabled()
    }

    /// 正在编辑的线路现在能不能当出口（共享层 `exitAvailability`，如「已停用」）；新线路总是可以。
    private var fallbackUnavailableReason: String? {
        guard let editingLine else { return nil }
        return store.library.exitAvailability(forTargetID: editingLine.id).reason
    }

    /// 开关显示的值。编辑已有线路、开关还没拨过时跟随选中场景的现值（编辑期间别处换过兜底出口，这里如实显示，
    /// 保存时也不去动它）；拨过之后是用户选的值。新建时就是 `useAsFinal`（默认值或用户选的）。
    private var effectiveUseAsFinal: Bool {
        guard let editingLine, !useAsFinalTouched else { return useAsFinal }
        return store.activeScenario?.finalLineID == editingLine.id
    }

    /// 这个开关改的是「当前选中的场景」，标题写出场景名；它和隧道在跑的场景不一样时，保存后顶部会提示改动尚未生效。
    /// 开关本身说清了作用，只在不能设的时候说一句原因。
    private var fallbackSection: some View {
        let scenarioName = store.activeScenario?.name ?? "未选择场景"
        return Section {
            Toggle("设为「\(scenarioName)」的兜底出口", isOn: Binding(
                get: { effectiveUseAsFinal },
                set: { next in
                    useAsFinal = next
                    useAsFinalTouched = true
                }
            ))
            // 不能当出口的线路（已停用）不让打开；已经是兜底出口的照常可以关掉。
            .disabled(fallbackUnavailableReason != nil && !effectiveUseAsFinal)
            if let reason = fallbackUnavailableReason {
                Text("\(reason)，不能设为兜底出口")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func handleTypeChange(from previousType: String, to nextType: String) {
        // TLS 输入（与 iOS 同一口径）：换到另一种 TLS（代理 TLS ↔ OpenConnect 网关证书）时，
        // 显示已保存线路里同一种的设置，没有就从空白开始，不把上一种的 SNI 带过去。
        let nextFamily = TVLineTraits.tlsFamily(nextType)
        let familyChanged = nextFamily != .none && nextFamily != tlsInputsFamily
        if familyChanged {
            let storedTLS = editingLine.flatMap { TVLineTraits.tlsFamily($0.type) == nextFamily ? $0.tls : nil }
            tlsServerName = storedTLS?.serverName ?? ""
            tlsInsecure = storedTLS?.insecure ?? false
            tlsInputsFamily = nextFamily
        }
        if let base = editingLine, base.type == nextType {
            tlsEnabled = TVLineTraits.compiledTLSEnabled(base.tls)
        } else if familyChanged || editingLine == nil || TVLineTraits.tlsMode(for: nextType) == .forced {
            tlsEnabled = TVLineTraits.initialTLSEnabled(stored: editingLine, type: nextType)
        }
        // 其余情况（同属代理 TLS）开关保持原样：原线路的 TLS 设置会一起带到新协议。

        // 凭据类输入只在两种协议下含义相同时沿用（与 Mac 同一规则，共享的 `secretMeaning`）：Trojan 和
        // Shadowsocks 的密码都是代理密码，可以带过去；代理密码换成 SOCKS 的账号密码就成了另一种东西，清空，
        // 并在那一刻说一句（共享的 `secretClearedNotice`）。UUID 只在两种协议都用 UUID 时沿用。
        // 换回这条线路原本的协议时，恢复打开表单时显示的那一份（与 `loadedSecrets` 同一口径，共享合并据此认出没动过）。
        if let base = editingLine, base.type == nextType {
            let secrets = Self.storedSecrets(of: base, in: openedSecrets)
            uuid = secrets.uuid
            secret = secrets.password
            tailscaleAuthKey = secrets.tailscaleAuthKey
            ocCookieInput = secrets.cookie
            ocTOTPInput = secrets.totp
            secretClearedNotice = nil
        } else {
            let oldMeaning = XDialEditorReload.secretMeaning(ofType: previousType)
            let newMeaning = XDialEditorReload.secretMeaning(ofType: nextType)
            if oldMeaning != newMeaning {
                secretClearedNotice = secret.isEmpty ? nil : XDialEditorInputs.secretClearedNotice(old: oldMeaning, new: newMeaning)
                secret = ""
            }
            if !(TVLineTraits.usesUUID(previousType) && TVLineTraits.usesUUID(nextType)) {
                uuid = ""
            }
            // Auth Key、Cookie、令牌密钥只属于各自的协议，换走了输入框也就不在了。
            tailscaleAuthKey = ""
            ocCookieInput = ""
            ocTOTPInput = ""
        }
        // 「不再使用」只对原协议下丢失的凭据有意义；换回原协议时重新显示说明，由用户再选。
        clearedSecretRefs = []

        // 端口还是上一个协议的预填值（或空着）就跟着换成新协议的预填值；用户自己填的不动。规则在共享层。
        portText = XDialEditorValidation.portTextAfterTypeChange(portText, from: previousType, to: nextType)

        guard editingLine == nil else { return }
        if nextType == XDialConstants.lineTypeTailscale && name.tvTrimmed.isEmpty {
            name = "Tailscale"
        }
        if !useAsFinalTouched {
            useAsFinal = Self.defaultUseAsFinal(type: nextType, store: store)
        }
    }

    /// 服务器栏里写成了「主机:端口」（电视上常见：整段地址一起粘进来）：端口栏还空着、只是预填值，
    /// 或者正好是同一个端口时，把端口拆到端口栏。端口栏里另填了别的端口就不动，保存时由共享校验提示
    /// 「端口要填在端口一栏」。OpenConnect 的网关地址本来就可以带端口，不拆。
    private func splitPortOutOfServer() {
        guard !isTailscale, !isOpenConnect,
              let split = XDialEditorValidation.splitHostAndPort(server),
              let port = split.port else {
            return
        }
        let currentPort = portText.tvTrimmed
        let prefill = XDialEditorValidation.defaultPortText(forLineType: lineType)
        guard currentPort.isEmpty || currentPort == prefill || currentPort == String(port) else {
            return
        }
        server = split.host
        portText = String(port)
        serverSplitNote = (split.host, "已把端口 \(port) 移到端口一栏")
    }

    /// 保存成功（表单随即关闭）时返回 true。
    @discardableResult
    private func saveLine() -> Bool {
        // 已经存好、正在收起：连按保存不会再存一次（新建时会多建出一条同名线路）。
        guard !isClosing else { return true }
        errorMessage = nil
        showsProblems = true
        splitPortOutOfServer()
        let save = makeSave()
        // 能不能存由共享校验决定；问题已经按输入项标在表单里。
        guard problems(for: save).isEmpty else {
            return false
        }
        if editingLine != nil {
            return saveEditedLine(save.edit)
        }
        return createNewLine(save.edit)
    }

    /// 新建：交给 `store.createLine(_:credentials:)`，线路和它的全部凭据一次保存，要么全成要么全不动。
    /// ID 万一已被占用它会拒绝，绝不会覆盖已有的线路或线路组。
    private func createNewLine(_ edit: XDialLineEdit) -> Bool {
        let line = edit.line
        do {
            try store.createLine(line, credentials: edit.credentials)
            // 已经存下：此后表单只等着收起（下面改兜底出口也会触发重绘）。
            isClosing = true
        } catch let error as AppStoreError {
            if case .objectIDConflict = error {
                errorMessage = tvObjectIDConflictMessage
            } else {
                errorMessage = SystemErrorText.describe(error)
            }
            return false
        } catch {
            errorMessage = SystemErrorText.describe(error)
            return false
        }

        // 线路已经建好：兜底出口没改成也照常关闭（留在表单里再点保存会重复创建），原因进横幅槽。
        if let notice = applyRequestedFallback(lineID: line.id, lineName: line.name) {
            store.postNotice(notice)
        }
        close()
        return true
    }

    /// 编辑：`makeSave()` 合并好的线路和凭据交给 `store.upsertLine(_:credentials:)`（编辑期间被删掉的，
    /// 另存出来的新线路交给 `createLine`）。凭据怎么写、怎么删（别的线路还共用的只放手、不删值）由 store 统一处理。
    /// 兜底出口开关要求的场景改动先在「保存后的库」上过一遍共享校验，过不了就什么都不存；
    /// 线路存好之后再单独保存场景，万一那一步失败，提示里写明线路已保存、兜底出口没改成。
    private func saveEditedLine(_ edit: XDialLineEdit) -> Bool {
        var preview = store.library
        if let index = preview.lines.firstIndex(where: { $0.id == edit.line.id }) {
            preview.lines[index] = edit.line
        } else {
            preview.lines.append(edit.line)
        }
        if let change = requestedFallbackChange(in: preview, lineID: edit.line.id, lineName: edit.line.name) {
            let scenarioProblems = tvAdaptedScenarioProblems(XDialEditorValidation.problems(for: change.scenario, in: preview),
                                                              scenario: change.scenario, in: preview)
            guard scenarioProblems.isEmpty else {
                errorMessage = "没有保存：场景「\(change.scenario.name)」的兜底出口改不了。\n" + scenarioProblems.summary
                return false
            }
        }

        do {
            if edit.isNew {
                try store.createLine(edit.line, credentials: edit.credentials)
            } else {
                try store.upsertLine(edit.line, credentials: edit.credentials)
            }
            // 已经存下：此后表单只等着收起，库里刚存的这一版不算「已在别处更新」。
            isClosing = true
        } catch let error as AppStoreError {
            if case .objectIDConflict = error {
                // 另存的新 ID 刚好被占了：再点一次会重新生成。
                errorMessage = tvObjectIDConflictMessage
            } else {
                errorMessage = SystemErrorText.describe(error)
            }
            return false
        } catch {
            errorMessage = SystemErrorText.describe(error)
            return false
        }

        var notices: [String] = []
        if edit.isNew {
            notices.append("已另存为新线路")
        }
        if let notice = applyRequestedFallback(lineID: edit.line.id, lineName: edit.line.name) {
            notices.append(notice)
        }
        if !notices.isEmpty {
            store.postNotice(notices.joined(separator: "，"))
        }
        close()
        return true
    }

    /// 「设为兜底出口」开关要求的场景改动（在 `library` 上算）。编辑已有线路时只有开关被拨过才算：
    /// 没拨过就跟随场景的现值（开关本身也如实显示现值，见 `effectiveUseAsFinal`），编辑期间别处换过的
    /// 兜底出口不会被改回去。新建时按开关的值（默认值或用户选的）。
    private func requestedFallbackChange(
        in library: XDialLibrary,
        lineID: String,
        lineName: String
    ) -> (scenario: XDialScenario, notice: String)? {
        if editingLine != nil, !useAsFinalTouched {
            return nil
        }
        return fallbackChange(in: library, lineID: lineID, lineName: lineName)
    }

    /// 线路存好之后，按开关改选中场景的兜底出口（以库里场景的现值为底，只改兜底出口这一项）。
    /// 改成了返回要放进成功浮层的话；没改成时原因进横幅槽（错误），返回 nil；不需要改时也返回 nil。
    private func applyRequestedFallback(lineID: String, lineName: String) -> String? {
        guard let change = requestedFallbackChange(in: store.library, lineID: lineID, lineName: lineName) else {
            return nil
        }
        if let reason = tvAdaptedScenarioProblems(XDialEditorValidation.problems(for: change.scenario, in: store.library),
                                                  scenario: change.scenario, in: store.library).firstMessage {
            store.postError("线路已保存，「\(change.scenario.name)」的兜底出口没改成：\(reason)")
            return nil
        }
        do {
            try store.upsertScenario(change.scenario)
            return change.notice
        } catch {
            // 失败原因由 store 记入错误（横幅槽）。
            return nil
        }
    }

    /// 按「设为兜底出口」开关算出选中场景要怎么改；不需要改时返回 nil。
    private func fallbackChange(
        in library: XDialLibrary,
        lineID: String,
        lineName: String
    ) -> (scenario: XDialScenario, notice: String)? {
        guard var scenario = library.activeScenario() else {
            return nil
        }
        if useAsFinal, scenario.finalLineID != lineID {
            scenario.finalLineID = lineID
            return (scenario, "「\(scenario.name)」的兜底出口已改为「\(lineName)」")
        }
        if !useAsFinal, scenario.finalLineID == lineID {
            scenario.finalLineID = XDialConstants.lineDirect
            return (scenario, "「\(scenario.name)」的兜底出口已恢复为直连")
        }
        return nil
    }

    /// 各凭据输入框「没动过」时的取值：协议没换时是打开表单时这条线路已保存的凭据（打开表单、换回原协议时
    /// 填进去的正是它），新建或换了协议时是空的（与 `init`、`handleTypeChange` 同一口径）。
    private var loadedSecrets: StoredSecrets {
        guard let base = editingLine, base.type == lineType else {
            return StoredSecrets()
        }
        return Self.storedSecrets(of: base, in: openedSecrets)
    }

    /// 凭据输入框里要交出去的值。没动过的原样交出（连首尾空白也不去），共享合并比对打开时的值认出它没动过，
    /// 不写不删；动过的去掉首尾空白。
    private func credentialInput(_ input: String, loaded: String) -> String {
        input == loaded ? input : input.tvTrimmed
    }

    /// 文本字段要存的值：输入框和打开时显示的一样（去掉首尾空白后比较）就原样保留字段，共享合并会把它当作
    /// 「没改过」、跟随库里的现值；改过才写去掉空白后的值（空的存 nil）。
    private static func editedText(_ stored: String?, input: String) -> String? {
        let clean = input.tvTrimmed
        return clean == (stored ?? "").tvTrimmed ? stored : clean.tvNilIfEmpty
    }

    /// 把当前输入拼成「编辑后的线路」和各凭据框的值。编辑时以打开表单时的线路（`editingLine`）为底，
    /// 只改用户在表单上改过的字段，再交给 `makeSave()` 做三方合并；新建时从一条空线路开始。
    /// 这里只做「输入 → 字段」的搬运和纯输入层面的处理（去空白、端口文本转数字）；
    /// 填得对不对全部由 `problems(for:)` 里的共享校验判断。
    /// `cleared`：用户点了「不再使用」的引用名（TUIC 的凭据排布与 OpenConnect 的令牌模式要据此决定）。
    private func makeDraft(base: XDialLine?, cleared: Set<String>) -> LineDraft {
        let library = store.library
        let cleanName = name.tvTrimmed

        // 电视端改不了这种类型的参数：只改名称，其余原样保留。
        if let base, !isTypeEditable {
            var line = base
            line.name = Self.editedText(base.name, input: name) ?? ""
            return LineDraft(line: line, secrets: [:], inputProblems: [])
        }

        var line: XDialLine
        if let base, base.type == lineType {
            line = base
            line.name = Self.editedText(base.name, input: name) ?? ""
        } else if let base {
            // 换了协议：只带走与协议无关的部分和新协议同样读的 TLS / 传输层 / 多路复用；
            // 其余会被清掉的设置已在表单脚注里列出（`droppedSettingsNote`）。
            line = TVLineTraits.carriedLine(from: base, to: lineType)
            line.name = Self.editedText(base.name, input: name) ?? ""
        } else {
            // 新线路的 ID 由共享层按名称生成，会避开已有的线路、线路组和引擎保留 ID。
            line = XDialLine(id: library.uniqueID(basedOn: cleanName, kind: .line), name: cleanName, type: lineType)
        }
        line.type = lineType
        let lineID = line.id
        var secrets: [String: String] = [:]
        var inputProblems: [XDialEditorProblem] = []

        if isTailscale {
            let before = line.tailscale ?? XDialTailscaleOptions()
            var ts = before
            ts.controlURL = Self.editedText(ts.controlURL, input: tailscaleControlURL)
            ts.hostname = Self.editedText(ts.hostname, input: tailscaleHostname)
            // 只在开关和原值（缺省即关闭）不一样时回写。
            if tailscaleAcceptRoutes != (ts.acceptRoutes ?? false) {
                ts.acceptRoutes = tailscaleAcceptRoutes
            }
            let cleanAuthKey = credentialInput(tailscaleAuthKey, loaded: loadedSecrets.tailscaleAuthKey)
            if cleanAuthKey.isEmpty {
                ts.authKeyRef = nil
            } else {
                let ref = ts.authKeyRef?.tvTrimmed.tvNilIfEmpty ?? "line:\(lineID):ts-auth"
                ts.authKeyRef = ref
                secrets[ref] = cleanAuthKey
            }
            if ts != before {
                line.tailscale = ts
            }
            return LineDraft(line: line, secrets: secrets, inputProblems: [])
        }

        line.server = Self.editedText(line.server, input: server)
        let cleanPort = portText.tvTrimmed
        if cleanPort.isEmpty {
            // 留空不替用户补默认值：OpenConnect 本来可选，其余协议由共享校验报「请填写端口」。
            line.serverPort = nil
        } else if let port = XDialEditorValidation.parsePort(cleanPort) {
            line.serverPort = port
        } else {
            line.serverPort = nil
            inputProblems.append(XDialEditorProblem(
                .port,
                XDialEditorValidation.portProblem(cleanPort) ?? "端口格式不正确：应为 1–65535 之间的整数"
            ))
        }
        if TVLineTraits.usesUsername(lineType) {
            line.username = Self.editedText(line.username, input: username)
        }
        if lineType == XDialConstants.lineTypeShadowsocks, (line.method ?? "").tvTrimmed.isEmpty || ssMethod != line.method {
            line.method = ssMethod
        }

        let cleanUUID = credentialInput(uuid, loaded: loadedSecrets.uuid)
        let cleanSecret = credentialInput(secret, loaded: loadedSecrets.password)
        // 用私钥登录的 SSH 线路（协议没换）：凭据原样保留，既不改写引用，也不碰它指向的内容
        //（密码框不显示，这里也不交出任何凭据，共享合并对这个凭据位什么都不做）。
        let keepsSSHPrivateKey = base.map {
            $0.type == lineType && TVLineTraits.sshUsesPrivateKey($0, credentials: openedSecrets)
        } ?? false
        let secretRef = line.credentialRef?.tvTrimmed.tvNilIfEmpty ?? "line:\(lineID):secret"
        switch lineType {
        case XDialConstants.lineTypeVLESS, XDialConstants.lineTypeVMess:
            // 编译器明文 uuid 与凭据都认；统一放凭据存储（与订阅导入的产物一致），清掉明文。
            line.uuid = nil
            if cleanUUID.isEmpty {
                line.credentialRef = nil
            } else {
                line.credentialRef = secretRef
                secrets[secretRef] = cleanUUID
            }
        case XDialConstants.lineTypeTUIC:
            // 两个输入框怎么落到线路上由共享的 `tuicCredentialLayout` 决定（三端一致）：有密码时 UUID 放明文、
            // 凭据存密码；没有密码时 UUID 本身进钥匙串；UUID 没填什么都不存。原线路「UUID 明文 + 密码」而密码
            // 已经丢了、密码框仍空着时，保持这个排布、保留密码的引用，由共享规则要求重填——
            // 不会把 UUID 挪进密码的位置（那样「需重新填写密码」的标记会消失，线路也连不上）。
            let layout = XDialEditorMerge.tuicCredentialLayout(
                uuid: cleanUUID,
                password: cleanSecret,
                original: base,
                openedSecrets: openedSecrets,
                clearedReferences: cleared
            )
            line.uuid = layout.uuid.flatMap { Self.editedText(line.uuid, input: $0) }
            if let mainSecret = layout.mainSecret {
                line.credentialRef = secretRef
                // 没动过的框交出打开时的原值（连首尾空白），共享合并才认得出没改。
                secrets[secretRef] = mainSecret == cleanSecret.tvTrimmed ? cleanSecret
                    : (mainSecret == cleanUUID.tvTrimmed ? cleanUUID : mainSecret)
            } else if layout.keepsLostPassword {
                line.credentialRef = base?.credentialRef
            } else {
                line.credentialRef = nil
            }
        default:
            if keepsSSHPrivateKey {
                break
            }
            if cleanSecret.isEmpty {
                line.credentialRef = nil
            } else {
                line.credentialRef = secretRef
                secrets[secretRef] = cleanSecret
            }
        }

        if isOpenConnect {
            // 新建的 OpenConnect 配置写明 anyconnect；已有的不补（编译器对空值同样取 anyconnect）。
            var oc = line.openconnect ?? XDialOpenConnectOptions(flavor: "anyconnect")
            let cleanCookie = credentialInput(ocCookieInput, loaded: loadedSecrets.cookie)
            if cleanCookie.isEmpty {
                oc.cookieRef = nil
            } else {
                let ref = oc.cookieRef?.tvTrimmed.tvNilIfEmpty ?? "line:\(lineID):cookie"
                oc.cookieRef = ref
                secrets[ref] = cleanCookie
            }
            let cleanTOTP = credentialInput(ocTOTPInput, loaded: loadedSecrets.totp)
            // 电视上没有令牌模式的开关：用户不再用令牌密钥（把显示过的密钥删空，或对丢失的点了「不再使用」）时，
            // 软件令牌一起关掉，否则共享规则会以「选了令牌模式就要填密钥」拦下，而电视上改不了令牌模式。
            // 密钥框只是因为钥匙串里没了值而空着、用户没动它时不算，令牌模式照旧。
            let totpRef = oc.totpCredentialRef?.tvTrimmed.tvNilIfEmpty
            let givesUpTOTP = cleanTOTP.isEmpty
                && (!loadedSecrets.totp.isEmpty || totpRef.map(cleared.contains) == true)
            if givesUpTOTP, oc.tokenMode != nil {
                oc.tokenMode = nil
            }
            if cleanTOTP.isEmpty {
                oc.totpCredentialRef = nil
            } else {
                let ref = oc.totpCredentialRef?.tvTrimmed.tvNilIfEmpty ?? "line:\(lineID):totp"
                oc.totpCredentialRef = ref
                secrets[ref] = cleanTOTP
            }
            line.openconnect = oc
        }

        applyTLS(to: &line)
        return LineDraft(line: line, secrets: secrets, inputProblems: inputProblems)
    }

    /// 只改界面上露出来的 TLS 字段（开关、SNI、跳过证书校验），而且只改和打开时显示的不一样的那几项：
    /// 没动过的跟随库里的现值。Reality、ALPN、证书等其余内容原样保留。
    private func applyTLS(to line: inout XDialLine) {
        // 输入框打开时显示的就是起点线路（原线路，或换协议带过来的）的这几项。
        let shown = line.tls
        let sniChanged = tlsServerName.tvTrimmed != (shown?.serverName ?? "").tvTrimmed
        let insecureChanged = tlsInsecure != (shown?.insecure ?? false)
        func applyDetails(_ tls: inout XDialTLSOptions) {
            if sniChanged {
                tls.serverName = tlsServerName.tvTrimmed.tvNilIfEmpty
            }
            if insecureChanged {
                tls.insecure = tlsInsecure ? true : nil
            }
        }
        switch effectiveTLSMode {
        case .none:
            // 该协议编译器不读 TLS：不显示，也不清已有数据。
            break
        case .optional:
            let shownEnabled = TVLineTraits.compiledTLSEnabled(shown)
            if tlsEnabled {
                var tls = shown ?? XDialTLSOptions()
                if !shownEnabled {
                    tls.enabled = true
                }
                applyDetails(&tls)
                line.tls = tls
            } else if shownEnabled, var tls = shown {
                // 关掉 TLS 只关开关，已填的 SNI 等留着，重新打开时还在。
                tls.enabled = false
                var residue = tls
                residue.enabled = nil
                line.tls = residue == XDialTLSOptions() ? nil : tls
            }
        case .forced:
            // 编译器对这几种协议总是开 TLS（`buildTLS(_, forceEnabled: true)`），`enabled` 写不写都一样：
            // 已有的 TLS 块不碰它，原来没有块、SNI / 跳过校验也没改就不凭空加一个。
            guard shown != nil || sniChanged || insecureChanged else { break }
            var tls = shown ?? XDialTLSOptions(enabled: true)
            applyDetails(&tls)
            line.tls = tls
        case .openConnect:
            var tls = shown ?? XDialTLSOptions()
            applyDetails(&tls)
            line.tls = tls == XDialTLSOptions() ? nil : tls
        }
    }
}
