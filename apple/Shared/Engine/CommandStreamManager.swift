import Foundation
import Observation
#if canImport(Libbox)
@preconcurrency import Libbox
#endif

private struct SendableRef<T>: @unchecked Sendable {
    let value: T
}

public enum CommandStreamError: Error, LocalizedError, Sendable {
    case notConnected
    case libboxUnavailable
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "尚未连接到隧道运行时控制服务"
        case .libboxUnavailable:
            return "当前构建未链接 Libbox.xcframework"
        case .operationFailed(let detail):
            return detail
        }
    }
}

/// Manages live gRPC streams (`LibboxCommandClient`) for traffic stats, logs, outbound groups,
/// Tailscale peer/login state, and OpenConnect auth challenges.
@MainActor
@Observable
public final class CommandStreamManager {
    public private(set) var traffic = RuntimeTrafficSnapshot()
    public private(set) var groups: [RuntimeGroupSnapshot] = []
    public private(set) var logs: [RuntimeLogEntry] = []
    public private(set) var tailscaleEndpoints: [TailscaleRuntimeSnapshot] = []
    public private(set) var openConnectEndpoints: [OpenConnectRuntimeSnapshot] = []
    public private(set) var isConnected = false
    public private(set) var lastError: String?
    public var onConnected: (@MainActor () -> Void)?
    public var onUnexpectedDisconnect: (@MainActor () -> Void)?
    /// Called with the new list whenever `openConnectEndpoints` changes (status update, teardown).
    public var onOpenConnectEndpointsChanged: (@MainActor ([OpenConnectRuntimeSnapshot]) -> Void)?

    private static let setupLock = NSLock()

    private let maxLogEntries = 500
    private var isManuallyDisconnecting = false
    private var activeConnectionID = UUID()
    private var didReceiveGroupsSnapshot = false
    private var readinessWaiters: [UUID: (expectsGroups: Bool, continuation: CheckedContinuation<Void, Never>)] = [:]

    #if canImport(Libbox)
    private var commandClient: LibboxCommandClient?
    private var clientAdapter: ClientHandlerAdapter?
    private var tailscaleSubscription: LibboxTailscaleStatusSubscription?
    private var tailscaleAdapter: TailscaleHandlerAdapter?
    private var openConnectSubscription: LibboxOpenConnectStatusSubscription?
    private var openConnectAdapter: OpenConnectHandlerAdapter?
    #endif

    public init() {}

