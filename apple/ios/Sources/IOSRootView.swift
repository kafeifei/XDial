import SwiftUI
import os

public struct IOSRootView: View {
    @Bindable var store: AppStore

    @State private var selectedTab: IOSTab = .home
    @State private var showOpenConnectSheet = false
    @State private var openConnectSheetEndpointTag: String?
    /// A sheet that was just taken down is still animating out; the next one waits until it is gone.
    @State private var isOpenConnectSheetLeaving = false
    /// The step last shown in the sheet. It stays on screen while the sheet animates out (the live challenge is
    /// usually gone by then) and while a "取消" is on its way to the gateway.
    @State private var lastShownOpenConnectChallenge: ShownOpenConnectChallenge?
    /// The step last submitted from the sheet. Closing the sheet while the gateway is still answering it is
    /// "I don't want to watch", not "not now".
    @State private var submittedOpenConnectChallengeKey: String?
    /// From the sheet's "取消" until the sheet is gone. The store records that postponement itself.
    @State private var isCancellingOpenConnectAuth = false
    /// Endpoints the user asked to authenticate while their gateway had no challenge pending: the next challenge
    /// presents itself, and the status card says so until it arrives.
    @State private var openConnectAwaitingChallengeTags: Set<String> = []
    /// How many copies of the form are on screen right now (onAppear +1, onDisappear -1). A count rather than a
    /// flag: when the form is rebuilt for another endpoint, "new one appeared" and "old one went" may come in
    /// either order.
    @State private var openConnectFormAppearCount = 0
    /// Checks that a requested sheet really came up, see `verifyOpenConnectSheetAppears()`.
    @State private var openConnectPresentationCheck: Task<Void, Never>?
    @State private var inspectingTailscale: TailscaleRuntimeSnapshot?
    @State private var actionError: String?
    /// Outcome of a library recovery action, shown once the tabs are back.
    @State private var recoveryOutcome: String?
    /// The unreadable credentials were reset: the home tab keeps a card up until the user closes it or no line lacks
    /// its password / key any more.
    @State private var showsCredentialResetCard = false
    /// Bumped by that card's "去填写": the config tab shows the lines concerned.
    @State private var missingCredentialsFocusRequest = 0

    enum IOSTab: Hashable {
        case home
        case config
        case diagnostics
        case settings
    }

    private struct ShownOpenConnectChallenge {
        let endpointTag: String
        let challenge: OpenConnectAuthChallengeSnapshot

        var key: String {
            "\(endpointTag)\u{1F}\(challenge.id)"
        }
    }

    public init(store: AppStore) {
        self.store = store
    }

