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

/// What macOS currently reports for the main-app login item (`SMAppService.Status` without the framework dependency).
public enum LaunchAtLoginStatus: Sendable, Equatable {
    case notRegistered
    case enabled
    /// Registered, but the user still has to allow it under System Settings → Login Items.
    case requiresApproval
    case notFound
}

/// Manages macOS Login Item registration via `SMAppService.mainApp`.
@MainActor
public enum LaunchAtLoginController {
    /// The live system state; the user can change it in System Settings at any time, so never cache it across activations.
    public static var status: LaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        case .notRegistered:
            return .notRegistered
        @unknown default:
            return .notRegistered
        }
    }

    public static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static var requiresApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    /// Opens System Settings → General → Login Items so the user can approve or review the login item.
    public static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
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
    case identityMismatch(String)
    case downgradeRejected(installed: Int64, candidate: Int64)
    case stagingCopyFailed(String)
    case quarantineRemovalFailed(String)
    case replaceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .codesignVerificationFailed(let detail):
            return "应用签名校验失败，已中止迁移：\(detail)"
        case .identityMismatch(let detail):
            return "目标应用签名或身份不匹配，已中止覆盖：\(detail)"
        case .downgradeRejected(let installed, let candidate):
            return "已安装的应用构建号 (\(installed)) 高于当前版本 (\(candidate))，已阻止降级覆盖"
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

    /// Verifies the current bundle signature, checks downgrade and identity gates against any existing `/Applications`
    /// installation, terminates any outgoing host at `targetInstallURL`, stages a copy, strips `com.apple.quarantine`,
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

            if FileManager.default.fileExists(atPath: targetURL.path) {
                try validateReplacementCompatibility(sourceURL: sourceURL, existingTargetURL: targetURL)
                terminateRunningInstances(at: canonicalTargetURL)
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

    public static func shouldRejectDowngrade(
        installedBuildString: String?,
        candidateBuildString: String?,
        allowOverride: Bool = ProcessInfo.processInfo.environment["XDIAL_ALLOW_DOWNGRADE"] == "1"
    ) -> (installed: Int64, candidate: Int64)? {
        guard !allowOverride,
              let installedRaw = installedBuildString?.trimmingCharacters(in: .whitespacesAndNewlines),
              let candidateRaw = candidateBuildString?.trimmingCharacters(in: .whitespacesAndNewlines),
              let installed = Int64(installedRaw),
              let candidate = Int64(candidateRaw),
              candidate < installed else {
            return nil
        }
        return (installed, candidate)
    }

    private static func validateReplacementCompatibility(sourceURL: URL, existingTargetURL: URL) throws {
        let sourceBundle = Bundle(url: sourceURL)
        let targetBundle = Bundle(url: existingTargetURL)

        let sourceID = sourceBundle?.bundleIdentifier
        let targetID = targetBundle?.bundleIdentifier
        if let sourceID, let targetID, sourceID != targetID {
            throw AppInstallLocationError.identityMismatch("Bundle ID 不一致（当前 \(sourceID)，目标 \(targetID)）")
        }

        let sourceBuild = sourceBundle?.infoDictionary?["CFBundleVersion"] as? String
        let targetBuild = targetBundle?.infoDictionary?["CFBundleVersion"] as? String
        if let rejected = shouldRejectDowngrade(installedBuildString: targetBuild, candidateBuildString: sourceBuild) {
            throw AppInstallLocationError.downgradeRejected(installed: rejected.installed, candidate: rejected.candidate)
        }
    }

    private static func terminateRunningInstances(at canonicalTargetURL: URL) {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let matching = NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != selfPID,
                  let bundleURL = app.bundleURL else {
                return false
            }
            let canonicalAppURL = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
            return canonicalAppURL == canonicalTargetURL
                || canonicalAppURL.path.hasPrefix(canonicalTargetURL.path + "/")
        }
        guard !matching.isEmpty else { return }
        for app in matching {
            _ = app.terminate()
        }
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if matching.allSatisfy({ $0.isTerminated }) {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        for app in matching where !app.isTerminated {
            _ = app.forceTerminate()
        }
    }

    /// Runs optional pre-launch cleanup (such as stopping the control socket and releasing the single-instance lock),
    /// launches the installed bundle at `targetURL` without creating a sticky Dock Recent-Apps tile, awaits its launch,
    /// and terminates the current process.
    @MainActor
    public static func launchInstalledBundleAndTerminate(
        at targetURL: URL,
        beforeLaunchCleanup: (@MainActor () async -> Void)? = nil
    ) async {
        await beforeLaunchCleanup?()

        let openConfig = NSWorkspace.OpenConfiguration()
        ApplicationLaunchPolicy.configure(openConfig)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            NSWorkspace.shared.openApplication(at: targetURL, configuration: openConfig) { _, _ in
                continuation.resume()
            }
        }

        MacHostTerminationPolicy.shared.markExplicitQuitRequested()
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

/// Tracks explicit user/system quit intent so spurious SwiftUI `MenuBarExtra` scene removals
/// never kill the background menu-bar agent.
@MainActor
public final class MacHostTerminationPolicy {
    public static let shared = MacHostTerminationPolicy()

    public private(set) var explicitlyQuitting = false

    private init() {}

    public func markExplicitQuitRequested() {
        explicitlyQuitting = true
    }

    public func resetForTesting() {
        explicitlyQuitting = false
    }

    public var isCurrentAppleEventQuit: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return false
        }
        // kCoreEventClass ('aevt') = 0x61657674, kAEQuitApplication ('quit') = 0x71756974
        return event.eventClass == AEEventClass(0x61657674) && event.eventID == AEEventID(0x71756974)
    }
}

/// Application delegate for the macOS menu-bar host supporting spurious-quit suppression,
/// Finder/Spotlight reopen recovery, and non-modal async teardown on quit.
@MainActor
public final class MacHostAppDelegate: NSObject, NSApplicationDelegate {
    public var onBeforeTerminate: (@MainActor () async -> Void)?
    public var onReopenRequested: (@MainActor () -> Void)?

    private var terminationApproved = false
    private var drainTask: Task<Void, Never>?

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        _ = notification
        _ = NSApp?.setActivationPolicy(.accessory)
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        _ = sender
        return false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        _ = (sender, flag)
        onReopenRequested?()
        return false
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        _ = sender
        if terminationApproved {
            return .terminateNow
        }
        if drainTask != nil {
            return .terminateCancel
        }

        let policy = MacHostTerminationPolicy.shared
        guard policy.explicitlyQuitting || policy.isCurrentAppleEventQuit else {
            // Spurious termination triggered by SwiftUI MenuBarExtra scene removal/rebuild; keep host alive.
            return .terminateCancel
        }

        guard let drain = onBeforeTerminate else {
            terminationApproved = true
            return .terminateNow
        }

        // Use .terminateCancel + normal main-runloop async drain + re-issue terminate(nil)
        // instead of .terminateLater, avoiding AppKit's modal termination runloop stall.
        drainTask = Task { @MainActor [weak self] in
            let timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.completeDrainAndTerminate()
            }
            await drain()
            timeout.cancel()
            self?.completeDrainAndTerminate()
        }
        return .terminateCancel
    }

    private func completeDrainAndTerminate() {
        guard !terminationApproved else { return }
        terminationApproved = true
        drainTask = nil
        NSApplication.shared.terminate(nil)
    }
}
