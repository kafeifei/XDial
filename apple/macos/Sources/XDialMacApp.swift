import AppKit
import SwiftUI

@MainActor
final class MacAppRuntimeCoordinator {
    let store: AppStore
    let extensionInstaller: SystemExtensionInstaller
    let updateManager: UpdateReleaseManager
    let controlServer: ControlSocketServer
    private var didStart = false

    private static var isInstalledInApplications: Bool {
        let canonical = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        return canonical.hasPrefix("/Applications/")
    }

    init() {
        ProcessInfo.processInfo.disableAutomaticTermination("XDial menu bar host")
        ProcessInfo.processInfo.disableSuddenTermination()

        let store = AppStore()
        let installer = SystemExtensionInstaller()
        if Self.isInstalledInApplications {
            store.preConnectHook = { [weak installer] in
                try await installer?.ensureActivated()
            }
        }
        self.store = store
        self.extensionInstaller = installer
        self.updateManager = UpdateReleaseManager()
        self.controlServer = ControlSocketServer(store: store, extensionStatusProvider: installer)
    }

    func startIfNeeded() {
        guard !didStart else { return }
        didStart = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            try? self.controlServer.start()
            self.extensionInstaller.unregisterLegacyDaemonIfPresent()
            if Self.isInstalledInApplications {
                self.extensionInstaller.activateExtension()
            }
            await self.store.bootstrap()
        }
    }
}

@main
struct XDialMacApp: App {
    @State private var coordinator: MacAppRuntimeCoordinator
    @Environment(\.openWindow) private var openWindow

    init() {
        let coord = MacAppRuntimeCoordinator()
        coord.startIfNeeded()
        _coordinator = State(initialValue: coord)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                store: coordinator.store,
                extensionInstaller: coordinator.extensionInstaller,
                onOpenWorkspace: openWorkspaceWindow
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
                updateManager: coordinator.updateManager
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
