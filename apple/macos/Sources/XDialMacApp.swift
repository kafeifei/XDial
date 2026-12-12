import AppKit
import Observation
import SwiftUI

extension Notification.Name {
    static let xdialRequestOpenWorkspace = Notification.Name("com.kafeifei.xdial.open-workspace")
}

/// Self-heals `MenuBarExtra(isInserted:)` if macOS drops the status item across display/notch changes,
/// while guarding against redundant `Binding` writes that could trigger SwiftUI scene invalidation loops.
@MainActor
@Observable
final class MenuBarPresenceController {
    private(set) var isInserted = true
    @ObservationIgnored private var consecutiveMissingSamples = 0
    @ObservationIgnored private var rebuildAttempts = 0
    @ObservationIgnored private let maxRebuildAttempts = 3
    @ObservationIgnored private var sessionActive = true
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []

    var insertionBinding: Binding<Bool> {
        Binding(
            get: { self.isInserted },
            set: { next in
                guard self.isInserted != next else { return }
                self.isInserted = next
            }
        )
    }

    func start() {
        guard monitorTask == nil else { return }
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.sessionActive = false
                    self?.consecutiveMissingSamples = 0
                }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.sessionActive = true
                    self?.consecutiveMissingSamples = 0
                }
            }
        )
        monitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                self?.checkPresence()
            }
        }
    }

    func stop() {
        monitorTask?.cancel()
        monitorTask = nil
        rebuildTask?.cancel()
        rebuildTask = nil
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }

    func recoverOnReopen() {
        guard !MacHostTerminationPolicy.shared.explicitlyQuitting else { return }
        rebuildAttempts = 0
        consecutiveMissingSamples = 0
        if !isInserted {
            isInserted = true
        }
    }

    private func checkPresence() {
        guard !MacHostTerminationPolicy.shared.explicitlyQuitting,
              rebuildTask == nil,
              sessionActive,
              !NSScreen.screens.isEmpty,
              NSMenu.menuBarVisible() else {
            consecutiveMissingSamples = 0
            return
        }

        guard let app = NSApp else {
            consecutiveMissingSamples = 0
            return
        }
        let hasStatusWindow = app.windows.contains { window in
            window.level == .statusBar && window.isVisible
        }
        if hasStatusWindow {
            consecutiveMissingSamples = 0
            rebuildAttempts = 0
            return
        }

        consecutiveMissingSamples += 1
        guard consecutiveMissingSamples >= 3, rebuildAttempts < maxRebuildAttempts else {
            return
        }
        consecutiveMissingSamples = 0
        rebuildAttempts += 1
        isInserted = false
        rebuildTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, !MacHostTerminationPolicy.shared.explicitlyQuitting else { return }
            self.isInserted = true
            self.rebuildTask = nil
        }
    }
}

/// Runs the recovery actions offered while `AppStore.bootstrapFailure` is set. One instance is shared by
/// the menu bar popover and the workspace window, so progress, failures and the backup location are the
/// same in both, and the backup path stays visible after the store has switched to the fresh library.
@MainActor
@Observable
public final class LibraryRecoveryModel {
    public enum Action: Equatable, Sendable {
        case retry
        case skipLegacyMigration
        case backupAndReset
        /// The saved credentials cannot be decoded (`BootstrapFailure.canResetCredentials`): set them
        /// aside in the keychain, start without them and keep the library.
        case resetCredentials
    }

    @ObservationIgnored private let store: AppStore
    private(set) var runningAction: Action?
    private(set) var errorMessage: String?
    /// Where the unreadable library file was moved to. Kept until the user dismisses the notice.
    private(set) var backupURL: URL?
    /// Set by `resetCredentials`: the keychain item the damaged credential data was set aside as. While
    /// set, `credentialResetFollowUp` reports the lines still missing a secret. Cleared when the user
    /// dismisses the follow-up or once every line has its secrets again.
    private(set) var credentialResetBackupAccount: String?

    public init(store: AppStore) {
        self.store = store
    }

