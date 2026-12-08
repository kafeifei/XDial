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
    private let lifecycleQueue = DispatchQueue(label: "com.kafeifei.xdial.tunnel.lifecycle", qos: .userInitiated)
    private var tunnelGeneration: UInt64 = 0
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
        stateLock.lock()
        tunnelGeneration &+= 1
        let generation = tunnelGeneration
        stateLock.unlock()

        let workingRoot = resolveWorkingDirectory()
        let tempRoot = resolveTempDirectory()
        let baseRoot = resolveBaseDirectory(workingFallback: workingRoot)
        let providerCfg = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration

        let resolved = resolveStartConfiguration(
            options: options,
            providerConfiguration: providerCfg,
            workingRoot: workingRoot
        )

        guard let singBoxJSON = resolved.singBoxJSON, !singBoxJSON.isEmpty else {
            let err = NSError(domain: "com.kafeifei.xdial.tunnel", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "缺少已编译的 sing-box 配置，无法启动隧道"
            ])
            recordError(err.localizedDescription, ifGeneration: generation)
            completionHandler(err)
            return
        }

        // Dispatch onto a dedicated serial lifecycle queue (off NEProvider's internal serial XPC queue)
        // so openTun can call setTunnelNetworkSettings(...) without deadlocking while serializing starts & reloads.
        let completionBox = UnsafeSendableBox(value: completionHandler)
        lifecycleQueue.async { [weak self] in
            guard let self else {
                completionBox.value(NSError(domain: "com.kafeifei.xdial.tunnel", code: 9, userInfo: [
                    NSLocalizedDescriptionKey: "NEPacketTunnelProvider 已释放"
                ]))
                return
            }
            self.startTunnelOffQueue(
                singBoxJSON: singBoxJSON,
                scenarioID: resolved.scenarioID,
                generation: generation,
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
        generation: UInt64,
        baseRoot: URL,
        workingRoot: URL,
        tempRoot: URL,
        completionHandler: (Error?) -> Void
    ) {
        #if canImport(Libbox)
        var platform: ExtensionPlatformInterface?
        var server: LibboxCommandServer?

        do {
            guard isCurrentGeneration(generation) else {
                completionHandler(Self.cancelledStartError())
                return
            }

            // Ensure any leftover runtime from an ungraceful restart is closed before starting a new instance.
            cleanupRuntime()

            guard isCurrentGeneration(generation) else {
                completionHandler(Self.cancelledStartError())
                return
            }

            try FileManager.default.createDirectory(at: baseRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: workingRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

            var listenPort: Int32 = 0
            var portError: NSError?
            let portAllocated = LibboxAvailablePort(29100, &listenPort, &portError) && portError == nil && listenPort > 0
            #if os(macOS)
            guard portAllocated else {
                throw portError ?? NSError(domain: "com.kafeifei.xdial.tunnel", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "无法分配 CommandServer 本地端口"
                ])
            }
            #else
            if !portAllocated {
                listenPort = 0
            }
            #endif
            let secret = LibboxRandomHex(32)?.value ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")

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
            setupOptions.oomMemoryLimit = 0
            #endif

            var setupError: NSError?
            guard LibboxSetup(setupOptions, &setupError), setupError == nil else {
                throw setupError ?? NSError(domain: "com.kafeifei.xdial.tunnel", code: 12, userInfo: [
                    NSLocalizedDescriptionKey: "LibboxSetup 失败"
                ])
            }
            LibboxReloadSetupOptions(setupOptions)

            guard isCurrentGeneration(generation) else {
                completionHandler(Self.cancelledStartError())
                return
            }

            let createdPlatform = ExtensionPlatformInterface(provider: self)
            var serverError: NSError?
            guard let createdServer = LibboxNewCommandServer(self, createdPlatform, &serverError), serverError == nil else {
                createdPlatform.stopMonitoring()
                throw serverError ?? NSError(domain: "com.kafeifei.xdial.tunnel", code: 13, userInfo: [
                    NSLocalizedDescriptionKey: "创建 LibboxCommandServer 失败"
                ])
            }
            platform = createdPlatform
            server = createdServer

            try createdServer.start()
            guard isCurrentGeneration(generation) else {
                Self.closeUnpublishedRuntime(platform: createdPlatform, server: createdServer)
                completionHandler(Self.cancelledStartError())
                return
            }

            let overrideOptions = LibboxOverrideOptions()
            try createdServer.startOrReloadService(singBoxJSON, options: overrideOptions)

            stateLock.lock()
            guard self.tunnelGeneration == generation else {
                stateLock.unlock()
                Self.closeUnpublishedRuntime(platform: createdPlatform, server: createdServer)
                completionHandler(Self.cancelledStartError())
                return
            }
            self.platformInterface = createdPlatform
            self.commandServer = createdServer
            self.commandPort = Int(listenPort)
            self.commandSecret = secret
            self.currentScenarioID = scenarioID
            self.lastError = nil
            stateLock.unlock()

            try? TunnelEnvelopeStore.saveExtensionLocalEnvelope(
                singBoxJSON: singBoxJSON,
                scenarioID: scenarioID,
                in: workingRoot
            )
            completionHandler(nil)
        } catch {
            Self.closeUnpublishedRuntime(platform: platform, server: server)
            if isCurrentGeneration(generation) {
                recordError(error.localizedDescription, ifGeneration: generation)
                cleanupRuntime()
            }
            completionHandler(error)
        }
        #else
        _ = (generation, baseRoot, workingRoot, tempRoot, singBoxJSON, scenarioID)
        let err = NSError(domain: "com.kafeifei.xdial.tunnel", code: 14, userInfo: [
            NSLocalizedDescriptionKey: "TunnelExtension 未链接 Libbox.xcframework"
        ])
        recordError(err.localizedDescription, ifGeneration: generation)
        completionHandler(err)
        #endif
    }

    public override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        stateLock.lock()
        tunnelGeneration &+= 1
        stateLock.unlock()

        let completionBox = UnsafeSendableBox(value: completionHandler)
        lifecycleQueue.async { [weak self] in
            self?.cleanupRuntime()
            if reason == .userInitiated {
                TunnelEnvelopeStore.clearSharedEnvelope()
            }
            completionBox.value()
        }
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
            lifecycleQueue.async { [weak self] in
                guard let self else {
                    completionBox.value?(nil)
                    return
                }
                self.stateLock.lock()
                let generation = self.tunnelGeneration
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
                    guard self.tunnelGeneration == generation else {
                        self.stateLock.unlock()
                        let response = TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: "隧道重载已被取消")
                        completionBox.value?(try? JSONEncoder().encode(response))
                        return
                    }
                    self.currentScenarioID = scenarioID
                    self.lastError = nil
                    self.stateLock.unlock()
                    try? TunnelEnvelopeStore.saveExtensionLocalEnvelope(
                        singBoxJSON: singBoxJSON,
                        scenarioID: scenarioID,
                        in: self.resolveWorkingDirectory()
                    )
                    let response = TunnelReloadResponse(ok: true, scenarioID: scenarioID, error: nil)
                    completionBox.value?(try? JSONEncoder().encode(response))
                } catch {
                    self.recordError(error.localizedDescription, ifGeneration: generation)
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

        case .wake:
            #if canImport(Libbox)
            stateLock.lock()
            let server = commandServer
            stateLock.unlock()
            server?.wakeNow()
            #endif
            completionHandler?(Data("{\"ok\":true}".utf8))
        }
    }

    // MARK: - Helpers

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        stateLock.lock()
        let current = tunnelGeneration
        stateLock.unlock()
        return current == generation
    }

    private static func cancelledStartError() -> NSError {
        NSError(domain: "com.kafeifei.xdial.tunnel", code: 15, userInfo: [
            NSLocalizedDescriptionKey: "隧道启动已被取消"
        ])
    }

    #if canImport(Libbox)
    private static func closeUnpublishedRuntime(
        platform: ExtensionPlatformInterface?,
        server: LibboxCommandServer?
    ) {
        platform?.stopMonitoring()
        try? server?.closeService()
        server?.close()
    }
    #endif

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

    private func recordError(_ message: String, ifGeneration generation: UInt64? = nil) {
        stateLock.lock()
        if let generation, tunnelGeneration != generation {
            stateLock.unlock()
            return
        }
        lastError = message
        stateLock.unlock()
    }

    private func resolveStartConfiguration(
        options: [String: NSObject]?,
        providerConfiguration: [String: Any]?,
        workingRoot: URL
    ) -> (singBoxJSON: String?, scenarioID: String) {
        let explicitScenarioID = (options?[TunnelProviderOptionKey.scenarioID] as? String)
        let providerScenarioID = (providerConfiguration?[TunnelProviderOptionKey.scenarioID] as? String)

        if let explicitJSON = options?[TunnelProviderOptionKey.singBoxJSON] as? String,
           !explicitJSON.isEmpty {
            let scenarioID = explicitScenarioID ?? providerScenarioID ?? ""
            return (explicitJSON, scenarioID)
        }

        #if !os(macOS)
        if let sharedEnvelope = try? TunnelEnvelopeStore.loadSharedEnvelope(),
           !sharedEnvelope.singBoxJSON.isEmpty {
            let scenarioID = explicitScenarioID
                ?? (sharedEnvelope.scenarioID.isEmpty ? nil : sharedEnvelope.scenarioID)
                ?? providerScenarioID
                ?? ""
            return (sharedEnvelope.singBoxJSON, scenarioID)
        }
        #endif

        if let localEnvelope = TunnelEnvelopeStore.loadExtensionLocalEnvelope(in: workingRoot),
           !localEnvelope.singBoxJSON.isEmpty {
            let scenarioID = explicitScenarioID
                ?? (localEnvelope.scenarioID.isEmpty ? nil : localEnvelope.scenarioID)
                ?? providerScenarioID
                ?? ""
            return (localEnvelope.singBoxJSON, scenarioID)
        }

        return (nil, explicitScenarioID ?? providerScenarioID ?? "")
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
}

