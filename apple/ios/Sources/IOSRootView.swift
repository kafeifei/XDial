import SwiftUI

public struct IOSRootView: View {
    @Bindable var store: AppStore

    @State private var selectedTab: IOSTab = .home
    @State private var showOpenConnectSheet = false
    @State private var openConnectSheetEndpointTag: String?
    @State private var inspectingTailscale: TailscaleRuntimeSnapshot?
    @State private var actionError: String?
    /// Outcome of a library recovery action, shown once the tabs are back.
    @State private var recoveryOutcome: String?

    enum IOSTab: Hashable {
        case home
        case config
        case diagnostics
        case settings
    }

    public init(store: AppStore) {
        self.store = store
    }

    /// Challenge shown by the auth sheet: always the one of the endpoint the sheet was opened for.
    private var sheetChallenge: (endpointTag: String, challenge: OpenConnectAuthChallengeSnapshot)? {
        guard let tag = openConnectSheetEndpointTag,
              let challenge = store.openConnectEndpoints.first(where: { $0.endpointTag == tag })?.authChallenge else {
            return nil
        }
        return (tag, challenge)
    }

    /// One entry per pending challenge; changes whenever a challenge appears, advances a step or goes away.
    private var pendingOpenConnectChallengeKeys: [String] {
        store.openConnectEndpoints.compactMap { endpoint in
            endpoint.authChallenge.map { "\(endpoint.endpointTag)\u{1F}\($0.id)" }
        }
    }

    public var body: some View {
        Group {
            if store.isBootstrapped {
                tabs
            } else {
                // The store only holds a placeholder library: show nothing of it and allow no edits.
                IOSLibraryRecoveryView(store: store) { outcome in
                    recoveryOutcome = outcome
                }
            }
        }
        .onAppear {
            syncOpenConnectAuthPresentation()
        }
        .onChange(of: selectedTab) { _, _ in
            actionError = nil
        }
        .onChange(of: pendingOpenConnectChallengeKeys) { _, _ in
            syncOpenConnectAuthPresentation()
        }
        .sheet(isPresented: $showOpenConnectSheet, onDismiss: openConnectSheetDismissed) {
            openConnectSheetContent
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
        .alert(
            "配置库已就绪",
            isPresented: Binding(
                get: { recoveryOutcome != nil },
                set: { isPresented in
                    if !isPresented {
                        recoveryOutcome = nil
                    }
                }
            ),
            presenting: recoveryOutcome
        ) { _ in
            Button("好", role: .cancel) {}
        } message: { outcome in
            Text(outcome)
        }
    }

    private var tabs: some View {
        TabView(selection: $selectedTab) {
            IOSHomeTabView(
                store: store,
                inspectingTailscale: $inspectingTailscale,
                actionError: $actionError,
                onOpenConnectAuth: { endpointTag in
                    openOpenConnectAuthManually(endpointTag: endpointTag)
                }
            )
            .modifier(IOSGlobalStatusInset(store: store, actionError: $actionError))
            .tabItem {
                Label("连接", systemImage: "dial.high.fill")
            }
            .tag(IOSTab.home)

            IOSConfigView(store: store, actionError: $actionError)
                .modifier(IOSGlobalStatusInset(store: store, actionError: $actionError))
                .tabItem {
                    Label("配置", systemImage: "slider.horizontal.3")
                }
                .tag(IOSTab.config)

            IOSDiagnosticsTabView(store: store)
                .modifier(IOSGlobalStatusInset(store: store, actionError: $actionError))
                .tabItem {
                    Label("诊断", systemImage: "stethoscope")
                }
                .tag(IOSTab.diagnostics)

            IOSSettingsTabView(store: store)
                .modifier(IOSGlobalStatusInset(store: store, actionError: $actionError))
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
                .tag(IOSTab.settings)
        }
    }

    // MARK: OpenConnect authentication sheet

    @ViewBuilder
    private var openConnectSheetContent: some View {
        if let challenge = sheetChallenge {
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
                    // The store also remembers this as "not now" for the endpoint: whatever the gateway asks
                    // next is not thrown back at the user.
                    try await store.cancelOpenConnectAuth(
                        endpointTag: challenge.endpointTag,
                        challengeID: challenge.challenge.id
                    )
                }
            )
        }
    }

    /// Keeps the auth sheet in step with the pending challenges. Whether a challenge may come up by itself is the
    /// store's call (`shouldAutoPresentOpenConnectAuth`): each challenge at most once, and none at all for an
    /// endpoint the user put off, until the status card's "去认证" asks for it again. The sheet is only closed
    /// here when its challenge is really gone: a challenge the store keeps across a trip to the background
    /// (authenticator app) leaves the keys, and with them the sheet, untouched.
    private func syncOpenConnectAuthPresentation() {
        if showOpenConnectSheet {
            if let shown = sheetChallenge {
                // Still on screen, possibly advanced to the next step: that step has been shown as well.
                store.markOpenConnectAuthPresented(endpointTag: shown.endpointTag, challengeID: shown.challenge.id)
                return
            }
            if let next = nextAutoPresentableChallenge() {
                presentOpenConnectAuth(endpointTag: next.endpointTag, challengeID: next.challengeID)
            } else {
                showOpenConnectSheet = false
            }
            return
        }
        if let next = nextAutoPresentableChallenge() {
            presentOpenConnectAuth(endpointTag: next.endpointTag, challengeID: next.challengeID)
        }
    }

    private func nextAutoPresentableChallenge() -> (endpointTag: String, challengeID: String)? {
        for endpoint in store.openConnectEndpoints {
            guard let challenge = endpoint.authChallenge,
                  store.shouldAutoPresentOpenConnectAuth(endpointTag: endpoint.endpointTag, challengeID: challenge.id) else {
                continue
            }
            return (endpoint.endpointTag, challenge.id)
        }
        return nil
    }

    private func presentOpenConnectAuth(endpointTag: String, challengeID: String) {
        openConnectSheetEndpointTag = endpointTag
        showOpenConnectSheet = true
        store.markOpenConnectAuthPresented(endpointTag: endpointTag, challengeID: challengeID)
    }

    /// The sheet went away while its challenge is still waiting: the user closed it by hand (swiped it down, or
    /// pressed "取消", which the store has recorded already). That is a "not now" for the endpoint, so its later
    /// challenges wait for "去认证" too. A sheet closed because its challenge went away records nothing.
    private func openConnectSheetDismissed() {
        guard let shown = sheetChallenge else { return }
        store.deferOpenConnectAuth(endpointTag: shown.endpointTag)
    }

    /// "去认证" on the status card: the user asked for it, so the store drops its "already shown" / "put off" marks.
    private func openOpenConnectAuthManually(endpointTag: String) {
        store.clearOpenConnectAuthPresentation(endpointTag: endpointTag)
        guard let challenge = store.openConnectEndpoints
            .first(where: { $0.endpointTag == endpointTag })?.authChallenge else {
            return
        }
        presentOpenConnectAuth(endpointTag: endpointTag, challengeID: challenge.id)
    }
}