    var isRunning: Bool {
        runningAction != nil
    }

    func perform(_ action: Action) async {
        guard runningAction == nil else { return }
        runningAction = action
        errorMessage = nil
        defer { runningAction = nil }
        do {
            switch action {
            case .retry:
                // A failed retry simply leaves `bootstrapFailure` set (possibly with a new reason).
                await store.retryBootstrap()
            case .skipLegacyMigration:
                try await store.skipLegacyMigrationAndStartFresh()
            case .backupAndReset:
                if let url = try await store.backupUnreadableLibraryAndReset() {
                    backupURL = url
                    // The standing notice built from `backupURL` shows the full path; the store's
                    // one-line notice (file name only) would just say the same thing twice.
                    store.clearNotice()
                }
            case .resetCredentials:
                let backupAccount = try await store.resetUnreadableCredentials()
                // Empty: the credentials turned out readable (or gone) and loading simply went on.
                guard !backupAccount.isEmpty else { break }
                if store.isBootstrapped, store.linesMissingCredentials.isEmpty {
                    // The store's own notice says that no line needs anything; it stays as it is.
                    break
                }
                credentialResetBackupAccount = backupAccount
                // The store's notice is a snapshot of the lines to fix (only written once loading went
                // through). The follow-up says the same and keeps up with the lines filled in since.
                if store.isBootstrapped {
                    store.clearNotice()
                }
                followMissingCredentials()
            }
        } catch {
            errorMessage = SystemErrorText.describe(error)
        }
    }

    func dismissBackupNotice() {
        backupURL = nil
    }

    /// What is left to do after `resetCredentials`, computed from the lines as they are now: `nil` when
    /// there is no reset to follow up, the library is not loaded, or no line is missing a secret.
    var credentialResetFollowUp: CredentialResetFollowUp? {
        guard let backupAccount = credentialResetBackupAccount, store.isBootstrapped else {
            return nil
        }
        return CredentialResetFollowUp(
            backupAccount: backupAccount,
            missing: store.linesMissingCredentials,
            library: store.library
        )
    }

    func dismissCredentialResetFollowUp() {
        credentialResetBackupAccount = nil
    }

    /// Ends the follow-up for good once every line has its secrets again, whether or not a window is
    /// open to see it: a secret lost later for another reason is not "the reset" any more.
    private func followMissingCredentials() {
        guard credentialResetBackupAccount != nil else {
            return
        }
        if store.isBootstrapped, store.linesMissingCredentials.isEmpty {
            credentialResetBackupAccount = nil
            return
        }
        withObservationTracking {
            _ = store.isBootstrapped
            _ = store.linesMissingCredentials
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.followMissingCredentials()
            }
        }
    }

    func revealBackupInFinder() {
        guard let backupURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([backupURL])
    }
}

/// The lines still missing a secret after the damaged credentials were reset, and how to get each kind
/// back. Built from `AppStore.linesMissingCredentials` every time it is shown, so it shrinks as lines are
/// filled in. Sorted by the shared remedy on the Mac (`XDialEditorInputs.remedy(for:in:on: .mac)`): a line
/// of a subscription with a link gets its secret back when that subscription is refreshed, which also
/// puts back what was changed on this Mac in that subscription's lines (the shared caveat). Every other
/// line (added by hand, imported from text or a file, migrated from the old app) is filled in again in its
/// editor: the Mac edits every field, and importing again would make another source or bring nothing.
struct CredentialResetFollowUp: Equatable {
    let backupAccount: String
    let missing: [XDialLine]
    /// Names of the subscriptions (sources with a link) the lines refreshed back come from, in library order.
    let subscriptionNames: [String]
    /// What refreshing those subscriptions also does (the shared `LineRemedy.caveat`), `nil` for none.
    let refreshCaveat: String?
    /// Lines a refresh of their subscription gets back.
    let subscriptionCount: Int
    /// Lines filled in again in the line editor.
    let fillInCount: Int

