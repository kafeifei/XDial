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

@MainActor
@Observable
final class MacAppRuntimeCoordinator {
    @ObservationIgnored let store: AppStore
    @ObservationIgnored let extensionInstaller: SystemExtensionInstaller
    @ObservationIgnored let updateManager: UpdateReleaseManager
    @ObservationIgnored let controlServer: ControlSocketServer
    @ObservationIgnored let singleInstanceLock = HostSingleInstanceLock()
    @ObservationIgnored let windowLifecycle = WorkspaceWindowLifecycleController()
    let menuBarPresence = MenuBarPresenceController()
    var pendingDeepLink: WorkspaceDeepLink?
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?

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
        self.controlServer = ControlSocketServer(store: store, extensionStatusProvider: installer)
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
            try? self.controlServer.start()
            self.extensionInstaller.unregisterLegacyDaemonIfPresent()
            if AppInstallLocationHelper.isInApplicationsFolder() {
                await self.extensionInstaller.refreshStatus()
                if !self.extensionInstaller.state.isReady {
                    self.extensionInstaller.activateExtension()
                }
            }
            await self.store.bootstrap()
        }
    }

    func prepareForRelaunch() {
        if let observer = appActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appActiveObserver = nil
        }
        menuBarPresence.stop()
        windowLifecycle.stop()
        store.prepareForHostExit()
        controlServer.stop()
        singleInstanceLock.release()
    }

    func gracefulShutdown() async {
        if let observer = appActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appActiveObserver = nil
        }
        menuBarPresence.stop()
        windowLifecycle.stop()
        store.prepareForHostExit()
        controlServer.stop()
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
            let wasInserted = coord?.menuBarPresence.isInserted ?? true
            coord?.menuBarPresence.recoverOnReopen()
            if wasInserted {
                NotificationCenter.default.post(name: .xdialRequestOpenWorkspace, object: nil)
            } else {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    NotificationCenter.default.post(name: .xdialRequestOpenWorkspace, object: nil)
                }
            }
        }
    }

    var body: some Scene {
        MenuBarExtra(isInserted: coordinator.menuBarPresence.insertionBinding) {
            MenuBarView(
                store: coordinator.store,
                extensionInstaller: coordinator.extensionInstaller,
                onOpenWorkspace: openWorkspaceWindow,
                onOpenOpenConnectAuth: {
                    coordinator.pendingDeepLink = .openConnectAuth
                    openWorkspaceWindow()
                },
                onOpenTailscaleAuth: { endpointTag in
                    coordinator.pendingDeepLink = .tailscale(endpointTag)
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