    public func connectAndAwaitReadiness(
        handshake: TunnelHandshakeResponse,
        expectsGroups: Bool = false,
        timeout: TimeInterval = 1.2,
        preservingPendingAuthentication: Bool = false
    ) async {
        connect(handshake: handshake, preservingPendingAuthentication: preservingPendingAuthentication)
        #if canImport(Libbox)
        guard commandClient != nil, !isManuallyDisconnecting else {
            return
        }
        if isConnected && (!expectsGroups || didReceiveGroupsSnapshot) {
            return
        }
        let waiterID = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            readinessWaiters[waiterID] = (expectsGroups: expectsGroups, continuation: continuation)
            Task { @MainActor [weak self] in
                if timeout > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                }
                self?.finishReadinessWaiter(id: waiterID)
            }
        }
        #else
        _ = (expectsGroups, timeout)
        #endif
    }

    /// Port 0 means "unix socket at `<base path>/command.sock`" to libbox. Only iOS can use that:
    /// on macOS host and system extension do not share the directory, and on tvOS the base path
    /// (`<group container>/Library/Caches`) makes the socket path longer than `sun_path` allows.
    /// The tunnel extension applies the same rule when it allocates the port.
    nonisolated static var platformAllowsUnixSocketFallback: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    /// Whether a handshake describes a command server this host can attach to.
    nonisolated static func isUsableCommandEndpoint(
        port: Int,
        secret: String,
        allowsUnixSocketFallback: Bool
    ) -> Bool {
        guard !secret.isEmpty else {
            return false
        }
        return allowsUnixSocketFallback ? port >= 0 : port > 0
    }

    /// - Parameter preservingPendingAuthentication: pass `true` when re-attaching to the SAME running
    ///   service (stream dropped, app returned to the foreground). Re-subscribing makes upstream
    ///   resend the current endpoint status including the very same pending challenge (sing-box
    ///   `subscribeEndpointStatus`), so an on-screen auth challenge is kept until the first fresh
    ///   snapshot replaces it. Pass `false` after a start or reload: the service was rebuilt and every
    ///   earlier challenge is void.
    public func connect(handshake: TunnelHandshakeResponse, preservingPendingAuthentication: Bool = false) {
        teardown(preservingPendingAuthentication: preservingPendingAuthentication)
        guard Self.isUsableCommandEndpoint(
            port: handshake.commandPort,
            secret: handshake.commandSecret,
            allowsUnixSocketFallback: Self.platformAllowsUnixSocketFallback
        ) else {
            return
        }
        isManuallyDisconnecting = false
        didReceiveGroupsSnapshot = false
        let connID = UUID()
        activeConnectionID = connID

        #if canImport(Libbox)
        let hostClientWorkingDir = BuildIdentity.workingDirectoryURL
            .appendingPathComponent("host-client", isDirectory: true)
        let hostClientTempDir = BuildIdentity.tempDirectoryURL
            .appendingPathComponent("host-client", isDirectory: true)

        let setupOptions = LibboxSetupOptions()
        setupOptions.basePath = BuildIdentity.sharedRootDirectory.path
        setupOptions.workingPath = hostClientWorkingDir.path
        setupOptions.tempPath = hostClientTempDir.path
        setupOptions.commandServerListenPort = Int32(handshake.commandPort)
        setupOptions.commandServerSecret = handshake.commandSecret
        setupOptions.crashReportSource = "app"
        setupOptions.appVersion = BuildIdentity.appBuildNumber
        setupOptions.appMarketingVersion = BuildIdentity.appMarketingVersion
        setupOptions.logMaxLines = Int(maxLogEntries)

        try? FileManager.default.createDirectory(
            at: hostClientWorkingDir,
            withIntermediateDirectories: true
        )
        try? FileManager.default.createDirectory(
            at: hostClientTempDir,
            withIntermediateDirectories: true
        )

        // Upstream LibboxReloadSetupOptions only updates OOM/Power fields and does NOT update
        // sCommandServerListenPort or sCommandServerSecret; always call LibboxSetup on each
        // handshake so reconnects and crash recoveries authenticate with the new port & secret.
        Self.setupLock.lock()
        var setupErr: NSError?
        _ = LibboxSetup(setupOptions, &setupErr)
        Self.setupLock.unlock()
        if let setupErr {
            lastError = "初始化 Libbox 客户端配置失败：\(setupErr.localizedDescription)"
            return
        }

        let clientOptions = LibboxCommandClientOptions()
        clientOptions.statusInterval = 1_000_000_000
        clientOptions.addCommand(LibboxCommandStatus)
        clientOptions.addCommand(LibboxCommandGroup)
        clientOptions.addCommand(LibboxCommandLog)

        let adapter = ClientHandlerAdapter(owner: self, connectionID: connID)
        guard let client = LibboxNewCommandClient(adapter, clientOptions) else {
            lastError = "无法初始化 LibboxCommandClient"
            return
        }

        self.clientAdapter = adapter
        self.commandClient = client

        let clientBox = SendableRef(value: client)
        Task.detached { [weak self] in
            do {
                try clientBox.value.connect()
                await MainActor.run { [weak self] in
                    guard let self, self.activeConnectionID == connID, !self.isManuallyDisconnecting else {
                        try? clientBox.value.disconnect()
                        return
                    }
                    self.subscribeEndpointStreams(using: clientBox.value, connectionID: connID)
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.handleDisconnected(connectionID: connID, message: error.localizedDescription)
                }
            }
        }
        #else
        _ = handshake
        #endif
    }

    /// Tears the command streams down and clears every runtime snapshot. Use when the tunnel itself
    /// is going away.
    public func disconnect() {
        teardown(preservingPendingAuthentication: false)
    }

    /// Tears the command streams down because the host is going to the background or the stream is
    /// being re-established, while the tunnel keeps running. OpenConnect endpoints that are waiting
    /// for interactive authentication keep their snapshot so the auth sheet (and whatever the user
    /// already typed) survives a trip to an authenticator app.
    public func suspendPreservingPendingAuthentication() {
        teardown(preservingPendingAuthentication: true)
    }

    /// True while at least one retained or live OpenConnect endpoint is waiting for authentication.
    public var hasPendingOpenConnectChallenge: Bool {
        openConnectEndpoints.contains { $0.authChallenge != nil }
    }

    func replaceOpenConnectSnapshotsForTesting(_ snapshots: [OpenConnectRuntimeSnapshot]) {
        setOpenConnectEndpoints(snapshots)
    }

    private func setOpenConnectEndpoints(_ snapshots: [OpenConnectRuntimeSnapshot]) {
        guard openConnectEndpoints != snapshots else {
            return
        }
        openConnectEndpoints = snapshots
        onOpenConnectEndpointsChanged?(snapshots)
    }

    func replaceTailscaleSnapshotsForTesting(_ snapshots: [TailscaleRuntimeSnapshot]) {
        tailscaleEndpoints = snapshots
    }

    func replaceGroupsForTesting(_ snapshots: [RuntimeGroupSnapshot]) {
        groups = snapshots
    }

    /// The two commands that change what a running engine does without a reload.
    enum LiveSwitchCommand: Sendable, Equatable {
        case selectOutbound(groupTag: String, outboundTag: String)
        case setTailscaleExitNode(endpointTag: String, stableID: String)
    }

    /// Test seam: when set, stands in for the engine for `LiveSwitchCommand`s (no command client
    /// needed). Throw from it to simulate the engine refusing.
    @ObservationIgnored var liveSwitchHandlerForTesting: (@MainActor (LiveSwitchCommand) async throws -> Void)?

    private func teardown(preservingPendingAuthentication: Bool) {
        isManuallyDisconnecting = true
        activeConnectionID = UUID()

        #if canImport(Libbox)
        let tsSub = tailscaleSubscription
        let ocSub = openConnectSubscription
        let client = commandClient

        tailscaleSubscription = nil
        tailscaleAdapter = nil
        openConnectSubscription = nil
        openConnectAdapter = nil
        commandClient = nil
        clientAdapter = nil

        if tsSub != nil || ocSub != nil || client != nil {
            let tsBox = SendableRef(value: tsSub)
            let ocBox = SendableRef(value: ocSub)
            let clientBox = SendableRef(value: client)
            Task.detached(priority: .utility) {
                try? tsBox.value?.close()
                try? ocBox.value?.close()
                try? clientBox.value?.disconnect()
            }
        }
        #endif

        isConnected = false
        didReceiveGroupsSnapshot = false
        traffic = RuntimeTrafficSnapshot()
        groups = []
        tailscaleEndpoints = []
        if preservingPendingAuthentication {
            setOpenConnectEndpoints(openConnectEndpoints.filter { $0.authChallenge != nil })
        } else {
            setOpenConnectEndpoints([])
        }
        flushAllReadinessWaiters()
    }

    public func clearLogs() {
        logs = []
    }

    public func selectOutbound(groupTag: String, outboundTag: String) async throws {
        if let liveSwitchHandlerForTesting {
            try await liveSwitchHandlerForTesting(.selectOutbound(groupTag: groupTag, outboundTag: outboundTag))
            return
        }
        #if canImport(Libbox)
        guard let client = commandClient else {
            throw CommandStreamError.notConnected
        }
        let clientBox = SendableRef(value: client)
        try await Task.detached {
            try clientBox.value.selectOutbound(groupTag, outboundTag: outboundTag)
        }.value
        #else
        _ = (groupTag, outboundTag)
        throw CommandStreamError.libboxUnavailable
        #endif
    }

    public func urlTest(outboundTag: String) async throws {
        #if canImport(Libbox)
        guard let client = commandClient else {
            throw CommandStreamError.notConnected
        }
        let clientBox = SendableRef(value: client)
        try await Task.detached {
            try clientBox.value.urlTest(outboundTag)
        }.value
        #else
        _ = outboundTag
        throw CommandStreamError.libboxUnavailable
        #endif
    }

    public func submitOpenConnectAuth(
        endpointTag: String,
        challengeID: String,
        formValues: [String: String]
    ) async throws {
        #if canImport(Libbox)
        guard let client = commandClient else {
            throw CommandStreamError.notConnected
        }
        guard let values = LibboxNewOpenConnectFormValues() else {
            throw CommandStreamError.operationFailed("无法创建 OpenConnect 表单")
        }
        for (key, value) in formValues {
            values.add(key, value: value)
        }
        guard let response = LibboxNewOpenConnectAuthFormResponse(values) else {
            throw CommandStreamError.operationFailed("无法构建 OpenConnect 认证响应")
        }
        let clientBox = SendableRef(value: client)
        let responseBox = SendableRef(value: response)
        try await Task.detached {
            try clientBox.value.submitOpenConnectAuthResponse(endpointTag, challengeID: challengeID, response: responseBox.value)
        }.value
        #else
        _ = (endpointTag, challengeID, formValues)
        throw CommandStreamError.libboxUnavailable
        #endif
    }

    public func submitOpenConnectBrowserAuth(
        endpointTag: String,
        challengeID: String,
        finalURL: String,
        cookies: [(String, String)],
        headers: [(String, String)]
    ) async throws {
        #if canImport(Libbox)
        guard let client = commandClient else {
            throw CommandStreamError.notConnected
        }
        guard let result = LibboxNewOpenConnectBrowserResult(finalURL) else {
            throw CommandStreamError.operationFailed("无法构建浏览器认证结果")
        }
        for (name, value) in cookies {
            result.addCookie(name, value: value)
        }
        for (name, value) in headers {
            result.addHeader(name, value: value)
        }
        guard let response = LibboxNewOpenConnectBrowserAuthResponse(result) else {
            throw CommandStreamError.operationFailed("无法构建 OpenConnect 浏览器认证响应")
        }
        let clientBox = SendableRef(value: client)
        let responseBox = SendableRef(value: response)
        try await Task.detached {
            try clientBox.value.submitOpenConnectAuthResponse(endpointTag, challengeID: challengeID, response: responseBox.value)
        }.value
        #else
        _ = (endpointTag, challengeID, finalURL, cookies, headers)
        throw CommandStreamError.libboxUnavailable
        #endif
    }

    public func cancelOpenConnectAuth(endpointTag: String, challengeID: String) async throws {
        #if canImport(Libbox)
        guard let client = commandClient else {
            throw CommandStreamError.notConnected
        }
        let clientBox = SendableRef(value: client)
        try await Task.detached {
            try clientBox.value.cancelOpenConnectAuthChallenge(endpointTag, challengeID: challengeID)
        }.value
        #else
        _ = (endpointTag, challengeID)
        throw CommandStreamError.libboxUnavailable
        #endif
    }

    public func setTailscaleExitNode(endpointTag: String, stableID: String) async throws {
        if let liveSwitchHandlerForTesting {
            try await liveSwitchHandlerForTesting(.setTailscaleExitNode(endpointTag: endpointTag, stableID: stableID))
            return
        }
        #if canImport(Libbox)
        guard let client = commandClient else {
            throw CommandStreamError.notConnected
        }
        let clientBox = SendableRef(value: client)
        try await Task.detached {
            try clientBox.value.setTailscaleExitNode(endpointTag, stableID: stableID)
        }.value
        #else
        _ = (endpointTag, stableID)
        throw CommandStreamError.libboxUnavailable
        #endif
    }

    public func tailscaleLogout(endpointTag: String) async throws {
        #if canImport(Libbox)
        guard let client = commandClient else {
            throw CommandStreamError.notConnected
        }
        let clientBox = SendableRef(value: client)
        try await Task.detached {
            try clientBox.value.tailscaleLogout(endpointTag)
        }.value
        #else
        _ = endpointTag
        throw CommandStreamError.libboxUnavailable
        #endif
    }

    // MARK: - Internal State Mutators (MainActor)

    fileprivate func handleConnected(connectionID: UUID) {
        guard connectionID == activeConnectionID, !isManuallyDisconnecting else {
            return
        }
        isConnected = true
        lastError = nil
        notifySatisfiedReadinessWaiters()
        onConnected?()
    }

    fileprivate func handleDisconnected(connectionID: UUID, message: String) {
        guard connectionID == activeConnectionID, !isManuallyDisconnecting else {
            return
        }
        activeConnectionID = UUID()
        isConnected = false
        if !message.isEmpty {
            lastError = message
        }
        flushAllReadinessWaiters()
        onUnexpectedDisconnect?()
    }

    fileprivate func appendLogs(_ entries: [RuntimeLogEntry], connectionID: UUID) {
        guard connectionID == activeConnectionID, !entries.isEmpty else { return }
        logs.append(contentsOf: entries)
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    fileprivate func updateTraffic(_ snapshot: RuntimeTrafficSnapshot, connectionID: UUID) {
        guard connectionID == activeConnectionID, traffic != snapshot else { return }
        traffic = snapshot
    }

    fileprivate func updateGroups(_ newGroups: [RuntimeGroupSnapshot], connectionID: UUID) {
        guard connectionID == activeConnectionID else { return }
        didReceiveGroupsSnapshot = true
        if groups != newGroups {
            groups = newGroups
        }
        notifySatisfiedReadinessWaiters()
    }

    private func finishReadinessWaiter(id: UUID) {
        if let entry = readinessWaiters.removeValue(forKey: id) {
            entry.continuation.resume()
        }
    }

    private func notifySatisfiedReadinessWaiters() {
        guard isConnected, !readinessWaiters.isEmpty else { return }
        let readyIDs = readinessWaiters.compactMap { id, entry in
            (!entry.expectsGroups || didReceiveGroupsSnapshot) ? id : nil
        }
        for id in readyIDs {
            finishReadinessWaiter(id: id)
        }
    }

    private func flushAllReadinessWaiters() {
        guard !readinessWaiters.isEmpty else { return }
        let waiters = readinessWaiters
        readinessWaiters.removeAll()
        for (_, entry) in waiters {
            entry.continuation.resume()
        }
    }

    fileprivate func clearLogs(connectionID: UUID) {
        guard connectionID == activeConnectionID, !logs.isEmpty else { return }
        logs = []
    }

    fileprivate func updateTailscale(_ snapshots: [TailscaleRuntimeSnapshot], connectionID: UUID) {
        guard connectionID == activeConnectionID, !isManuallyDisconnecting, tailscaleEndpoints != snapshots else { return }
        tailscaleEndpoints = snapshots
    }

    fileprivate func updateOpenConnect(_ snapshots: [OpenConnectRuntimeSnapshot], connectionID: UUID) {
        guard connectionID == activeConnectionID, !isManuallyDisconnecting else { return }
        setOpenConnectEndpoints(snapshots)
    }

    fileprivate func recordStreamError(_ message: String, connectionID: UUID) {
        guard connectionID == activeConnectionID, !isManuallyDisconnecting else { return }
        if !message.isEmpty {
            lastError = message
        }
    }

    #if canImport(Libbox)
    private func subscribeEndpointStreams(using client: LibboxCommandClient, connectionID: UUID) {
        let tsAdapter = TailscaleHandlerAdapter(owner: self, connectionID: connectionID)
        self.tailscaleAdapter = tsAdapter
        if let tsSub = try? client.subscribeTailscaleStatus(tsAdapter) {
            self.tailscaleSubscription = tsSub
        }

        let ocAdapter = OpenConnectHandlerAdapter(owner: self, connectionID: connectionID)
        self.openConnectAdapter = ocAdapter
        if let ocSub = try? client.subscribeOpenConnectStatus(ocAdapter) {
            self.openConnectSubscription = ocSub
        }
    }
    #endif
}