    init?(backupAccount: String, missing: [XDialLine], library: XDialLibrary) {
        guard !missing.isEmpty else {
            return nil
        }
        self.backupAccount = backupAccount
        self.missing = missing
        var subscriptionIDs: Set<String> = []
        var caveat: String?
        var refreshed = 0
        for line in missing {
            let remedy = XDialEditorInputs.remedy(for: line, in: library, on: .mac)
            if case .updateSubscription(let sourceID, _) = remedy {
                subscriptionIDs.insert(sourceID)
                caveat = caveat ?? remedy.caveat
                refreshed += 1
            }
        }
        subscriptionNames = library.sources.filter { subscriptionIDs.contains($0.id) }.map(\.name)
        subscriptionCount = refreshed
        fillInCount = missing.count - refreshed
        // "…本机对这个订阅里各条线路的修改也会恢复", said of every subscription refreshed when there are several.
        refreshCaveat = subscriptionIDs.count > 1
            ? caveat?.replacingOccurrences(of: "这个订阅", with: "这些订阅")
            : caveat
    }

    var title: String {
        "\(missing.count) 条线路需要重新填写密码或密钥"
    }

    /// Which lines, and what to do for each kind.
    var detail: String {
        let preview = missing.prefix(5).map { "「\($0.name)」" }.joined(separator: "、")
        var parts = ["钥匙串里损坏的凭据已清除，线路本身都还在：\(preview)\(missing.count > 5 ? " 等" : "")。"]
        if subscriptionCount > 0 {
            let names = subscriptionNames.map { "「\($0)」" }.joined(separator: "、")
            parts.append("来自订阅的 \(subscriptionCount) 条：刷新订阅\(names)即可从订阅里重新取回"
                + (refreshCaveat.map { "；\($0)。" } ?? "。"))
        }
        if fillInCount > 0 {
            let lead = subscriptionCount > 0 ? "其余 \(fillInCount) 条：" : ""
            parts.append("\(lead)在线路列表里编辑它（已标“需重新填写密码”），重新填写即可。")
        }
        return parts.joined(separator: "\n")
    }

    /// The help of the workspace banner's "查看线路".
    var viewLinesHelp: String {
        var text = "线路列表里标着“需重新填写密码”的就是要补填的线路，编辑它重新填写即可"
        if subscriptionCount > 0 {
            text += "；来自订阅的也可以刷新订阅取回"
                + (refreshCaveat.map { "，但\($0)" } ?? "")
        }
        return text
    }

    var backupNote: String {
        AppStore.unreadableCredentialsBackupNote() + "。"
    }
}

/// Decides which OpenConnect authentication sheet the workspace window shows, and gets that window on
/// screen when a challenge needs the user. It lives with the app rather than in the window: the workspace
/// window of a menu bar app is usually closed, and a challenge must not sit there unseen while the
/// connection keeps spinning.
///
/// Endpoints are handled one at a time, in the order the engine reports them. A challenge presents by
/// itself only while `AppStore.shouldAutoPresentOpenConnectAuth` says so, which leaves out every endpoint
/// whose authentication the user put off.
///
/// The workspace window shows one sheet, alert or dialog at a time. While another one is up the
/// authentication sheet waits its turn, and a challenge only counts as presented once its sheet is really
/// on screen (`sheetDidAppear`): one that was asked for but never came up is asked for again.
@MainActor
@Observable
public final class OpenConnectAuthPresenter {
    public struct Target: Identifiable, Equatable, Sendable {
        public let endpointTag: String
        public var id: String { endpointTag }
    }

    public enum ManualRequestOutcome: Equatable, Sendable {
        /// The sheet is on screen, or follows as soon as the one that is up closes.
        case presenting
        /// The postponement was lifted but the gateway is not asking at this moment; its next
        /// challenge presents by itself.
        case waitingForChallenge
        /// No OpenConnect endpoint wants authentication.
        case nothingPending
    }

