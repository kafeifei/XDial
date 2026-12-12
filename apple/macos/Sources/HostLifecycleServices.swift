import AppKit
import Darwin
import Foundation
import LightweightCodeRequirements
import Security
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
    case identityMismatch(String)
    case downgradeRejected(installed: Int64, candidate: Int64)
    case stagingCopyFailed(String)
    case quarantineRemovalFailed(String)
    case installBusy
    case previousVersionStillRunning
    case legacyCleanupFailed(String)
    case legacyReplacementFailed
    case replaceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .identityMismatch(let detail):
            return "目标应用签名或身份不匹配，已中止覆盖：\(detail)"
        case .downgradeRejected(let installed, let candidate):
            return "已安装的应用构建号 (\(installed)) 高于当前版本 (\(candidate))，已阻止降级覆盖"
        case .stagingCopyFailed(let detail):
            return "暂存复制到应用程序目录失败：\(detail)"
        case .quarantineRemovalFailed(let detail):
            return "清除隔离属性失败：\(detail)"
        case .installBusy:
            return "无法独占安装目录。请确认没有其他安装正在进行后再试。"
        case .previousVersionStillRunning:
            return "原程序还在运行，未覆盖。请先退出原程序再试。"
        case .legacyCleanupFailed(let operation):
            return "\(operation)失败，未覆盖。旧版和配置仍在，可从「应用程序」重新打开旧版。"
        case .legacyReplacementFailed:
            return "旧版网络服务已停用，但安装未完成。旧版和配置仍在，请从「应用程序」重新打开旧版。"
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

    static func requireRealTarget(_ url: URL) throws {
        guard url.resolvingSymlinksInPath().path == url.path,
              (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else {
            throw AppInstallLocationError.identityMismatch("安装位置是符号链接，请先移走该链接")
        }
    }

    /// Stage and verify the complete replacement before disturbing an installed host.
    public static func installBundleToApplications() throws -> URL {
        let sourceURL = canonicalBundleURL()
        let targetURL = targetInstallURL
        // The installed host may still be running. Serialize competing downloads separately.
        let lock = HostSingleInstanceLock()
        guard lock.tryAcquire(lockURL: BuildIdentity.tempDirectoryURL.appendingPathComponent("install.lock")) else {
            throw AppInstallLocationError.installBusy
        }
        defer { lock.release() }
        try requireRealTarget(targetURL)

        if sourceURL != targetURL {
            let source = try verifiedBundle(at: sourceURL)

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

            let candidate = try verifiedBundle(at: stagingURL)
            guard candidate.hash == source.hash else {
                throw AppInstallLocationError.identityMismatch("暂存的应用与原文件不符")
            }
            let replacing = FileManager.default.fileExists(atPath: targetURL.path)
            if replacing {
                let installed = try verifiedBundle(at: targetURL)
                if let rejected = shouldRejectDowngrade(
                    installedBuildString: installed.build, candidateBuildString: candidate.build
                ) {
                    throw AppInstallLocationError.downgradeRejected(installed: rejected.installed, candidate: rejected.candidate)
                }
                let legacy = try needsLegacyCleanup(version: installed.version, development: BuildIdentity.isDevelopmentIdentity)
                if legacy {
                    try validateLegacyTarget(at: targetURL, installed: installed)
                }
                try terminateRunningInstances(at: targetURL, allowForce: !legacy)
                if legacy {
                    try prepareLegacyReplacement(at: targetURL, installed: installed)
                    // Keep the original in place on any failure, including low disk space.
                    // On success the staging path now holds the old bundle for the defer above.
                    guard (try? verifiedBundle(at: stagingURL).hash) == candidate.hash,
                          (try? verifiedBundle(at: targetURL).hash) == installed.hash,
                          runningInstances(at: targetURL).isEmpty else {
                        throw AppInstallLocationError.legacyReplacementFailed
                    }
                    try swapLegacyBundle(at: targetURL, with: stagingURL)
                    return targetURL
                }
            }

            do {
                if replacing {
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

    private static let releaseTeam = "UVZM439VGU"
    private static let releaseID = "com.kafeifei.xdial.app"

    struct VerifiedBundle {
        let hash: Data
        let build: String
        let version: String
        let proxyID: String?
    }

    /// Read the signed plist afresh. Bundle(url:) caches metadata across replacements at the same path.
    static func verifiedBundle(at url: URL) throws -> VerifiedBundle {
        let executable = url.appendingPathComponent("Contents/MacOS/\(BuildIdentity.tunnelDisplayName)")
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var info: CFDictionary?
        if !BuildIdentity.isDevelopmentIdentity {
            let rule = """
                anchor apple generic and identifier "\(releaseID)" and certificate leaf[subject.OU] = "\(releaseTeam)"
                and certificate 1[field.1.2.840.113635.100.6.2.6] exists
                and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
                """
            guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
                  requirement != nil else {
                throw AppInstallLocationError.identityMismatch("无法验证发布者")
            }
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard executable.resolvingSymlinksInPath().path == executable.path,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any],
              let hash = values[kSecCodeInfoUnique as String] as? Data,
              let plist = values[kSecCodeInfoPList as String] as? [String: Any],
              plist["CFBundleIdentifier"] as? String == BuildIdentity.appBundleID,
              plist["CFBundleExecutable"] as? String == BuildIdentity.tunnelDisplayName,
              let build = plist["CFBundleVersion"] as? String, Int64(build) != nil,
              let version = plist["CFBundleShortVersionString"] as? String else {
            throw AppInstallLocationError.identityMismatch("无法确认应用的签名和版本")
        }
        return VerifiedBundle(hash: hash, build: build, version: version,
                              proxyID: plist["XDialTransparentProxyBundleIdentifier"] as? String)
    }

    static func needsLegacyCleanup(version: String, development: Bool) throws -> Bool {
        guard !development else { return false }
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        if let first = components.first, let major = Int(first), major >= 3 { return false }
        guard components.count == 3, components[0] == "0", components[1] == "9",
              let patch = Int(components[2]), patch >= 0 else {
            throw AppInstallLocationError.identityMismatch("无法确认旧版是否支持升级，原程序仍在")
        }
        return true
    }

    private static func validateLegacyTarget(at url: URL, installed: VerifiedBundle) throws {
        let label = "\(releaseID).daemon"
        let plistURL = url.appendingPathComponent("Contents/Library/LaunchDaemons/\(label).plist")
        let daemon = url.appendingPathComponent("Contents/MacOS/xdial-daemon")
        guard url.path == "/Applications/XDial.app",
              installed.proxyID == "\(releaseID).transparent-proxy",
              daemon.resolvingSymlinksInPath().path == daemon.path,
              FileManager.default.isExecutableFile(atPath: daemon.path),
              plistURL.resolvingSymlinksInPath().path == plistURL.path,
              let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListDecoder().decode(LegacyService.self, from: data),
              plist.Label == label, plist.Program == daemon.path else {
            throw AppInstallLocationError.identityMismatch("无法确认旧版后台服务，原程序仍在")
        }
    }

    private struct LegacyService: Decodable {
        let Label: String
        let Program: String
    }

    /// A missing launchd job is normal on machines where the old helper was never enabled.
    /// All other failures must prevent replacement, including a failed status query.
    static func legacyDaemonLoaded(bundleID: String = "com.kafeifei.xdial.app") throws -> Bool {
        do {
            try runTool("/bin/launchctl", arguments: ["print", "system/\(bundleID).daemon"])
            return true
        } catch let error as NSError where error.domain == "com.kafeifei.xdial.install" && error.code == 113 {
            return false
        }
    }

    enum LegacyAction: String {
        case network = "--remove-owned-network-configurations"
        case daemon = "--prepare-helper-for-replacement"

        var confirmation: String {
            switch self {
            case .network: "XDial network configurations removed successfully."
            case .daemon: "XDial outgoing helper teardown completed."
            }
        }
    }

    static func cleanLegacyServices(daemonLoaded: () throws -> Bool, perform: (LegacyAction) throws -> Void) throws {
        var operation = "检查旧版后台服务"
        do {
            let loaded = try daemonLoaded()
            operation = "停用旧版网络配置"
            try perform(.network)
            operation = "注销旧版后台服务"
            if loaded { try perform(.daemon) }
            guard try !daemonLoaded() else { throw AppInstallLocationError.legacyCleanupFailed(operation) }
        } catch {
            throw AppInstallLocationError.legacyCleanupFailed(operation)
        }
    }

    private static func prepareLegacyReplacement(at url: URL, installed: VerifiedBundle) throws {
        // Pin the old executable at exec time too. A validation before Process.run alone
        // would allow another process to swap in a different executable between the two.
        let requirement = try LaunchCodeRequirement.allOf {
            SigningIdentifier(releaseID)
            TeamIdentifier(releaseTeam)
            ValidationCategory(.developerID)
            CodeDirectoryHash(installed.hash)
        }
        try cleanLegacyServices(daemonLoaded: { try legacyDaemonLoaded() }) { action in
            guard runningInstances(at: url).isEmpty else {
                throw AppInstallLocationError.previousVersionStillRunning
            }
            let output = try runTool(url.appendingPathComponent("Contents/MacOS/XDial").path,
                                     arguments: [action.rawValue], requirement: requirement)
            guard output.split(whereSeparator: \.isNewline).contains(where: { $0 == action.confirmation }) else {
                throw AppInstallLocationError.legacyCleanupFailed("停用旧版服务")
            }
        }
    }

    static func swapLegacyBundle(at target: URL, with staged: URL) throws {
        guard renamex_np(target.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
            throw AppInstallLocationError.legacyReplacementFailed
        }
    }

    private static func runningInstances(at canonicalTargetURL: URL) -> [NSRunningApplication] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != selfPID, !app.isTerminated,
                  let bundleURL = app.bundleURL else {
                return false
            }
            let canonicalAppURL = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
            return canonicalAppURL == canonicalTargetURL
                || canonicalAppURL.path.hasPrefix(canonicalTargetURL.path + "/")
        }
    }

    private static func terminateRunningInstances(at canonicalTargetURL: URL, allowForce: Bool) throws {
        let matching = runningInstances(at: canonicalTargetURL)
        guard !matching.isEmpty else { return }
        for app in matching {
            _ = app.terminate()
        }
        let deadline = Date().addingTimeInterval(allowForce ? 3.0 : 20.0)
        while Date() < deadline && matching.contains(where: { !$0.isTerminated }) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if allowForce {
            for app in matching where !app.isTerminated {
                _ = app.forceTerminate()
            }
            let forceDeadline = Date().addingTimeInterval(3.0)
            while Date() < forceDeadline && matching.contains(where: { !$0.isTerminated }) {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        guard runningInstances(at: canonicalTargetURL).isEmpty else {
            throw AppInstallLocationError.previousVersionStillRunning
        }
    }

    /// The copy outside Applications is only an installer. Never run its host on launch failure.
    @MainActor
    public static func launchInstalledBundleAndTerminate(at targetURL: URL) async {
        let openConfig = NSWorkspace.OpenConfiguration()
        ApplicationLaunchPolicy.configure(openConfig)
        do {
            _ = try await NSWorkspace.shared.openApplication(at: targetURL, configuration: openConfig)
        } catch {
            let alert = NSAlert()
            alert.messageText = "\(BuildIdentity.tunnelDisplayName) 已安装，但未能自动打开"
            alert.informativeText = "请从「应用程序」手动打开。"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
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

    @discardableResult
    private static func runTool(
        _ executablePath: String, arguments: [String], requirement: LaunchCodeRequirement? = nil
    ) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.launchRequirement = requirement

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

        guard process.terminationReason == .exit && process.terminationStatus == 0 else {
            let errData = stderrBox.get()
            let outData = stdoutBox.get()
            let message = String(data: errData.isEmpty ? outData : errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(
                domain: "com.kafeifei.xdial.install",
                code: process.terminationReason == .exit ? Int(process.terminationStatus) : -1,
                userInfo: [
                    NSLocalizedDescriptionKey: (message?.isEmpty == false ? message! : "\(executablePath) exit \(process.terminationStatus)")
                ]
            )
        }
        return String(decoding: stdoutBox.get(), as: UTF8.self)
    }
}

/// Tracks explicit user/system quit intent so spurious SwiftUI `MenuBarExtra` scene removals
/// never kill the background menu-bar agent.
@MainActor
public final class MacHostTerminationPolicy {
    public static let shared = MacHostTerminationPolicy()

    public private(set) var explicitlyQuitting = false
    var installing = false

    private init() {}

    public func markExplicitQuitRequested() {
        explicitlyQuitting = true
    }

    public func resetForTesting() {
        explicitlyQuitting = false
        installing = false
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
        // A normal quit must not strand the outgoing app between teardown and replacement.
        guard !MacHostTerminationPolicy.shared.installing else { return .terminateCancel }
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
