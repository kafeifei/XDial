import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class MacAppRuntimeCoordinator {
    @ObservationIgnored let store: AppStore
    @ObservationIgnored let extensionInstaller: SystemExtensionInstaller
    @ObservationIgnored let updateManager: UpdateReleaseManager
    @ObservationIgnored let controlServer: ControlSocketServer
    @ObservationIgnored let singleInstanceLock = HostSingleInstanceLock()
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
            NSApplication.shared.terminate(nil)
            return
        }
        didStart = true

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
        store.prepareForHostExit()
        controlServer.stop()
        singleInstanceLock.release()
    }

    func gracefulShutdown() async {
        if let observer = appActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appActiveObserver = nil
        }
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
        return store.lastError != nil
    }

    private var updateAvailable: Bool {
        updateManager.lastDecision?.requiresAction == true
    }

    private var animates: Bool {
        connection == .connecting && !reduceMotion
    }

    var body: some View {
        let isConnected = store.connectionPhase.isConnected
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
        .onAppear {
            if NSApp.activationPolicy() == .regular {
                AppIcon.applyDockState(connected: isConnected)
            }
        }
        .onChange(of: isConnected) { _, nextConnected in
            if NSApp.activationPolicy() == .regular {
                AppIcon.applyDockState(connected: nextConnected)
            }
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
    }

    var body: some Scene {
        MenuBarExtra {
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
                updateManager: coordinator.updateManager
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
            .onAppear {
                NSApp.setActivationPolicy(.regular)
                AppIcon.applyDockState(connected: coordinator.store.connectionPhase.isConnected)
                NSApp.activate(ignoringOtherApps: true)
            }
            .onDisappear {
                Task { @MainActor in
                    let hasOtherRegularWindow = NSApp.windows.contains { window in
                        let className = NSStringFromClass(type(of: window))
                        guard !className.contains("MenuBarExtra"),
                              !className.contains("StatusBar"),
                              !className.contains("Popup") else {
                            return false
                        }
                        return window.isVisible && (window.canBecomeMain || window.isSheet || window.attachedSheet != nil)
                    }
                    if !hasOtherRegularWindow {
                        NSApp.setActivationPolicy(.accessory)
                    }
                }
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
        }
    }

    private func openWorkspaceWindow() {
        for window in NSApp.windows where NSStringFromClass(type(of: window)).contains("MenuBarExtra") {
            window.orderOut(nil)
        }
        NSApp.setActivationPolicy(.regular)
        AppIcon.applyDockState(connected: coordinator.store.connectionPhase.isConnected)
        openWindow(id: "workspace")
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            for window in NSApp.windows where
                window.identifier?.rawValue == "workspace"
                || window.identifier?.rawValue.hasPrefix("workspace-") == true
                || window.title == BuildIdentity.tunnelDisplayName
            {
                if window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                window.makeKeyAndOrderFront(nil)
            }
        }
    }
}