    /// Long enough for a sheet to finish closing before the next one may come up.
    private static let sheetTurnaround: Duration = .milliseconds(500)

    @ObservationIgnored private let store: AppStore
    /// Opens the workspace window, or brings it forward, and activates the app.
    @ObservationIgnored var revealWorkspace: (@MainActor () -> Void)?
    /// Whether the workspace window is on screen (neither closed nor minimized).
    @ObservationIgnored var isWorkspaceOnScreen: (@MainActor () -> Bool)?
    /// The endpoint whose authentication sheet is on screen. The workspace window binds its sheet to this.
    public private(set) var target: Target?
    /// Endpoints the user asked to authenticate while the gateway had no challenge pending.
    public private(set) var awaitingChallengeEndpointTags: Set<String> = []
    @ObservationIgnored private var isObserving = false
    /// Running while a sheet that just closed is still on its way out.
    @ObservationIgnored private var turnaroundTask: Task<Void, Never>?
    /// The workspace window has another sheet, alert or dialog up (an editor, a delete confirmation, …).
    @ObservationIgnored private var isWorkspacePresentingOther = false
    /// The sheet for `target` is on screen, not merely asked for.
    @ObservationIgnored private var isSheetOnScreen = false

    public init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard !isObserving else { return }
        isObserving = true
        observe()
        reconcile()
    }

    func stop() {
        isObserving = false
        turnaroundTask?.cancel()
        turnaroundTask = nil
    }

    /// Reported by the workspace window whenever one of its other sheets, alerts or dialogs comes up or
    /// goes away.
    public func workspacePresentationDidChange(isPresentingOther: Bool) {
        guard isWorkspacePresentingOther != isPresentingOther else { return }
        isWorkspacePresentingOther = isPresentingOther
        if isPresentingOther {
            // The authentication sheet was asked for but the other one got there first. Take the
            // request back, so it is made again (and seen) once the window is free.
            if target != nil, !isSheetOnScreen {
                target = nil
            }
        } else if isObserving {
            // Whatever just closed gets the time to finish closing before the next sheet comes up.
            reconcileAfterTurnaround()
        }
    }

    /// Reported by the workspace window when the authentication sheet for `endpointTag` is on screen.
    /// Only now is its challenge recorded as presented.
    public func sheetDidAppear(endpointTag: String) {
        guard target?.endpointTag == endpointTag else { return }
        isSheetOnScreen = true
        if let challenge = store.openConnectEndpoints.first(where: { $0.endpointTag == endpointTag })?.authChallenge {
            store.markOpenConnectAuthPresented(endpointTag: endpointTag, challengeID: challenge.id)
        }
    }

    /// For `.sheet(item:)`. SwiftUI writes `nil` through it when the sheet is closed from the inside (Esc,
    /// the sheet's own "取消", any `dismiss()`); the presenter taking a sheet down itself never goes
    /// through here. That is how "the user closed it" is told apart from "there was nothing left to show".
    public var sheetBinding: Binding<Target?> {
        Binding(
            get: { self.target },
            set: { next in
                guard next == nil, let closed = self.target else { return }
                self.target = nil
                self.isSheetOnScreen = false
                // Closed without an answer: not now. Without this the gateway's next challenge, a few
                // seconds later, would bring the sheet straight back. (Idempotent after "取消".)
                self.store.deferOpenConnectAuth(endpointTag: closed.endpointTag)
                self.reconcileAfterTurnaround()
            }
        )
    }

    public func isAwaitingChallenge(endpointTag: String) -> Bool {
        awaitingChallengeEndpointTags.contains(endpointTag)
    }

    /// The manual "去认证": ends the postponement and shows the sheet even if it was shown before.
    /// `endpointTag == nil` means whichever endpoint is waiting.
    @discardableResult
    public func presentManually(endpointTag requestedTag: String? = nil) -> ManualRequestOutcome {
        let pending = store.openConnectEndpoints.first { endpoint in
            endpoint.authChallenge != nil && (requestedTag == nil || endpoint.endpointTag == requestedTag)
        }
        if let pending, let challenge = pending.authChallenge {
            store.clearOpenConnectAuthPresentation(endpointTag: pending.endpointTag)
            if target == nil, turnaroundTask == nil, !isWorkspacePresentingOther {
                present(endpointTag: pending.endpointTag, requestedByUser: true)
            } else {
                // A sheet is up or just closing (this presenter's, or another one of the window). This
                // endpoint is no longer postponed, so it comes up in its turn; if it is the one already
                // showing, it only needs to be in front.
                if target?.endpointTag == pending.endpointTag, isSheetOnScreen {
                    store.markOpenConnectAuthPresented(endpointTag: pending.endpointTag, challengeID: challenge.id)
                }
                revealWorkspace?()
            }
            return .presenting
        }

        // Nothing to show right now. A postponed endpoint is asked again by its gateway within a minute;
        // with the postponement lifted that challenge presents itself.
        let postponed = requestedTag.map { [$0] } ?? Array(store.deferredOpenConnectAuthEndpointTags)
        let resumed = postponed.filter { store.isOpenConnectAuthDeferred(endpointTag: $0) }
        guard !resumed.isEmpty else {
            return .nothingPending
        }
        for tag in resumed {
            store.clearOpenConnectAuthPresentation(endpointTag: tag)
            awaitingChallengeEndpointTags.insert(tag)
        }
        return .waitingForChallenge
    }

    /// Asks the workspace window for the sheet. The challenge is marked as presented by
    /// `sheetDidAppear`, when the sheet is really there.
    private func present(endpointTag: String, requestedByUser: Bool) {
        isSheetOnScreen = false
        target = Target(endpointTag: endpointTag)
        // A challenge that arrives by itself opens the window (and takes the foreground) only when the
        // window is not there to show it; a window that is already on screen is not pulled in front of
        // whatever the user is doing.
        if requestedByUser || isWorkspaceOnScreen?() != true {
            revealWorkspace?()
        }
    }

    private func observe() {
        withObservationTracking {
            // Everything `reconcile()` decides on: pending challenges and postponed endpoints.
            _ = store.openConnectEndpoints
            _ = store.deferredOpenConnectAuthEndpointTags
        } onChange: { [weak self] in
            // Fires before the change lands; look at the new state on the next turn.
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.observe()
                self.reconcile()
            }
        }
    }

    private func reconcile() {
        let endpoints = store.openConnectEndpoints
        pruneAwaitingChallenge(endpoints)

        if let target {
            let challenge = endpoints.first { $0.endpointTag == target.endpointTag }?.authChallenge
            if let challenge {
                // The next step of a multi-step login replaces the challenge inside the open sheet.
                if isSheetOnScreen {
                    store.markOpenConnectAuthPresented(endpointTag: target.endpointTag, challengeID: challenge.id)
                }
            } else {
                // Answered, cancelled, or gone with the tunnel: nothing left to show for this endpoint.
                self.target = nil
                isSheetOnScreen = false
                reconcileAfterTurnaround()
            }
            return
        }
        guard turnaroundTask == nil else { return }
        // Another sheet or dialog has the window; `workspacePresentationDidChange` comes back here.
        guard !isWorkspacePresentingOther else { return }

        for endpoint in endpoints {
            guard let challenge = endpoint.authChallenge,
                  store.shouldAutoPresentOpenConnectAuth(
                      endpointTag: endpoint.endpointTag,
                      challengeID: challenge.id
                  ) else {
                continue
            }
            present(endpointTag: endpoint.endpointTag, requestedByUser: false)
            return
        }
    }

    /// The next endpoint gets its turn once the sheet that just closed is really gone. Presenting it
    /// right away would let the old sheet's teardown be mistaken for the user closing the new one.
    private func reconcileAfterTurnaround() {
        turnaroundTask?.cancel()
        turnaroundTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.sheetTurnaround)
            guard let self, !Task.isCancelled else { return }
            self.turnaroundTask = nil
            if self.isObserving {
                self.reconcile()
            }
        }
    }

    private func pruneAwaitingChallenge(_ endpoints: [OpenConnectRuntimeSnapshot]) {
        guard !awaitingChallengeEndpointTags.isEmpty else { return }
        let stillWaiting = awaitingChallengeEndpointTags.filter { tag in
            guard let endpoint = endpoints.first(where: { $0.endpointTag == tag }) else {
                return false
            }
            return endpoint.authChallenge == nil
                && endpoint.state.lowercased() != "connected"
                && !store.isOpenConnectAuthDeferred(endpointTag: tag)
        }
        if stillWaiting != awaitingChallengeEndpointTags {
            awaitingChallengeEndpointTags = stillWaiting
        }
    }
}

