import Foundation
import NetworkExtension
#if canImport(Libbox)
import Libbox
#endif

private struct UnsafeSendableBox<T>: @unchecked Sendable {
    let value: T
}

/// Single cross-platform `NEPacketTunnelProvider` shared by macOS System Extension,
/// iOS App Extension, and tvOS App Extension.
public final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let stateLock = NSLock()
    private var platformInterface: ExtensionPlatformInterface?
    private var currentScenarioID: String = ""
    private var commandPort: Int = 0
    private var commandSecret: String = ""
    private var lastError: String?

    #if canImport(Libbox)
    private var commandServer: LibboxCommandServer?
    #endif

    public override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let workingRoot = resolveWorkingDirectory()
        let tempRoot = resolveTempDirectory()
        let baseRoot = resolveBaseDirectory(workingFallback: workingRoot)
        let providerCfg = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration

        // Prefer explicit start options first, then the latest in-tunnel reload snapshot,
        // and finally NETunnelProviderProtocol.providerConfiguration so hot-reloaded scenarios
        // never silently roll back on system reconnect or cold start.
        let singBoxJSON = (options?[TunnelProviderOptionKey.singBoxJSON] as? String)
            ?? loadFallbackConfig(in: workingRoot)
            ?? (providerCfg?[TunnelProviderOptionKey.singBoxJSON] as? String)
        let scenarioID = (options?[TunnelProviderOptionKey.scenarioID] as? String)
            ?? loadFallbackScenarioID(in: workingRoot)
            ?? (providerCfg?[TunnelProviderOptionKey.scenarioID] as? String)
            ?? ""

        guard let singBoxJSON, !singBoxJSON.isEmpty else {
            let err = NSError(domain: "com.kafeifei.xdial.tunnel", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "缺少已编译的 sing-box 配置，无法启动隧道"
            ])
            recordError(err.localizedDescription)
            completionHandler(err)
            return
        }

        // Dispatch off NEProvider's internal serial XPC queue so ExtensionPlatformInterface.openTun
        // can call setTunnelNetworkSettings(...) and wait for its completion without deadlocking.
        let completionBox = UnsafeSendableBox(value: completionHandler)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                completionBox.value(NSError(domain: "com.kafeifei.xdial.tunnel", code: 9, userInfo: [
                    NSLocalizedDescriptionKey: "NEPacketTunnelProvider 已释放"
                ]))
                return
            }
            self.startTunnelOffQueue(
                singBoxJSON: singBoxJSON,
                scenarioID: scenarioID,
                baseRoot: baseRoot,
                workingRoot: workingRoot,
                tempRoot: tempRoot,
                completionHandler: completionBox.value
            )
        }
    }

    private func startTunnelOffQueue(
        singBoxJSON: String,
        scenarioID: String,
        baseRoot: URL,
        workingRoot: URL,
        tempRoot: URL,
        completionHandler: (Error?) -> Void
    ) {
        #if canImport(Libbox)
        do {
            try FileManager.default.createDirectory(at: baseRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: workingRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

            var listenPort: Int32 = 0
            var secret = ""
            #if os(macOS)
            var portError: NSError?
            guard LibboxAvailablePort(29100, &listenPort, &portError), portError == nil else {
                throw portError ?? NSError(domain: "com.kafeifei.xdial.tunnel", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "无法分配 CommandServer 本地端口"
                ])
            }
            secret = LibboxRandomHex(32)?.value ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")
            #endif

            let setupOptions = LibboxSetupOptions()
            setupOptions.basePath = baseRoot.path
            setupOptions.workingPath = workingRoot.path
            setupOptions.tempPath = tempRoot.path
            setupOptions.commandServerListenPort = listenPort
            setupOptions.commandServerSecret = secret
            setupOptions.crashReportSource = "tunnel"
            setupOptions.logMaxLines = 500
            #if !os(macOS)
            setupOptions.oomKillerEnabled = true
            #endif

            var setupError: NSError?
            guard LibboxSetup(setupOptions, &setupError), setupError == nil else {
                throw setupError ?? NSError(domain: "com.kafeifei.xdial.tunnel", code: 12, userInfo: [
                    NSLocalizedDescriptionKey: "LibboxSetup 失败"
                ])
            }

            let platform = ExtensionPlatformInterface(provider: self)
            var serverError: NSError?
            guard let server = LibboxNewCommandServer(self, platform, &serverError), serverError == nil else {
                throw serverError ?? NSError(domain: "com.kafeifei.xdial.tunnel", code: 13, userInfo: [
                    NSLocalizedDescriptionKey: "创建 LibboxCommandServer 失败"
                ])
            }

            try server.start()
            let overrideOptions = LibboxOverrideOptions()
            try server.startOrReloadService(singBoxJSON, options: overrideOptions)

            stateLock.lock()
            self.platformInterface = platform
            self.commandServer = server
            self.commandPort = Int(listenPort)
            self.commandSecret = secret
            self.currentScenarioID = scenarioID
            self.lastError = nil
            stateLock.unlock()

            saveFallbackSnapshot(singBoxJSON: singBoxJSON, scenarioID: scenarioID, in: workingRoot)
            completionHandler(nil)
        } catch {
            recordError(error.localizedDescription)
            cleanupRuntime()
            completionHandler(error)
        }
        #else
        _ = (baseRoot, tempRoot, singBoxJSON, scenarioID)
        let err = NSError(domain: "com.kafeifei.xdial.tunnel", code: 14, userInfo: [
            NSLocalizedDescriptionKey: "TunnelExtension 未链接 Libbox.xcframework"
        ])
        recordError(err.localizedDescription)
        completionHandler(err)
        #endif
    }

    public override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        _ = reason
        cleanupRuntime()
        completionHandler()
    }

    public override func sleep(completionHandler: @escaping () -> Void) {
        #if canImport(Libbox)
        stateLock.lock()
        let server = commandServer
        stateLock.unlock()
        server?.pause()
        #endif
        completionHandler()
    }

    public override func wake() {
        #if canImport(Libbox)
        stateLock.lock()
        let server = commandServer
        stateLock.unlock()
        // Upstream CommandServer.Wake() is Android-only (`if !C.IsAndroid { return }`);
        // WakeNow() unpauses PauseManager and triggers network recovery across Apple platforms.
        server?.wakeNow()
        #endif
    }

    public override func handleAppMessage(
        _ messageData: Data,
        completionHandler: ((Data?) -> Void)?
    ) {
        guard let message = try? TunnelIPCMessage.decode(from: messageData) else {
            completionHandler?(nil)
            return
        }

        switch message {
        case .handshake:
            stateLock.lock()
            let response = TunnelHandshakeResponse(
                commandPort: commandPort,
                commandSecret: commandSecret,
                scenarioID: currentScenarioID,
                lastError: lastError
            )
            stateLock.unlock()
            completionHandler?(try? JSONEncoder().encode(response))

        case .reloadConfig(let singBoxJSON, let scenarioID):
            #if canImport(Libbox)
            let completionBox = UnsafeSendableBox(value: completionHandler)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    completionBox.value?(nil)
                    return
                }
                self.stateLock.lock()
                let server = self.commandServer
                self.stateLock.unlock()
                guard let server else {
                    let response = TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: "隧道服务未启动")
                    completionBox.value?(try? JSONEncoder().encode(response))
                    return
                }
                do {
                    try server.startOrReloadService(singBoxJSON, options: LibboxOverrideOptions())
                    self.stateLock.lock()
                    self.currentScenarioID = scenarioID
                    self.lastError = nil
                    self.stateLock.unlock()
                    self.saveFallbackSnapshot(singBoxJSON: singBoxJSON, scenarioID: scenarioID, in: self.resolveWorkingDirectory())
                    let response = TunnelReloadResponse(ok: true, scenarioID: scenarioID, error: nil)
                    completionBox.value?(try? JSONEncoder().encode(response))
                } catch {
                    self.recordError(error.localizedDescription)
                    let response = TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: error.localizedDescription)
                    completionBox.value?(try? JSONEncoder().encode(response))
                }
            }
            #else
            _ = (singBoxJSON, scenarioID)
            let response = TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: "Libbox 不可用")
            completionHandler?(try? JSONEncoder().encode(response))
            #endif

        case .status:
            stateLock.lock()
            #if canImport(Libbox)
            let isRunning = commandServer != nil
            #else
            let isRunning = false
            #endif
            let response = TunnelStatusResponse(
                scenarioID: currentScenarioID,
                running: isRunning,
                lastError: lastError
            )
            stateLock.unlock()
            completionHandler?(try? JSONEncoder().encode(response))
        }
    }

    // MARK: - Helpers

    private func cleanupRuntime() {
        stateLock.lock()
        let platform = platformInterface
        platformInterface = nil
        #if canImport(Libbox)
        let server = commandServer
        commandServer = nil
        #endif
        commandPort = 0
        commandSecret = ""
        stateLock.unlock()

        platform?.stopMonitoring()
        #if canImport(Libbox)
        try? server?.closeService()
        server?.close()
        #endif
    }

    private func recordError(_ message: String) {
        stateLock.lock()
        lastError = message
        stateLock.unlock()
    }

    private func resolveBaseDirectory(workingFallback: URL) -> URL {
        #if os(macOS)
        return workingFallback
        #else
        return BuildIdentity.sharedRootDirectory
        #endif
    }

    private func resolveWorkingDirectory() -> URL {
        #if os(macOS)
        // Always use the System Extension's own sandboxed container rather than a host user path.
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent(BuildIdentity.tunnelBundleID, isDirectory: true)
            .appendingPathComponent("working", isDirectory: true)
        #else
        return BuildIdentity.workingDirectoryURL
        #endif
    }

    private func resolveTempDirectory() -> URL {
        #if os(macOS)
        return FileManager.default.temporaryDirectory
            .appendingPathComponent(BuildIdentity.tunnelBundleID, isDirectory: true)
        #else
        return BuildIdentity.tempDirectoryURL
        #endif
    }

    private func saveFallbackSnapshot(singBoxJSON: String, scenarioID: String, in workingDir: URL) {
        try? FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)
        let configURL = workingDir.appendingPathComponent("last_sing_box.json")
        let scenarioURL = workingDir.appendingPathComponent("last_scenario_id.txt")
        try? singBoxJSON.data(using: .utf8)?.write(to: configURL, options: .atomic)
        try? scenarioID.data(using: .utf8)?.write(to: scenarioURL, options: .atomic)
    }

    private func loadFallbackConfig(in workingDir: URL) -> String? {
        let configURL = workingDir.appendingPathComponent("last_sing_box.json")
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func loadFallbackScenarioID(in workingDir: URL) -> String? {
        let scenarioURL = workingDir.appendingPathComponent("last_scenario_id.txt")
        guard let data = try? Data(contentsOf: scenarioURL) else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

#if canImport(Libbox)
extension PacketTunnelProvider: LibboxCommandServerHandlerProtocol {
    public func serviceStop() throws {
        cleanupRuntime()
        cancelTunnelWithError(nil)
    }

    public func serviceReload() throws {
        let workingRoot = resolveWorkingDirectory()
        guard let singBoxJSON = loadFallbackConfig(in: workingRoot), !singBoxJSON.isEmpty else {
            throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "没有可重载的配置快照"
            ])
        }
        stateLock.lock()
        let server = commandServer
        stateLock.unlock()
        try server?.startOrReloadService(singBoxJSON, options: LibboxOverrideOptions())
    }

    public func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let status = LibboxSystemProxyStatus()
        status.available = false
        status.enabled = false
        return status
    }

    public func setSystemProxyEnabled(_ enabled: Bool) throws {
        _ = enabled
    }

    public func triggerNativeCrash() throws {
        fatalError("Triggered native crash via LibboxCommandServerHandler")
    }

    public func writeDebugMessage(_ message: String?) {
        _ = message
    }

    public func connectSSHAgent(_ ret0_: UnsafeMutablePointer<Int32>?) throws {
        _ = ret0_
        throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 21, userInfo: [
            NSLocalizedDescriptionKey: "SSH agent bridge is not enabled"
        ])
    }
}
#endif
