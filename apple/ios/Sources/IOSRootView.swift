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
    /// How many copies of the form are on screen right now (onAppear +1, onDisappear -1). A count rather than a
    /// flag: when the form is rebuilt for another endpoint, "new one appeared" and "old one went" may come in
    /// either order.
    @State private var openConnectFormAppearCount = 0
    /// Checks that a requested sheet really came up, see `verifyOpenConnectSheetAppears()`.
    @State private var openConnectPresentationCheck: Task<Void, Never>?
    @State private var inspectingTailscale: TailscaleRuntimeSnapshot?
    /// What the user's last action on the current tab failed with; a prompt of its own (cleared on a tab switch).
    @State private var actionError: String?
    /// The prompt slot's prompts, worded and ordered by the shared list; one per app run (it remembers ✕).
    @State private var promptList: XDialPromptList
    /// What the prompt slot opened: the full list, a source's warnings, the migration report.
    @State private var promptSheet: IOSPromptSheet?
    /// Only while the slot's own "立即应用" runs.
    @State private var isApplyingChanges = false
    /// Bumped by the missing-password prompt's "查看": the config tab shows the lines concerned.
    @State private var missingCredentialsFocusRequest = 0
    @Environment(\.openURL) private var openURL

    enum IOSTab: Hashable {
        case home
        case config
        case diagnostics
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
        _promptList = State(initialValue: XDialPromptList(store: store))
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
                IOSLibraryRecoveryView(store: store)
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
        .onChange(of: store.deferredOpenConnectAuthEndpointTags) { _, _ in
            // The store ends a postponement on its own too (a new connect / apply): the waiting challenge is due.
            syncOpenConnectAuthPresentation()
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
            .modifier(promptSlot(on: .home))
            .tabItem {
                Label("连接", systemImage: "dial.high.fill")
            }
            .tag(IOSTab.home)

            IOSConfigView(
                store: store,
                actionError: $actionError,
                missingCredentialsFocusRequest: missingCredentialsFocusRequest
            )
                .modifier(promptSlot(on: .config))
                .tabItem {
                    Label("配置", systemImage: "slider.horizontal.3")
                }
                .tag(IOSTab.config)

            IOSDiagnosticsTabView(store: store)
                .modifier(promptSlot(on: .diagnostics))
                .tabItem {
                    Label("诊断与设置", systemImage: "stethoscope")
                }
                .tag(IOSTab.diagnostics)
        }
        .sheet(item: $promptSheet) { sheet in
            switch sheet {
            case .list:
                IOSPromptListSheet(
                    prompts: prompts(on: selectedTab),
                    isApplying: isApplyingChanges,
                    onAction: perform,
                    onClose: closePrompt
                )
            case .warnings(let report):
                IOSWarningListSheet(title: XDialCopy.warningsListTitle(sourceName: report.sourceName), warnings: report.warnings)
                    .onDisappear {
                        // Seen in full: drop what it showed; the next source's warnings (if any) take the slot.
                        store.clearSubscriptionWarningReport(report)
                    }
            case .migrationReport(let report):
                IOSMigrationReportSheet(report: report)
            }
        }
    }

    // MARK: Prompt slot

    /// The prompt slot of `tab` (spec 3.C.2): the shared prompts, the tab's own failed action as an error of its own
    /// (then the store's error, most likely the same failure, is left out). "连接" leaves out the logins: its endpoint
    /// cards carry "去认证"; "配置" lists the lines itself, so the missing-password prompt has no "查看" there.
    private func prompts(on tab: IOSTab) -> [XDialPrompt] {
        let ownError = (actionError ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var extra: [XDialPrompt] = []
        if !ownError.isEmpty {
            extra.append(XDialPrompt(
                id: Self.actionErrorPromptID, rank: .error, level: .error,
                systemImage: "exclamationmark.octagon.fill", text: ownError
            ))
        }
        return promptList.prompts(on: tab == .config ? .lines : .all, adding: extra).filter { prompt in
            if prompt.rank == .error, prompt.id != Self.actionErrorPromptID, !ownError.isEmpty {
                return false
            }
            return tab != .home || prompt.rank != .authentication
        }
    }

    private static let actionErrorPromptID = "ios-action-error"

    private func promptSlot(on tab: IOSTab) -> IOSPromptSlotInset {
        IOSPromptSlotInset(
            store: store,
            prompts: prompts(on: tab),
            isApplying: isApplyingChanges,
            onAction: perform,
            onShowAll: { promptSheet = .list },
            onClose: closePrompt
        )
    }

    /// ✕: the tab's own error goes with the store's; anything else is the shared list's to dismiss.
    private func closePrompt(_ prompt: XDialPrompt) {
        if prompt.id == Self.actionErrorPromptID {
            actionError = nil
            store.clearError()
        } else {
            promptList.dismiss(prompt)
        }
    }

    private func perform(_ action: XDialPrompt.Action) {
        switch action {
        case .applyChanges:
            Task { await applyPendingChanges() }
        case .reconnect:
            Task { await reconnect() }
        case .stopReconnecting:
            Task { await store.disconnect() }
        case .authenticate(let endpointTag):
            afterPromptSheet { openOpenConnectAuthManually(endpointTag: endpointTag) }
        case .openLogin(_, let url):
            openURL(url)
        case .viewLines:
            promptSheet = nil
            missingCredentialsFocusRequest += 1
            selectedTab = .config
        case .viewWarnings(let sourceID):
            if let report = store.subscriptionWarningReports.first(where: { $0.sourceID == sourceID }) {
                promptSheet = .warnings(report)
            }
        case .viewMigrationReport:
            if let summary = store.migrationSummary {
                promptSheet = .migrationReport(IOSMigrationReportPresentation(summary: summary, date: store.migrationSummaryDate))
            }
        case .custom:
            break
        }
    }

    /// Runs `body` once the slot's sheet is out of the way (another sheet cannot come up while it is).
    private func afterPromptSheet(_ body: @escaping @MainActor () -> Void) {
        guard promptSheet != nil else {
            return body()
        }
        promptSheet = nil
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            body()
        }
    }

    /// With a scenario switch pending this also switches scenarios; when the saved configuration does not compile
    /// (`store.pendingRuntimeChangesError`) it fails and the reason becomes the slot's error.
    private func applyPendingChanges() async {
        guard !isApplyingChanges else { return }
        actionError = nil
        isApplyingChanges = true
        defer { isApplyingChanges = false }
        do {
            try await store.applyPendingChanges()
        } catch {
            if !AppStoreError.isUserCancellation(error) {
                actionError = SystemErrorText.describe(error)
            }
        }
    }

    private func reconnect() async {
        actionError = nil
        do {
            try await store.connect()
        } catch {
            if !AppStoreError.isUserCancellation(error) {
                actionError = SystemErrorText.describe(error)
            }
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
            // postponement lifted that challenge presents itself.
            let name = store.openConnectEndpoints.first(where: { $0.endpointTag == endpointTag })?.lineName
                ?? store.library.lines.first(where: { $0.id == endpointTag })?.name ?? "这条线路"
            store.postNotice("网关下次发起认证时会自动弹出「\(name)」的认证")
            return
        }
        // With a sheet still on its way out the challenge comes up by itself once that one is gone.
        guard !isOpenConnectSheetLeaving else { return }
        presentOpenConnectAuth(endpointTag: endpointTag, challenge: challenge)
    }
}

