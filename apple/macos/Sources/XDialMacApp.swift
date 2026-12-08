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
        let parsedBuildNumber = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        self.updateManager = UpdateReleaseManager(currentBuildNumber: parsedBuildNumber)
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

    func gracefulShutdown() async {
        if store.connectionPhase.isActive {
            await store.disconnect()
        }
        controlServer.stop()
        singleInstanceLock.release()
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
            Image(systemName: menuBarSymbolName)
                .symbolRenderingMode(.palette)
                .foregroundStyle(
                    coordinator.store.connectionPhase.isConnected ? XDialTheme.connected : .primary
                )
        }
        .menuBarExtraStyle(.window)

        Window("XDial", id: "workspace") {
            WorkspaceWindowView(
                store: coordinator.store,
                extensionInstaller: coordinator.extensionInstaller,
                updateManager: coordinator.updateManager,
                deepLink: $coordinator.pendingDeepLink
            )
            .onAppear {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
            .onDisappear {
                NSApp.setActivationPolicy(.accessory)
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

    private var menuBarSymbolName: String {
        switch coordinator.store.connectionPhase {
        case .connected:
            return "dial.high.fill"
        case .connecting, .reasserting, .disconnecting:
            return "dial.medium.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .disconnected:
            return "dial.low"
        }
    }

    private func openWorkspaceWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "workspace")
    }
}
