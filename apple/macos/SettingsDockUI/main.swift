import AppKit
import Foundation

@MainActor
private final class SettingsDockUIDelegate: NSObject, NSApplicationDelegate {
    private let hostPID: pid_t?
    private var dismissalObserver: NSObjectProtocol?
    private var hostWatchTimer: Timer?

    init(hostPID: pid_t?) {
        self.hostPID = hostPID
        super.init()
    }

    /// Uses only the static `SettingsDockIcon` compiled into the bundle asset catalog.
    /// Never mutates `NSApp.applicationIconImage` at runtime so macOS Dock's closing
    /// animation never flashes back to a different `.icns` image.
    func configure(_ application: NSApplication) {
        _ = application.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = notification
        ProcessInfo.processInfo.disableAutomaticTermination(
            "Temporary XDial Dock carrier follows the workspace settings window"
        )
        ProcessInfo.processInfo.disableSuddenTermination()

        dismissalObserver = DistributedNotificationCenter.default().addObserver(
            forName: SettingsDockProxyProtocol.dismissalNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                NSApplication.shared.terminate(nil)
            }
        }

        if let watchedPID = hostPID {
            hostWatchTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                if NSRunningApplication(processIdentifier: watchedPID)?.isTerminated != false {
                    MainActor.assumeIsolated {
                        NSApplication.shared.terminate(nil)
                    }
                }
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        _ = notification
        requestSettingsActivation()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        _ = (sender, flag)
        requestSettingsActivation()
        return true
    }

    private func requestSettingsActivation() {
        DistributedNotificationCenter.default().postNotificationName(
            SettingsDockProxyProtocol.activationNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

private let application = NSApplication.shared
private let delegate = SettingsDockUIDelegate(
    hostPID: SettingsDockProxyProtocol.hostPID(in: CommandLine.arguments)
)
application.delegate = delegate
delegate.configure(application)
application.run()
