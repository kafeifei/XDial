import Foundation
@preconcurrency import NetworkExtension
#if canImport(Libbox)
@preconcurrency import Libbox
#endif

private struct UnsafeSendableBox<T>: @unchecked Sendable {
    let value: T
}

/// Single cross-platform `NEPacketTunnelProvider` shared by macOS System Extension,
/// iOS App Extension, and tvOS App Extension.
public final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private static let lifecycleQueue = DispatchQueue(label: "com.kafeifei.xdial.tunnel.lifecycle", qos: .userInitiated)
    private static let activeProviderLock = NSLock()
    nonisolated(unsafe) private static weak var activeProvider: PacketTunnelProvider?

    private let stateLock = NSLock()
    private var tunnelGeneration: UInt64 = 0
    private var platformInterface: ExtensionPlatformInterface?
    private var currentScenarioID: String = ""
    private var currentRuntimeFingerprint: String?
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
            // A start the host is not part of, with nothing valid to run. When the host withdrew its
            // snapshots (the saved configuration stopped compiling) say exactly that.
            let err = NSError(domain: "com.kafeifei.xdial.tunnel", code: resolved.withdrawal == nil ? 10 : 14, userInfo: [
                NSLocalizedDescriptionKey: resolved.withdrawal?.startErrorMessage
                    ?? "缺少已编译的 sing-box 配置，无法启动隧道"
            ])
            recordError(err.localizedDescription, ifGeneration: generation)
            completionHandler(err)
            return
        }

        // Dispatch onto a dedicated serial lifecycle queue (off NEProvider's internal serial XPC queue)
        // so openTun can call setTunnelNetworkSettings(...) without deadlocking while serializing starts & reloads.
        let completionBox = UnsafeSendableBox(value: completionHandler)
        Self.lifecycleQueue.async { [weak self] in
            guard let self else {
                completionBox.value(NSError(domain: "com.kafeifei.xdial.tunnel", code: 9, userInfo: [
                    NSLocalizedDescriptionKey: "NEPacketTunnelProvider 已释放"
                ]))
                return
            }
            self.startTunnelOffQueue(
                singBoxJSON: singBoxJSON,
                scenarioID: resolved.scenarioID,
                runtimeFingerprint: resolved.runtimeFingerprint,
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
        runtimeFingerprint: String?,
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

            if let oldProvider = Self.swapActiveProvider(with: self), oldProvider !== self {
                oldProvider.invalidateGenerationForReplacement()
                oldProvider.cleanupRuntime()
            }

            // Ensure any leftover runtime from an ungraceful restart is closed before starting a new instance.
            cleanupRuntime(clearActiveRegistration: false)

            guard isCurrentGeneration(generation) else {
                Self.clearActiveProviderIfCurrent(self)
                completionHandler(Self.cancelledStartError())
                return
            }

            try FileManager.default.createDirectory(at: baseRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: workingRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

            var listenPort: Int32 = 0
            var portError: NSError?
            let portAllocated = LibboxAvailablePort(29100, &listenPort, &portError) && portError == nil && listenPort > 0
            #if os(macOS) || os(tvOS)
            // The command channel must be a loopback TCP port here. Port 0 would make libbox fall
            // back to a unix socket at `<base path>/command.sock`:
            // - macOS: host and system extension do not share that directory;
            // - tvOS: the base path is `<group container>/Library/Caches`, which puts the socket
            //   path (about 111 bytes) past the 104-byte `sun_path` limit, so the fallback could only
            //   fail later with an obscure bind error. Upstream uses TCP only on tvOS as well.
            guard portAllocated else {
                let detail = portError?.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var message = "无法为命令通道分配本机环回端口（127.0.0.1，自 29100 起）"
                if !detail.isEmpty {
                    message += "：\(detail)"
                }
                #if os(tvOS)
                message += "。tvOS 上命令通道只能使用环回端口，请重启 Apple TV 后重试"
                #endif
                throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: message
                ])
            }
            #else
            // iOS: fall back to the unix socket in the shared app group container (short path).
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
            setupOptions.appVersion = BuildIdentity.appBuildNumber
            setupOptions.appMarketingVersion = BuildIdentity.appMarketingVersion
            #if os(macOS)
            setupOptions.logMaxLines = 500
            #else
            setupOptions.logMaxLines = 100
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
                Self.clearActiveProviderIfCurrent(self)
                completionHandler(Self.cancelledStartError())
                return
            }

            let createdPlatform = ExtensionPlatformInterface(provider: self)
            createdPlatform.onUnderlayAddressChanged = { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let activeServer = self.commandServer
                self.stateLock.unlock()
                activeServer?.resetNetwork()
            }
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
                Self.clearActiveProviderIfCurrent(self)
                completionHandler(Self.cancelledStartError())
                return
            }

            let overrideOptions = LibboxOverrideOptions()
            do {
                defer { scrubPlaintextConfigurationFile(baseRoot: baseRoot) }
                try createdServer.startOrReloadService(singBoxJSON, options: overrideOptions)
            }

            stateLock.lock()
            guard self.tunnelGeneration == generation else {
                stateLock.unlock()
                Self.closeUnpublishedRuntime(platform: createdPlatform, server: createdServer)
                Self.clearActiveProviderIfCurrent(self)
                completionHandler(Self.cancelledStartError())
                return
            }
            self.platformInterface = createdPlatform
            self.commandServer = createdServer
            self.commandPort = Int(listenPort)
            self.commandSecret = secret
            self.currentScenarioID = scenarioID
            self.currentRuntimeFingerprint = runtimeFingerprint
            self.lastError = nil
            stateLock.unlock()

            try? TunnelEnvelopeStore.saveExtensionLocalEnvelope(
                singBoxJSON: singBoxJSON,
                scenarioID: scenarioID,
                runtimeFingerprint: runtimeFingerprint,
                in: workingRoot
            )
            completionHandler(nil)
        } catch {
            scrubPlaintextConfigurationFile(baseRoot: baseRoot)
            Self.closeUnpublishedRuntime(platform: platform, server: server)
            if isCurrentGeneration(generation) {
                recordError(error.localizedDescription, ifGeneration: generation)
                cleanupRuntime()
            }
            completionHandler(error)
        }
        #else
        _ = (generation, baseRoot, workingRoot, tempRoot, singBoxJSON, scenarioID, runtimeFingerprint)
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
        _ = reason
        stateLock.lock()
        tunnelGeneration &+= 1
        stateLock.unlock()

        let completionBox = UnsafeSendableBox(value: completionHandler)
        Self.lifecycleQueue.async { [weak self] in
            self?.cleanupRuntime()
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
                runtimeFingerprint: currentRuntimeFingerprint,
                lastError: lastError
            )
            stateLock.unlock()
            completionHandler?(try? JSONEncoder().encode(response))

        case .reloadConfig(let singBoxJSON, let scenarioID, let runtimeFingerprint):
            #if canImport(Libbox)
            let completionBox = UnsafeSendableBox(value: completionHandler)
            Self.lifecycleQueue.async { [weak self] in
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
                let workingRoot = self.resolveWorkingDirectory()
                let baseRoot = self.resolveBaseDirectory(workingFallback: workingRoot)
                let previousEnvelope = TunnelEnvelopeStore.loadExtensionLocalEnvelope(in: workingRoot)
                do {
                    do {
                        defer { self.scrubPlaintextConfigurationFile(baseRoot: baseRoot) }
                        try server.startOrReloadService(singBoxJSON, options: LibboxOverrideOptions())
                    }
                    self.stateLock.lock()
                    guard self.tunnelGeneration == generation else {
                        self.stateLock.unlock()
                        let response = TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: "隧道重载已被取消")
                        completionBox.value?(try? JSONEncoder().encode(response))
                        return
                    }
                    self.currentScenarioID = scenarioID
                    self.currentRuntimeFingerprint = runtimeFingerprint
                    self.lastError = nil
                    self.stateLock.unlock()
                    try? TunnelEnvelopeStore.saveExtensionLocalEnvelope(
                        singBoxJSON: singBoxJSON,
                        scenarioID: scenarioID,
                        runtimeFingerprint: runtimeFingerprint,
                        in: workingRoot
                    )
                    let response = TunnelReloadResponse(ok: true, scenarioID: scenarioID, error: nil)
                    completionBox.value?(try? JSONEncoder().encode(response))
                } catch {
                    self.scrubPlaintextConfigurationFile(baseRoot: baseRoot)
                    self.recordError(error.localizedDescription, ifGeneration: generation)
                    var rolledBack = false
                    if let previousEnvelope, !previousEnvelope.singBoxJSON.isEmpty, self.isCurrentGeneration(generation) {
                        do {
                            defer { self.scrubPlaintextConfigurationFile(baseRoot: baseRoot) }
                            try server.startOrReloadService(previousEnvelope.singBoxJSON, options: LibboxOverrideOptions())
                            rolledBack = true
                        } catch {
                            rolledBack = false
                        }
                    }
                    if !rolledBack && self.isCurrentGeneration(generation) {
                        self.cleanupRuntime()
                        self.cancelTunnelWithError(error)
                    }
                    let response = TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: error.localizedDescription)
                    completionBox.value?(try? JSONEncoder().encode(response))
                }
            }
            #else
            _ = (singBoxJSON, scenarioID, runtimeFingerprint)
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

        case .updateEnvelope(let singBoxJSON, let scenarioID, let runtimeFingerprint):
            // Hot switches (selector outbound / Tailscale exit node) already took effect through the
            // command server; this only brings the handshake fingerprint and the sealed cold-start
            // snapshot in line with what is running. Serialized with starts and reloads.
            let completionBox = UnsafeSendableBox(value: completionHandler)
            Self.lifecycleQueue.async { [weak self] in
                guard let self else {
                    completionBox.value?(nil)
                    return
                }
                let response = self.applyEnvelopeUpdate(
                    singBoxJSON: singBoxJSON,
                    scenarioID: scenarioID,
                    runtimeFingerprint: runtimeFingerprint
                )
                completionBox.value?(try? JSONEncoder().encode(response))
            }
        }
    }

    private func applyEnvelopeUpdate(
        singBoxJSON: String,
        scenarioID: String,
        runtimeFingerprint: String?
    ) -> TunnelReloadResponse {
        stateLock.lock()
        let generation = tunnelGeneration
        let runningScenarioID = currentScenarioID
        #if canImport(Libbox)
        let isRunning = commandServer != nil
        #else
        let isRunning = false
        #endif
        stateLock.unlock()

        guard isRunning else {
            return TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: "隧道服务未启动")
        }
        guard !singBoxJSON.isEmpty else {
            return TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: "配置信封内容为空")
        }
        // A snapshot for another scenario would make the next cold start silently switch scenarios.
        guard runningScenarioID.isEmpty || runningScenarioID == scenarioID else {
            return TunnelReloadResponse(
                ok: false,
                scenarioID: runningScenarioID,
                error: "运行中的场景（\(runningScenarioID)）与待同步的配置信封（\(scenarioID)）不一致"
            )
        }

        do {
            try TunnelEnvelopeStore.saveExtensionLocalEnvelope(
                singBoxJSON: singBoxJSON,
                scenarioID: scenarioID,
                runtimeFingerprint: runtimeFingerprint,
                in: resolveWorkingDirectory()
            )
        } catch {
            return TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: error.localizedDescription)
        }

        stateLock.lock()
        guard tunnelGeneration == generation else {
            stateLock.unlock()
            return TunnelReloadResponse(ok: false, scenarioID: scenarioID, error: "隧道已重启，配置信封同步已取消")
        }
        currentScenarioID = scenarioID
        currentRuntimeFingerprint = runtimeFingerprint
        stateLock.unlock()
        return TunnelReloadResponse(ok: true, scenarioID: scenarioID, error: nil)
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

    private static func swapActiveProvider(with next: PacketTunnelProvider?) -> PacketTunnelProvider? {
        activeProviderLock.lock()
        defer { activeProviderLock.unlock() }
        let previous = activeProvider
        activeProvider = next
        return previous
    }

    private static func clearActiveProviderIfCurrent(_ candidate: PacketTunnelProvider) {
        activeProviderLock.lock()
        if activeProvider === candidate {
            activeProvider = nil
        }
        activeProviderLock.unlock()
    }

    private func invalidateGenerationForReplacement() {
        stateLock.lock()
        tunnelGeneration &+= 1
        stateLock.unlock()
    }

    private func scrubPlaintextConfigurationFile(baseRoot: URL? = nil) {
        let working = resolveWorkingDirectory()
        let resolvedBase = baseRoot ?? resolveBaseDirectory(workingFallback: working)
        try? FileManager.default.removeItem(at: resolvedBase.appendingPathComponent("configuration.json", isDirectory: false))
        if resolvedBase.standardizedFileURL != working.standardizedFileURL {
            try? FileManager.default.removeItem(at: working.appendingPathComponent("configuration.json", isDirectory: false))
        }
    }

    private func cleanupRuntime(clearActiveRegistration: Bool = true) {
        if clearActiveRegistration {
            Self.clearActiveProviderIfCurrent(self)
        }
        stateLock.lock()
        let platform = platformInterface
        platformInterface = nil
        #if canImport(Libbox)
        let server = commandServer
        commandServer = nil
        #endif
        commandPort = 0
        commandSecret = ""
        currentRuntimeFingerprint = nil
        stateLock.unlock()

        platform?.stopMonitoring()
        #if canImport(Libbox)
        try? server?.closeService()
        server?.close()
        #endif
        scrubPlaintextConfigurationFile()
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
    ) -> (
        singBoxJSON: String?,
        scenarioID: String,
        runtimeFingerprint: String?,
        withdrawal: TunnelStartSnapshotWithdrawal?
    ) {
        let explicitScenarioID = (options?[TunnelProviderOptionKey.scenarioID] as? String)
        let explicitFingerprint = (options?[TunnelProviderOptionKey.runtimeFingerprint] as? String)
        let providerScenarioID = (providerConfiguration?[TunnelProviderOptionKey.scenarioID] as? String)

        if let explicitJSON = options?[TunnelProviderOptionKey.singBoxJSON] as? String,
           !explicitJSON.isEmpty {
            let scenarioID = explicitScenarioID ?? providerScenarioID ?? ""
            return (explicitJSON, scenarioID, explicitFingerprint, nil)
        }

        // Not started by the host app (Settings toggle, on-demand, reboot): run the newest snapshot,
        // unless the host has withdrawn its snapshots since.
        #if os(macOS)
        // The system extension only has its own sealed copy. The host cannot reach into this
        // container while the extension is not running, so a withdrawal cannot be signalled here:
        // accepted limitation, the copy of the last configuration that ran is what starts.
        let sharedFileURL: URL? = nil
        #else
        let sharedFileURL: URL? = BuildIdentity.sharedTunnelEnvelopeFileURL
        #endif
        switch TunnelEnvelopeStore.coldStartSnapshot(extensionWorkingDirectory: workingRoot, sharedFileURL: sharedFileURL) {
        case .envelope(let chosenEnvelope):
            let scenarioID = explicitScenarioID
                ?? (chosenEnvelope.scenarioID.isEmpty ? nil : chosenEnvelope.scenarioID)
                ?? providerScenarioID
                ?? ""
            return (chosenEnvelope.singBoxJSON, scenarioID, chosenEnvelope.runtimeFingerprint, nil)
        case .withdrawn(let withdrawal):
            return (nil, explicitScenarioID ?? providerScenarioID ?? "", explicitFingerprint, withdrawal)
        case .unavailable:
            return (nil, explicitScenarioID ?? providerScenarioID ?? "", explicitFingerprint, nil)
        }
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
        Self.lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.cleanupRuntime()
            self.cancelTunnelWithError(nil)
        }
    }

    public func serviceReload() throws {
        Self.lifecycleQueue.async { [weak self] in
            guard let self else { return }
            let workingRoot = self.resolveWorkingDirectory()
            let baseRoot = self.resolveBaseDirectory(workingFallback: workingRoot)
            let localEnvelope = TunnelEnvelopeStore.loadExtensionLocalEnvelope(in: workingRoot)
            let previousEnvelope = localEnvelope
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
                do {
                    defer { self.scrubPlaintextConfigurationFile(baseRoot: baseRoot) }
                    try server.startOrReloadService(envelope.singBoxJSON, options: LibboxOverrideOptions())
                }
                self.stateLock.lock()
                if self.tunnelGeneration == generation {
                    if !envelope.scenarioID.isEmpty {
                        self.currentScenarioID = envelope.scenarioID
                    }
                    self.currentRuntimeFingerprint = envelope.runtimeFingerprint
                    self.lastError = nil
                }
                self.stateLock.unlock()
                try? TunnelEnvelopeStore.saveExtensionLocalEnvelope(
                    singBoxJSON: envelope.singBoxJSON,
                    scenarioID: envelope.scenarioID,
                    runtimeFingerprint: envelope.runtimeFingerprint,
                    in: workingRoot
                )
            } catch {
                self.scrubPlaintextConfigurationFile(baseRoot: baseRoot)
                self.recordError(error.localizedDescription, ifGeneration: generation)
                var rolledBack = false
                if let previousEnvelope,
                   !previousEnvelope.singBoxJSON.isEmpty,
                   self.isCurrentGeneration(generation) {
                    do {
                        defer { self.scrubPlaintextConfigurationFile(baseRoot: baseRoot) }
                        try server.startOrReloadService(previousEnvelope.singBoxJSON, options: LibboxOverrideOptions())
                        rolledBack = true
                    } catch {
                        rolledBack = false
                    }
                }
                if !rolledBack && self.isCurrentGeneration(generation) {
                    self.cleanupRuntime()
                    self.cancelTunnelWithError(error)
                }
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