#if canImport(Libbox)
private func drainStringIterator(_ iterator: (any LibboxStringIteratorProtocol)?) -> [String] {
    guard let iterator else { return [] }
    var values: [String] = []
    while iterator.hasNext() {
        autoreleasepool {
            values.append(iterator.next())
        }
    }
    return values
}

private func mapTailscalePeer(_ peer: LibboxTailscalePeer?) -> TailscalePeerSnapshot? {
    guard let peer else { return nil }
    return TailscalePeerSnapshot(
        stableID: peer.stableID,
        hostName: peer.hostName,
        dnsName: peer.dnsName,
        os: peer.os,
        tailscaleIPs: drainStringIterator(peer.tailscaleIPs()),
        online: peer.online,
        isExitNode: peer.exitNode,
        isExitNodeOption: peer.exitNodeOption,
        active: peer.active,
        rxBytes: peer.rxBytes,
        txBytes: peer.txBytes
    )
}

private final class ClientHandlerAdapter: NSObject, LibboxCommandClientHandlerProtocol, @unchecked Sendable {
    private weak var owner: CommandStreamManager?
    private let connectionID: UUID

    init(owner: CommandStreamManager, connectionID: UUID) {
        self.owner = owner
        self.connectionID = connectionID
    }

    func connected() {
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.handleConnected(connectionID: connID)
        }
    }

    func disconnected(_ message: String?) {
        let msg = message ?? ""
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.handleDisconnected(connectionID: connID, message: msg)
        }
    }

    func setDefaultLogLevel(_ level: Int32) {
        _ = level
    }

    func clearLogs() {
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.clearLogs(connectionID: connID)
        }
    }

    func writeLogs(_ messageList: (any LibboxLogIteratorProtocol)?) {
        guard let messageList else { return }
        var parsed: [RuntimeLogEntry] = []
        while messageList.hasNext() {
            autoreleasepool {
                if let entry = messageList.next() {
                    parsed.append(RuntimeLogEntry(level: entry.level, message: RuntimeLogEntry.strippingColorCodes(entry.message)))
                }
            }
        }
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.appendLogs(parsed, connectionID: connID)
        }
    }

    func writeStatus(_ message: LibboxStatusMessage?) {
        guard let message else { return }
        let snapshot = RuntimeTrafficSnapshot(
            uplinkBytesPerSecond: message.uplink,
            downlinkBytesPerSecond: message.downlink,
            uplinkTotalBytes: message.uplinkTotal,
            downlinkTotalBytes: message.downlinkTotal,
            memoryBytes: message.memory,
            connectionsIn: message.connectionsIn,
            connectionsOut: message.connectionsOut,
            trafficAvailable: message.trafficAvailable
        )
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.updateTraffic(snapshot, connectionID: connID)
        }
    }

    func writeGroups(_ message: (any LibboxOutboundGroupIteratorProtocol)?) {
        guard let message else { return }
        var parsedGroups: [RuntimeGroupSnapshot] = []
        while message.hasNext() {
            autoreleasepool {
                guard let group = message.next() else { return }
                var members: [RuntimeGroupMemberSnapshot] = []
                if let itemIter = group.getItems() {
                    while itemIter.hasNext() {
                        autoreleasepool {
                            if let item = itemIter.next() {
                                members.append(
                                    RuntimeGroupMemberSnapshot(
                                        tag: item.tag,
                                        type: item.type,
                                        urlTestTime: item.urlTestTime,
                                        urlTestDelayMS: item.urlTestDelay
                                    )
                                )
                            }
                        }
                    }
                }
                parsedGroups.append(
                    RuntimeGroupSnapshot(
                        tag: group.tag,
                        type: group.type,
                        selectable: group.selectable,
                        selected: group.selected,
                        members: members
                    )
                )
            }
        }
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.updateGroups(parsedGroups, connectionID: connID)
        }
    }

    func writeOutbounds(_ message: (any LibboxOutboundGroupItemIteratorProtocol)?) {
        _ = message
    }

    func initializeClashMode(_ modeList: (any LibboxStringIteratorProtocol)?, currentMode: String?) {
        _ = (modeList, currentMode)
    }

    func updateClashMode(_ newMode: String?) {
        _ = newMode
    }

    func write(_ events: LibboxConnectionEvents?) {
        _ = events
    }
}