#if canImport(Libbox)
extension PacketTunnelProvider: LibboxCommandServerHandlerProtocol {
    public func serviceStop() throws {
        stateLock.lock()
        tunnelGeneration &+= 1
        stateLock.unlock()
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.cleanupRuntime()
            self.cancelTunnelWithError(nil)
        }
    }

    public func serviceReload() throws {
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            let workingRoot = self.resolveWorkingDirectory()
            let localEnvelope = TunnelEnvelopeStore.loadExtensionLocalEnvelope(in: workingRoot)
            #if !os(macOS)
            let sharedEnvelope = try? TunnelEnvelopeStore.loadSharedEnvelope()
            let resolvedEnvelope: TunnelStartEnvelope?
            if let localEnvelope, let sharedEnvelope {
                resolvedEnvelope = sharedEnvelope.updatedAt >= localEnvelope.updatedAt ? sharedEnvelope : localEnvelope
            } else {
                resolvedEnvelope = localEnvelope ?? sharedEnvelope
            }
            #else
            let resolvedEnvelope = localEnvelope
            #endif

            self.stateLock.lock()
            let generation = self.tunnelGeneration
            let server = self.commandServer
            self.stateLock.unlock()

            guard let envelope = resolvedEnvelope, !envelope.singBoxJSON.isEmpty else {
                self.recordError("没有可重载的配置快照", ifGeneration: generation)
                return
            }
            guard let server else {
                self.recordError("隧道服务未启动", ifGeneration: generation)
                return
            }
            do {
                try server.startOrReloadService(envelope.singBoxJSON, options: LibboxOverrideOptions())
                self.stateLock.lock()
                if self.tunnelGeneration == generation {
                    if !envelope.scenarioID.isEmpty {
                        self.currentScenarioID = envelope.scenarioID
                    }
                    self.lastError = nil
                }
                self.stateLock.unlock()
            } catch {
                self.recordError(error.localizedDescription, ifGeneration: generation)
            }
        }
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
