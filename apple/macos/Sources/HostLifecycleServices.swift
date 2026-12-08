import AppKit
import Darwin
import Foundation
import ServiceManagement

/// Ensures only one host instance per `BuildIdentity` runs at a time so duplicate launches
/// cannot steal `ControlSocketServer`'s Unix domain socket.
public final class HostSingleInstanceLock: @unchecked Sendable {
    private let lock = NSLock()
    private var lockFD: Int32 = -1
    private var lockedURL: URL?

    public init() {}

    deinit {
        release()
    }

    /// Attempts a non-blocking exclusive `flock(LOCK_EX | LOCK_NB)` on `lockURL`
    /// with `0o700` parent directory and `0o600` lock file permissions, writing the current PID.
    public func tryAcquire(lockURL: URL = BuildIdentity.hostLockFileURL) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if lockFD >= 0 {
            if lockedURL == lockURL {
                return true
            }
            releaseLocked()
        }

        let dirURL = lockURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            _ = Darwin.chmod(dirURL.path, 0o700)
        } catch {
            return false
        }

        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            return false
        }

        var flockResult: Int32
        repeat {
            flockResult = flock(fd, LOCK_EX | LOCK_NB)
        } while flockResult != 0 && errno == EINTR

        guard flockResult == 0 else {
            Darwin.close(fd)
            return false
        }

        _ = Darwin.fchmod(fd, 0o600)
        _ = Darwin.ftruncate(fd, 0)
        _ = Darwin.lseek(fd, 0, SEEK_SET)

        let pidBytes = Array("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
        _ = pidBytes.withUnsafeBytes { rawPtr in
            Darwin.write(fd, rawPtr.baseAddress, rawPtr.count)
        }

        lockFD = fd
        lockedURL = lockURL
        return true
    }

    /// Releases the held `flock` and closes the underlying file descriptor.
    public func release() {
        lock.lock()
        defer { lock.unlock() }
        releaseLocked()
    }

    private func releaseLocked() {
        guard lockFD >= 0 else { return }
        _ = flock(lockFD, LOCK_UN)
        _ = Darwin.close(lockFD)
        lockFD = -1
        lockedURL = nil
    }

    /// Activates any other already-running host instance matching `bundleID` before exiting a duplicate launch.
    @MainActor
    public static func activateExistingInstance(bundleID: String = BuildIdentity.appBundleID) {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        for app in runningApps where app.processIdentifier != currentPID && !app.isTerminated {
            _ = app.activate(options: [.activateAllWindows])
        }
    }
}

/// Manages macOS Login Item registration via `SMAppService.mainApp`.
@MainActor
public enum LaunchAtLoginController {
    public static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static var requiresApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    public static func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        let status = service.status
        if enabled {
            if status != .enabled {
                try service.register()
            }
        } else {
            if status == .enabled || status == .requiresApproval {
                try service.unregister()
            }
        }
    }
}

public enum AppInstallLocationError: LocalizedError, Sendable {
    case codesignVerificationFailed(String)
    case stagingCopyFailed(String)
    case quarantineRemovalFailed(String)
    case replaceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .codesignVerificationFailed(let detail):
            return "应用签名校验失败，已中止迁移：\(detail)"
        case .stagingCopyFailed(let detail):
            return "暂存复制到应用程序目录失败：\(detail)"
        case .quarantineRemovalFailed(let detail):
            return "清除隔离属性失败：\(detail)"
        case .replaceFailed(let detail):
            return "替换目标应用失败：\(detail)"
        }
    }
}

/// Detects App Translocation and non-`/Applications` launches, and relocates the verified bundle when requested by the user.
public enum AppInstallLocationHelper: Sendable {
    private static let cachedMainBundleURL: URL = Bundle.main.bundleURL
    private static let cachedCanonicalMainBundleURL: URL = Bundle.main.bundleURL
        .standardizedFileURL
        .resolvingSymlinksInPath()