// MARK: - Library Recovery (replaces the tabs until the library is loaded)

/// While the library is not loaded the store only holds a placeholder default library. Showing it as the user's
/// configuration, connecting with it or editing it would be wrong, so this screen stands in for all four tabs and
/// offers the recovery actions that fit the failure.
private struct IOSLibraryRecoveryView: View {
    let store: AppStore
    /// Called with a message worth keeping on screen after the tabs are back (backup file name, …).
    let onRecovered: (String) -> Void

    /// Last failure seen, kept on screen while a retry clears and re-evaluates `store.bootstrapFailure`.
    @State private var shownFailure: BootstrapFailure?
    @State private var isWorking = false
    @State private var actionError: String?
    @State private var confirmSkipMigration = false
    @State private var confirmBackupAndReset = false

    var body: some View {
        let failure = store.bootstrapFailure ?? shownFailure
        return NavigationStack {
            Group {
                if let failure {
                    failureContent(failure)
                } else {
                    loadingContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(XDialTheme.windowCanvas)
            .navigationTitle("XDial")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onAppear {
            if let current = store.bootstrapFailure {
                shownFailure = current
            }
        }
        .onChange(of: store.bootstrapFailure) { _, next in
            if let next {
                shownFailure = next
            }
        }
        .alert("跳过旧版迁移？", isPresented: $confirmSkipMigration) {
            Button("取消", role: .cancel) {}
            Button("跳过并新建") {
                Task { await skipLegacyMigration() }
            }
        } message: {
            Text("会创建一个全新的空白配置库，旧版里的线路、订阅和场景不会带过来，需要重新导入。旧版配置库文件不会被改动，但之后不会再自动迁移它。")
        }
        .alert("备份并重置配置库？", isPresented: $confirmBackupAndReset) {
            Button("取消", role: .cancel) {}
            Button("备份并重置", role: .destructive) {
                Task { await backupAndReset() }
            }
        } message: {
            Text("无法读取的配置库文件会改名保留为备份，然后创建一个全新的空白配置库。原来的线路、订阅和场景不会出现在新库里，需要重新导入。备份留在 App 的数据目录中，供日后排查或恢复。")
        }
    }

    private var loadingContent: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在加载配置库…")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func failureContent(_ failure: BootstrapFailure) -> some View {
        // A bootstrap run clears `store.bootstrapFailure` first: nil here means one is in progress.
        let isReloading = isWorking || store.bootstrapFailure == nil
        return ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 44))
                    .foregroundStyle(XDialTheme.failed)
                    .padding(.top, 12)

                Text(failure.title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)

                Text("配置库没有加载成功。在它恢复之前，这里不显示线路、订阅和场景，连接、切换场景、编辑和导入也都不可用，以免把空白配置当成你的配置。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                VStack(alignment: .leading, spacing: 8) {
                    Text("原因")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(failure.message)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                    Divider()
                    Text(failure.recoveryHint)
                        .font(.footnote)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                if store.connectionPhase.isActive {
                    runningTunnelCard
                }

                if let actionError {
                    Label(actionError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(XDialTheme.failed)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                recoveryButtons(failure, isReloading: isReloading)

                Text("应用版本 \(BuildIdentity.versionDisplayString)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding()
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
    }

    private var runningTunnelCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.horizontal.circle.fill")
                .foregroundStyle(XDialTheme.phaseColor(store.connectionPhase))
            VStack(alignment: .leading, spacing: 2) {
                Text("隧道仍在运行")
                    .font(.subheadline.weight(.semibold))
                Text("它用的是上次启动时的配置。配置库恢复前无法重新连接，断开后要等恢复才能再连。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("断开") {
                Task { await store.disconnect() }
            }
            .buttonStyle(.bordered)
            .tint(XDialTheme.failed)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func recoveryButtons(_ failure: BootstrapFailure, isReloading: Bool) -> some View {
        VStack(spacing: 10) {
            if failure.canRetry {
                Button {
                    Task { await retry() }
                } label: {
                    HStack(spacing: 8) {
                        if isReloading {
                            ProgressView()
                        }
                        Text(isReloading ? "正在重新加载…" : "重试")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
            }

            if failure.canSkipLegacyMigration {
                Button {
                    confirmSkipMigration = true
                } label: {
                    Text("跳过旧版迁移，从全新配置开始")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
            }

            if failure.canBackupAndReset {
                Button(role: .destructive) {
                    confirmBackupAndReset = true
                } label: {
                    Text("备份损坏的配置库并重置")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
            }
        }
        .disabled(isReloading)
    }

    // MARK: Actions

    private func retry() async {
        actionError = nil
        isWorking = true
        defer { isWorking = false }
        await store.retryBootstrap()
    }

    private func skipLegacyMigration() async {
        actionError = nil
        isWorking = true
        defer { isWorking = false }
        do {
            try await store.skipLegacyMigrationAndStartFresh()
            guard store.isBootstrapped else { return }
            // The alert carries the outcome; the store's own notice would only repeat it.
            store.clearNotice()
            onRecovered("已跳过旧版迁移，现在是全新的空白配置库。旧版配置库文件没有被改动。")
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func backupAndReset() async {
        actionError = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let backupURL = try await store.backupUnreadableLibraryAndReset()
            guard store.isBootstrapped else {
                if let backupURL {
                    actionError = "原配置库已备份为 \(backupURL.lastPathComponent)，但重新加载仍然失败，原因见上。"
                }
                return
            }
            store.clearNotice()
            if let backupURL {
                onRecovered("无法读取的配置库已备份为 \(backupURL.lastPathComponent)，现在是全新的空白配置库。")
            } else {
                onRecovered("这次配置库读取成功了，没有备份也没有重置，原来的配置都还在。")
            }
        } catch {
            actionError = error.localizedDescription
        }
    }
}

// MARK: - Global Status Bar (visible on every tab)

/// Pins the pending-changes banner, subscription warnings and `store.lastError` / `store.lastNotice` above the tab
/// bar of every tab, so edits made under "配置" / "设置" never look applied while the tunnel still runs the old config.
private struct IOSGlobalStatusInset: ViewModifier {
    let store: AppStore
    @Binding var actionError: String?

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            IOSGlobalStatusBar(store: store, actionError: $actionError)
        }
    }
}

private struct IOSGlobalStatusBar: View {
    let store: AppStore
    @Binding var actionError: String?

    /// Set only while this bar's own "应用" is running; `store.isBusy` alone also covers imports and refreshes.
    @State private var isApplying = false
    @State private var shownWarningReport: IOSSubscriptionWarningPresentation?
    /// The report the open sheet is showing, so closing it only clears that one (not a newer report).
    @State private var viewedWarningReport: SubscriptionWarningReport?

    private static let noticeAutoDismissSeconds: UInt64 = 8

    var body: some View {
        let showsPending = store.connectionPhase.isConnected && store.hasPendingRuntimeChanges
        let errorText = actionError ?? store.lastError
        let noticeText = errorText == nil ? store.lastNotice : nil
        let warningReport = store.lastSubscriptionWarningReport

        // The container is always there (empty = no height) so the warning sheet outlives the rows that opened it.
        return VStack(spacing: 0) {
            if showsPending || errorText != nil || noticeText != nil || warningReport != nil {
                VStack(spacing: 8) {
                    if let errorText {
                        messageRow(errorText, symbol: "exclamationmark.triangle.fill", tint: XDialTheme.failed) {
                            actionError = nil
                            store.clearError()
                        }
                    } else if let noticeText {
                        messageRow(noticeText, symbol: "checkmark.circle.fill", tint: XDialTheme.connected) {
                            store.clearNotice()
                        }
                        .task(id: noticeText) {
                            try? await Task.sleep(nanoseconds: Self.noticeAutoDismissSeconds * 1_000_000_000)
                            if !Task.isCancelled, store.lastNotice == noticeText {
                                store.clearNotice()
                            }
                        }
                    }

                    if let warningReport {
                        subscriptionWarningRow(warningReport)
                    }

                    if showsPending {
                        PendingRuntimeChangesBanner(
                            compact: true,
                            isApplying: isApplying,
                            scenarioSwitch: store.pendingScenarioSwitch,
                            errorMessage: store.pendingRuntimeChangesError,
                            onApply: {
                                Task { await applyPendingChanges() }
                            }
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(.bar)
                .overlay(alignment: .top) {
                    Divider()
                }
            }
        }
        .sheet(item: $shownWarningReport, onDismiss: {
            // Seen in full: drop it, unless a newer report replaced it meanwhile.
            if let viewed = viewedWarningReport, store.lastSubscriptionWarningReport == viewed {
                store.clearSubscriptionWarningReport()
            }
            viewedWarningReport = nil
        }) { presentation in
            IOSWarningListSheet(
                title: "订阅警告",
                summary: Self.warningHeadline(presentation.report),
                warnings: presentation.report.warnings
            )
        }
    }

    private static func warningHeadline(_ report: SubscriptionWarningReport) -> String {
        let operation: String
        switch report.operation {
        case .imported: operation = "导入"
        case .refreshed: operation = "刷新"
        case .autoUpdated: operation = "自动更新"
        }
        return "订阅「\(report.sourceName)」\(operation)时有 \(report.warnings.count) 条警告"
    }

    /// The notice only quotes the first two warnings and fades after a few seconds; this row stays until the
    /// user has looked at the full list or dismisses it.
    private func subscriptionWarningRow(_ report: SubscriptionWarningReport) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.bubble.fill")
                .font(.caption)
                .foregroundStyle(XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.warningHeadline(report))
                    .font(.caption)
                    .lineLimit(2)
                Button(report.warnings.count > 1 ? "查看全部 \(report.warnings.count) 条警告" : "查看警告") {
                    viewedWarningReport = report
                    shownWarningReport = IOSSubscriptionWarningPresentation(report: report)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("关闭") {
                store.clearSubscriptionWarningReport()
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(XDialTheme.connecting.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func messageRow(
        _ text: String,
        symbol: String,
        tint: Color,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("关闭", action: onDismiss)
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// With a scenario switch pending this also switches scenarios; when the saved configuration does not compile
    /// (`store.pendingRuntimeChangesError`) it fails and the reason lands in the error row above.
    private func applyPendingChanges() async {
        guard !isApplying else { return }
        actionError = nil
        isApplying = true
        defer { isApplying = false }
        do {
            try await store.applyPendingChanges()
        } catch {
            if !AppStoreError.isUserCancellation(error) {
                actionError = error.localizedDescription
            }
        }
    }
}

private struct IOSSubscriptionWarningPresentation: Identifiable {
    let id = UUID()
    let report: SubscriptionWarningReport
}

/// Full list behind a "查看全部 N 条警告" entry.
private struct IOSWarningListSheet: View {
    let title: String
    let summary: String
    let warnings: [String]

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Array(warnings.enumerated()), id: \.offset) { index, warning in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(index + 1)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(warning)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    Text(summary)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") {
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - 1. Home Tab

private struct IOSHomeTabView: View {
    let store: AppStore
    @Binding var inspectingTailscale: TailscaleRuntimeSnapshot?
    @Binding var actionError: String?
    let onOpenConnectAuth: (String) -> Void

    @State private var migrationReport: IOSMigrationReportPresentation?
    /// Last error seen per OpenConnect endpoint, kept until that endpoint connects or the tunnel goes away,
    /// so a retry that flips the state back to "connecting" does not hide why the previous attempt failed.
    @State private var openConnectLastErrors: [String: String] = [:]

    var body: some View {
        let targetNames = store.library.targetDisplayNameMap()
        let scenarioGroups = store.activeScenarioReferencedGroups
        return NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    heroConnectionCard

                    if let reason = store.automaticReconnectStoppedReason {
                        reconnectStoppedCard(reason)
                    }

                    if store.isCommandStreamUnavailable {
                        commandStreamUnavailableCard
                    }

                    if let summary = store.migrationSummary {
                        migrationCard(summary)
                    }

                    if !store.openConnectEndpoints.isEmpty {
                        ForEach(store.openConnectEndpoints) { endpoint in
                            openConnectCard(
                                endpoint,
                                displayName: targetNames[endpoint.endpointTag] ?? endpoint.endpointTag
                            )
                        }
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
        .onAppear {
            rememberOpenConnectErrors(store.openConnectEndpoints)
        }
        .onChange(of: store.openConnectEndpoints) { _, endpoints in
            rememberOpenConnectErrors(endpoints)
        }
        .sheet(item: $migrationReport) { report in
            IOSMigrationReportSheet(report: report) {
                store.dismissMigrationSummary()
            }
        }
    }

    // MARK: Primary connection button

    private enum PrimaryAction {
        case connect
        case cancel
        case disconnect

        var title: String {
            switch self {
            case .connect: return "连接"
            case .cancel: return "取消"
            case .disconnect: return "断开"
            }
        }

        var stopsTunnel: Bool {
            self != .connect
        }
    }

    /// `store.isConnectInFlight` covers every connect in progress (this button, a scenario card, an automatic
    /// reconnect, a queued request), including the pre-flight where the tunnel phase still reads "disconnected".
    private var primaryAction: PrimaryAction {
        switch store.connectionPhase {
        case .connected, .reasserting:
            return .disconnect
        case .connecting:
            return .cancel
        case .disconnected, .disconnecting, .failed:
            return store.isConnectInFlight ? .cancel : .connect
        }
    }

    /// The tunnel is down but something is on its way: a connect in flight or an armed automatic reconnect.
    private var isWaitingToConnect: Bool {
        !store.connectionPhase.isConnected && (store.isConnectInFlight || store.isAutomaticReconnectScheduled)
    }

    /// Status line under the scenario name. The tunnel phase alone reads "未连接" during the pre-flight of a
    /// connect and while an automatic reconnect waits for its delay / the network; spell those states out.
    private var connectionStatusText: String {
        let phase = store.connectionPhase
        if store.isConnectInFlight {
            switch phase {
            case .connected, .reasserting:
                return "正在重载隧道…"
            case .connecting, .disconnecting:
                return phase.localizedLabel
            case .disconnected, .failed:
                return "正在准备连接…"
            }
        }
        if store.isAutomaticReconnectScheduled, !phase.isActive {
            return "等待自动重连…"
        }
        return phase.localizedLabel
    }

    /// The failure the status line no longer shows while a retry is under way.
    private var connectionStatusDetail: String? {
        if isWaitingToConnect, case .failed(let message) = store.connectionPhase {
            return "上次失败：\(message)"
        }
        return nil
    }

    private var heroConnectionCard: some View {
        let phaseColor = isWaitingToConnect ? XDialTheme.connecting : XDialTheme.phaseColor(store.connectionPhase)
        let action = primaryAction
        return VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    // While connected this is the scenario the tunnel really runs; a different selection is
                    // spelled out by the pending banner ("应用后切到…"). `pendingScenarioSwitch.running` comes
                    // first so the title matches that banner even when the running scenario was deleted
                    // meanwhile (it is no longer in the library, so `appliedScenario` is nil).
                    Text(
                        store.pendingScenarioSwitch?.running
                            ?? store.appliedScenario?.name
                            ?? store.activeScenario?.name
                            ?? "默认直连"
                    )
                        .font(.title2.bold())
                    HStack(spacing: 6) {
                        Circle()
                            .fill(phaseColor)
                            .frame(width: 9, height: 9)
                        Text(connectionStatusText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let detail = connectionStatusDetail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Button {
                    Task { await performPrimaryAction(action) }
                } label: {
                    Text(action.title)
                        .font(.headline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(action.stopsTunnel ? XDialTheme.failed : XDialTheme.accent)
                // Stopping (disconnect / cancel a connect in flight) must always be reachable; only a fresh
                // connect is held back while another operation (import, refresh, …) is running.
                .disabled(!action.stopsTunnel && store.isBusy)
            }

            if store.isAutomaticReconnectScheduled, action == .connect {
                HStack(spacing: 8) {
                    Text("网络恢复或等待时间到了会自动重连，也可以现在点「连接」。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("停止自动重连") {
                        Task { await store.disconnect() }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                }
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

    // MARK: Connection hints

    private func reconnectStoppedCard(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundStyle(XDialTheme.failed)
            VStack(alignment: .leading, spacing: 2) {
                Text("已停止自动重连")
                    .font(.subheadline.weight(.semibold))
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(5)
            }
            Spacer(minLength: 8)
            Button("重新连接") {
                Task { await connect() }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(store.isConnectInFlight)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(XDialTheme.failed.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var commandStreamUnavailableCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .foregroundStyle(XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 2) {
                Text("实时状态暂不可用（流量、节点与认证提示可能不更新）")
                    .font(.subheadline.weight(.semibold))
                Text("隧道本身仍在运行，App 会在后台继续重试。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(XDialTheme.connecting.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: Legacy migration report

    private func migrationCard(_ summary: MigrationSummary) -> some View {
        let warningText = summary.warnings.isEmpty ? "没有警告" : "\(summary.warnings.count) 条警告"
        let dateText = store.migrationSummaryDate.map { " · " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        return Button {
            migrationReport = IOSMigrationReportPresentation(summary: summary, date: store.migrationSummaryDate)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox.fill")
                    .foregroundStyle(summary.warnings.isEmpty ? XDialTheme.connected : XDialTheme.connecting)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已从旧版配置库迁移")
                        .font(.subheadline.weight(.semibold))
                    Text("\(summary.importedProfiles) 个配置、\(summary.importedLines) 条线路 · \(warningText)\(dateText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("点开查看完整迁移报告")
                        .font(.caption2)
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

    // MARK: OpenConnect status card

    private struct OpenConnectPresentation {
        let label: String
        let symbol: String
        let tint: Color
    }

    private static func openConnectPresentation(for endpoint: OpenConnectRuntimeSnapshot) -> OpenConnectPresentation {
        if endpoint.authChallenge != nil {
            return OpenConnectPresentation(label: "等待认证", symbol: "key.fill", tint: XDialTheme.connecting)
        }
        // State strings mirror sing-box `adapter.OpenConnectState*`.
        switch endpoint.state {
        case "connected":
            return OpenConnectPresentation(label: "已连接", symbol: "lock.shield.fill", tint: XDialTheme.connected)
        case "connecting":
            return OpenConnectPresentation(label: "正在连接", symbol: "lock.shield", tint: XDialTheme.connecting)
        case "auth-pending":
            return OpenConnectPresentation(label: "等待认证", symbol: "key.fill", tint: XDialTheme.connecting)
        case "error":
            return OpenConnectPresentation(label: "连接出错", symbol: "exclamationmark.shield.fill", tint: XDialTheme.failed)
        default:
            return OpenConnectPresentation(
                label: endpoint.state.isEmpty ? "状态未知" : endpoint.state,
                symbol: "lock.shield",
                tint: Color.secondary
            )
        }
    }

    private static func currentOpenConnectError(_ endpoint: OpenConnectRuntimeSnapshot) -> String? {
        for candidate in [endpoint.error, endpoint.authChallenge?.error] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private func rememberOpenConnectErrors(_ endpoints: [OpenConnectRuntimeSnapshot]) {
        let liveTags = Set(endpoints.map(\.endpointTag))
        var next = openConnectLastErrors.filter { liveTags.contains($0.key) }
        for endpoint in endpoints {
            if let message = Self.currentOpenConnectError(endpoint) {
                next[endpoint.endpointTag] = message
            } else if endpoint.state == "connected" {
                next[endpoint.endpointTag] = nil
            }
        }
        if next != openConnectLastErrors {
            openConnectLastErrors = next
        }
    }

    private func openConnectCard(_ endpoint: OpenConnectRuntimeSnapshot, displayName: String) -> some View {
        let presentation = Self.openConnectPresentation(for: endpoint)
        let currentError = Self.currentOpenConnectError(endpoint)
        let previousError = currentError == nil ? openConnectLastErrors[endpoint.endpointTag] : nil

        var statusParts = [presentation.label]
        let detail = endpoint.stateText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty, detail.caseInsensitiveCompare(endpoint.state) != .orderedSame {
            statusParts.append(detail)
        }
        if endpoint.state == "connected", let address = endpoint.ipv4.first ?? endpoint.ipv6.first {
            statusParts.append("内网地址 \(address)")
        }
        let challengeHint: String? = endpoint.authChallenge.flatMap { challenge in
            let message = challenge.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? "网关在等你完成登录，点「去认证」继续" : message
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: presentation.symbol)
                    .foregroundStyle(presentation.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("OpenConnect · \(displayName)")
                        .font(.subheadline.weight(.semibold))
                    Text(statusParts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let challengeHint {
                        Text(challengeHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: 8)
                if endpoint.authChallenge != nil {
                    Button("去认证") {
                        onOpenConnectAuth(endpoint.endpointTag)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(XDialTheme.connecting)
                }
            }

            if let currentError {
                Text(currentError)
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
                    .lineLimit(4)
            } else if let previousError {
                Text("最近一次错误：\(previousError)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            endpoint.authChallenge != nil ? XDialTheme.connecting.opacity(0.12) : XDialTheme.cardSurface,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    // MARK: Quick groups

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

    // MARK: Actions

    private func performPrimaryAction(_ action: PrimaryAction) async {
        actionError = nil
        switch action {
        case .disconnect, .cancel:
            await store.disconnect()
        case .connect:
            await connect()
        }
    }

    private func connect() async {
        actionError = nil
        do {
            try await store.connect()
        } catch {
            report(error)
        }
    }

    /// A connect cancelled by the user's own later disconnect is an outcome they asked for, not an error.
    private func report(_ error: Error) {
        if !AppStoreError.isUserCancellation(error) {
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
            report(error)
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

// MARK: - Legacy Migration Report Sheet

/// Value snapshot of `store.migrationSummary`, so the sheet keeps its content while "知道了" clears the store's copy.
private struct IOSMigrationReportPresentation: Identifiable {
    let id = UUID()
    let importedProfiles: Int
    let importedLines: Int
    let importedRuleSets: Int
    let importedScenarios: Int
    let warnings: [String]
    let date: Date?

    init(summary: MigrationSummary, date: Date?) {
        self.importedProfiles = summary.importedProfiles
        self.importedLines = summary.importedLines
        self.importedRuleSets = summary.importedRuleSets
        self.importedScenarios = summary.importedScenarios
        self.warnings = summary.warnings
        self.date = date
    }
}

private struct IOSMigrationReportSheet: View {
    let report: IOSMigrationReportPresentation
    /// "知道了": hide the report for good.
    let onAcknowledge: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("迁移结果") {
                    LabeledContent("配置", value: "\(report.importedProfiles) 个")
                    LabeledContent("线路", value: "\(report.importedLines) 条")
                    LabeledContent("规则集", value: "\(report.importedRuleSets) 个")
                    LabeledContent("场景", value: "\(report.importedScenarios) 个")
                    if let date = report.date {
                        LabeledContent("迁移时间", value: date.formatted(date: .abbreviated, time: .shortened))
                    }
                }

                Section {
                    if report.warnings.isEmpty {
                        Text("没有警告，旧版配置库里的内容都已迁移。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(report.warnings.enumerated()), id: \.offset) { _, warning in
                            Text(warning)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("警告与跳过项（\(report.warnings.count)）")
                } footer: {
                    Text("这里列出的项目没有迁移过来或迁移时做了调整，需要的话请手动补上。点「知道了」后这份报告不再显示；点「以后再看」会保留首页的入口。旧版配置库文件没有被改动。")
                }
            }
            .navigationTitle("旧版迁移报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("以后再看") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") {
                        onAcknowledge()
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - 3. Diagnostics Tab

private struct IOSDiagnosticsTabView: View {
    let store: AppStore

    @State private var showsCompileWarnings = false

    var body: some View {
        NavigationStack {
            List {
                if !store.lastCompileWarnings.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $showsCompileWarnings) {
                            ForEach(Array(store.lastCompileWarnings.enumerated()), id: \.offset) { _, warning in
                                Text(warning)
                                    .font(.caption)
                                    .textSelection(.enabled)
                            }
                        } label: {
                            Label("配置编译警告 \(store.lastCompileWarnings.count) 条", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(XDialTheme.connecting)
                        }
                    } footer: {
                        Text("来自最近一次成功编译。连接不受影响，但警告提到的配置项可能没有按你写的方式生效。")
                    }
                }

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
            if store.isCommandStreamUnavailable {
                Label("实时状态通道暂不可用，日志可能没有更新。", systemImage: "antenna.radiowaves.left.and.right.slash")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.connecting)
            }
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

// MARK: - 4. Settings Tab

private struct IOSSettingsTabView: View {
    let store: AppStore

    private enum DNSField: Hashable {
        case server
        case path
    }

    @State private var remoteDNSServerDraft = ""
    @State private var remoteDNSPathDraft = ""
    @State private var settingsError: String?
    @State private var settingsNotice: String?
    @FocusState private var focusedDNSField: DNSField?

    private static let defaultDNSServer = "1.1.1.1"
    private static let defaultDNSPath = "/dns-query"

    private var storedDNSServer: String {
        store.library.settings.remoteDNSServer ?? ""
    }

    private var storedDNSPath: String {
        store.library.settings.remoteDNSPath ?? ""
    }

    private var isDNSDraftDirty: Bool {
        remoteDNSServerDraft.trimmingCharacters(in: .whitespacesAndNewlines) != storedDNSServer
            || remoteDNSPathDraft.trimmingCharacters(in: .whitespacesAndNewlines) != storedDNSPath
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("IPv6", selection: Binding(
                        get: { store.library.settings.normalizedIPv6Mode },
                        set: { next in
                            // Same option as what is already shown (a stored legacy `prefer_ipv4` reads as "自动"): no write-back.
                            guard next != store.library.settings.normalizedIPv6Mode else {
                                return
                            }
                            settingsError = nil
                            settingsNotice = nil
                            do {
                                try store.updateSettings { $0.normalizedIPv6Mode = next }
                            } catch {
                                settingsError = error.localizedDescription
                            }
                        }
                    )) {
                        ForEach(XDialIPv6Mode.selectableModes) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                } header: {
                    Text("网络")
                } footer: {
                    Text(XDialIPv6Mode.selectableModes.map { "\($0.displayName)：\($0.detail)。" }.joined(separator: "\n"))
                }

                Section {
                    LabeledContent("DoH 服务器") {
                        TextField(Self.defaultDNSServer, text: $remoteDNSServerDraft)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.done)
                            .focused($focusedDNSField, equals: .server)
                            .onSubmit { commitDNSSettings() }
                    }

                    LabeledContent("DoH 路径") {
                        TextField(Self.defaultDNSPath, text: $remoteDNSPathDraft)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.done)
                            .focused($focusedDNSField, equals: .path)
                            .onSubmit { commitDNSSettings() }
                    }

                    if isDNSDraftDirty {
                        HStack {
                            Button("保存 DNS 设置") {
                                commitDNSSettings()
                                focusedDNSField = nil
                            }
                            Spacer()
                            Button("还原") {
                                focusedDNSField = nil
                                syncDNSDrafts()
                                settingsError = nil
                            }
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }

                    if let settingsError {
                        Text(settingsError)
                            .foregroundStyle(XDialTheme.failed)
                            .font(.callout)
                    } else if let settingsNotice {
                        Text(settingsNotice)
                            .foregroundStyle(XDialTheme.connected)
                            .font(.callout)
                    }
                } header: {
                    Text("远端 DNS（DoH）")
                } footer: {
                    Text("留空使用默认 \(Self.defaultDNSServer) 与 \(Self.defaultDNSPath)。输入完按回车、离开输入框或点「保存」才会写入；格式不对不会保存。")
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
                settingsError = nil
            }
            .onDisappear {
                settingsNotice = nil
            }
            .onChange(of: focusedDNSField) { previous, _ in
                // Leaving a DNS field commits the draft (validated); an invalid draft is reported and not written.
                if previous != nil {
                    commitDNSSettings()
                }
            }
            .onChange(of: store.library.settings.remoteDNSServer) { _, _ in
                if focusedDNSField == nil {
                    remoteDNSServerDraft = storedDNSServer
                }
            }
            .onChange(of: store.library.settings.remoteDNSPath) { _, _ in
                if focusedDNSField == nil {
                    remoteDNSPathDraft = storedDNSPath
                }
            }
        }
    }

    // MARK: DNS draft handling

    private func syncDNSDrafts() {
        remoteDNSServerDraft = storedDNSServer
        remoteDNSPathDraft = storedDNSPath
    }

    private func commitDNSSettings() {
        let server = remoteDNSServerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var path = remoteDNSPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard server != storedDNSServer || path != storedDNSPath else {
            settingsError = nil
            return
        }

        if let problem = Self.dohServerProblem(server) ?? Self.dohPathProblem(path) {
            settingsError = problem
            settingsNotice = nil
            return
        }
        if !path.isEmpty, !path.hasPrefix("/") {
            path = "/" + path
        }

        do {
            try store.updateSettings { settings in
                settings.remoteDNSServer = server.isEmpty ? nil : server
                settings.remoteDNSPath = path.isEmpty ? nil : path
            }
            remoteDNSServerDraft = server
            remoteDNSPathDraft = path
            settingsError = nil
            settingsNotice = "DNS 设置已保存"
        } catch {
            settingsError = error.localizedDescription
            settingsNotice = nil
        }
    }

    /// Accepts what `core/compiler` `normalizeRemoteDoHEndpoint` understands: an IP / hostname, `host:port`,
    /// `[v6]:port`, or a full `https://host[:port][/path]` URL. Returns a user-facing problem, or nil when valid.
    private static func dohServerProblem(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        if raw.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return "DoH 服务器不能包含空格"
        }

        if raw.contains("://") {
            guard let components = URLComponents(string: raw),
                  components.scheme?.lowercased() == "https",
                  let host = components.host,
                  !host.isEmpty else {
                return "DoH 服务器写成网址时必须是 https://主机名 的形式"
            }
            if let port = components.port, !(1...65535).contains(port) {
                return "DoH 服务器端口必须在 1–65535 之间"
            }
            return nil
        }

        var host = raw
        var portText: String?
        if raw.hasPrefix("[") {
            guard let closing = raw.firstIndex(of: "]") else {
                return "DoH 服务器的 IPv6 地址缺少右括号"
            }
            host = String(raw[raw.index(after: raw.startIndex)..<closing])
            let rest = raw[raw.index(after: closing)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else {
                    return "DoH 服务器格式应为 [IPv6]:端口"
                }
                portText = String(rest.dropFirst())
            }
        } else if raw.filter({ $0 == ":" }).count == 1, let colon = raw.firstIndex(of: ":") {
            host = String(raw[..<colon])
            portText = String(raw[raw.index(after: colon)...])
        }

        if let portText {
            guard let port = Int(portText), (1...65535).contains(port) else {
                return "DoH 服务器端口必须在 1–65535 之间"
            }
        }
        guard isIPAddressLiteral(host) || isHostname(host) else {
            return "DoH 服务器应为 IP、域名或 https:// 网址"
        }
        return nil
    }

    private static func dohPathProblem(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        if raw.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return "DoH 路径不能包含空格"
        }
        if raw.contains("://") {
            return "DoH 路径只填路径部分（如 /dns-query），不要带主机名"
        }
        return nil
    }

    private static func isIPAddressLiteral(_ host: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return host.withCString { cString in
            inet_pton(AF_INET, cString, &v4) == 1 || inet_pton(AF_INET6, cString, &v6) == 1
        }
    }

    private static func isHostname(_ host: String) -> Bool {
        let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard !trimmed.isEmpty, trimmed.count <= 253 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        for label in trimmed.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty, label.count <= 63,
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                return false
            }
        }
        return true
    }
}