@MainActor
@Observable
final class MacAppRuntimeCoordinator {
    @ObservationIgnored let store: AppStore
    @ObservationIgnored let extensionInstaller: SystemExtensionInstaller
    @ObservationIgnored let updateManager: UpdateReleaseManager
    @ObservationIgnored let libraryRecovery: LibraryRecoveryModel
    @ObservationIgnored let openConnectAuth: OpenConnectAuthPresenter
    @ObservationIgnored let controlServer: ControlSocketServer
    /// Whether the control socket is listening, for the diagnostics page and the menu bar.
    @ObservationIgnored let controlService: ControlServiceStatus
    @ObservationIgnored let singleInstanceLock = HostSingleInstanceLock()
    @ObservationIgnored let windowLifecycle = WorkspaceWindowLifecycleController()
    let menuBarPresence = MenuBarPresenceController()
    var pendingDeepLink: WorkspaceDeepLink?
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?
    @ObservationIgnored private var autoUpdateCheckTask: Task<Void, Never>?

    init() {
        ProcessInfo.processInfo.disableAutomaticTermination("XDial menu bar host")
        ProcessInfo.processInfo.disableSuddenTermination()

        let store = AppStore()
        let installer = SystemExtensionInstaller()
        if AppInstallLocationHelper.isInApplicationsFolder() {
            store.preConnectHook = { [weak installer] in
                try await installer?.ensureActivated()
            }
        }
        self.store = store
        self.extensionInstaller = installer
        self.updateManager = UpdateReleaseManager(currentBuildNumber: Int(BuildIdentity.appBuildNumber))
        self.libraryRecovery = LibraryRecoveryModel(store: store)
        self.openConnectAuth = OpenConnectAuthPresenter(store: store)
        let controlServer = ControlSocketServer(store: store, extensionStatusProvider: installer)
        self.controlServer = controlServer
        self.controlService = ControlServiceStatus(server: controlServer)
    }