    public static func canonicalBundleURL(_ url: URL = Bundle.main.bundleURL) -> URL {
        if url == cachedMainBundleURL {
            return cachedCanonicalMainBundleURL
        }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    public static func isTranslocated(_ url: URL = Bundle.main.bundleURL) -> Bool {
        canonicalBundleURL(url).path.contains("/AppTranslocation/")
    }

    public static func isInApplicationsFolder(_ url: URL = Bundle.main.bundleURL) -> Bool {
        canonicalBundleURL(url).deletingLastPathComponent().path == "/Applications"
    }

    public static var targetInstallURL: URL {
        let appName = BuildIdentity.isDevelopmentIdentity ? "XDial Debug.app" : "XDial.app"
        return URL(fileURLWithPath: "/Applications/\(appName)", isDirectory: true)
    }

    /// Verifies the current bundle signature, stages a copy into `/Applications`, strips `com.apple.quarantine`,
    /// and atomically replaces `targetInstallURL`, returning the installed bundle URL.
    public static func installBundleToApplications() throws -> URL {
        let sourceURL = canonicalBundleURL()
        let targetURL = targetInstallURL
        let canonicalTargetURL = canonicalBundleURL(targetURL)

        if sourceURL != canonicalTargetURL {
            do {
                try runTool("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", sourceURL.path])
            } catch {
                throw AppInstallLocationError.codesignVerificationFailed(error.localizedDescription)
            }

            let applicationsDir = targetURL.deletingLastPathComponent()
            let targetName = targetURL.lastPathComponent
            let stagingURL = applicationsDir.appendingPathComponent(
                ".\(targetName).staging-\(UUID().uuidString)",
                isDirectory: true
            )
            var stagingRemovedOrMoved = false
            defer {
                if !stagingRemovedOrMoved {
                    try? FileManager.default.removeItem(at: stagingURL)
                }
            }

            do {
                try runTool("/usr/bin/ditto", arguments: [sourceURL.path, stagingURL.path])
            } catch {
                throw AppInstallLocationError.stagingCopyFailed(error.localizedDescription)
            }

            do {
                try runTool("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", stagingURL.path])
            } catch {
                throw AppInstallLocationError.quarantineRemovalFailed(error.localizedDescription)
            }

            do {
                if FileManager.default.fileExists(atPath: targetURL.path) {
                    _ = try FileManager.default.replaceItemAt(
                        targetURL,
                        withItemAt: stagingURL,
                        backupItemName: nil,
                        options: .usingNewMetadataOnly
                    )
                } else {
                    try FileManager.default.moveItem(at: stagingURL, to: targetURL)
                }
                stagingRemovedOrMoved = true
            } catch {
                throw AppInstallLocationError.replaceFailed(error.localizedDescription)
            }
        }

        return targetURL
    }

    /// Runs optional pre-launch cleanup (such as stopping the control socket and releasing the single-instance lock),
    /// launches the installed bundle at `targetURL`, awaits its launch completion, and terminates the current process.
    @MainActor
    public static func launchInstalledBundleAndTerminate(
        at targetURL: URL,
        beforeLaunchCleanup: (@MainActor () async -> Void)? = nil
    ) async {
        await beforeLaunchCleanup?()

        let openConfig = NSWorkspace.OpenConfiguration()
        openConfig.createsNewApplicationInstance = true
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            NSWorkspace.shared.openApplication(at: targetURL, configuration: openConfig) { _, _ in
                continuation.resume()
            }
        }

        NSApp?.terminate(nil)
    }

    /// Verifies the current bundle signature, stages a copy into `/Applications`, strips `com.apple.quarantine`,
    /// atomically replaces `targetInstallURL`, opens the relocated bundle, and requests graceful host termination.
    public static func relocateToApplicationsAndRelaunch() throws {
        let targetURL = try installBundleToApplications()
        Task { @MainActor in
            await launchInstalledBundleAndTerminate(at: targetURL)
        }
    }

    private final class LockedDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func set(_ next: Data) {
            lock.lock()
            data = next
            lock.unlock()
        }

        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    private static func runTool(_ executablePath: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        // Drain stdout and stderr concurrently before waiting on exit to avoid >64KB pipe buffer deadlocks.
        let drainGroup = DispatchGroup()
        let stdoutBox = LockedDataBox()
        let stderrBox = LockedDataBox()

        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            drainGroup.leave()
        }

        drainGroup.wait()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errData = stderrBox.get()
            let outData = stdoutBox.get()
            let message = String(data: errData.isEmpty ? outData : errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(
                domain: "com.kafeifei.xdial.install",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: (message?.isEmpty == false ? message! : "\(executablePath) exit \(process.terminationStatus)")
                ]
            )
        }
    }
}

/// Application delegate for the macOS menu-bar host supporting non-blocking async tunnel drain on quit.
@MainActor
public final class MacHostAppDelegate: NSObject, NSApplicationDelegate {
    public var onBeforeTerminate: (@MainActor () async -> Void)?
    private var isDrainingTermination = false
    private var didReplyToTermination = false

    public override init() {
        super.init()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        _ = sender
        return false
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isDrainingTermination {
            return didReplyToTermination ? .terminateNow : .terminateLater
        }
        guard let drain = onBeforeTerminate else {
            return .terminateNow
        }

        isDrainingTermination = true
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.finishTerminationDrain()
        }
        Task { @MainActor [weak self] in
            await drain()
            timeoutTask.cancel()
            self?.finishTerminationDrain()
        }
        return .terminateLater
    }

    private func finishTerminationDrain() {
        guard !didReplyToTermination else { return }
        didReplyToTermination = true
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }
}