private final class TailscaleHandlerAdapter: NSObject, LibboxTailscaleStatusHandlerProtocol, @unchecked Sendable {
    private weak var owner: CommandStreamManager?
    private let connectionID: UUID

    init(owner: CommandStreamManager, connectionID: UUID) {
        self.owner = owner
        self.connectionID = connectionID
    }

    func onStatusUpdate(_ status: LibboxTailscaleStatusUpdate?) {
        guard let iter = status?.endpoints() else { return }
        var snapshots: [TailscaleRuntimeSnapshot] = []
        while iter.hasNext() {
            autoreleasepool {
                guard let ep = iter.next() else { return }
                var peers: [TailscalePeerSnapshot] = []
                if let groupIter = ep.userGroups() {
                    while groupIter.hasNext() {
                        autoreleasepool {
                            guard let group = groupIter.next(), let peerIter = group.peers() else { return }
                            while peerIter.hasNext() {
                                autoreleasepool {
                                    if let peer = mapTailscalePeer(peerIter.next()) {
                                        peers.append(peer)
                                    }
                                }
                            }
                        }
                    }
                }
                snapshots.append(
                    TailscaleRuntimeSnapshot(
                        endpointTag: ep.endpointTag,
                        backendState: ep.backendState,
                        stateText: ep.stateText,
                        authURL: ep.authURL.isEmpty ? nil : ep.authURL,
                        networkName: ep.networkName.isEmpty ? nil : ep.networkName,
                        magicDNSSuffix: ep.magicDNSSuffix.isEmpty ? nil : ep.magicDNSSuffix,
                        selfPeer: mapTailscalePeer(ep.self_),
                        exitNode: mapTailscalePeer(ep.exitNode),
                        peers: peers
                    )
                )
            }
        }
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.updateTailscale(snapshots, connectionID: connID)
        }
    }

    func onError(_ message: String?) {
        let msg = message ?? ""
        guard !msg.isEmpty else { return }
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.recordStreamError(msg, connectionID: connID)
        }
    }
}

