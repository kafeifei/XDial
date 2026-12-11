import AppKit
import SwiftUI

/// Launches and dismisses the lightweight embedded `XDial Settings UI.app` Dock carrier
/// whenever the Workspace window is visible or minimized, keeping the main `LSUIElement`
/// host permanently in `.accessory` policy without Dock ghost icons or exit flashes.
@MainActor
final class SettingsDockProxyCoordinator {
    static let shared = SettingsDockProxyCoordinator()
    private static let helperBundleName = "XDial Settings UI.app"

    var activationRequested: (() -> Void)?

    private var desiredVisible = false
    private var launchInFlight = false
    private var runningApplication: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var dismissalFallbackTask: Task<Void, Never>?

    var isDesiredVisible: Bool { desiredVisible }
    var isRunning: Bool { runningApplication?.isTerminated == false }

    private init() {
        activationObserver = DistributedNotificationCenter.default().addObserver(
            forName: SettingsDockProxyProtocol.activationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard self?.desiredVisible == true else { return }
                self?.activationRequested?()
            }
        }

        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let terminatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            Task { @MainActor [weak self] in
                guard let self,
                      let terminatedPID,
                      terminatedPID == self.runningApplication?.processIdentifier else {
                    return
                }
                self.runningApplication = nil
                if self.desiredVisible {
                    self.present()
                }
            }
        }
    }

    private var helperBundleURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent(Self.helperBundleName, isDirectory: true)
    }

    func present() {
        desiredVisible = true
        dismissalFallbackTask?.cancel()
        dismissalFallbackTask = nil

        if runningApplication?.isTerminated == false || launchInFlight {
            return
        }
        guard FileManager.default.fileExists(atPath: helperBundleURL.path) else {
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        ApplicationLaunchPolicy.configure(configuration)
        configuration.arguments = [
            SettingsDockProxyProtocol.hostPIDArgumentPrefix + String(ProcessInfo.processInfo.processIdentifier)
        ]
        launchInFlight = true
        NSWorkspace.shared.openApplication(at: helperBundleURL, configuration: configuration) { [weak self] application, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.launchInFlight = false
                guard error == nil, let application else {
                    return
                }
                guard self.desiredVisible else {
                    _ = application.terminate()
                    return
                }
                self.runningApplication = application
            }
        }
    }

    func dismiss() {
        desiredVisible = false
        dismissalFallbackTask?.cancel()
        DistributedNotificationCenter.default().postNotificationName(
            SettingsDockProxyProtocol.dismissalNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        dismissalFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, !self.desiredVisible else { return }
            if let application = self.runningApplication, !application.isTerminated {
                _ = application.terminate()
            }
            if self.runningApplication?.isTerminated != false {
                self.runningApplication = nil
            }
            self.dismissalFallbackTask = nil
        }
    }
}

/// Coordinates Workspace window visibility (including minimized state), Dock carrier lifecycle,
/// and clean `.accessory` deactivation when the Workspace window closes.
@MainActor
final class WorkspaceWindowLifecycleController {
    static let workspaceWindowIdentifier = NSUserInterfaceItemIdentifier("com.kafeifei.xdial.window.workspace")

    private var observers: [NSObjectProtocol] = []

    func start() {
        guard observers.isEmpty else { return }
        _ = NSApp?.setActivationPolicy(.accessory)
        SettingsDockProxyCoordinator.shared.dismiss()
        SettingsDockProxyCoordinator.shared.activationRequested = { [weak self] in
            self?.bringWorkspaceWindowForward()
        }

        let nc = NotificationCenter.default
        observers.append(
            nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
                let win = note.object as? NSWindow
                Task { @MainActor [weak self] in
                    self?.handleWindowBecameKey(win)
                }
            }
        )
        observers.append(
            nc.addObserver(forName: NSWindow.didMiniaturizeNotification, object: nil, queue: .main) { [weak self] note in
                let win = note.object as? NSWindow
                Task { @MainActor [weak self] in
                    guard let self, self.isWorkspaceWindow(win) else { return }
                    self.prepareToPresentWorkspaceWindow()
                }
            }
        )
        observers.append(
            nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
                let win = note.object as? NSWindow
                Task { @MainActor [weak self] in
                    guard let self, self.isWorkspaceWindow(win) else { return }
                    DispatchQueue.main.async { @MainActor [weak self] in
                        self?.reconcileAfterWindowClose()
                    }
                }
            }
        )
    }

    func stop() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        SettingsDockProxyCoordinator.shared.dismiss()
    }

    func prepareToPresentWorkspaceWindow() {
        SettingsDockProxyCoordinator.shared.present()
        _ = NSApp?.setActivationPolicy(.accessory)
    }

    func bringWorkspaceWindowForward() {
        guard let app = NSApp,
              let window = (app.orderedWindows + app.windows).first(where: {
                  isWorkspaceWindow($0) && ($0.isVisible || $0.isMiniaturized)
              }) else {
            return
        }
        window.hidesOnDeactivate = false
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
    }

    var hasOpenWorkspaceWindow: Bool {
        guard let app = NSApp else { return false }
        return app.windows.contains { window in
            isWorkspaceWindow(window) && (window.isVisible || window.isMiniaturized)
        }
    }

    /// The workspace window is on screen: neither closed nor minimized.
    var isWorkspaceWindowOnScreen: Bool {
        guard let app = NSApp else { return false }
        return app.windows.contains { window in
            isWorkspaceWindow(window) && window.isVisible && !window.isMiniaturized
        }
    }

    private func handleWindowBecameKey(_ window: NSWindow?) {
        guard let window, isWorkspaceWindow(window) else { return }
        window.hidesOnDeactivate = false
        prepareToPresentWorkspaceWindow()
    }

    private func reconcileAfterWindowClose() {
        if hasOpenWorkspaceWindow {
            prepareToPresentWorkspaceWindow()
            return
        }
        SettingsDockProxyCoordinator.shared.dismiss()
        _ = NSApp?.setActivationPolicy(.accessory)
        NSApp?.deactivate()
    }

    private func isWorkspaceWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        if window.identifier == Self.workspaceWindowIdentifier {
            return true
        }
        if window.identifier?.rawValue == "workspace" {
            return true
        }
        return false
    }
}

/// Tags the SwiftUI Workspace `Window` with a deterministic `NSWindow.identifier` and `hidesOnDeactivate = false`.
struct WorkspaceWindowTagAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        TagView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? TagView)?.applyTag()
    }

    private final class TagView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyTag()
            DispatchQueue.main.async { [weak self] in
                self?.applyTag()
            }
        }

        func applyTag() {
            guard let window else { return }
            window.identifier = WorkspaceWindowLifecycleController.workspaceWindowIdentifier
            window.hidesOnDeactivate = false
        }
    }
}