// MARK: - Library Recovery (replaces the tabs until the library is loaded)

/// While the library is not loaded the store only holds a placeholder default library. Showing it as the user's
/// configuration, connecting with it or editing it would be wrong, so this screen stands in for the tabs and offers
/// the ways out that fit the failure, worded as on the Mac and the TV (`LibraryRecoveryCopy`).
private struct IOSLibraryRecoveryView: View {
    let store: AppStore

    /// Last failure seen, kept on screen while a retry clears and re-evaluates `store.bootstrapFailure`.
    @State private var shownFailure: BootstrapFailure?
    @State private var isWorking = false
    /// What the last attempt came to while the library is still not loaded, under the buttons.
    @State private var outcome: String?
    @State private var confirming: LibraryRecoveryCopy.Action?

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
        .alert(
            confirming?.confirmationTitle ?? "",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { action in
            Button("取消", role: .cancel) {}
            Button(action.buttonTitle, role: action == .skipLegacyMigration ? nil : .destructive) {
                Task { await run(action) }
            }
        } message: { action in
            Text(action.confirmationMessage)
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

                Text(LibraryRecoveryCopy.title(for: failure))
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)

                Text(LibraryRecoveryCopy.consequence(for: failure))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                recoveryButtons(failure, isReloading: isReloading)

                if let outcome {
                    Label(outcome, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(XDialTheme.failed)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if store.connectionPhase.isActive {
                    runningTunnelRow
                }

                VStack(spacing: 4) {
                    Text(failure.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("应用版本 \(BuildIdentity.versionDisplayString)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            }
            .padding()
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
    }

    private var runningTunnelRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(XDialTheme.phaseColor(store.connectionPhase))
                .frame(width: 9, height: 9)
            Text("仍在用之前的配置连接")
                .font(.subheadline)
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

            ForEach(LibraryRecoveryCopy.actions(for: failure), id: \.self) { action in
                Button(role: action == .skipLegacyMigration ? nil : .destructive) {
                    confirming = action
                } label: {
                    Text(action.buttonTitle)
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
        outcome = nil
        isWorking = true
        defer { isWorking = false }
        await store.retryBootstrap()
        if !store.isBootstrapped {
            outcome = LibraryRecoveryCopy.retryFailed
        }
    }

    private static let libraryLog = Logger(subsystem: BuildIdentity.appBundleID, category: "library")

    /// Once the library is back the tabs replace this screen, and what happened is the success notice (the store's own
    /// names a backup file nothing on the iPhone can open); the missing-password prompt follows a credential reset by
    /// itself. Still not loaded: said under the buttons.
    private func run(_ action: LibraryRecoveryCopy.Action) async {
        outcome = nil
        isWorking = true
        defer { isWorking = false }
        do {
            var notice: String?
            switch action {
            case .resetCredentials:
                // The backup's keychain item name only goes to the system log.
                _ = try await store.resetUnreadableCredentials()
            case .skipLegacyMigration:
                try await store.skipLegacyMigrationAndStartFresh()
                notice = "已跳过旧版配置迁移"
            case .backupAndReset:
                let backupURL = try await store.backupUnreadableLibraryAndReset()
                if let backupURL {
                    Self.libraryLog.notice(
                        "Unreadable library set aside; backup file=\(backupURL.lastPathComponent, privacy: .public)"
                    )
                    notice = "无法读取的配置库已备份，现在是新的配置库"
                }
            }
            guard store.isBootstrapped else {
                outcome = LibraryRecoveryCopy.actionDidNotLoad
                return
            }
            if let notice {
                store.postNotice(notice)
            } else {
                store.clearNotice()
            }
        } catch {
            outcome = SystemErrorText.describe(error)
        }
    }
}

// MARK: - Prompt Slot (above the tab bar, on every tab)

/// What the prompt slot opened.
private enum IOSPromptSheet: Identifiable {
    /// Every prompt of the tab ("另有 N 条", or the sentence itself).
    case list
    case warnings(SubscriptionWarningReport)
    case migrationReport(IOSMigrationReportPresentation)

    var id: String {
        switch self {
        case .list: return "list"
        case .warnings(let report): return "warnings-\(report.sourceID)"
        case .migrationReport(let report): return "migration-\(report.id)"
        }
    }
}

/// Pins the prompt slot above the tab bar of every tab (spec 3.C.2): one line, `[icon] sentence [action] [另有 N 条] [✕]`,
/// nothing at all without prompts. The success notice floats above it: it does not change the safe area, so the page
/// does not jump when it comes and goes.
private struct IOSPromptSlotInset: ViewModifier {
    let store: AppStore
    let prompts: [XDialPrompt]
    let isApplying: Bool
    let onAction: (XDialPrompt.Action) -> Void
    let onShowAll: () -> Void
    let onClose: (XDialPrompt) -> Void

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let prompt = prompts.first {
                    IOSPromptRow(
                        prompt: prompt,
                        isApplying: isApplying,
                        moreTitle: XDialPromptList.moreTitle(prompts.count - 1),
                        onAction: onAction,
                        onOpenList: onShowAll,
                        onClose: { onClose(prompt) }
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.bar)
                    .overlay(alignment: .top) {
                        Divider()
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .overlay(alignment: .top) {
                IOSNoticeOverlay(store: store)
                    .alignmentGuide(.top) { $0[.bottom] + 10 }
            }
        }
    }
}

/// One prompt. In the slot: one line (an error two), the sentence opens the full list. In the list (`showsDetail`):
/// the whole sentence with its `detail` under it.
private struct IOSPromptRow: View {
    let prompt: XDialPrompt
    let isApplying: Bool
    var moreTitle: String?
    let onAction: (XDialPrompt.Action) -> Void
    var onOpenList: (() -> Void)?
    let onClose: () -> Void
    var showsDetail = false

    var body: some View {
        let tint = prompt.level == .error ? XDialTheme.failed : XDialTheme.connecting
        HStack(spacing: 8) {
            Image(systemName: prompt.systemImage)
                .font(.footnote)
                .foregroundStyle(tint)
            sentence
            if let action = prompt.action {
                let applying = action == .applyChanges && isApplying
                Button(applying ? "应用中…" : action.title) {
                    onAction(action)
                }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(applying)
            }
            if let moreTitle, let onOpenList {
                Button(moreTitle, action: onOpenList)
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .fixedSize()
            }
            if prompt.isDismissible {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("关闭")
            }
        }
    }

    @ViewBuilder
    private var sentence: some View {
        let text = VStack(alignment: .leading, spacing: 2) {
            Text(prompt.text)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(showsDetail ? nil : (prompt.level == .error ? 2 : 1))
            if showsDetail, let detail = prompt.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if let onOpenList, !showsDetail {
            Button(action: onOpenList) {
                text.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("显示全部提醒")
        } else {
            text
        }
    }
}

/// "另有 N 条": every prompt of the tab, each with its own action and ✕; closes itself once none is left.
private struct IOSPromptListSheet: View {
    let prompts: [XDialPrompt]
    let isApplying: Bool
    let onAction: (XDialPrompt.Action) -> Void
    let onClose: (XDialPrompt) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(prompts) { prompt in
                IOSPromptRow(
                    prompt: prompt,
                    isApplying: isApplying,
                    onAction: onAction,
                    onClose: { onClose(prompt) },
                    showsDetail: true
                )
            }
            .navigationTitle("提醒（\(prompts.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onChange(of: prompts.isEmpty) { _, isEmpty in
            if isEmpty {
                dismiss()
            }
        }
    }
}

/// The success notice (`store.lastNotice`) as a capsule above the slot: one at a time, a new one replaces it, gone after
/// 4 seconds. Not tappable; read out to VoiceOver when it appears.
private struct IOSNoticeOverlay: View {
    let store: AppStore

    /// The store's "已从旧版配置库迁移…" says what the slot's "已从旧版迁移" says: not twice.
    private var visibleNotice: String? {
        guard let notice = store.lastNotice?.trimmingCharacters(in: .whitespacesAndNewlines), !notice.isEmpty else {
            return nil
        }
        if store.migrationSummary != nil, notice.hasPrefix(MigrationSummary.migrationNoticePrefix) {
            return nil
        }
        return notice
    }

    var body: some View {
        if let notice = visibleNotice {
            Label {
                Text(notice)
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(XDialTheme.connected)
            }
            .font(.footnote.weight(.semibold))
            .lineLimit(2)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .padding(.horizontal, 24)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("success-notice")
            .task(id: notice) {
                AccessibilityNotification.Announcement(notice).post()
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, store.lastNotice?.trimmingCharacters(in: .whitespacesAndNewlines) == notice else {
                    return
                }
                store.clearNotice()
            }
        }
    }
}

/// A source's warnings, numbered (the prompt's "查看").
private struct IOSWarningListSheet: View {
    let title: String
    let warnings: [String]

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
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
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") {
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

    /// Last error seen per OpenConnect endpoint, kept until that endpoint connects or the tunnel goes away,
    /// so a retry that flips the state back to "connecting" does not hide why the previous attempt failed.
    @State private var openConnectLastErrors: [String: String] = [:]

    var body: some View {
        let targetNames = store.library.targetDisplayNameMap()
        let scenarioGroups = store.activeScenarioReferencedGroups
        return NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    // Stopped / waiting reconnects, live status, missing passwords and the migration report are
                    // prompts of the slot above the tab bar.
                    heroConnectionCard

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
                                        Text(ts.authURL != nil ? "需要授权" : ts.statusDescription)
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
                        Text("场景")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        // One compact row each: icon, name, mark (current ✓ / ● 运行中 / 待应用). The rule count and the
                        // fallback exit are on the "配置" page's scenario rows.
                        VStack(spacing: 0) {
                            ForEach(Array(store.library.scenarios.enumerated()), id: \.element.id) { index, scenario in
                                let isSelected = scenario.id == store.activeScenarioID
                                if index > 0 {
                                    Divider()
                                        .padding(.leading, 34)
                                }
                                ScenarioCompactRow(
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
                        .padding(.horizontal, 6)
                        .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                return "正在重新连接…"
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

            LiveTrafficRateBadge(store: store, compact: false, fillsLeadingWidth: true)
        }
        .padding(16)
        .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(phaseColor.opacity(store.connectionPhase.isActive ? 0.5 : 0.15), lineWidth: 1.5)
        )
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
        // The state line and "去认证" say what to do; only what the gateway itself says is added. After "去认证" with
        // nothing to answer yet, the success notice said the next challenge comes up by itself.
        let gatewayMessage = endpoint.authChallenge?.message.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hint: String? = isDeferred || gatewayMessage.isEmpty ? nil : gatewayMessage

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
                Text("上次失败：\(previousError)")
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

    /// A group's title line: the name and, in grey, the mode; an automatic-test group adds how many lines it tests
    /// (they are not listed under it). Same words as the Mac and the TV.
    private func groupTitle(_ name: String, isAutomatic: Bool, memberCount: Int) -> some View {
        HStack(spacing: 8) {
            Text(name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(isAutomatic ? "自动测速 · \(memberCount) 条" : "手动选择")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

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
                            groupTitle(
                                targetNames[group.tag] ?? "已删除的线路组",
                                isAutomatic: !group.selectable,
                                memberCount: group.members.count
                            )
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
                    VStack(alignment: .leading, spacing: 8) {
                        groupTitle(group.name, isAutomatic: !isSelector, memberCount: members.count)

                        if isSelector {
                            if members.isEmpty {
                                Text("没有可用成员")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                let offlineList = LazyVStack(spacing: 0) {
                                    ForEach(members, id: \.self) { memberID in
                                        let isPicked = (group.selected ?? members.first) == memberID
                                        // A stopped line or a group without a usable member cannot carry traffic:
                                        // shown greyed with the reason; the current pick stays and says "已失效".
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
                                                    Text(isPicked ? "已失效" : unavailableReason)
                                                        .font(.caption2)
                                                        .foregroundStyle(isPicked ? XDialTheme.connecting : Color.secondary)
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
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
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

/// Value snapshot of `store.migrationSummary`, so the sheet keeps its content when the slot's ✕ clears the store's copy.
private struct IOSMigrationReportPresentation: Identifiable {
    let id = UUID()
    /// A legacy "profile" becomes a source in this library.
    let importedSources: Int
    let importedLines: Int
    let importedGroups: Int
    let importedRuleSets: Int
    let importedScenarios: Int
    /// Passwords, keys and tokens carried over.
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

/// The migration report ("查看报告"). Only "关闭": the report stays until the slot's ✕ dismisses it.
private struct IOSMigrationReportSheet: View {
    let report: IOSMigrationReportPresentation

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
                    LabeledContent("密码与密钥", value: "\(report.importedSecrets) 个")
                    if let date = report.date {
                        LabeledContent("迁移时间", value: date.formatted(date: .abbreviated, time: .shortened))
                    }
                }

                Section("警告与跳过项（\(report.warnings.count)）") {
                    if report.warnings.isEmpty {
                        Text("没有警告")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(report.warnings.enumerated()), id: \.offset) { _, warning in
                            Text(warning)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("旧版迁移报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - 3. Diagnostics & Settings Tab

/// "诊断与设置" (as on the TV): compile warnings, the routing test, the general settings, the run log.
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
                            Label("编译警告 \(store.lastCompileWarnings.count) 条", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(XDialTheme.connecting)
                        }
                    }
                }

                Section(ExplainInspectorView.title) {
                    ExplainInspectorView(
                        // Explain answers for the selected scenario (`explainAsync`).
                        scenarioName: store.activeScenario?.name ?? "未选择场景",
                        onExplainAsync: { target in
                            try await store.explainAsync(target: target)
                        }
                    )
                    .padding(.vertical, 4)
                }

                IOSGeneralSettingsSections(store: store)

                IOSLogsSectionView(store: store)
            }
            .navigationTitle("诊断与设置")
        }
    }
}

private struct IOSLogsSectionView: View {
    let store: AppStore

    var body: some View {
        Section {
            if store.logs.isEmpty {
                Text(store.connectionPhase.isConnected ? "还没有日志" : "连接后显示日志")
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

/// IPv6, the remote DNS and the app's identity, within "诊断与设置". The DNS inputs are drafts: written on return, on
/// leaving the field or on "保存", through the shared rule; a draft in the wrong format is not written and says why.
private struct IOSGeneralSettingsSections: View {
    let store: AppStore

    private enum DNSField: Hashable {
        case server
        case path
    }

    @State private var remoteDNSServerDraft = ""
    @State private var remoteDNSPathDraft = ""
    @State private var dnsError: String?
    @State private var ipv6Error: String?
    @FocusState private var focusedDNSField: DNSField?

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
        Section("通用") {
            Picker("IPv6", selection: Binding(
                get: { store.library.settings.normalizedIPv6Mode },
                set: { next in
                    // Same option as what is already shown (a stored legacy `prefer_ipv4` reads as "自动"): no write-back.
                    guard next != store.library.settings.normalizedIPv6Mode else {
                        return
                    }
                    ipv6Error = nil
                    do {
                        try store.updateSettings { $0.normalizedIPv6Mode = next }
                    } catch {
                        ipv6Error = SystemErrorText.describe(error)
                    }
                }
            )) {
                ForEach(XDialIPv6Mode.selectableModes) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            if let ipv6Error {
                Text(ipv6Error)
                    .font(.footnote)
                    .foregroundStyle(XDialTheme.failed)
            }
        }

        Section("远端 DNS") {
            LabeledContent("DNS 服务器") {
                TextField("DNS 服务器", text: $remoteDNSServerDraft, prompt: Text("默认 1.1.1.1"))
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.done)
                    .focused($focusedDNSField, equals: .server)
                    .onSubmit { commitDNSSettings() }
            }

            LabeledContent("DNS 路径") {
                TextField("DNS 路径", text: $remoteDNSPathDraft, prompt: Text("默认 \(Self.defaultDNSPath)"))
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.done)
                    .focused($focusedDNSField, equals: .path)
                    .onSubmit { commitDNSSettings() }
            }

            if let dnsError {
                Text(dnsError)
                    .font(.footnote)
                    .foregroundStyle(XDialTheme.failed)
            }

            HStack(spacing: 20) {
                Spacer()
                if isDNSDraftDirty {
                    Button("还原") {
                        focusedDNSField = nil
                        syncDNSDrafts()
                        dnsError = nil
                    }
                    .foregroundStyle(.secondary)
                }
                Button("保存") {
                    commitDNSSettings()
                    focusedDNSField = nil
                }
                .disabled(!isDNSDraftDirty)
            }
            .buttonStyle(.borderless)
        }
        .onAppear {
            syncDNSDrafts()
            dnsError = nil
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

        Section {
            LabeledContent("应用版本", value: BuildIdentity.versionDisplayString)
            LabeledContent("Bundle ID", value: BuildIdentity.appBundleID)
            LabeledContent("Tunnel ID", value: BuildIdentity.tunnelBundleID)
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
    /// Saved: the success notice; while connected the slot's "改动尚未生效" says the rest.
    private func commitDNSSettings() {
        let draftServer = remoteDNSServerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftPath = remoteDNSPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draftServer != storedDNSServer || draftPath != storedDNSPath else {
            dnsError = nil
            return
        }

        let setting: XDialRemoteDNSSetting
        switch XDialEditorValidation.normalizedRemoteDNS(server: remoteDNSServerDraft, path: remoteDNSPathDraft) {
        case .failure(let problem):
            dnsError = problem.message
            return
        case .success(let normalized):
            setting = normalized
        }

        let current = store.library.settings
        guard setting.server != Self.storedValue(current.remoteDNSServer, isPath: false)
            || setting.path != Self.storedValue(current.remoteDNSPath, isPath: true) else {
            // Only spelled differently from what is stored (e.g. "dns.google:443" for "dns.google").
            syncDNSDrafts()
            dnsError = nil
            return
        }

        do {
            try store.updateSettings { settings in
                settings.remoteDNSServer = setting.server
                settings.remoteDNSPath = setting.path
            }
            syncDNSDrafts()
            dnsError = nil
            store.postNotice("已保存")
        } catch {
            dnsError = SystemErrorText.describe(error)
        }
    }

    /// A stored setting as the shared rule would write it: blank and the standard path mean "default" (`nil`).
    private static func storedValue(_ value: String?, isPath: Bool) -> String? {
        let clean = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || (isPath && clean == defaultDNSPath) ? nil : clean
    }
}