    /// Live challenge of the endpoint the auth sheet was opened for.
    private var sheetChallenge: ShownOpenConnectChallenge? {
        guard let tag = openConnectSheetEndpointTag,
              let challenge = store.openConnectEndpoints.first(where: { $0.endpointTag == tag })?.authChallenge else {
            return nil
        }
        return ShownOpenConnectChallenge(endpointTag: tag, challenge: challenge)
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
                IOSLibraryRecoveryView(
                    store: store,
                    onRecovered: { outcome in
                        recoveryOutcome = outcome
                    },
                    onCredentialsReset: {
                        showsCredentialResetCard = true
                    }
                )
            }
        }
        .onAppear {
            syncOpenConnectAuthPresentation()
        }
        .onChange(of: selectedTab) { _, _ in
            actionError = nil
        }
        .onChange(of: store.linesMissingCredentials.isEmpty) { _, isEmpty in
            // Every line has its password / key again: the follow-up card has done its job.
            if isEmpty {
                showsCredentialResetCard = false
            }
        }
        .onChange(of: pendingOpenConnectChallengeKeys) { _, _ in
            syncOpenConnectAuthPresentation()
        }
        .onChange(of: store.deferredOpenConnectAuthEndpointTags) { _, _ in
            // The store ends a postponement on its own too (a new connect / apply): the waiting challenge is due.
            syncOpenConnectAuthPresentation()
        }
        .onChange(of: store.openConnectEndpoints) { _, _ in
            pruneOpenConnectAwaitingChallenge()
        }
        .sheet(isPresented: openConnectSheetBinding, onDismiss: openConnectSheetDismissed) {
            openConnectSheetContent
        }
        .task(id: isOpenConnectSheetLeaving) {
            // Safety net: `onDismiss` is not called for a sheet that was closed before it ever got on screen,
            // and a stuck "leaving" mark would keep every later challenge from presenting.
            guard isOpenConnectSheetLeaving else { return }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled, isOpenConnectSheetLeaving {
                openConnectSheetDismissed()
            }
        }
        .sheet(item: $inspectingTailscale) { snapshot in
            TailscaleStatusSheet(
                initialSnapshot: snapshot,
                liveSnapshot: {
                    store.tailscaleEndpoints.first(where: { $0.endpointTag == snapshot.endpointTag })
                },
                lineName: store.library.lines.first(where: { $0.id == snapshot.endpointTag })?.name ?? snapshot.lineName,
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
                openConnectAwaitingChallengeTags: openConnectAwaitingChallengeTags,
                onOpenConnectAuth: { endpointTag in
                    openOpenConnectAuthManually(endpointTag: endpointTag)
                },
                showsCredentialResetCard: $showsCredentialResetCard,
                onFillMissingCredentials: {
                    missingCredentialsFocusRequest += 1
                    selectedTab = .config
                }
            )
            .modifier(IOSGlobalStatusInset(store: store, actionError: $actionError))
            .tabItem {
                Label("连接", systemImage: "dial.high.fill")
            }
            .tag(IOSTab.home)

            IOSConfigView(
                store: store,
                actionError: $actionError,
                missingCredentialsFocusRequest: missingCredentialsFocusRequest
            )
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

    /// For `.sheet(isPresented:)`. SwiftUI only writes `false` through it when the sheet is closed from the
    /// inside: swiped down, or the sheet's own `dismiss()` after "取消". Taking the sheet down from here
    /// (`syncOpenConnectAuthPresentation`, `verifyOpenConnectSheetAppears`) sets the state directly and never
    /// passes through this setter. That is what tells "the user closed it" apart from "its challenge went away",
    /// however late `onDismiss` arrives.
    private var openConnectSheetBinding: Binding<Bool> {
        Binding(
            get: { showOpenConnectSheet },
            set: { isPresented in
                guard !isPresented, showOpenConnectSheet else { return }
                openConnectSheetClosedByUser()
                showOpenConnectSheet = false
                isOpenConnectSheetLeaving = true
            }
        )
    }

    @ViewBuilder
    private var openConnectSheetContent: some View {
        if let shown = sheetChallenge ?? lastShownOpenConnectChallenge {
            OpenConnectAuthSheet(
                endpointTag: shown.endpointTag,
                challenge: shown.challenge,
                onSubmitForm: { values in
                    try await store.submitOpenConnectForm(
                        endpointTag: shown.endpointTag,
                        challengeID: shown.challenge.id,
                        values: values
                    )
                    submittedOpenConnectChallengeKey = shown.key
                },
                onSubmitBrowserAuth: { finalURL, cookies, headers in
                    try await store.submitOpenConnectBrowserResult(
                        endpointTag: shown.endpointTag,
                        challengeID: shown.challenge.id,
                        finalURL: finalURL,
                        cookies: cookies,
                        headers: headers
                    )
                    submittedOpenConnectChallengeKey = shown.key
                },
                onCancel: {
                    // The store records this as "not now" for the endpoint (whatever its gateway asks next is
                    // not thrown back at the user); the sheet then dismisses itself.
                    isCancellingOpenConnectAuth = true
                    try await store.cancelOpenConnectAuth(
                        endpointTag: shown.endpointTag,
                        challengeID: shown.challenge.id
                    )
                }
            )
            // The sheet keeps its input per endpoint, not per presentation.
            .id(shown.endpointTag)
            // "Already shown" is recorded only here, once the form is really on screen (`.task` runs when the
            // view appears): asking for the sheet is not enough, the request can be dropped (another sheet of
            // the app is up). Every step that shows up in the open form is recorded, or closing the form right
            // after a submit or a step change would bring that very step straight back. Nothing is recorded
            // while the sheet animates out: a step that arrives then was not seen and presents itself next.
            .task(id: shown.key) {
                guard showOpenConnectSheet, !isOpenConnectSheetLeaving, sheetChallenge?.key == shown.key else {
                    return
                }
                store.markOpenConnectAuthPresented(endpointTag: shown.endpointTag, challengeID: shown.challenge.id)
            }
            .onAppear {
                openConnectFormAppearCount += 1
                openConnectPresentationCheck?.cancel()
                openConnectPresentationCheck = nil
            }
            .onDisappear {
                openConnectFormAppearCount = max(0, openConnectFormAppearCount - 1)
            }
        }
    }

    /// Keeps the auth sheet in step with the pending challenges. Whether a challenge may come up by itself is the
    /// store's call (`shouldAutoPresentOpenConnectAuth`): each challenge at most once, and none at all for an
    /// endpoint the user put off, until the status card's "去认证" asks for it again. The sheet is only closed
    /// here when its challenge is really gone: a challenge the store keeps across a trip to the background
    /// (authenticator app) leaves the keys, and with them the sheet, untouched.
    private func syncOpenConnectAuthPresentation() {
        pruneOpenConnectAwaitingChallenge()
        if showOpenConnectSheet {
            if let shown = sheetChallenge {
                // Still up, possibly advanced to the next step (the form records that step as shown itself).
                lastShownOpenConnectChallenge = shown
                return
            }
            // "取消" was pressed and the sheet is about to dismiss itself: do not hand it another endpoint's
            // challenge for those few hundred milliseconds (it would be closed unseen and never offered again).
            guard !isCancellingOpenConnectAuth else { return }
            if let next = nextAutoPresentableChallenge() {
                presentOpenConnectAuth(endpointTag: next.endpointTag, challenge: next.challenge)
            } else {
                // Answered or gone with the tunnel: nothing left to show.
                showOpenConnectSheet = false
                isOpenConnectSheetLeaving = true
            }
            return
        }
        // A sheet on its way out is not replaced mid-animation, and a challenge that arrives meanwhile (the
        // next step of a multi-step login) is not marked as shown: `openConnectSheetDismissed` comes back here.
        guard !isOpenConnectSheetLeaving else { return }
        if let next = nextAutoPresentableChallenge() {
            presentOpenConnectAuth(endpointTag: next.endpointTag, challenge: next.challenge)
        }
    }

    private func nextAutoPresentableChallenge() -> ShownOpenConnectChallenge? {
        for endpoint in store.openConnectEndpoints {
            guard let challenge = endpoint.authChallenge,
                  store.shouldAutoPresentOpenConnectAuth(endpointTag: endpoint.endpointTag, challengeID: challenge.id) else {
                continue
            }
            return ShownOpenConnectChallenge(endpointTag: endpoint.endpointTag, challenge: challenge)
        }
        return nil
    }

    /// Asks for the sheet. The challenge counts as shown once the form is on screen (see `openConnectSheetContent`).
    private func presentOpenConnectAuth(endpointTag: String, challenge: OpenConnectAuthChallengeSnapshot) {
        openConnectSheetEndpointTag = endpointTag
        lastShownOpenConnectChallenge = ShownOpenConnectChallenge(endpointTag: endpointTag, challenge: challenge)
        openConnectAwaitingChallengeTags.remove(endpointTag)
        if !showOpenConnectSheet {
            showOpenConnectSheet = true
            verifyOpenConnectSheetAppears()
        }
    }

    /// Setting `showOpenConnectSheet` does not guarantee a sheet: while another sheet of the app is up (an editor
    /// under "配置", the Tailscale status) the request is dropped, and the flag would then block every later
    /// challenge. So check a little later: with no form on screen and the step still not recorded as shown,
    /// withdraw the request and try again shortly. A form that is on screen is never touched.
    private func verifyOpenConnectSheetAppears() {
        openConnectPresentationCheck?.cancel()
        openConnectPresentationCheck = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled,
                  openConnectFormAppearCount == 0,
                  showOpenConnectSheet,
                  !isOpenConnectSheetLeaving,
                  let target = sheetChallenge,
                  store.shouldAutoPresentOpenConnectAuth(
                      endpointTag: target.endpointTag,
                      challengeID: target.challenge.id
                  ) else {
                return
            }
            // Set directly, not through `openConnectSheetBinding`: this is not the user closing the sheet.
            showOpenConnectSheet = false
            lastShownOpenConnectChallenge = nil
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            openConnectPresentationCheck = nil
            syncOpenConnectAuthPresentation()
        }
    }

    /// The user closed the sheet. Only an unanswered step that was neither submitted nor cancelled counts as
    /// "not now": then the endpoint is put off and its later challenges wait for "去认证" too.
    private func openConnectSheetClosedByUser() {
        // "取消": the store put the endpoint off when it cancelled.
        guard !isCancellingOpenConnectAuth, let shown = sheetChallenge else { return }
        // Submitted and still waiting for the gateway: the user just does not want to watch, the next step
        // presents itself as usual. A step the gateway handed back with an error is an open question again.
        let isAwaitingAnswer = shown.key == submittedOpenConnectChallengeKey && (shown.challenge.error ?? "").isEmpty
        guard !isAwaitingAnswer else { return }
        store.deferOpenConnectAuth(endpointTag: shown.endpointTag)
    }

    /// The sheet is really gone, whoever closed it: whatever arrived meanwhile gets its turn now.
    private func openConnectSheetDismissed() {
        isOpenConnectSheetLeaving = false
        isCancellingOpenConnectAuth = false
        if !showOpenConnectSheet {
            lastShownOpenConnectChallenge = nil
        }
        syncOpenConnectAuthPresentation()
    }

    /// "去认证" on the status card: the user asked for it, so the store drops its "already shown" / "put off" marks.
    private func openOpenConnectAuthManually(endpointTag: String) {
        actionError = nil
        store.clearOpenConnectAuthPresentation(endpointTag: endpointTag)
        guard let challenge = store.openConnectEndpoints
            .first(where: { $0.endpointTag == endpointTag })?.authChallenge else {
            // Nothing to fill in right now: after a cancel the gateway asks again a little later, and with the
            // postponement lifted that challenge presents itself. The status card says so until it arrives.
            openConnectAwaitingChallengeTags.insert(endpointTag)
            return
        }
        // With a sheet still on its way out the challenge comes up by itself once that one is gone.
        guard !isOpenConnectSheetLeaving else { return }
        presentOpenConnectAuth(endpointTag: endpointTag, challenge: challenge)
    }

    private func pruneOpenConnectAwaitingChallenge() {
        guard !openConnectAwaitingChallengeTags.isEmpty else { return }
        let endpoints = store.openConnectEndpoints
        let stillWaiting = openConnectAwaitingChallengeTags.filter { tag in
            guard let endpoint = endpoints.first(where: { $0.endpointTag == tag }) else {
                return false
            }
            return endpoint.authChallenge == nil
                && endpoint.state.lowercased() != "connected"
                && !store.isOpenConnectAuthDeferred(endpointTag: tag)
        }
        if stillWaiting != openConnectAwaitingChallengeTags {
            openConnectAwaitingChallengeTags = stillWaiting
        }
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
    /// Called after the unreadable credentials were reset and some lines now lack their password / key. The
    /// follow-up stays on the home tab instead of a one-off alert.
    let onCredentialsReset: () -> Void

    /// Last failure seen, kept on screen while a retry clears and re-evaluates `store.bootstrapFailure`.
    @State private var shownFailure: BootstrapFailure?
    @State private var isWorking = false
    @State private var actionError: String?
    @State private var confirmSkipMigration = false
    @State private var confirmBackupAndReset = false
    @State private var confirmResetCredentials = false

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
            Text("无法读取的配置库会先另存一份备份，然后创建一个全新的空白配置库。原来的线路、订阅和场景不会出现在新库里，需要重新导入。备份留着供日后排查或恢复。")
        }
        .alert("清除已保存的密码并继续？", isPresented: $confirmResetCredentials) {
            Button("取消", role: .cancel) {}
            Button("清除并继续", role: .destructive) {
                Task { await resetCredentials() }
            }
        } message: {
            Text("钥匙串里保存的密码和密钥数据已损坏，重试也读不出来。清除后：线路、订阅、场景和规则都会保留；用到密码或密钥的线路需要重新填写；损坏的原始数据会先另存一份备份，不会直接丢掉。")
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
            Button(store.isDisconnecting ? "正在断开…" : "断开") {
                Task { await store.disconnect() }
            }
            .buttonStyle(.bordered)
            .tint(XDialTheme.failed)
            .disabled(store.isDisconnecting)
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

            if failure.canResetCredentials {
                Button(role: .destructive) {
                    confirmResetCredentials = true
                } label: {
                    Text("清除已保存的密码并继续")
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
            actionError = SystemErrorText.describe(error)
        }
    }

    private static let libraryLog = Logger(subsystem: BuildIdentity.appBundleID, category: "library")

    private func backupAndReset() async {
        actionError = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let backupURL = try await store.backupUnreadableLibraryAndReset()
            // The backup's file name goes to the system log only: nothing on the iPhone opens the app's data
            // directory, so the screen just says a backup was kept.
            if let backupURL {
                Self.libraryLog.notice(
                    "Unreadable library set aside; backup file=\(backupURL.lastPathComponent, privacy: .public)"
                )
            }
            guard store.isBootstrapped else {
                if backupURL != nil {
                    actionError = "原配置库已另存一份备份，但重新加载仍然失败，原因见上。"
                }
                return
            }
            // The store's notice names the backup file: not for the screen.
            store.clearNotice()
            if backupURL != nil {
                onRecovered("无法读取的配置库已另存一份备份，现在是全新的空白配置库。")
            } else {
                onRecovered("这次配置库读取成功了，没有备份也没有重置，原来的配置都还在。")
            }
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    private func resetCredentials() async {
        actionError = nil
        isWorking = true
        defer { isWorking = false }
        do {
            // The backup's keychain item name (empty: nothing was reset) only goes to the system log, never on screen;
            // what the screen says is the shared `unreadableCredentialsBackupNote()`.
            let didReset = !(try await store.resetUnreadableCredentials()).isEmpty
            let backupNote = AppStore.unreadableCredentialsBackupNote()
            guard store.isBootstrapped else {
                if didReset {
                    actionError = "损坏的凭据已清除（\(backupNote)），但配置库仍然没有加载成功，原因见上。"
                }
                return
            }
            // The store's notice names the lines that need their secrets again. With lines to fix it would be gone
            // after one look, so the home tab carries a card for them instead (and the config tab marks them).
            let outcome = store.lastNotice
            store.clearNotice()
            if !didReset {
                onRecovered(outcome ?? "这次凭据读取成功了，没有清除任何内容，原来的密码都还在。")
            } else if store.linesMissingCredentials.isEmpty {
                onRecovered(outcome ?? "损坏的凭据已清除，\(backupNote)。当前没有线路需要重新填写密码。")
            } else {
                onCredentialsReset()
            }
        } catch {
            actionError = SystemErrorText.describe(error)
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
    /// The report the open sheet is showing, so closing it only clears what it showed (not another source's report,
    /// nor warnings an automatic update added meanwhile).
    @State private var viewedWarningReport: SubscriptionWarningReport?
    /// Same for the notes ("提示") of an import / refresh, shown in the same sheet.
    @State private var viewedNotesReport: SubscriptionNotesReport?

    private static let noticeAutoDismissSeconds: UInt64 = 8

    var body: some View {
        let showsPending = store.connectionPhase.isConnected && store.hasPendingRuntimeChanges
        let errorText = actionError ?? store.lastError
        let noticeText = errorText == nil ? store.lastNotice : nil
        let warningReport = store.lastSubscriptionWarningReport
        // What the import / refresh did, for information only: its own row, never counted with the warnings.
        let notesReport = store.lastSubscriptionNotes.flatMap { $0.notes.isEmpty ? nil : $0 }

        // The container is always there (empty = no height) so the warning sheet outlives the rows that opened it.
        return VStack(spacing: 0) {
            if showsPending || errorText != nil || noticeText != nil || warningReport != nil || notesReport != nil {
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

                    if let notesReport {
                        subscriptionNotesRow(notesReport)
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
            // Seen in full: drop what it showed; the next source's report (if any) takes the row.
            if let viewed = viewedWarningReport {
                store.clearSubscriptionWarningReport(viewed)
            }
            if let viewed = viewedNotesReport, store.lastSubscriptionNotes == viewed {
                store.clearSubscriptionNotes()
            }
            viewedWarningReport = nil
            viewedNotesReport = nil
        }) { presentation in
            switch presentation.content {
            case .warnings(let report):
                IOSWarningListSheet(
                    title: isSubscription(report.sourceID) ? "订阅警告" : "导入警告",
                    summary: warningHeadline(report),
                    warnings: report.warnings
                )
            case .notes(let report):
                IOSWarningListSheet(
                    title: isSubscription(report.sourceID) ? "订阅提示" : "导入提示",
                    summary: notesHeadline(report),
                    warnings: report.notes
                )
            }
        }
    }

    private static func operationName(_ operation: SubscriptionWarningReport.Operation) -> String {
        switch operation {
        case .imported: return "导入"
        case .refreshed: return "刷新"
        case .autoUpdated: return "自动更新"
        }
    }

    /// The source has a subscription link: only then is it a "订阅" (refreshed, updated automatically). A text or file
    /// import is a "来源", as everywhere else; one gone from the library meanwhile too.
    private func isSubscription(_ sourceID: String) -> Bool {
        guard let source = store.library.sources.first(where: { $0.id == sourceID }) else { return false }
        return !(source.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// "订阅「X」" / "来源「X」".
    private func sourceTitle(_ sourceID: String, _ sourceName: String) -> String {
        (isSubscription(sourceID) ? "订阅" : "来源") + "「\(sourceName)」"
    }

    private func warningHeadline(_ report: SubscriptionWarningReport) -> String {
        "\(sourceTitle(report.sourceID, report.sourceName))\(Self.operationName(report.operation))时有 \(report.warnings.count) 条警告"
    }

    private func notesHeadline(_ report: SubscriptionNotesReport) -> String {
        "\(sourceTitle(report.sourceID, report.sourceName))\(Self.operationName(report.operation))时有 \(report.notes.count) 条提示"
    }

    /// The notes of the last import / refresh: neutral (nothing to fix), until looked at or dismissed.
    private func subscriptionNotesRow(_ report: SubscriptionNotesReport) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(notesHeadline(report))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button("查看 \(report.notes.count) 条提示") {
                    viewedNotesReport = report
                    shownWarningReport = IOSSubscriptionWarningPresentation(content: .notes(report))
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("关闭") {
                store.clearSubscriptionNotes()
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderless)
            .accessibilityLabel("关闭\(sourceTitle(report.sourceID, report.sourceName))的提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// The notice only quotes the first two warnings and fades after a few seconds; this row stays until the
    /// user has looked at the full list or dismisses it. One source's report at a time (the newest); closing it
    /// brings up the next source's, and the row says how many more sources have warnings.
    private func subscriptionWarningRow(_ report: SubscriptionWarningReport) -> some View {
        let otherSources = max(0, store.subscriptionWarningReports.count - 1)
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.bubble.fill")
                .font(.caption)
                .foregroundStyle(XDialTheme.connecting)
            VStack(alignment: .leading, spacing: 2) {
                Text(warningHeadline(report))
                    .font(.caption)
                    .lineLimit(2)
                if otherSources > 0 {
                    Text("另有 \(otherSources) 个来源有警告，关掉这条后接着显示。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button(report.warnings.count > 1 ? "查看全部 \(report.warnings.count) 条警告" : "查看警告") {
                    viewedWarningReport = report
                    shownWarningReport = IOSSubscriptionWarningPresentation(content: .warnings(report))
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("关闭") {
                store.clearSubscriptionWarningReport(report)
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderless)
            .accessibilityLabel("关闭\(sourceTitle(report.sourceID, report.sourceName))的警告")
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
                actionError = SystemErrorText.describe(error)
            }
        }
    }
}

private struct IOSSubscriptionWarningPresentation: Identifiable {
    enum Content {
        /// What needs attention (`AppStore.lastSubscriptionWarningReport`).
        case warnings(SubscriptionWarningReport)
        /// What the import / refresh did, for information only (`AppStore.lastSubscriptionNotes`).
        case notes(SubscriptionNotesReport)
    }

    let id = UUID()
    let content: Content
}

/// Full list behind a "查看全部 N 条警告" / "查看 N 条提示" entry.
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
    /// Endpoints whose "去认证" was pressed while the gateway had nothing to ask (see `IOSRootView`).
    let openConnectAwaitingChallengeTags: Set<String>
    let onOpenConnectAuth: (String) -> Void
    /// Set after the unreadable credentials were reset; false once closed.
    @Binding var showsCredentialResetCard: Bool
    let onFillMissingCredentials: () -> Void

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

                    if showsCredentialResetCard {
                        let missing = store.linesMissingCredentials
                        if !missing.isEmpty {
                            credentialResetCard(missing: missing)
                        }
                    }

                    if let summary = store.migrationSummary {
                        migrationCard(summary)
                    }

                    if !store.openConnectEndpoints.isEmpty {
                        ForEach(store.openConnectEndpoints) { endpoint in
                            openConnectCard(endpoint, displayName: Self.endpointLineName(endpoint.lineName))
                        }
                    }

                    if !store.tailscaleEndpoints.isEmpty {
                        ForEach(store.tailscaleEndpoints) { ts in
                            Button {
                                inspectingTailscale = ts
                            } label: {
                                HStack {
                                    Image(systemName: "network.badge.shield.half.filled")
                                        .foregroundStyle(Self.tailscaleTint(ts))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Tailscale · \(Self.endpointLineName(ts.lineName))")
                                            .font(.subheadline.weight(.semibold))
                                        Text(ts.authURL != nil ? "需要登录授权（点击查看链接或二维码）" : ts.statusDescription)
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
                                    // An empty fallback is "direct"; one that left the library has no name to show.
                                    finalLineName: targetNames[scenario.finalLineID.isEmpty ? XDialConstants.lineDirect : scenario.finalLineID]
                                        ?? "已删除的出口",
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
        /// A disconnect is on its way down; nothing to press until it has landed.
        case disconnecting

        var title: String {
            switch self {
            case .connect: return "连接"
            case .cancel: return "取消"
            case .disconnect: return "断开"
            case .disconnecting: return "正在断开…"
            }
        }

        var stopsTunnel: Bool {
            self != .connect
        }
    }

    /// `store.isConnectInFlight` covers every connect in progress (this button, a scenario card, an automatic
    /// reconnect, a queued request), including the pre-flight where the tunnel phase still reads "disconnected".
    /// `store.isDisconnecting` is the store's own, bounded "a disconnect is under way" (it falls back to
    /// disconnected when the system hangs), so the button can never be stuck on "正在断开…".
    private var primaryAction: PrimaryAction {
        if store.isDisconnecting {
            // A connect queued behind the stop (e.g. a scenario card tapped meanwhile) can still be called off:
            // "取消" stops it from starting once the tunnel is down. Otherwise there is nothing to press.
            return store.isConnectInFlight ? .cancel : .disconnecting
        }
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
        if store.isDisconnecting {
            // The tunnel phase may still read "已连接" at this point; a request in flight is a connect waiting for
            // the stop to finish, not a reload of the running tunnel.
            return store.isConnectInFlight ? "正在断开，随后重新连接…" : "正在断开…"
        }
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
                    // While connected this is the scenario the tunnel really runs, by the same name the pending
                    // banner uses ("应用后切到…"), also once it was deleted meanwhile ("…（已删除）"); never an
                    // internal ID. Otherwise the selected one.
                    Text(store.runningScenarioDisplayName ?? store.activeScenario?.name ?? "未选择场景")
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
                .disabled(action == .disconnecting || (!action.stopsTunnel && store.isBusy))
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
                Text("实时状态暂不可用（流量、线路状态与认证提示可能不更新）")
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

    // MARK: Credentials reset follow-up

    /// Stays up after "清除已保存的密码并继续" until closed or until every line has its password / key again; the
    /// list follows what is still missing. Says what to do by where the lines come from, as the Mac's card does:
    /// a line of a subscription with a link gets its secrets back when that subscription is refreshed (the source
    /// list's "刷新"; `XDialLineRefresh.Overwriter.subscription`), every other one is filled in again ("去填写").
    private func credentialResetCard(missing: [XDialLine]) -> some View {
        let preview = missing.prefix(5).map { "「\($0.name)」" }.joined(separator: "、")
        let tail = missing.count > 5 ? " 等" : ""
        var subscriptionIDs: Set<String> = []
        var fromSubscriptions = 0
        for line in missing {
            if case .subscription(let sourceID, _) = XDialLineRefresh.overwriter(of: line, in: store.library) {
                subscriptionIDs.insert(sourceID)
                fromSubscriptions += 1
            }
        }
        let others = missing.count - fromSubscriptions
        let subscriptionNames = store.library.sources.filter { subscriptionIDs.contains($0.id) }.map { "「\($0.name)」" }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "key.slash")
                    .foregroundStyle(XDialTheme.connecting)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(missing.count) 条线路需要重新填写密码或密钥")
                        .font(.subheadline.weight(.semibold))
                    Text("钥匙串里损坏的凭据已清除，线路本身都还在：\(preview)\(tail)。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if fromSubscriptions > 0 {
                        Text("来自订阅的 \(fromSubscriptions) 条：在「配置」的「来源」里刷新\(subscriptionNames.joined(separator: "、"))，即可从订阅里重新取回；除名称和启用状态外，本机对这些订阅里线路的修改也会恢复。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if others > 0 {
                        Text(fromSubscriptions > 0 ? "其余 \(others) 条：点「去填写」逐条重新填写。" : "点「去填写」逐条重新填写。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    // Not the keychain item's name: nothing on the iPhone can look it up (it is in the system log).
                    Text(AppStore.unreadableCredentialsBackupNote() + "。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                Spacer()
                Button("知道了") {
                    showsCredentialResetCard = false
                }
                .buttonStyle(.bordered)
                // The missing lines on the config page (a subscription line's editor offers "刷新订阅" under its lost
                // secret too).
                Button("去填写") {
                    onFillMissingCredentials()
                }
                .buttonStyle(.borderedProminent)
            }
            .font(.caption.weight(.semibold))
            .controlSize(.small)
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
                    Text(MigrationSummary.migrationNoticePrefix)
                        .font(.subheadline.weight(.semibold))
                    Text("\(summary.countsDescription) · \(warningText)\(dateText)")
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

    // MARK: Endpoint cards

    /// The line an OpenConnect / Tailscale endpoint belongs to, by name (the store fills `lineName` in). The
    /// endpoint tag is the line's internal ID and is never shown; a line that left the library has no name.
    private static func endpointLineName(_ lineName: String?) -> String {
        let name = (lineName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "已不在配置库中的线路" : name
    }

    private static func tailscaleTint(_ snapshot: TailscaleRuntimeSnapshot) -> Color {
        if snapshot.authURL != nil || XDialConstants.tailscaleBackendNeedsUser(snapshot.backendState) {
            return XDialTheme.connecting
        }
        return XDialConstants.isTailscaleBackendRunning(snapshot.backendState) ? XDialTheme.connected : Color.secondary
    }

    // MARK: OpenConnect status card

    private struct OpenConnectPresentation {
        let label: String
        let symbol: String
        let tint: Color
    }

    private static func openConnectPresentation(
        for endpoint: OpenConnectRuntimeSnapshot,
        isDeferred: Bool
    ) -> OpenConnectPresentation {
        if isDeferred {
            return OpenConnectPresentation(label: "已暂缓认证", symbol: "pause.circle.fill", tint: XDialTheme.connecting)
        }
        if endpoint.authChallenge != nil {
            return OpenConnectPresentation(
                label: XDialConstants.openConnectStateDisplayName("auth-pending"),
                symbol: "key.fill",
                tint: XDialTheme.connecting
            )
        }
        // The words are the shared ones (`statusDescription`); only the icon and colour are decided here.
        let label = endpoint.statusDescription
        switch endpoint.state {
        case "connected":
            return OpenConnectPresentation(label: label, symbol: "lock.shield.fill", tint: XDialTheme.connected)
        case "connecting":
            return OpenConnectPresentation(label: label, symbol: "lock.shield", tint: XDialTheme.connecting)
        case "auth-pending":
            return OpenConnectPresentation(label: label, symbol: "key.fill", tint: XDialTheme.connecting)
        case "error":
            return OpenConnectPresentation(label: label, symbol: "exclamationmark.shield.fill", tint: XDialTheme.failed)
        default:
            return OpenConnectPresentation(label: label, symbol: "lock.shield", tint: Color.secondary)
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
        // Put off by the user ("取消", or the sheet closed unanswered). That holds between the gateway's repeated
        // challenges as well, so the way back in has to be here the whole time, challenge pending or not.
        let isDeferred = store.isOpenConnectAuthDeferred(endpointTag: endpoint.endpointTag)
        let hasChallenge = endpoint.authChallenge != nil
        let wantsAuth = isDeferred || hasChallenge
        let isAwaitingChallenge = !wantsAuth && openConnectAwaitingChallengeTags.contains(endpoint.endpointTag)
        let presentation = Self.openConnectPresentation(for: endpoint, isDeferred: isDeferred)
        // While put off, the "error" on record is the cancelled login itself: nothing the user has to read.
        let currentError = isDeferred ? nil : Self.currentOpenConnectError(endpoint)
        let previousError = (isDeferred || currentError != nil) ? nil : openConnectLastErrors[endpoint.endpointTag]

        // The engine's own `stateText` is in the extension's language (often English): the shared Chinese state
        // above says the same, so it is not repeated here.
        var statusParts = [presentation.label]
        if !isDeferred {
            if endpoint.state == "connected", let address = endpoint.ipv4.first ?? endpoint.ipv6.first {
                statusParts.append("内网地址 \(address)")
            }
        }
        let hint: String?
        if isDeferred {
            hint = "认证弹窗被关掉了。点「去认证」之前不会再自动弹出，这条线路在认证完成前也连不上。"
        } else if let challenge = endpoint.authChallenge {
            let message = challenge.message.trimmingCharacters(in: .whitespacesAndNewlines)
            hint = message.isEmpty ? "网关在等你完成登录，点「去认证」继续" : message
        } else if isAwaitingChallenge {
            hint = "已恢复认证：网关下次发起认证时会自动弹出（通常一分钟内）。"
        } else {
            hint = nil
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
                    if let hint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: 8)
                if wantsAuth {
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
            wantsAuth ? XDialTheme.connecting.opacity(0.12) : XDialTheme.cardSurface,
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
                            // Tags are library IDs; one the library no longer has (removed while the tunnel still runs
                            // the old configuration) is never shown raw.
                            Text("\(targetNames[group.tag] ?? "已删除的线路组") (\(group.members.count))")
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
                                        Text(targetNames[member.tag] ?? "已删除的出口")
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
                                        // A stopped line or a group without a usable member cannot carry
                                        // traffic: shown, greyed, with the reason; the current pick stays
                                        // visible and is marked as no longer valid.
                                        let unavailableReason = store.library.exitAvailability(forTargetID: memberID).reason
                                        Button {
                                            Task { await selectOutbound(groupTag: group.id, outboundTag: memberID) }
                                        } label: {
                                            HStack {
                                                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                                                    .foregroundStyle(isPicked ? XDialTheme.accent : .secondary)
                                                Text(targetNames[memberID] ?? "已删除的出口")
                                                    .foregroundStyle(unavailableReason == nil ? Color.primary : Color.secondary)
                                                    .lineLimit(1)
                                                Spacer()
                                                if let unavailableReason {
                                                    Text(isPicked ? "已失效（\(unavailableReason)）" : unavailableReason)
                                                        .font(.caption2)
                                                        .foregroundStyle(isPicked ? XDialTheme.failed : Color.secondary)
                                                } else if group.selected == nil && memberID == members.first {
                                                    Text("默认")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            .padding(.vertical, 6)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(unavailableReason != nil)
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
                            Text("\(group.modeDisplayName) · \(members.count) 个成员")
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
        case .disconnecting:
            break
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
            actionError = SystemErrorText.describe(error)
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
            actionError = SystemErrorText.describe(error)
        }
    }

    private func triggerURLTest(groupTag: String) async {
        actionError = nil
        do {
            try await store.triggerURLTest(groupTag: groupTag)
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }
}

// MARK: - Legacy Migration Report Sheet

/// Value snapshot of `store.migrationSummary`, so the sheet keeps its content while "知道了" clears the store's copy.
private struct IOSMigrationReportPresentation: Identifiable {
    let id = UUID()
    /// A legacy "profile" becomes a source in this library.
    let importedSources: Int
    let importedLines: Int
    let importedGroups: Int
    let importedRuleSets: Int
    let importedScenarios: Int
    /// Passwords, keys and tokens moved into the keychain.
    let importedSecrets: Int
    let warnings: [String]
    let date: Date?

    init(summary: MigrationSummary, date: Date?) {
        self.importedSources = summary.importedSources
        self.importedLines = summary.importedLines
        self.importedGroups = summary.importedGroups
        self.importedRuleSets = summary.importedRuleSets
        self.importedScenarios = summary.importedScenarios
        self.importedSecrets = summary.importedSecrets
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
                    LabeledContent("来源", value: "\(report.importedSources) 个")
                    LabeledContent("线路", value: "\(report.importedLines) 条")
                    LabeledContent("线路组", value: "\(report.importedGroups) 个")
                    LabeledContent("规则集", value: "\(report.importedRuleSets) 个")
                    LabeledContent("场景", value: "\(report.importedScenarios) 个")
                    LabeledContent("密码与密钥", value: "\(report.importedSecrets) 个（已存入钥匙串）")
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
                        // Explain answers for the selected scenario (`explainAsync`).
                        scenarioName: store.activeScenario?.name ?? "未选择场景",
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
                                settingsError = SystemErrorText.describe(error)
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
                    Text("远端加密 DNS（DoH）")
                } footer: {
                    Text("留空使用默认 \(Self.defaultDNSServer) 与 \(Self.defaultDNSPath)。输入完按回车、离开输入框或点「保存 DNS 设置」才会写入；格式不对不会保存。")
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

    /// Writes the drafts through the shared rule (`XDialEditorValidation.normalizedRemoteDNS`), the same one
    /// the macOS and tvOS settings use: empty = default, a host name / IP / `host:port` / `https://` URL
    /// otherwise, the path gets its leading "/". What is stored is the normalised form, shown back afterwards.
    private func commitDNSSettings() {
        let draftServer = remoteDNSServerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftPath = remoteDNSPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draftServer != storedDNSServer || draftPath != storedDNSPath else {
            settingsError = nil
            return
        }

        let setting: XDialRemoteDNSSetting
        switch XDialEditorValidation.normalizedRemoteDNS(server: remoteDNSServerDraft, path: remoteDNSPathDraft) {
        case .failure(let problem):
            settingsError = problem.message
            settingsNotice = nil
            return
        case .success(let normalized):
            setting = normalized
        }

        let current = store.library.settings
        guard setting.server != Self.storedValue(current.remoteDNSServer, isPath: false)
            || setting.path != Self.storedValue(current.remoteDNSPath, isPath: true) else {
            // Only spelled differently from what is stored (e.g. "dns.google:443" for "dns.google").
            syncDNSDrafts()
            settingsError = nil
            return
        }

        do {
            try store.updateSettings { settings in
                settings.remoteDNSServer = setting.server
                settings.remoteDNSPath = setting.path
            }
            syncDNSDrafts()
            settingsError = nil
            settingsNotice = store.connectionPhase.isConnected
                ? "远端加密 DNS 设置已保存；当前连接仍在用原来的设置，点底部「立即应用」后生效。"
                : "远端加密 DNS 设置已保存"
        } catch {
            settingsError = SystemErrorText.describe(error)
            settingsNotice = nil
        }
    }

    /// A stored setting as the shared rule would write it: blank and the standard path mean "default" (`nil`).
    private static func storedValue(_ value: String?, isPath: Bool) -> String? {
        let clean = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || (isPath && clean == defaultDNSPath) ? nil : clean
    }
}