    func startIfNeeded() {
        guard !didStart else { return }
        guard singleInstanceLock.tryAcquire() else {
            HostSingleInstanceLock.activateExistingInstance()
            MacHostTerminationPolicy.shared.markExplicitQuitRequested()
            if let app = NSApp {
                app.terminate(nil)
            } else {
                Darwin.exit(0)
            }
            return
        }
        didStart = true
        windowLifecycle.start()
        menuBarPresence.start()
        openConnectAuth.revealWorkspace = { [weak self] in
            self?.requestOpenWorkspaceWindow()
        }
        openConnectAuth.isWorkspaceOnScreen = { [weak self] in
            self?.windowLifecycle.isWorkspaceWindowOnScreen ?? false
        }
        openConnectAuth.start()

        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.store.handleHostDidBecomeActive()
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            // A failure is kept in `controlService`, which the diagnostics page and the menu bar show:
            // without the socket the `xdial` command line cannot reach this app at all.
            self.controlService.start()
            self.extensionInstaller.unregisterLegacyDaemonIfPresent()
            if AppInstallLocationHelper.isInApplicationsFolder() {
                await self.extensionInstaller.refreshStatus()
                if !self.extensionInstaller.state.isReady {
                    self.extensionInstaller.activateExtension()
                }
            }
            await self.store.bootstrap()
        }
        startAutoUpdateChecks()
    }

    /// Opens the workspace window, or brings it forward, and activates the app. Goes through the menu bar
    /// label, which owns SwiftUI's `openWindow`; when macOS dropped the status item it is put back first.
    func requestOpenWorkspaceWindow() {
        guard !MacHostTerminationPolicy.shared.explicitlyQuitting else { return }
        let wasInserted = menuBarPresence.isInserted
        menuBarPresence.recoverOnReopen()
        if wasInserted {
            NotificationCenter.default.post(name: .xdialRequestOpenWorkspace, object: nil)
        } else {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                NotificationCenter.default.post(name: .xdialRequestOpenWorkspace, object: nil)
            }
        }
    }

    /// "去认证" from the menu bar. Showing the sheet brings the workspace forward by itself; when the
    /// gateway is not asking at this moment the window is opened anyway, so the click visibly lands.
    func requestOpenConnectAuthentication(endpointTag: String?) {
        if openConnectAuth.presentManually(endpointTag: endpointTag) != .presenting {
            requestOpenWorkspaceWindow()
        }
    }

    /// Checks for updates shortly after launch and then every 24 hours while the "自动检查更新" preference is on.
    /// Reuses the manual check; the result only lights the menu bar badge and the workspace update card.
    private func startAutoUpdateChecks() {
        guard autoUpdateCheckTask == nil, !BuildIdentity.isDevelopmentIdentity else { return }
        autoUpdateCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(AutoUpdateCheckPolicy.initialDelaySeconds))
            while !Task.isCancelled {
                guard let self else { return }
                if AutoUpdateCheckPolicy.isEnabled,
                   self.store.isBootstrapped,
                   AutoUpdateCheckPolicy.isDue(lastCheckedAt: self.updateManager.lastCheckedAt) {
                    let channel = UpdateChannel.resolved(from: self.store.library.settings.updateChannel)
                    await self.updateManager.checkForUpdates(channel: channel)
                }
                try? await Task.sleep(for: .seconds(AutoUpdateCheckPolicy.pollIntervalSeconds))
            }
        }
    }

    private func stopAutoUpdateChecks() {
        autoUpdateCheckTask?.cancel()
        autoUpdateCheckTask = nil
    }

    func prepareForRelaunch() {
        if let observer = appActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appActiveObserver = nil
        }
        stopAutoUpdateChecks()
        openConnectAuth.stop()
        menuBarPresence.stop()
        windowLifecycle.stop()
        store.prepareForHostExit()
        controlService.stop()
        singleInstanceLock.release()
    }

    func gracefulShutdown() async {
        if let observer = appActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appActiveObserver = nil
        }
        stopAutoUpdateChecks()
        openConnectAuth.stop()
        menuBarPresence.stop()
        windowLifecycle.stop()
        store.prepareForHostExit()
        controlService.stop()
        singleInstanceLock.release()
    }
}

