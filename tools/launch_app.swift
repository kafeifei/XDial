import AppKit
import Foundation

private final class LaunchOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var app: NSRunningApplication?
    private var error: Error?

    func record(app: NSRunningApplication?, error: Error?) {
        lock.lock()
        self.app = app
        self.error = error
        lock.unlock()
    }

    func snapshot() -> (NSRunningApplication?, Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (app, error)
    }
}

enum LaunchMacApp {
    static func run() {
        guard CommandLine.arguments.count == 2 else {
            fputs("usage: launch_app /path/to/Application.app\n", stderr)
            exit(2)
        }

        let appURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let config = NSWorkspace.OpenConfiguration()
        config.addsToRecentItems = false
        config.activates = false
        config.createsNewApplicationInstance = true

        let sema = DispatchSemaphore(value: 0)
        let box = LaunchOutcomeBox()
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, err in
            box.record(app: app, error: err)
            sema.signal()
        }

        guard sema.wait(timeout: .now() + 30) == .success else {
            fputs("error: timed out launching \(appURL.path)\n", stderr)
            exit(1)
        }

        let (app, err) = box.snapshot()
        if let err {
            fputs("error: failed to launch \(appURL.path): \(err.localizedDescription)\n", stderr)
            exit(1)
        }
        guard app != nil else {
            fputs("error: NSWorkspace returned nil running application for \(appURL.path)\n", stderr)
            exit(1)
        }
    }
}

LaunchMacApp.run()
