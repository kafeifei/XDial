import SwiftUI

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

    @State private var actionError: String?
    @State private var actionNotice: String?

    enum TVTab: Hashable {
        case dashboard
        case subscriptions
        case diagnostics
    }

    public init(store: AppStore) {
        self.store = store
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
        TabView(selection: $selectedTab) {
            TVDashboardTabView(
                store: store,
                activeSheet: $activeSheet,
                pendingDialog: $pendingDialog,
                actionError: $actionError,
                actionNotice: $actionNotice
            )
            .tabItem {
                Label("连接", systemImage: "dial.high.fill")
            }
            .tag(TVTab.dashboard)

            TVSubscriptionsTabView(
                store: store,
                activeSheet: $activeSheet,
                pendingDialog: $pendingDialog,
                actionError: $actionError,
                actionNotice: $actionNotice
            )
            .tabItem {
                Label("订阅与配置", systemImage: "square.and.arrow.down")
            }
            .tag(TVTab.subscriptions)

            TVDiagnosticsTabView(
                store: store,
                activeSheet: $activeSheet,
                actionError: $actionError,
                actionNotice: $actionNotice
            )
            .tabItem {
                Label("诊断与设置", systemImage: "stethoscope")
            }
            .tag(TVTab.diagnostics)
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
            Text(dialogMessage(for: dialog))
        }
    }

    // MARK: Sheets

    /// `.sheet` 用的绑定。只有表单「自己被关掉」（遥控器返回键 / Menu 键，或表单内部调用 dismiss）时，
    /// SwiftUI 才会经由它写入 nil；代码里直接给 `activeSheet` 赋值不走这里。
    /// 借此认出「用户把认证表单直接关掉了」。
    private var sheetBinding: Binding<TVRootSheet?> {
        Binding(
            get: { activeSheet },
            set: { newValue in
                if newValue == nil, case .openConnectAuth(let preferredTag) = activeSheet {
                    openConnectAuthSheetClosedByUser(preferredTag: preferredTag)
                }
                activeSheet = newValue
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
                TVNewLineSheet(store: store, preset: preset, editingLine: nil, actionNotice: $actionNotice)
            case .edit(let line):
                TVNewLineSheet(store: store, preset: nil, editingLine: line, actionNotice: $actionNotice)
            }
        case .warnings(let list):
            TVWarningListSheet(
                list: list,
                onConfirm: { warningListConfirmed(list) },
                onClose: { warningListClosed(list) }
            )
        }
    }

    /// 点了清单里的确认按钮。旧库迁移报告只有点「知道了」才算看过并永久收起；
    /// 按遥控器返回键退出的话入口还在，下次还能看。
    private func warningListConfirmed(_ list: TVWarningList) {
        if case .migration = list.origin {
            store.dismissMigrationSummary()
        }
    }

    /// 清单关闭（点按钮或按返回键都算）。订阅警告看过就清；
    /// 期间若又来了新一轮警告（比如自动更新），那一份留给用户下次再看。
    private func warningListClosed(_ list: TVWarningList) {
        if case .subscriptionReport(let report) = list.origin,
           store.lastSubscriptionWarningReport == report {
            store.clearSubscriptionWarningReport()
        }
    }

    @ViewBuilder
    private func openConnectAuthContent(preferredTag: String?) -> some View {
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
            // 凡是在这张表单里露过面的挑战都记为「已弹过」：否则刚提交完、或表单中途换了一步之后一关表单，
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
            store.markOpenConnectAuthPresented(endpointTag: endpoint.endpointTag, challengeID: challenge.id)
            activeSheet = .openConnectAuth(endpointTag: endpoint.endpointTag)
            return
        }
    }

    // MARK: Dialogs

    private func dialogTitle(for dialog: TVRootDialog) -> String {
        switch dialog {
        case .deleteSource(_, let impact, let force):
            if force {
                return "来源仍被引用，强制删除？"
            }
            return impact.isBlocked ? "来源仍被引用，暂不能删除" : "确认删除来源？"
        case .deleteScenario:
            return "确认删除场景？"
        case .deleteLine(_, let impact):
            return impact.isBlocked ? "线路仍在使用，暂不能删除" : "确认删除线路？"
        case .openConnectDetail(let endpointTag):
            return "OpenConnect · \(store.library.displayName(forTargetID: endpointTag))"
        }
    }

    private func dialogMessage(for dialog: TVRootDialog) -> String {
        switch dialog {
        case .deleteSource(let source, let impact, let force):
            return tvSourceDeletionMessage(sourceName: source.name, impact: impact, force: force)
        case .deleteScenario(let scenario):
            return tvScenarioDeletionMessage(scenario, store: store)
        case .deleteLine(let line, let impact):
            return tvLineDeletionMessage(lineName: line.name, impact: impact)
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
                Button("强制删除并清理引用", role: .destructive) {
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
        case .deleteScenario(let scenario):
            Button("删除", role: .destructive) {
                deleteScenarioConfirmed(scenario)
            }
            Button("取消", role: .cancel) {}
        case .deleteLine(let line, let impact):
            if impact.isBlocked {
                // 线路没有强制删除：只能先在引用它的地方改用别的出口。
                Button("好", role: .cancel) {}
            } else {
                Button("删除", role: .destructive) {
                    deleteLineConfirmed(line)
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
                Button("重载隧道重试") {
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
            actionError = "来源「\(source.name)」的引用情况刚刚发生变化，请重新点一次删除并确认。"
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
                actionError = error.localizedDescription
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

    private func deleteScenarioConfirmed(_ scenario: XDialScenario) {
        actionError = nil
        do {
            try store.deleteScenario(id: scenario.id)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func deleteLineConfirmed(_ line: XDialLine) {
        actionError = nil
        do {
            try store.deleteLine(id: line.id)
        } catch {
            // 线路没有强制删除；被引用时错误信息里已写明是谁在用。
            actionError = error.localizedDescription
        }
    }

    /// OpenConnect 端点出错后的「重载隧道重试」。配置没变时 `connect()` 不会重启引擎，
    /// 所以这里必须用强制重启的 `reconnect()`。
    private func reloadTunnel() async {
        actionError = nil
        do {
            try await store.reconnect()
        } catch {
            guard !AppStoreError.isUserCancellation(error) else { return }
            actionError = error.localizedDescription
        }
    }
}

// MARK: - Library Gate (loading & bootstrap recovery)

/// 配置库还没加载成功时的全屏界面：加载中显示进度，加载失败时给出原因与恢复办法。
private struct TVLibraryGateView: View {
    let store: AppStore

    @State private var isWorking = false
    @State private var showsSkipMigrationConfirm = false
    @State private var showsResetConfirm = false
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
                Text(failure.title)
                    .font(.largeTitle.bold())
            }

            VStack(alignment: .leading, spacing: 14) {
                Text("原因：\(failure.message)")
                    .font(.title3)
                    .lineLimit(6)
                Text(failure.recoveryHint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(storageNote(for: failure))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("配置库加载成功之前，连接、切换场景以及所有编辑和导入功能都不可用。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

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
        }
        .padding(80)
        .frame(maxWidth: 1500, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

            if failure.canSkipLegacyMigration {
                Button("跳过旧版迁移，从全新配置开始") {
                    showsSkipMigrationConfirm = true
                }
                .buttonStyle(.bordered)
                .alert("跳过旧版配置迁移？", isPresented: $showsSkipMigrationConfirm) {
                    Button("跳过迁移，新建配置库", role: .destructive) {
                        Task { await skipLegacyMigration() }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("会新建一个空的配置库并从它启动，旧版里的配置不会被导入。\n旧版配置库文件保持原样，不会被改动或删除。\n之后需要重新导入订阅、添加线路。")
                }
            }

            if failure.canBackupAndReset {
                Button("备份损坏的配置库并重置") {
                    showsResetConfirm = true
                }
                .buttonStyle(.bordered)
                .alert("备份并重置配置库？", isPresented: $showsResetConfirm) {
                    Button("备份并重置", role: .destructive) {
                        Task { await backupAndReset() }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("会把读不出来的配置库（文件，以及钥匙串里的那份备份）另存为带时间的备份文件，再新建一个空的配置库。\n原来的来源、线路、场景和规则不会出现在新库里，需要重新导入；备份文件不会自动恢复。\n备份文件放在 Apple TV 的系统缓存目录，存储空间不足时可能被系统清理。")
                }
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
            VStack(alignment: .leading, spacing: 4) {
                Text("隧道状态：\(store.connectionPhase.localizedLabel)")
                    .font(.headline)
                Text("隧道沿用此前已生效的配置继续运行。断开之后，要等配置库恢复才能重新连接。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("断开连接") {
                Task { await store.disconnect() }
            }
            .buttonStyle(.bordered)
        }
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// Apple TV 上配置库文件只能放在系统缓存目录，可能被系统清掉；清掉后启动时会自动从钥匙串里的备份恢复。
    /// 所以能走到这个页面的，要么是文件还在但读不了，要么是文件没了、备份也读不了。按文件的真实状态说清楚。
    private func storageNote(for failure: BootstrapFailure) -> String {
        let fileExists = FileManager.default.fileExists(atPath: BuildIdentity.libraryFileURL.path)
        switch failure.kind {
        case .libraryUnreadable:
            return fileExists
                ? "配置库文件仍在这台 Apple TV 上，并没有被系统清理，只是无法读取或解密。"
                : "配置库文件已经不在这台 Apple TV 上（它只能存放在系统缓存目录，存储空间不足时会被系统清理），"
                    + "而钥匙串里的那份备份也读不出来，所以没能自动恢复。"
        case .legacyMigration:
            return "新的配置库还没有建立，这次失败出在读取或转换旧版配置上。"
        case .credentialsUnreadable, .other:
            return fileExists
                ? "配置库文件仍在这台 Apple TV 上，没有被系统清理。"
                : "这台 Apple TV 上目前没有配置库文件（首次启动，或已被系统清理）。"
                    + "问题解决后会先尝试从钥匙串里的备份恢复，没有备份才以全新的空配置库启动。"
        }
    }

    private func retry() async {
        guard !isWorking else { return }
        isWorking = true
        recoveryError = nil
        attemptNote = nil
        await store.retryBootstrap()
        isWorking = false
        if store.bootstrapFailure != nil {
            attemptNote = "已重试，仍未成功。"
        }
    }

    private func skipLegacyMigration() async {
        await runRecovery {
            try await store.skipLegacyMigrationAndStartFresh()
        }
    }

    private func backupAndReset() async {
        await runRecovery {
            try await store.backupUnreadableLibraryAndReset()
        }
    }

    private func runRecovery(_ action: @MainActor () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        recoveryError = nil
        attemptNote = nil
        do {
            try await action()
            if store.bootstrapFailure != nil {
                attemptNote = "操作已执行，但配置库仍未加载成功，原因见上。"
            }
        } catch {
            recoveryError = error.localizedDescription
        }
        isWorking = false
    }
}

// MARK: - Root Sheet & Dialog Routing

private enum TVRootSheet: Identifiable {
    /// `endpointTag` 为用户从状态卡点进来的端点；为空或该端点已无挑战时退回第一个待认证端点。
    case openConnectAuth(endpointTag: String?)
    case tailscale(TailscaleRuntimeSnapshot)
    case editScenario(XDialScenario)
    case newScenario
    case line(TVLineSheetTarget)
    case warnings(TVWarningList)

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
        case .warnings(let list):
            return "warnings-\(list.id)"
        }
    }
}

private enum TVRootDialog {
    /// `impact` 是弹窗里展示给用户的删除影响；`force` 为 true 时确认即强制删除。
    case deleteSource(XDialSource, impact: DeletionImpact, force: Bool)
    case deleteScenario(XDialScenario)
    case deleteLine(XDialLine, impact: DeletionImpact)
    case openConnectDetail(endpointTag: String)
}

// MARK: - Warning Lists

/// 一份要完整展示的警告清单（订阅导入 / 刷新、旧库迁移、配置编译）。
/// 打开时就把内容定格，之后 store 里换了新一轮警告也不影响正在看的这份。
private struct TVWarningList {
    enum Origin {
        case migration
        case subscriptionReport(SubscriptionWarningReport)
        case sourceImport
        case compile
    }

    let id: String
    let origin: Origin
    let title: String
    let summary: String
    let warnings: [String]
    /// 清单为空时的说明（目前只有旧库迁移会出现「没有跳过任何内容」）。
    var emptyText = "没有警告。"
    var confirmTitle = "关闭"

    static func migration(_ summary: MigrationSummary, date: Date?) -> TVWarningList {
        var parts = [
            "\(summary.importedProfiles) 个配置",
            "\(summary.importedLines) 条线路",
            "\(summary.importedRuleSets) 个规则集",
            "\(summary.importedScenarios) 个场景"
        ]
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
            summary: "已从旧版配置库迁移：\(parts.joined(separator: "、"))。\(skipped)",
            warnings: summary.warnings,
            emptyText: "没有被跳过的内容。",
            confirmTitle: "知道了"
        )
    }

    static func subscriptionReport(_ report: SubscriptionWarningReport) -> TVWarningList {
        let operation = tvSubscriptionOperationName(report.operation)
        return TVWarningList(
            id: "subscription-\(report.sourceID)",
            origin: .subscriptionReport(report),
            title: "订阅警告 · \(report.sourceName)",
            summary: "来源「\(report.sourceName)」最近一次\(operation)产生了 \(report.warnings.count) 条警告。"
                + "有警告的条目通常是被跳过或降级处理的节点、线路组或规则。",
            warnings: report.warnings
        )
    }

    static func sourceImport(_ source: XDialSource, warnings: [String]) -> TVWarningList {
        TVWarningList(
            id: "source-\(source.id)",
            origin: .sourceImport,
            title: "订阅警告 · \(source.name)",
            summary: "来源「\(source.name)」最近一次导入 / 刷新时记录的 \(warnings.count) 条警告。",
            warnings: warnings
        )
    }

    static func compile(_ warnings: [String]) -> TVWarningList {
        TVWarningList(
            id: "compile",
            origin: .compile,
            title: "配置编译警告",
            summary: "最近一次成功编译配置时产生了 \(warnings.count) 条警告。配置仍可使用，但警告指出的部分可能没有按预期生效。",
            warnings: warnings
        )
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
                        Text(list.summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        Button(list.confirmTitle) {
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

// MARK: - Deletion Messages

/// 弹窗正文放不下长清单：只列前几行，其余合并成一句。
private func tvCappedLines(_ lines: [String], limit: Int = 5) -> [String] {
    guard lines.count > limit else {
        return lines
    }
    return Array(lines.prefix(limit)) + ["……另有 \(lines.count - limit) 项改动"]
}

/// 「A、B、C 等 5 项」：同上，只列前几项。
private func tvJoinedNames(_ names: [String], limit: Int = 4) -> String {
    guard names.count > limit else {
        return names.joined(separator: "、")
    }
    return names.prefix(limit).joined(separator: "、") + " 等 \(names.count) 项"
}

/// 删除来源的确认文案。会删什么、改什么、要不要强制，全部来自共享层的 `DeletionImpact`，这里只负责排版。
private func tvSourceDeletionMessage(sourceName: String, impact: DeletionImpact, force: Bool) -> String {
    if !force, let blocked = impact.blockedMessage {
        return blocked + "。"
    }
    var lines = ["将删除来源「\(sourceName)」。"]
    let details = impact.summaryLines
    if details.isEmpty {
        lines.append("它名下没有其他对象，也没有别的配置引用它。")
    } else {
        lines.append(contentsOf: tvCappedLines(details))
    }
    if force {
        if !impact.blockingReferences.isEmpty {
            lines.append("它仍被 \(tvJoinedNames(impact.blockingReferences)) 引用，按普通方式删除会被拒绝。")
        }
        lines.append("强制删除会按上面列出的方式改写这些引用。")
    }
    lines.append("此操作不可撤销。")
    return lines.joined(separator: "\n")
}

/// 删除线路的确认文案；线路没有强制删除，被引用时只说明是谁在用。
private func tvLineDeletionMessage(lineName: String, impact: DeletionImpact) -> String {
    if let blocked = impact.blockedMessage {
        return blocked + "。"
    }
    var lines = ["将删除线路「\(lineName)」及其保存的凭据。"]
    lines.append(contentsOf: tvCappedLines(impact.summaryLines))
    lines.append("此操作不可撤销。")
    return lines.joined(separator: "\n")
}

@MainActor
private func tvScenarioDeletionMessage(_ scenario: XDialScenario, store: AppStore) -> String {
    var lines = ["将删除场景「\(scenario.name)」及其 \(scenario.rules.count) 条分流规则；线路、线路组与规则集本身不受影响。"]
    if scenario.id == store.activeScenarioID {
        let nextName = store.library.scenarios.first(where: { $0.id != scenario.id })?.name ?? "默认"
        lines.append("它是当前选中的场景，删除后会改为选中「\(nextName)」。")
    }
    if store.connectionPhase.isConnected, (store.appliedScenarioID ?? store.activeScenarioID) == scenario.id {
        lines.append("隧道正在按该场景运行，删除后要点「立即应用」重载隧道才会切换。")
    }
    lines.append("此操作不可撤销。")
    return lines.joined(separator: "\n")
}

// MARK: - OpenConnect Status Helpers

/// sing-box `adapter.OpenConnectState*` 的取值。
private enum TVOpenConnectState {
    static let connecting = "connecting"
    static let authPending = "auth-pending"
    static let connected = "connected"
    static let error = "error"
}

private func tvOpenConnectStateLabel(_ endpoint: OpenConnectRuntimeSnapshot) -> String {
    switch endpoint.state {
    case TVOpenConnectState.connecting:
        return "正在连接网关"
    case TVOpenConnectState.authPending:
        return "等待认证"
    case TVOpenConnectState.connected:
        return "已连接"
    case TVOpenConnectState.error:
        return "连接出错"
    default:
        return endpoint.stateText.isEmpty ? endpoint.state : endpoint.stateText
    }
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
    var lines = ["状态：\(tvOpenConnectStateLabel(endpoint))"]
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

// MARK: - Shared Banners

/// 每个 Tab 顶部常驻：待应用提示、错误、通知，以及订阅警告 / 旧库迁移报告的入口。
/// 固定在滚动区之外，滚到哪都看得见。
private struct TVSharedBannersView: View {
    let store: AppStore
    @Binding var activeSheet: TVRootSheet?
    @Binding var actionError: String?
    @Binding var actionNotice: String?
    /// 所在页面已经单独展示的错误内容（首页的「已停止自动重连」）；内容相同的错误横幅不再重复出现。
    var errorShownElsewhere: String?
    /// 是否在这一页常驻显示「配置目前没有备份」（首页与「诊断与设置」页）。
    var showsStorageWarning = false

    /// 配置库只存在于可能被系统清理的缓存目录、钥匙串备份又没写成时的警告；备份写成后自动消失。
    private var storageWarning: String? {
        showsStorageWarning ? store.libraryStorageWarning : nil
    }

    private var showsPendingBanner: Bool {
        store.connectionPhase.isConnected && store.hasPendingRuntimeChanges
    }

    private var visibleError: String? {
        if let actionError {
            return actionError
        }
        guard let error = store.lastError else {
            return nil
        }
        if let shown = errorShownElsewhere, !shown.isEmpty, error.contains(shown) {
            return nil
        }
        return error
    }

    private var subscriptionWarningReport: SubscriptionWarningReport? {
        guard let report = store.lastSubscriptionWarningReport, !report.warnings.isEmpty else {
            return nil
        }
        return report
    }

    private var hasVisibleBanners: Bool {
        showsPendingBanner
            || storageWarning != nil
            || visibleError != nil
            || actionNotice != nil
            || store.lastNotice != nil
            || subscriptionWarningReport != nil
            || store.migrationSummary != nil
    }

    var body: some View {
        if hasVisibleBanners {
            VStack(spacing: 14) {
                if let storageWarning {
                    storageWarningBanner(storageWarning)
                }

                if showsPendingBanner {
                    // 共享横幅：会写明「运行的是 A，应用后切到 B」，以及已保存的配置为什么应用不了。
                    PendingRuntimeChangesBanner(
                        isApplying: store.isConnectInFlight,
                        scenarioSwitch: store.pendingScenarioSwitch,
                        errorMessage: store.pendingRuntimeChangesError,
                        onApply: {
                            Task { await applyPendingChanges() }
                        }
                    )
                    .focusSection()
                }

                if let error = visibleError {
                    messageBanner(
                        text: error,
                        symbol: "exclamationmark.triangle.fill",
                        tint: XDialTheme.failed,
                        onClose: {
                            actionError = nil
                            store.clearError()
                        }
                    )
                    .focusSection()
                }

                if let notice = actionNotice {
                    messageBanner(
                        text: notice,
                        symbol: "info.circle.fill",
                        tint: XDialTheme.accent,
                        onClose: { actionNotice = nil }
                    )
                    .focusSection()
                }

                if let notice = store.lastNotice {
                    messageBanner(
                        text: notice,
                        symbol: "info.circle.fill",
                        tint: XDialTheme.accent,
                        onClose: { store.clearNotice() }
                    )
                    .focusSection()
                }

                if let report = subscriptionWarningReport {
                    messageBanner(
                        text: "来源「\(report.sourceName)」这次\(tvSubscriptionOperationName(report.operation))有 \(report.warnings.count) 条警告",
                        symbol: "exclamationmark.bubble.fill",
                        tint: XDialTheme.connecting,
                        actionTitle: "查看全部 \(report.warnings.count) 条警告",
                        onAction: { activeSheet = .warnings(.subscriptionReport(report)) },
                        onClose: { store.clearSubscriptionWarningReport() }
                    )
                    .focusSection()
                }

                if let summary = store.migrationSummary {
                    messageBanner(
                        text: migrationBannerText(summary),
                        symbol: "shippingbox.fill",
                        tint: XDialTheme.accent,
                        actionTitle: "查看迁移报告",
                        onAction: {
                            activeSheet = .warnings(.migration(summary, date: store.migrationSummaryDate))
                        },
                        closeTitle: "知道了",
                        onClose: { store.dismissMigrationSummary() }
                    )
                    .focusSection()
                }
            }
            .padding(.horizontal, 48)
            .padding(.top, 20)
            .padding(.bottom, 12)
        }
    }

    /// 常驻警告，没有「关闭」：问题还在就一直显示。
    private func storageWarningBanner(_ warning: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: "externaldrive.badge.xmark")
                .font(.title3)
                .foregroundStyle(XDialTheme.failed)
            VStack(alignment: .leading, spacing: 4) {
                Text(warning)
                    .font(.callout.weight(.semibold))
                Text("存储空间不足时系统会清掉缓存，到时这些配置无法恢复。每次保存配置都会重新尝试备份，成功后本提示自动消失。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(XDialTheme.failed.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func migrationBannerText(_ summary: MigrationSummary) -> String {
        let base = "已从旧版配置库迁移 \(summary.importedProfiles) 个配置、\(summary.importedLines) 条线路"
        return summary.warnings.isEmpty
            ? "\(base)，没有被跳过的内容"
            : "\(base)，另有 \(summary.warnings.count) 项未能迁移或有调整"
    }

    private func messageBanner(
        text: String,
        symbol: String,
        tint: Color,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil,
        closeTitle: String = "关闭",
        onClose: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(text)
                .font(.callout)
            Spacer()
            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.bordered)
            }
            Button(closeTitle, action: onClose)
                .buttonStyle(.bordered)
        }
        .padding(20)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func applyPendingChanges() async {
        actionError = nil
        do {
            try await store.applyPendingChanges()
        } catch {
            // 应用途中被用户主动断开不算错误。
            guard !AppStoreError.isUserCancellation(error) else { return }
            actionError = error.localizedDescription
        }
    }
}

private func tvSubscriptionOperationName(_ operation: SubscriptionWarningReport.Operation) -> String {
    switch operation {
    case .imported:
        return "导入"
    case .refreshed:
        return "刷新"
    case .autoUpdated:
        return "自动更新"
    }
}

// MARK: - 1. Dashboard Tab

private struct TVDashboardTabView: View {
    let store: AppStore
    @Binding var activeSheet: TVRootSheet?
    @Binding var pendingDialog: TVRootDialog?
    @Binding var actionError: String?
    @Binding var actionNotice: String?

    var body: some View {
        let targetNames = store.library.targetDisplayNameMap()
        return VStack(spacing: 0) {
            TVSharedBannersView(
                store: store,
                activeSheet: $activeSheet,
                actionError: $actionError,
                actionNotice: $actionNotice,
                // 「已停止自动重连」在下面的状态区带着「重新连接」单独展示，横幅里不再说一遍。
                errorShownElsewhere: store.automaticReconnectStoppedReason,
                showsStorageWarning: true
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    heroBanner

                    // OpenConnect 端点状态常驻：认证表单关掉后从这里重新进入，也能看到卡在哪一步。
                    if !store.openConnectEndpoints.isEmpty {
                        VStack(alignment: .leading, spacing: 18) {
                            ForEach(store.openConnectEndpoints) { endpoint in
                                openConnectStatusCard(endpoint, targetNames: targetNames)
                            }
                        }
                        .focusSection()
                    }

                    if !store.tailscaleEndpoints.isEmpty {
                        ForEach(store.tailscaleEndpoints) { ts in
                            if ts.authURL != nil {
                                tailscaleLargeQRCodeCard(ts)
                            } else {
                                tailscaleConnectedStatusCard(ts, targetNames: targetNames)
                            }
                        }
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
                    let scenarioGroups = store.activeScenarioReferencedGroups
                    if !store.runtimeGroups.isEmpty || !scenarioGroups.isEmpty {
                        tvGroupsSection(targetNames: targetNames, scenarioGroups: scenarioGroups)
                            .focusSection()
                    }
                }
                .padding(.horizontal, 48)
                .padding(.vertical, 32)
            }
        }
    }

    // MARK: Hero

    /// 主按钮处于「停止」形态：隧道在线 / 正在起，或者有一次连接、重载正在进行（含自动重连和排队中的请求）。
    /// 与 `store.toggleConnection()` 的判定一致：此时点下去是断开或取消。
    private var primaryButtonStops: Bool {
        store.connectionPhase.isActive || store.isConnectInFlight
    }

    private var primaryButtonTitle: String {
        guard primaryButtonStops else {
            return "立即连接"
        }
        switch store.connectionPhase {
        case .connected, .reasserting:
            return "断开连接"
        case .connecting, .disconnected, .disconnecting, .failed:
            return "取消连接"
        }
    }

    /// 没在连接、但自动重连已经排上了（在等延迟、等网络或等唤醒）。
    private var isWaitingForAutomaticReconnect: Bool {
        !primaryButtonStops && store.isAutomaticReconnectScheduled
    }

    /// 状态文案：隧道自身的阶段之外，还要说清「正在准备 / 重载」和「等待自动重连」。
    private var heroStatusLabel: String {
        let phase = store.connectionPhase
        if store.isConnectInFlight {
            if phase.isConnected {
                return "正在重载隧道…"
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
        if isWaitingForAutomaticReconnect || (store.isConnectInFlight && !store.connectionPhase.isActive) {
            return XDialTheme.connecting
        }
        return XDialTheme.phaseColor(store.connectionPhase)
    }

    private var heroBanner: some View {
        let phaseColor = heroStatusColor
        // 已连接时标题写隧道实际在跑的场景；它和选中的场景不一样时，顶部横幅会说明待切换。
        let scenarioName = (store.appliedScenario ?? store.activeScenario)?.name ?? "默认直连"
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

                    LiveTrafficRateBadge(
                        store: store,
                        compact: false,
                        emptyHint: "使用 Siri Remote 选中下方场景，再点击右侧「立即连接」。已连接时点其他场景会重载整条隧道，现有连接会短暂中断"
                    )
                }

                Spacer()

                if isWaitingForAutomaticReconnect {
                    Button("停止自动重连") {
                        Task { await store.disconnect() }
                    }
                    .buttonStyle(.bordered)
                }

                Button {
                    Task { await togglePrimaryConnection() }
                } label: {
                    Label(primaryButtonTitle, systemImage: primaryButtonStops ? "stop.fill" : "play.fill")
                        .font(.headline)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(primaryButtonStops ? XDialTheme.failed : XDialTheme.accent)
                // 「停止」形态必须随时可点（断开，或取消正在进行的连接）；只有「未连接且忙」才禁用。
                .disabled(!primaryButtonStops && store.isBusy)
            }

            if let reason = store.automaticReconnectStoppedReason {
                reconnectStoppedRow(reason: reason)
            }

            if store.isCommandStreamUnavailable {
                Label(
                    "实时状态暂不可用：隧道仍在运行，但流量、线路组和认证提示可能没有及时更新；后台仍在自动重试。",
                    systemImage: "antenna.radiowaves.left.and.right.slash"
                )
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
            .disabled(store.isConnectInFlight)
        }
        .padding(18)
        .background(XDialTheme.failed.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func openConnectStatusCard(_ endpoint: OpenConnectRuntimeSnapshot, targetNames: [String: String]) -> some View {
        let displayName = targetNames[endpoint.endpointTag] ?? endpoint.endpointTag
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
                    Text(isDeferred ? "已暂缓认证" : "\(tvOpenConnectStateLabel(endpoint))\(addressSuffix)")
                        .font(.callout)
                        .foregroundStyle(tint)
                    if isDeferred {
                        Text("认证表单已被关掉，这个端点在认证完成前连不上，也不会再自动弹出表单。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else if let error = tvOpenConnectLatestError(endpoint) {
                        Text("最近错误：\(error)")
                            .font(.callout)
                            .foregroundStyle(XDialTheme.failed)
                            .lineLimit(2)
                    } else if let challenge = endpoint.authChallenge, !challenge.message.isEmpty {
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
            actionNotice = "已恢复「\(displayName)」的认证：网关下一次发起认证时会自动弹出表单（通常在一分钟内）。"
        }
    }

    private func tvScenarioCardContent(_ scenario: XDialScenario, isSelected: Bool, finalLineName: String) -> some View {
        let runningScenarioID = store.appliedScenarioID ?? store.activeScenarioID
        let isRunningScenario = store.connectionPhase.isConnected && scenario.id == runningScenarioID
        let isPendingScenario = store.connectionPhase.isConnected
            && scenario.id == store.activeScenarioID
            && store.appliedScenarioID != nil
            && store.appliedScenarioID != scenario.id
        let isHighlighted = isSelected || isRunningScenario
        let activeColor: Color = {
            if isRunningScenario { return XDialTheme.connected }
            if isPendingScenario { return XDialTheme.connecting }
            guard isSelected else { return Color.secondary }
            return store.connectionPhase.isActive ? XDialTheme.phaseColor(store.connectionPhase) : XDialTheme.accent
        }()
        let badgeInfo: (text: String, tint: Color)? = {
            if store.connectionPhase.isConnected {
                if isRunningScenario { return ("运行中", XDialTheme.connected) }
                if isPendingScenario { return ("待应用", XDialTheme.connecting) }
                return nil
            }
            return isSelected ? ("当前", activeColor) : nil
        }()
        return HStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(activeColor.opacity(isHighlighted ? 0.2 : 0.1))
                    .frame(width: 64, height: 64)
                Image(systemName: ScenarioIconCatalog.symbolName(for: scenario))
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(isHighlighted ? activeColor : .primary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(scenario.name)
                        .font(.title3.weight(.semibold))
                    if let badge = badgeInfo {
                        Text(badge.text)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(badge.tint.opacity(0.18), in: Capsule())
                            .foregroundStyle(badge.tint)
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

    private func tailscaleConnectedStatusCard(_ snapshot: TailscaleRuntimeSnapshot, targetNames: [String: String]) -> some View {
        let displayName = targetNames[snapshot.endpointTag] ?? snapshot.endpointTag
        let statusLine = snapshot.stateText.isEmpty ? snapshot.backendState : snapshot.stateText
        let ipSuffix = (snapshot.selfPeer?.tailscaleIPs.first).map { " · IP \($0)" } ?? ""
        let exitSuffix = snapshot.exitNode.map { " · Exit Node \($0.hostName)" } ?? ""
        return Button {
            activeSheet = .tailscale(snapshot)
        } label: {
            HStack(spacing: 18) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.title2)
                    .foregroundStyle(XDialTheme.connected)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tailscale · \(displayName)")
                        .font(.headline)
                    Text("\(statusLine)\(ipSuffix)\(exitSuffix)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("状态与 Exit Node")
                    .font(.callout.weight(.semibold))
            }
            .padding(22)
        }
        .buttonStyle(.card)
        .focusSection()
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
                ForEach(scenarioGroups) { group in
                    let members = store.library.effectiveGroupMembers(group)
                    let isSelector = group.mode == XDialConstants.groupModeSelector
                    let effectiveSelected = (group.selected?.isEmpty == false) ? group.selected : members.first

                    if isSelector && !members.isEmpty {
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
                                Text("可预设默认节点")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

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

    private func togglePrimaryConnection() async {
        actionError = nil
        do {
            try await store.toggleConnection()
        } catch {
            // 连接途中被用户自己断开 / 取消，不当成错误显示。
            guard !AppStoreError.isUserCancellation(error) else { return }
            actionError = error.localizedDescription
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
            actionError = error.localizedDescription
        }
    }

    /// 未连接时只是改选中的场景；隧道在线时会按新场景重载整条隧道（现有连接短暂中断）。
    private func handleScenarioTap(_ scenario: XDialScenario, isSelected: Bool) async {
        actionError = nil
        let isAlreadyApplied = isSelected && (!store.connectionPhase.isConnected || store.appliedScenarioID == nil || store.appliedScenarioID == scenario.id)
        guard !isAlreadyApplied else { return }
        do {
            if store.connectionPhase.isActive {
                try await store.switchScenario(scenario.id)
            } else {
                try store.selectScenario(scenario.id)
            }
        } catch {
            guard !AppStoreError.isUserCancellation(error) else { return }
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

private struct TVOfflineGroupCard: View {
    let group: XDialLineGroup
    let members: [String]
    let isSelector: Bool
    let targetNames: [String: String]
    @FocusState private var isFocused: Bool

    var body: some View {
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
                Text("该线路组暂无可用成员")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if !members.isEmpty {
                let previewNames = members.prefix(6).map { targetNames[$0] ?? $0 }
                Text(previewNames.joined(separator: " · ") + (members.count > 6 ? " · 等 \(members.count) 个节点" : ""))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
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

// MARK: - 2. Subscriptions & Config Tab

private struct TVSubscriptionsTabView: View {
    let store: AppStore
    @Binding var activeSheet: TVRootSheet?
    @Binding var pendingDialog: TVRootDialog?
    @Binding var actionError: String?
    @Binding var actionNotice: String?

    @State private var importMode: TVSubscriptionImportMode = .url
    @State private var subscriptionName = ""
    @State private var subscriptionURL = ""
    @State private var subscriptionText = ""
    @State private var importLinesOnly = false

    enum TVSubscriptionImportMode: String, CaseIterable, Identifiable {
        case url = "远程订阅链接"
        // tvOS 的系统键盘只有单行输入，多行的 Clash YAML / Surge 配置贴进来会丢换行，
        // 所以文本方式只承诺单行内容（节点 URI、Base64 订阅）。
        case text = "粘贴节点 URI / Base64"

        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            TVSharedBannersView(
                store: store,
                activeSheet: $activeSheet,
                actionError: $actionError,
                actionNotice: $actionNotice
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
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
                                    activeSheet = .tailscale(ts)
                                } label: {
                                    HStack {
                                        Text(store.library.displayName(forTargetID: ts.endpointTag))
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
                .pickerStyle(.segmented)
                .frame(maxWidth: 760)
            }

            TextField("来源名称（例如 公司 / 机场，留空自动命名）", text: $subscriptionName)

            if importMode == .url {
                TextField("订阅 URL（http:// 或 https://）", text: $subscriptionURL)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            } else {
                TextField("单行内容：节点 URI（vless://、ss:// 等）或 Base64 订阅", text: $subscriptionText)
                    .autocorrectionDisabled()
                Text("电视键盘只能输入单行，可用 iPhone 连续互通键盘粘贴；多条 URI 用空格隔开。Clash YAML、Surge 这类多行配置请改用「远程订阅链接」导入。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 28) {
                Toggle("仅导入线路", isOn: $importLinesOnly)
                    .frame(maxWidth: 520)
                Spacer()
                Button(store.isBusy ? "导入中..." : "导入") {
                    Task { await importSubscription() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isBusy || trimmedPayload.isEmpty)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(importLinesOnly
                    ? "仅导入线路：只导入节点，并生成两个默认线路组（手动选择 / 自动选优）；不导入订阅自带的线路组、规则集和场景。"
                    : "完整导入：除节点外，还会导入订阅自带的线路组、规则集和场景（若订阅里有）。")
                Text(postImportHint)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// 导入之后选中的场景会不会变。规则在共享层（导入时传 `activateAfterImport`）：
    /// 只有库里还只是没改过的默认场景时才自动启用导入结果，其余情况一律不动当前选中的场景。
    private var postImportHint: String {
        if store.hasOnlyPristineDefaultScenario {
            return importLinesOnly
                ? "现在还是全新的默认配置：导入后会自动把默认场景的出口指向导入的线路组，可以直接连接。"
                : "现在还是全新的默认配置：导入后会自动启用导入结果（订阅自带场景就选用它，否则把默认场景的出口指向导入的线路组）。"
        }
        return importLinesOnly
            ? "配置库里已有自己的配置：导入只会增加线路和线路组，不会改动任何场景；要用新线路，请在下方编辑场景的出口或规则。"
            : "配置库里已有自己的配置：导入不会切换当前选中的场景；订阅自带的场景会出现在下方场景列表里，可以手动切换。"
    }

    /// 来源行内直接展示的警告条数，超出的进「查看全部」。
    private static let inlineWarningCount = 2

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
                Text("暂无外部订阅来源，请使用上方输入框或 iPhone 连续互通键盘导入订阅地址或节点 URI。")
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

                                // 只有设了自动更新间隔、且有可下载地址的来源才有这一行；时间里已含失败后的退避。
                                if let nextUpdate = store.nextSubscriptionAutoUpdateDate(forSourceID: source.id) {
                                    Text(nextUpdate <= Date()
                                        ? "自动更新已到期，XDial 在前台运行时会尽快更新"
                                        : "下次自动更新 \(nextUpdate.formatted(date: .abbreviated, time: .shortened))（需 XDial 在前台运行）")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            HStack(spacing: 12) {
                                if let warnings = source.importWarnings, warnings.count > Self.inlineWarningCount {
                                    Button("查看全部 \(warnings.count) 条警告") {
                                        activeSheet = .warnings(.sourceImport(source, warnings: warnings))
                                    }
                                    .buttonStyle(.bordered)
                                }

                                if let url = source.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Button("刷新") {
                                        Task { await refreshSource(source) }
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(store.isBusy)
                                }

                                Button("删除", role: .destructive) {
                                    requestSourceDeletion(source)
                                }
                                .buttonStyle(.bordered)
                                .disabled(store.isBusy)
                            }
                        }

                        if let autoUpdateError = store.subscriptionAutoUpdateErrors[source.id], !autoUpdateError.isEmpty {
                            Label("最近一次自动更新失败：\(autoUpdateError)", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption)
                                .foregroundStyle(XDialTheme.failed)
                                .lineLimit(3)
                        }

                        if let warnings = source.importWarnings, !warnings.isEmpty {
                            // 行内只放前几条，完整清单走右侧的「查看全部」。
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(warnings.prefix(Self.inlineWarningCount).enumerated()), id: \.offset) { _, warning in
                                    Label(warning, systemImage: "exclamationmark.triangle")
                                        .font(.caption)
                                        .foregroundStyle(XDialTheme.connecting)
                                        .lineLimit(2)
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
                    activeSheet = .newScenario
                } label: {
                    Label("新建场景", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }

            ForEach(store.library.scenarios) { scenario in
                let isActive = scenario.id == store.activeScenarioID
                // 隧道实际在跑的场景；它和选中的场景不是同一个时，两个标记会分别落在两行上。
                let isRunning = store.appliedScenario?.id == scenario.id
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(scenario.name)
                                .font(.headline)
                            if isActive {
                                scenarioBadge("当前选中", tint: XDialTheme.accent)
                            }
                            if isRunning {
                                scenarioBadge("运行中", tint: XDialTheme.connected)
                            }
                        }
                        Text("兜底出口：\(store.library.displayName(forTargetID: scenario.finalLineID)) · \(tvRuleCountSummary(scenario))")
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
                        activeSheet = .editScenario(scenario)
                    }
                    .buttonStyle(.bordered)

                    if store.library.scenarios.count > 1 {
                        Button("删除", role: .destructive) {
                            pendingDialog = .deleteScenario(scenario)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(18)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private func scenarioBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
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
                    activeSheet = .line(.create(.tailscale))
                } label: {
                    Label("添加 Tailscale", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    activeSheet = .line(.create(.openconnect))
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
                            Button("编辑") {
                                activeSheet = .line(.edit(line))
                            }
                            .buttonStyle(.bordered)

                            Button("删除", role: .destructive) {
                                requestLineDeletion(line)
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

    /// 会连带删什么、改什么、需不需要强制，都由共享层的删除影响预览给出；这里只负责摆给用户确认。
    private func requestSourceDeletion(_ source: XDialSource) {
        actionError = nil
        let impact = store.sourceDeletionImpact(sourceID: source.id)
        pendingDialog = .deleteSource(source, impact: impact, force: impact.requiresForce)
    }

    private func requestLineDeletion(_ line: XDialLine) {
        actionError = nil
        pendingDialog = .deleteLine(line, impact: store.lineDeletionImpact(lineID: line.id))
    }

    /// 单行输入框里用空白隔开的多条节点 URI 还原成每行一条（解析器按行切分）。
    /// 只在每一段都是 URI 时才动，避免误伤名称里带空格的单条 URI 或 Base64 内容。
    private func normalizedTextPayload(_ raw: String) -> String {
        let tokens = raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline }).map(String.init)
        guard tokens.count > 1, tokens.allSatisfy({ $0.contains("://") }) else {
            return raw
        }
        return tokens.joined(separator: "\n")
    }

    private func importSubscription() async {
        actionError = nil
        let trimmedPayload = (importMode == .url ? subscriptionURL : subscriptionText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPayload.isEmpty else { return }

        let cleanPayload: String
        if importMode == .url {
            guard let components = URLComponents(string: trimmedPayload),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = components.host, !host.isEmpty else {
                actionError = "订阅地址无效：需要以 http:// 或 https:// 开头并包含主机名。"
                return
            }
            cleanPayload = trimmedPayload
        } else {
            cleanPayload = normalizedTextPayload(trimmedPayload)
        }

        let customName = subscriptionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if !customName.isEmpty {
            resolvedName = customName
        } else if importMode == .url, let host = URL(string: cleanPayload)?.host, !host.isEmpty {
            resolvedName = host
        } else {
            resolvedName = "导入订阅 \(store.library.sources.count + 1)"
        }

        do {
            // 导入后要不要启用导入结果由共享层统一决定（见 `postImportHint`），界面不再自己判断。
            if importMode == .url {
                try await store.importSubscription(
                    fromURL: cleanPayload,
                    name: resolvedName,
                    linesOnly: importLinesOnly,
                    activateAfterImport: true
                )
            } else {
                try await store.importSubscriptionAsync(
                    content: Data(cleanPayload.utf8),
                    name: resolvedName,
                    sourceURL: nil,
                    linesOnly: importLinesOnly,
                    activateAfterImport: true
                )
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
    @Binding var activeSheet: TVRootSheet?
    @Binding var actionError: String?
    @Binding var actionNotice: String?

    @State private var remoteDNSServer = "1.1.1.1"
    @State private var remoteDNSPath = "/dns-query"

    var body: some View {
        VStack(spacing: 0) {
            TVSharedBannersView(
                store: store,
                activeSheet: $activeSheet,
                actionError: $actionError,
                actionNotice: $actionNotice,
                showsStorageWarning: true
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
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
                        VStack(alignment: .leading, spacing: 4) {
                            Text("IPv6 策略")
                                .font(.headline)
                            // 档位、名称与说明都用共享层的 `XDialIPv6Mode`，三端口径一致。
                            Text(store.library.settings.normalizedIPv6Mode.detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("IPv6 策略", selection: Binding(
                            get: { store.library.settings.normalizedIPv6Mode },
                            set: { next in
                                // 旧值 prefer_ipv4 读作「自动」；选的档位没变就不保存，不平白改写存储。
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
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 620)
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
                .focusSection()

                if !store.lastCompileWarnings.isEmpty {
                    compileWarningsCard(store.lastCompileWarnings)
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
            }
        }
    }

    /// 钥匙串里那份配置库备份的状态。Apple TV 的配置库文件只能放在可能被系统清理的缓存目录，
    /// 每次保存后会镜像一份到钥匙串，文件被清掉时启动会自动恢复。不做镜像的平台返回 nil。
    private var libraryBackupStatus: (text: String, isFailure: Bool)? {
        switch store.libraryKeychainMirrorStatus {
        case .notApplicable:
            return nil
        case .pending:
            return ("尚未写入，下次保存配置时备份", false)
        case .upToDate:
            return ("已备份到钥匙串，配置库文件被系统清理后会自动恢复", false)
        case .failed:
            // 原因在页面顶部的常驻警告里。
            return ("备份失败，当前配置没有备份", true)
        }
    }

    /// 最近一次成功编译留下的警告：配置能用，但有些部分可能没按预期生效，值得让用户看得到。
    private func compileWarningsCard(_ warnings: [String]) -> some View {
        HStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 4) {
                Text("配置编译警告 \(warnings.count) 条")
                    .font(.headline)
                if let preview = warnings.first {
                    Text(preview)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            Button("查看全部") {
                activeSheet = .warnings(.compile(warnings))
            }
            .buttonStyle(.bordered)
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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

/// 「3 条规则」/「3 条规则（1 条已停用）」。
private func tvRuleCountSummary(_ scenario: XDialScenario) -> String {
    let disabled = scenario.rules.filter { !$0.isEnabled }.count
    return disabled > 0
        ? "\(scenario.rules.count) 条规则（\(disabled) 条已停用）"
        : "\(scenario.rules.count) 条规则"
}

/// 电视端的对象 ID 都是自动生成的，用户没法自己换一个；撞上已有对象时请他重试（会重新生成）。
private let tvObjectIDConflictMessage = "自动生成的 ID 与已有对象冲突，没有保存任何内容。请再点一次重试。"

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

/// 出口选择项。`current` 指向的对象若已不在库里，补一项「已失效」，
/// 既让 Picker 的选中值始终合法，也让用户看得出这里需要重选。
@ViewBuilder
private func tvTargetPickerOptions(for library: XDialLibrary, current: String) -> some View {
    let isKnown = current == XDialConstants.lineDirect
        || current == XDialConstants.lineBlock
        || library.groups.contains(where: { $0.id == current })
        || library.lines.contains(where: { $0.id == current })
    if !isKnown {
        Text("已失效：\(current.isEmpty ? "未设置" : current)").tag(current)
    }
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
                    Picker("兜底出口", selection: $finalLineID) {
                        tvTargetPickerOptions(for: store.library, current: finalLineID)
                    }
                    .pickerStyle(.navigationLink)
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
                        .disabled(name.tvTrimmed.isEmpty)
                }
            }
        }
    }

    private func createScenario() {
        let cleanName = name.tvTrimmed
        guard !cleanName.isEmpty else {
            errorMessage = "请输入场景名称"
            return
        }
        let scenario = XDialScenario(
            id: store.library.uniqueID(basedOn: cleanName, kind: .scenario),
            name: cleanName,
            icon: nil,
            finalLineID: finalLineID
        )
        do {
            // `createScenario` 只新建：ID 万一已被占用会报错，绝不会覆盖已有场景。
            try store.createScenario(scenario)
        } catch let error as AppStoreError {
            if case .objectIDConflict = error {
                errorMessage = tvObjectIDConflictMessage
            } else {
                errorMessage = error.localizedDescription
            }
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if setAsActive {
            // 场景已经建好：选中失败也照常关闭（留在表单里再点一次会重复创建），原因由 store 记入错误横幅。
            try? store.selectScenario(scenario.id)
        }
        dismiss()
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
            Text("实时运行日志")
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
                Text("暂无运行日志")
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

private struct TVScenarioEditorSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var scenario: XDialScenario
    @State private var newRuleSetID: String
    @State private var newRuleTargetID = XDialConstants.lineDirect
    @State private var showDeleteConfirm = false
    @State private var ruleActionTarget: XDialScenarioRule?
    @State private var errorMessage: String?

    init(store: AppStore, initialScenario: XDialScenario) {
        self.store = store
        self._scenario = State(initialValue: initialScenario)
        self._newRuleSetID = State(initialValue: store.library.ruleSets.first?.id ?? "")
    }

    var body: some View {
        let ruleSetNames = store.library.ruleSetNameMap()
        let targetNames = store.library.targetDisplayNameMap()
        return NavigationStack {
            Form {
                Section("基本信息与兜底出口") {
                    TextField("场景名称", text: $scenario.name)
                    Picker("兜底出口", selection: $scenario.finalLineID) {
                        tvTargetPickerOptions(for: store.library, current: scenario.finalLineID)
                    }
                    .pickerStyle(.navigationLink)
                    Button("保存场景设置") {
                        persist()
                    }
                }

                Section {
                    if scenario.rules.isEmpty {
                        Text("暂无分流规则，所有流量将走上方设定的兜底出口。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(scenario.rules.enumerated()), id: \.element.id) { index, rule in
                            Button {
                                ruleActionTarget = rule
                            } label: {
                                ruleRow(
                                    index: index,
                                    rule: rule,
                                    ruleSetName: ruleSetNames[rule.ruleSetID],
                                    targetName: targetNames[rule.lineID]
                                )
                            }
                        }
                    }
                } header: {
                    Text("分流规则 (\(tvRuleCountSummary(scenario)))")
                } footer: {
                    Text("规则自上而下匹配，先命中的生效，顺序就是优先级。选中一条规则可上移、下移、停用或移除；这些改动会立即保存。")
                }

                Section("添加规则") {
                    if !store.library.ruleSets.isEmpty {
                        Picker("规则集", selection: $newRuleSetID) {
                            ForEach(store.library.ruleSets) { rs in
                                Text(rs.name).tag(rs.id)
                            }
                        }
                        .pickerStyle(.navigationLink)
                        Picker("目标出口", selection: $newRuleTargetID) {
                            tvTargetPickerOptions(for: store.library, current: newRuleTargetID)
                        }
                        .pickerStyle(.navigationLink)
                        Button("添加到规则列表末尾") {
                            addRule()
                        }
                    } else {
                        Text("暂无可用规则集；可通过导入包含规则集的订阅来生成规则集。")
                            .font(.callout)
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
                        persist(dismissAfter: true)
                    }
                }
            }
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
            } message: { _ in
                Text("规则自上而下匹配，先命中的生效。")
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
            Text(tvScenarioDeletionMessage(scenario, store: store))
        }
    }

    private func ruleRow(
        index: Int,
        rule: XDialScenarioRule,
        ruleSetName: String?,
        targetName: String?
    ) -> some View {
        HStack(spacing: 16) {
            Text("\(index + 1)")
                .font(.headline.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text((ruleSetName ?? "已失效的规则集 \(rule.ruleSetID)") + (rule.invert == true ? "（取反）" : ""))
                Text("→ \(targetName ?? "已失效的出口 \(rule.lineID)")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !rule.isEnabled {
                Text("已停用")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.2), in: Capsule())
            }
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
        }
        .opacity(rule.isEnabled ? 1 : 0.55)
    }

    private func ruleActionTitle(ruleSetNames: [String: String]) -> String {
        guard let rule = ruleActionTarget,
              let index = scenario.rules.firstIndex(where: { $0.id == rule.id }) else {
            return "规则操作"
        }
        return "第 \(index + 1) 条 · \(ruleSetNames[rule.ruleSetID] ?? rule.ruleSetID)"
    }

    @ViewBuilder
    private func ruleActions(for rule: XDialScenarioRule) -> some View {
        let index = scenario.rules.firstIndex(where: { $0.id == rule.id }) ?? 0
        let lastIndex = scenario.rules.count - 1
        if index > 0 {
            Button("上移一位") { moveRule(id: rule.id, to: index - 1) }
            if index > 1 {
                Button("移到最前") { moveRule(id: rule.id, to: 0) }
            }
        }
        if index < lastIndex {
            Button("下移一位") { moveRule(id: rule.id, to: index + 1) }
            if index < lastIndex - 1 {
                Button("移到最后") { moveRule(id: rule.id, to: lastIndex) }
            }
        }
        Button(rule.isEnabled ? "停用这条规则" : "启用这条规则") {
            setRuleEnabled(id: rule.id, enabled: !rule.isEnabled)
        }
        Button("移除", role: .destructive) {
            removeRule(id: rule.id)
        }
        Button("取消", role: .cancel) {}
    }

    private func addRule() {
        let rsID = newRuleSetID.isEmpty ? (store.library.ruleSets.first?.id ?? "") : newRuleSetID
        guard !rsID.isEmpty else { return }
        let targetID = newRuleTargetID
        persist { $0.rules.append(XDialScenarioRule(ruleSetID: rsID, lineID: targetID, enabled: true)) }
    }

    private func removeRule(id: String) {
        persist { $0.rules.removeAll { $0.id == id } }
    }

    private func moveRule(id: String, to destination: Int) {
        persist { draft in
            guard let source = draft.rules.firstIndex(where: { $0.id == id }),
                  draft.rules.indices.contains(destination),
                  source != destination else {
                return
            }
            let rule = draft.rules.remove(at: source)
            draft.rules.insert(rule, at: destination)
        }
    }

    private func setRuleEnabled(id: String, enabled: Bool) {
        persist { draft in
            guard let index = draft.rules.firstIndex(where: { $0.id == id }) else { return }
            // 启用是缺省状态：写回 nil，不给原本没有该字段的规则平白加字段。
            draft.rules[index].enabled = enabled ? nil : false
        }
    }

    private func persist(dismissAfter: Bool = false, _ mutate: (inout XDialScenario) -> Void = { _ in }) {
        errorMessage = nil
        var draft = scenario
        mutate(&draft)
        draft.name = draft.name.tvTrimmed
        guard !draft.name.isEmpty else {
            errorMessage = "场景名称不能为空"
            return
        }
        // 以库里的最新对象为底，只覆盖本编辑器管理的字段，其余字段（图标等）原样保留。
        var candidate = store.library.scenarios.first(where: { $0.id == draft.id }) ?? draft
        candidate.name = draft.name
        candidate.finalLineID = draft.finalLineID
        candidate.rules = draft.rules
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

private enum TVLineTraits {
    /// tvOS 编辑器能完整编辑的线路类型。
    static let editableTypes: [(id: String, title: String)] = [
        (XDialConstants.lineTypeTailscale, "Tailscale"),
        (XDialConstants.lineTypeOpenConnect, "OpenConnect / AnyConnect"),
        (XDialConstants.lineTypeVLESS, "VLESS"),
        (XDialConstants.lineTypeTrojan, "Trojan"),
        (XDialConstants.lineTypeShadowsocks, "Shadowsocks"),
        (XDialConstants.lineTypeVMess, "VMess"),
        (XDialConstants.lineTypeHysteria2, "Hysteria2"),
        (XDialConstants.lineTypeTUIC, "TUIC"),
        (XDialConstants.lineTypeAnyTLS, "AnyTLS"),
        (XDialConstants.lineTypeSOCKS, "SOCKS5"),
        (XDialConstants.lineTypeHTTP, "HTTP"),
        (XDialConstants.lineTypeSSH, "SSH")
    ]

    static let shadowsocksMethods = [
        "aes-256-gcm",
        "aes-128-gcm",
        "chacha20-ietf-poly1305",
        "2022-blake3-aes-128-gcm",
        "2022-blake3-aes-256-gcm"
    ]

    static func title(for type: String) -> String {
        editableTypes.first(where: { $0.id == type })?.title ?? type
    }

    static func isEditable(_ type: String) -> Bool {
        editableTypes.contains(where: { $0.id == type })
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

    static func requiresPassword(_ type: String) -> Bool {
        type == XDialConstants.lineTypeShadowsocks
            || type == XDialConstants.lineTypeTrojan
            || type == XDialConstants.lineTypeHysteria2
            || type == XDialConstants.lineTypeTUIC
            || type == XDialConstants.lineTypeAnyTLS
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
}

private struct TVNewLineSheet: View {
    @Bindable var store: AppStore
    let editingLine: XDialLine?
    @Binding var actionNotice: String?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var lineType: String
    @State private var server: String
    @State private var portText: String
    @State private var username: String
    @State private var uuid: String
    @State private var secret: String
    @State private var ocCookieInput: String
    @State private var ocTOTPInput: String
    @State private var ssMethod: String
    @State private var tlsEnabled: Bool
    @State private var tlsServerName: String
    @State private var tlsInsecure: Bool
    @State private var tailscaleHostname: String
    @State private var tailscaleControlURL: String
    @State private var tailscaleAcceptRoutes: Bool
    @State private var useAsFinal: Bool
    @State private var useAsFinalTouched = false
    @State private var errorMessage: String?

    init(
        store: AppStore,
        preset: TVQuickLinePreset?,
        editingLine: XDialLine? = nil,
        actionNotice: Binding<String?>
    ) {
        self.store = store
        self.editingLine = editingLine
        self._actionNotice = actionNotice
        if let line = editingLine {
            let type = line.type
            let storedCred = line.credentialRef.flatMap { store.credentials[$0] } ?? ""
            let plainUUID = (line.uuid ?? "").tvTrimmed
            var initialUUID = ""
            var initialSecret = ""
            switch type {
            case XDialConstants.lineTypeTailscale:
                initialSecret = line.tailscale?.authKeyRef.flatMap { store.credentials[$0] } ?? ""
            case XDialConstants.lineTypeVLESS, XDialConstants.lineTypeVMess:
                initialUUID = plainUUID.isEmpty ? storedCred : plainUUID
            case XDialConstants.lineTypeTUIC:
                // 与编译器一致：有明文 uuid 时凭据是密码；否则凭据就是 UUID、没有密码。
                if plainUUID.isEmpty {
                    initialUUID = storedCred
                } else {
                    initialUUID = plainUUID
                    initialSecret = storedCred
                }
            default:
                initialSecret = storedCred
            }
            self._name = State(initialValue: line.name)
            self._lineType = State(initialValue: type)
            self._server = State(initialValue: line.server ?? "")
            self._portText = State(initialValue: line.serverPort.map(String.init) ?? "")
            self._username = State(initialValue: line.username ?? "")
            self._uuid = State(initialValue: initialUUID)
            self._secret = State(initialValue: initialSecret)
            self._ocCookieInput = State(initialValue: line.openconnect?.cookieRef.flatMap { store.credentials[$0] } ?? "")
            self._ocTOTPInput = State(initialValue: line.openconnect?.totpCredentialRef.flatMap { store.credentials[$0] } ?? "")
            self._ssMethod = State(initialValue: line.method?.tvNilIfEmpty ?? "aes-256-gcm")
            // 缺省值按编译器的解释取：nil 一律视为未开启，不当成 true。
            self._tlsEnabled = State(initialValue: TVLineTraits.compiledTLSEnabled(line.tls))
            self._tlsServerName = State(initialValue: line.tls?.serverName ?? "")
            self._tlsInsecure = State(initialValue: line.tls?.insecure ?? false)
            self._tailscaleHostname = State(initialValue: line.tailscale?.hostname ?? "")
            self._tailscaleControlURL = State(initialValue: line.tailscale?.controlURL ?? "")
            self._tailscaleAcceptRoutes = State(initialValue: line.tailscale?.acceptRoutes ?? false)
            // 开关反映真实状态：当前选中场景的兜底出口是不是这条线路。
            self._useAsFinal = State(initialValue: store.activeScenario?.finalLineID == line.id)
        } else {
            let initialType: String
            switch preset ?? .openconnect {
            case .tailscale:
                initialType = XDialConstants.lineTypeTailscale
            case .openconnect:
                initialType = XDialConstants.lineTypeOpenConnect
            }
            self._name = State(initialValue: initialType == XDialConstants.lineTypeTailscale ? "Tailscale" : "")
            self._lineType = State(initialValue: initialType)
            self._server = State(initialValue: "")
            self._portText = State(initialValue: "443")
            self._username = State(initialValue: "")
            self._uuid = State(initialValue: "")
            self._secret = State(initialValue: "")
            self._ocCookieInput = State(initialValue: "")
            self._ocTOTPInput = State(initialValue: "")
            self._ssMethod = State(initialValue: "aes-256-gcm")
            self._tlsEnabled = State(initialValue: TVLineTraits.defaultTLSEnabled(for: initialType))
            self._tlsServerName = State(initialValue: "")
            self._tlsInsecure = State(initialValue: false)
            self._tailscaleHostname = State(initialValue: "")
            self._tailscaleControlURL = State(initialValue: "")
            self._tailscaleAcceptRoutes = State(initialValue: true)
            self._useAsFinal = State(initialValue: Self.defaultUseAsFinal(type: initialType, store: store))
        }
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

    /// 协议未变时的原线路；换了协议后旧协议的专属参数不再适用。
    private var sameTypeBase: XDialLine? {
        guard let editingLine, editingLine.type == lineType else { return nil }
        return editingLine
    }

    private var hasReality: Bool {
        sameTypeBase?.tls?.reality?.enabled == true
    }

    private var effectiveTLSMode: TVLineTLSMode {
        let mode = TVLineTraits.tlsMode(for: lineType)
        // Reality 开着时编译器必然启用 TLS，开关没有意义。
        if mode == .optional && hasReality {
            return .forced
        }
        return mode
    }

    private var passwordTitle: String {
        switch lineType {
        case XDialConstants.lineTypeOpenConnect,
             XDialConstants.lineTypeSOCKS,
             XDialConstants.lineTypeHTTP:
            return "密码（可选）"
        case XDialConstants.lineTypeSSH:
            return "密码"
        default:
            return "密码（必填）"
        }
    }

    /// 原线路上存在、但 tvOS 编辑器不提供编辑的参数；保存时原样保留，在界面上如实告知。
    private var preservedAdvancedItems: [String] {
        guard let base = sameTypeBase else { return [] }
        var items: [String] = []
        if let transport = base.transport, !transport.type.isEmpty {
            items.append("传输层 \(transport.type)")
        }
        if base.tls?.reality?.enabled == true {
            items.append("Reality")
        }
        if let fingerprint = base.tls?.utlsFingerprint, !fingerprint.isEmpty {
            items.append("uTLS 指纹")
        }
        if !(base.tls?.alpn ?? []).isEmpty {
            items.append("ALPN")
        }
        if let pem = base.tls?.certificatePEM, !pem.isEmpty {
            items.append("自定义 CA 证书")
        }
        if let flow = base.flow, !flow.isEmpty {
            items.append("flow \(flow)")
        }
        if base.multiplex?.enabled == true {
            items.append("多路复用")
        }
        if let obfs = base.obfsType, !obfs.isEmpty {
            items.append("混淆 \(obfs)")
        }
        if let plugin = base.plugin, !plugin.isEmpty {
            items.append("插件 \(plugin)")
        }
        if base.detourTargetID != nil {
            items.append("前置代理")
        }
        if let group = base.openconnect?.authGroup, !group.isEmpty {
            items.append("认证组 \(group)")
        }
        if !(base.openconnect?.domains ?? []).isEmpty || !(base.tailscale?.domains ?? []).isEmpty {
            items.append("内网域名后缀")
        }
        if let exitNode = base.tailscale?.exitNode, !exitNode.isEmpty {
            items.append("Exit Node")
        }
        return items
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("线路类型与名称") {
                    if isTypeEditable {
                        Picker("线路类型", selection: $lineType) {
                            ForEach(TVLineTraits.editableTypes, id: \.id) { item in
                                Text(item.title).tag(item.id)
                            }
                        }
                        .pickerStyle(.navigationLink)
                    } else {
                        LabeledContent("线路类型", value: lineType)
                        Text("这种线路的参数请在 Mac 或 iPhone 上编辑；这里只能改名称，其余配置原样保留。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    TextField("线路名称", text: $name)
                }

                if isTypeEditable {
                    if isTailscale {
                        tailscaleSection
                    } else {
                        serverSection
                        tlsSection
                    }

                    if !preservedAdvancedItems.isEmpty {
                        Section {
                            Text("这条线路还带有电视端不提供编辑的参数：\(preservedAdvancedItems.joined(separator: "、"))。保存时原样保留。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                fallbackSection

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .navigationTitle(editingLine != nil ? "编辑线路" : (isTailscale ? "添加 Tailscale" : "添加线路"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveLine() }
                }
            }
            .onChange(of: lineType) { _, nextType in
                handleTypeChange(to: nextType)
            }
        }
    }

    private var tailscaleSection: some View {
        Section("Tailscale 配置") {
            TextField("主机名（可选，如 apple-tv）", text: $tailscaleHostname)
                .autocorrectionDisabled()
            TextField("Control URL（可选，留空用官方）", text: $tailscaleControlURL)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField("Auth Key（可选，留空则在电视扫码登录）", text: $secret)
            Toggle("接受子网路由 (accept_routes)", isOn: $tailscaleAcceptRoutes)
        }
    }

    private var serverSection: some View {
        Section("服务器与认证") {
            TextField(isOpenConnect ? "网关地址（域名、IP 或 https:// 地址）" : "服务器地址（域名或 IP）", text: $server)
                .autocorrectionDisabled()
            TextField("端口（留空默认 443）", text: $portText)
                .keyboardType(.numberPad)

            if lineType == XDialConstants.lineTypeShadowsocks {
                Picker("加密方式", selection: $ssMethod) {
                    if !TVLineTraits.shadowsocksMethods.contains(ssMethod) {
                        Text(ssMethod).tag(ssMethod)
                    }
                    ForEach(TVLineTraits.shadowsocksMethods, id: \.self) { method in
                        Text(method).tag(method)
                    }
                }
                .pickerStyle(.navigationLink)
            }

            if TVLineTraits.usesUsername(lineType) {
                TextField("用户名（可选）", text: $username)
                    .autocorrectionDisabled()
            }

            if TVLineTraits.usesUUID(lineType) {
                TextField("UUID（必填）", text: $uuid)
                    .autocorrectionDisabled()
            }

            if TVLineTraits.usesPassword(lineType) {
                SecureField(passwordTitle, text: $secret)
            }

            if isOpenConnect {
                SecureField("TOTP 密钥（可选，用于自动填动态码）", text: $ocTOTPInput)
                    .autocorrectionDisabled()
                SecureField("Cookie（SSO 可选）", text: $ocCookieInput)
                    .autocorrectionDisabled()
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
            Section {
                tlsDetailFields
            } header: {
                Text("TLS")
            } footer: {
                Text(hasReality ? "已启用 Reality，TLS 必然开启。" : "该协议强制使用 TLS，无需开关。")
            }
        case .openConnect:
            Section {
                Toggle("跳过证书校验", isOn: $tlsInsecure)
                TextField("SNI（可选，留空使用网关地址）", text: $tlsServerName)
                    .autocorrectionDisabled()
            } header: {
                Text("网关证书")
            } footer: {
                Text("仅当网关使用自签名证书或证书域名不匹配时才需要调整。")
            }
        }
    }

    @ViewBuilder
    private var tlsDetailFields: some View {
        TextField("SNI（可选，留空使用服务器地址）", text: $tlsServerName)
            .autocorrectionDisabled()
        Toggle("跳过证书校验", isOn: $tlsInsecure)
    }

    /// 这个开关改的是「当前选中的场景」，不一定是隧道正在跑的那个：标题写出场景名，两者不同时脚注点明。
    private var fallbackSection: some View {
        let scenarioName = store.activeScenario?.name ?? "默认"
        return Section {
            Toggle("设为当前选中场景「\(scenarioName)」的兜底出口", isOn: Binding(
                get: { useAsFinal },
                set: { next in
                    useAsFinal = next
                    useAsFinalTouched = true
                }
            ))
        } footer: {
            Text(fallbackFooter)
        }
    }

    private var fallbackFooter: String {
        let currentFinalID = store.activeScenario?.finalLineID ?? XDialConstants.lineDirect
        let currentFinalName = store.library.displayName(forTargetID: currentFinalID)
        let isCurrentFinal = editingLine.map { $0.id == currentFinalID } ?? false
        let effect: String
        switch (useAsFinal, isCurrentFinal) {
        case (true, true):
            effect = "这条线路现在就是该场景的兜底出口：没有命中任何规则的流量都走它。"
        case (true, false):
            effect = "保存后，该场景里没有命中任何规则的流量都会走这条线路（现在的兜底出口是「\(currentFinalName)」）。"
        case (false, true):
            effect = "关闭后保存，该场景的兜底出口会恢复为直连。"
        case (false, false):
            effect = TVLineTraits.isIntranet(lineType)
                ? "内网线路通常只承接内网流量，默认不当兜底出口；该场景的兜底出口保持「\(currentFinalName)」不变。"
                : "该场景的兜底出口保持「\(currentFinalName)」不变。"
        }
        guard let pending = store.pendingScenarioSwitch else {
            return effect
        }
        return effect + "\n注意：隧道现在运行的是场景「\(pending.running)」，这个开关改的是选中的场景「\(pending.target)」，"
            + "要等应用切换（重载隧道）之后才会影响实际流量。"
    }

    private func handleTypeChange(to nextType: String) {
        if let base = editingLine, base.type == nextType {
            tlsEnabled = TVLineTraits.compiledTLSEnabled(base.tls)
        } else {
            tlsEnabled = TVLineTraits.defaultTLSEnabled(for: nextType)
        }
        guard editingLine == nil else { return }
        if nextType == XDialConstants.lineTypeTailscale && name.tvTrimmed.isEmpty {
            name = "Tailscale"
        }
        if !useAsFinalTouched {
            useAsFinal = Self.defaultUseAsFinal(type: nextType, store: store)
        }
    }

    private func saveLine() {
        errorMessage = nil
        let cleanName = name.tvTrimmed
        guard !cleanName.isEmpty else {
            errorMessage = "请输入线路名称"
            return
        }
        if let editingLine {
            saveEditedLine(original: editingLine, name: cleanName)
        } else {
            createNewLine(name: cleanName)
        }
    }

    /// 新建：交给 `store.createLine(_:credentials:)`，线路和它的全部凭据一次保存，要么全成要么全不动。
    /// ID 万一已被占用它会拒绝，绝不会覆盖已有的线路或线路组。
    private func createNewLine(name cleanName: String) {
        // 新线路用到的凭据收在一张空表里，键就是线路上各个 `*_ref` 字段的引用名（密码 / UUID、
        // OpenConnect 的 TOTP 与 Cookie、Tailscale Auth Key），正是 `createLine` 要的格式。
        var secrets: [String: String] = [:]
        guard let line = buildEditedLine(base: nil, name: cleanName, library: store.library, credentials: &secrets) else {
            return
        }
        do {
            try store.createLine(line, credentials: secrets)
        } catch let error as AppStoreError {
            if case .objectIDConflict = error {
                errorMessage = tvObjectIDConflictMessage
            } else {
                errorMessage = error.localizedDescription
            }
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if let change = fallbackChange(in: store.library, lineID: line.id, lineName: cleanName) {
            do {
                try store.upsertScenario(change.scenario)
                actionNotice = change.notice
            } catch {
                // 线路已经建好：照常关闭（留在表单里再点保存会重复创建），失败原因由 store 记入错误横幅。
                actionNotice = "线路「\(cleanName)」已保存，但没能设为场景「\(change.scenario.name)」的兜底出口。"
            }
        }
        dismiss()
    }

    /// 编辑：线路、凭据和兜底出口的改动合成一次保存，要么全成要么全不动。
    private func saveEditedLine(original: XDialLine, name cleanName: String) {
        var updatedLib = store.library
        var updatedCreds = store.credentials
        // 以库里的最新对象为底：在原对象上改，不认识的字段一律保留。
        guard let index = updatedLib.lines.firstIndex(where: { $0.id == original.id }) else {
            errorMessage = "这条线路已经不在配置库里了（可能刚被删除），无法保存修改。"
            return
        }
        let base = updatedLib.lines[index]

        var line: XDialLine
        if isTypeEditable {
            guard let built = buildEditedLine(base: base, name: cleanName, library: updatedLib, credentials: &updatedCreds) else {
                return
            }
            line = built
        } else {
            line = base
            line.name = cleanName
        }
        updatedLib.lines[index] = line

        let stillReferenced = updatedLib.lines.reduce(into: Set<String>()) { acc, item in
            acc.formUnion(item.credentialRefs)
        }
        for ref in base.credentialRefs where !stillReferenced.contains(ref) {
            updatedCreds.removeValue(forKey: ref)
        }

        var fallbackNotice: String?
        if let change = fallbackChange(in: updatedLib, lineID: line.id, lineName: cleanName),
           let scenarioIndex = updatedLib.scenarios.firstIndex(where: { $0.id == change.scenario.id }) {
            updatedLib.scenarios[scenarioIndex] = change.scenario
            fallbackNotice = change.notice
        }

        do {
            try store.saveLibrary(updatedLib, credentials: updatedCreds)
            if let fallbackNotice {
                actionNotice = fallbackNotice
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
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
            return (scenario, "已把场景「\(scenario.name)」的兜底出口设为「\(lineName)」。")
        }
        if !useAsFinal, scenario.finalLineID == lineID {
            scenario.finalLineID = XDialConstants.lineDirect
            return (scenario, "已把场景「\(scenario.name)」的兜底出口恢复为直连。")
        }
        return nil
    }

    /// 校验输入并生成要保存的线路；校验不过时写好 `errorMessage` 并返回 nil。
    private func buildEditedLine(
        base: XDialLine?,
        name cleanName: String,
        library: XDialLibrary,
        credentials: inout [String: String]
    ) -> XDialLine? {
        let typeTitle = TVLineTraits.title(for: lineType)
        let cleanServer = server.tvTrimmed
        let cleanUser = username.tvTrimmed
        let cleanUUID = uuid.tvTrimmed
        let cleanSecret = secret.tvTrimmed
        let cleanControlURL = tailscaleControlURL.tvTrimmed

        // 编辑器层先拦住必然连不上的配置。
        var parsedPort: UInt16?
        if isTailscale {
            if !cleanControlURL.isEmpty {
                guard let components = URLComponents(string: cleanControlURL),
                      let scheme = components.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      let host = components.host, !host.isEmpty else {
                    errorMessage = "Control URL 无效：需要以 http:// 或 https:// 开头并包含主机名；用官方服务请留空。"
                    return nil
                }
            }
        } else {
            guard !cleanServer.isEmpty else {
                errorMessage = isOpenConnect ? "请输入网关地址" : "请输入服务器地址"
                return nil
            }
            guard !cleanServer.contains(where: \.isWhitespace) else {
                errorMessage = "服务器地址里不能有空格"
                return nil
            }
            let cleanPort = portText.tvTrimmed
            if cleanPort.isEmpty {
                // OpenConnect 留空交给网关默认端口；其余代理默认 443。
                parsedPort = isOpenConnect ? nil : 443
            } else if let portValue = UInt16(cleanPort), portValue > 0 {
                parsedPort = portValue
            } else {
                errorMessage = "端口必须是 1–65535 之间的数字"
                return nil
            }
            if TVLineTraits.usesUUID(lineType) {
                guard !cleanUUID.isEmpty else {
                    errorMessage = "\(typeTitle) 需要填写 UUID"
                    return nil
                }
                // sing-box 的 TUIC 出站要求标准格式 UUID，否则启动即失败。
                if lineType == XDialConstants.lineTypeTUIC, UUID(uuidString: cleanUUID) == nil {
                    errorMessage = "TUIC 的 UUID 格式不正确（应形如 xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx）"
                    return nil
                }
            }
            if TVLineTraits.requiresPassword(lineType), cleanSecret.isEmpty {
                errorMessage = lineType == XDialConstants.lineTypeTUIC
                    ? "TUIC 需要 UUID 和密码两项，请补上密码"
                    : "\(typeTitle) 需要填写密码"
                return nil
            }
        }

        var line: XDialLine
        if let base, base.type == lineType {
            line = base
        } else if let base {
            // 换了协议：旧协议的专属参数对新协议没有意义，只带走与协议无关的部分。
            line = XDialLine(
                id: base.id,
                name: cleanName,
                sourceID: base.sourceID,
                type: lineType,
                enabled: base.enabled
            )
            if let detour = base.extra?["detour"] {
                line.extra = ["detour": detour]
            }
        } else {
            // 新线路的 ID 由共享层按名称生成，会避开已有的线路、线路组和引擎保留 ID。
            line = XDialLine(id: library.uniqueID(basedOn: cleanName, kind: .line), name: cleanName, type: lineType)
        }
        line.name = cleanName
        line.type = lineType
        let lineID = line.id

        if isTailscale {
            var ts = line.tailscale ?? XDialTailscaleOptions()
            ts.controlURL = cleanControlURL.tvNilIfEmpty
            ts.hostname = tailscaleHostname.tvTrimmed.tvNilIfEmpty
            // 原值缺省（等同关闭）且开关仍关着时不回写，保持原样。
            if tailscaleAcceptRoutes || ts.acceptRoutes != nil {
                ts.acceptRoutes = tailscaleAcceptRoutes
            }
            if cleanSecret.isEmpty {
                ts.authKeyRef = nil
            } else {
                let ref = ts.authKeyRef?.tvNilIfEmpty ?? "line:\(lineID):ts-auth"
                ts.authKeyRef = ref
                credentials[ref] = cleanSecret
            }
            line.tailscale = ts
            return line
        }

        line.server = cleanServer
        line.serverPort = parsedPort
        if TVLineTraits.usesUsername(lineType) {
            line.username = cleanUser.tvNilIfEmpty
        }
        if lineType == XDialConstants.lineTypeShadowsocks {
            line.method = ssMethod
        }

        let secretRef = line.credentialRef?.tvNilIfEmpty ?? "line:\(lineID):secret"
        switch lineType {
        case XDialConstants.lineTypeVLESS, XDialConstants.lineTypeVMess:
            // 编译器明文 uuid 与凭据都认；统一放凭据存储（与订阅导入的产物一致），清掉明文。
            line.uuid = nil
            line.credentialRef = secretRef
            credentials[secretRef] = cleanUUID
        case XDialConstants.lineTypeTUIC:
            // 编译器读法：明文 uuid + 凭据里的密码。
            line.uuid = cleanUUID
            line.credentialRef = secretRef
            credentials[secretRef] = cleanSecret
        default:
            if cleanSecret.isEmpty {
                line.credentialRef = nil
            } else {
                line.credentialRef = secretRef
                credentials[secretRef] = cleanSecret
            }
        }

        if isOpenConnect {
            var oc = line.openconnect ?? XDialOpenConnectOptions(flavor: "anyconnect")
            if (oc.flavor ?? "").isEmpty {
                oc.flavor = "anyconnect"
            }
            let cleanCookie = ocCookieInput.tvTrimmed
            if cleanCookie.isEmpty {
                oc.cookieRef = nil
            } else {
                let ref = oc.cookieRef?.tvNilIfEmpty ?? "line:\(lineID):cookie"
                oc.cookieRef = ref
                credentials[ref] = cleanCookie
            }
            let cleanTOTP = ocTOTPInput.tvTrimmed
            if cleanTOTP.isEmpty {
                oc.totpCredentialRef = nil
            } else {
                let ref = oc.totpCredentialRef?.tvNilIfEmpty ?? "line:\(lineID):totp"
                oc.totpCredentialRef = ref
                credentials[ref] = cleanTOTP
            }
            line.openconnect = oc
        }

        applyTLS(to: &line)
        return line
    }

    /// 只改界面上露出来的 TLS 字段；Reality、ALPN、证书等其余内容原样保留。
    private func applyTLS(to line: inout XDialLine) {
        let cleanSNI = tlsServerName.tvTrimmed.tvNilIfEmpty
        let insecure: Bool? = tlsInsecure ? true : nil
        switch effectiveTLSMode {
        case .none:
            // 该协议编译器不读 TLS：不显示，也不清已有数据。
            break
        case .optional:
            if tlsEnabled {
                var tls = line.tls ?? XDialTLSOptions()
                tls.enabled = true
                tls.serverName = cleanSNI
                tls.insecure = insecure
                line.tls = tls
            } else if var tls = line.tls {
                // 关掉 TLS 只关开关，已填的 SNI 等留着，重新打开时还在。
                tls.enabled = false
                var residue = tls
                residue.enabled = nil
                line.tls = residue == XDialTLSOptions() ? nil : tls
            }
        case .forced:
            var tls = line.tls ?? XDialTLSOptions()
            tls.enabled = true
            tls.serverName = cleanSNI
            tls.insecure = insecure
            line.tls = tls
        case .openConnect:
            var tls = line.tls ?? XDialTLSOptions()
            tls.serverName = cleanSNI
            tls.insecure = insecure
            line.tls = tls == XDialTLSOptions() ? nil : tls
        }
    }
}