private final class OpenConnectHandlerAdapter: NSObject, LibboxOpenConnectStatusHandlerProtocol, @unchecked Sendable {
    private weak var owner: CommandStreamManager?
    private let connectionID: UUID

    init(owner: CommandStreamManager, connectionID: UUID) {
        self.owner = owner
        self.connectionID = connectionID
    }

    func onStatusUpdate(_ status: LibboxOpenConnectStatusUpdate?) {
        guard let iter = status?.endpoints() else { return }
        var snapshots: [OpenConnectRuntimeSnapshot] = []
        while iter.hasNext() {
            autoreleasepool {
                guard let ep = iter.next() else { return }
                var challengeSnapshot: OpenConnectAuthChallengeSnapshot?
                if let challenge = ep.authChallenge {
                    var fields: [OpenConnectAuthFormFieldSnapshot] = []
                    if let formFields = challenge.form?.fields() {
                        while formFields.hasNext() {
                            autoreleasepool {
                                guard let field = formFields.next() else { return }
                                var choices: [OpenConnectAuthChoiceSnapshot] = []
                                if let optIter = field.options() {
                                    while optIter.hasNext() {
                                        autoreleasepool {
                                            if let opt = optIter.next() {
                                                choices.append(OpenConnectAuthChoiceSnapshot(value: opt.value, label: opt.label))
                                            }
                                        }
                                    }
                                }
                                fields.append(
                                    OpenConnectAuthFormFieldSnapshot(
                                        submissionKey: field.submissionKey,
                                        name: field.name,
                                        label: field.label,
                                        kind: field.kind,
                                        value: field.value,
                                        options: choices
                                    )
                                )
                            }
                        }
                    }
                    var browserSnapshot: OpenConnectBrowserRequestSnapshot?
                    if let browser = challenge.browser {
                        browserSnapshot = OpenConnectBrowserRequestSnapshot(
                            url: browser.url,
                            finalURL: browser.finalURL,
                            cacheID: browser.cacheID,
                            cookieNames: drainStringIterator(browser.cookieNames()),
                            earlyCookieNames: drainStringIterator(browser.earlyCookieNames()),
                            headerNames: drainStringIterator(browser.headerNames()),
                            callbackURLPrefixes: drainStringIterator(browser.callbackURLPrefixes())
                        )
                    }
                    challengeSnapshot = OpenConnectAuthChallengeSnapshot(
                        id: challenge.id_,
                        banner: challenge.banner,
                        message: challenge.message,
                        error: challenge.error.isEmpty ? nil : challenge.error,
                        formFields: fields,
                        browserRequest: browserSnapshot
                    )
                }
                let tunnelInfo = ep.tunnelInfo
                snapshots.append(
                    OpenConnectRuntimeSnapshot(
                        endpointTag: ep.endpointTag,
                        state: ep.state,
                        stateText: ep.stateText,
                        error: ep.error.isEmpty ? nil : ep.error,
                        ipv4: drainStringIterator(tunnelInfo?.iPv4()),
                        ipv6: drainStringIterator(tunnelInfo?.iPv6()),
                        dns: drainStringIterator(tunnelInfo?.dns()),
                        mtu: tunnelInfo?.mtu ?? 0,
                        connectedSince: tunnelInfo?.connectedSince ?? 0,
                        authChallenge: challengeSnapshot
                    )
                )
            }
        }
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.updateOpenConnect(snapshots, connectionID: connID)
        }
    }

    func onError(_ message: String?) {
        let msg = message ?? ""
        guard !msg.isEmpty else { return }
        let connID = connectionID
        Task { @MainActor [weak owner] in
            owner?.recordStreamError(msg, connectionID: connID)
        }
    }
}
#endif