private struct MenuBarLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let store: AppStore
    let updateManager: UpdateReleaseManager
    let onRequestOpenWorkspace: () -> Void
    @State private var animationFrame = 0

    private var connection: MenuBarStatusIcon.ConnectionState {
        switch store.connectionPhase {
        case .connected:
            return .connected
        case .connecting, .reasserting, .disconnecting:
            return .connecting
        case .disconnected, .failed:
            return .disconnected
        }
    }

    private var hasError: Bool {
        if case .failed = store.connectionPhase {
            return true
        }
        return store.runtimeLastError != nil
    }

    private var updateAvailable: Bool {
        updateManager.lastDecision?.requiresAction == true
    }

    private var animates: Bool {
        connection == .connecting && !reduceMotion
    }

    var body: some View {
        Image(nsImage: MenuBarStatusIcon.image(
            connection: connection,
            badge: .resolve(hasError: hasError, updateAvailable: updateAvailable),
            menuBarTone: colorScheme == .dark ? .dark : .light,
            animationFrame: animationFrame,
            accessibilityDescription: BuildIdentity.tunnelDisplayName
        ))
        .frame(width: MenuBarStatusIcon.canvasSize, height: MenuBarStatusIcon.canvasSize)
        .frame(width: 16, height: 22)
        .accessibilityLabel(BuildIdentity.tunnelDisplayName)
        .task(id: animates) {
            guard animates else {
                animationFrame = 0
                return
            }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: MenuBarStatusIcon.animationFrameInterval)
                } catch {
                    return
                }
                animationFrame = (animationFrame + 1) % MenuBarStatusIcon.animationFramesPerCycle
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .xdialRequestOpenWorkspace)) { _ in
            onRequestOpenWorkspace()
        }
    }
}

@main
struct XDialMacApp: App {
    @NSApplicationDelegateAdaptor(MacHostAppDelegate.self) private var appDelegate
    @State private var coordinator: MacAppRuntimeCoordinator
    @Environment(\.openWindow) private var openWindow

    init() {
        let coord = MacAppRuntimeCoordinator()
        coord.startIfNeeded()
        _coordinator = State(initialValue: coord)
        appDelegate.onBeforeTerminate = { @MainActor [weak coord] in
            await coord?.gracefulShutdown()
        }
        appDelegate.onReopenRequested = { @MainActor [weak coord] in
            coord?.requestOpenWorkspaceWindow()
        }
    }

    var body: some Scene {
        MenuBarExtra(isInserted: coordinator.menuBarPresence.insertionBinding) {
            MenuBarView(
                store: coordinator.store,
                extensionInstaller: coordinator.extensionInstaller,
                updateManager: coordinator.updateManager,
                recovery: coordinator.libraryRecovery,
                controlService: coordinator.controlService,
                onOpenWorkspace: openWorkspaceWindow,
                onOpenOpenConnectAuth: { endpointTag in
                    coordinator.requestOpenConnectAuthentication(endpointTag: endpointTag)
                },
                onOpenTailscaleAuth: { endpointTag in
                    coordinator.pendingDeepLink = .tailscale(endpointTag)
                    openWorkspaceWindow()
                },
                onOpenLines: {
                    coordinator.pendingDeepLink = .lines
                    openWorkspaceWindow()
                }
            )
        } label: {
            MenuBarLabel(
                store: coordinator.store,
                updateManager: coordinator.updateManager,
                onRequestOpenWorkspace: openWorkspaceWindow
            )
        }
        .menuBarExtraStyle(.window)

        Window(BuildIdentity.tunnelDisplayName, id: "workspace") {
            WorkspaceWindowView(
                store: coordinator.store,
                extensionInstaller: coordinator.extensionInstaller,
                updateManager: coordinator.updateManager,
                recovery: coordinator.libraryRecovery,
                openConnectAuth: coordinator.openConnectAuth,
                controlService: coordinator.controlService,
                deepLink: $coordinator.pendingDeepLink,
                onBeforeRelocateRelaunch: {
                    coordinator.prepareForRelaunch()
                }
            )
            .background(WorkspaceWindowTagAccessor())
            .onAppear {
                coordinator.windowLifecycle.prepareToPresentWorkspaceWindow()
                NSApp?.activate(ignoringOtherApps: true)
            }
        }
        .defaultSize(width: 1040, height: 680)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("配置与诊断…") {
                    openWorkspaceWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .appTermination) {
                Button("退出 \(BuildIdentity.tunnelDisplayName)") {
                    MacHostTerminationPolicy.shared.markExplicitQuitRequested()
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }
    }

    private func openWorkspaceWindow() {
        for window in (NSApp?.windows ?? []) where NSStringFromClass(type(of: window)).contains("MenuBarExtra") {
            window.orderOut(nil)
        }
        coordinator.windowLifecycle.prepareToPresentWorkspaceWindow()
        openWindow(id: "workspace")
        Task { @MainActor in
            coordinator.windowLifecycle.bringWorkspaceWindowForward()
        }
    }
}
