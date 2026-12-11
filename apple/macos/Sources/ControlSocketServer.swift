import Darwin
import Foundation
import Observation

public enum ControlSocketError: Error, LocalizedError, Sendable {
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(Int32, String)
    case listenFailed(Int32)
    case chmodFailed(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "控制 Socket 路径过长（超过 Unix Socket 长度限制）：\(path)"
        case .socketCreationFailed(let code):
            return "创建控制 Socket 失败（\(Self.describe(errno: code))）"
        case .bindFailed(let code, let path):
            return "绑定控制 Socket 失败 \(path)（\(Self.describe(errno: code))）"
        case .listenFailed(let code):
            return "监听控制 Socket 失败（\(Self.describe(errno: code))）"
        case .chmodFailed(let code, let path):
            return "设置控制 Socket 权限失败 \(path)（\(Self.describe(errno: code))）"
        }
    }

    /// The system's own words for an errno next to the number, e.g. "errno=13：Permission denied".
    private static func describe(errno code: Int32) -> String {
        guard let text = strerror(code) else {
            return "errno=\(code)"
        }
        return "errno=\(code)：\(String(cString: text))"
    }
}

public struct ControlSocketErrorPayload: Codable, Sendable, Equatable {
    public var code: String
    public var message: String
    public var hint: String

    public init(code: String, message: String, hint: String = "") {
        self.code = code
        self.message = message
        self.hint = hint
    }
}

public struct ControlSocketResponse: Encodable, Sendable {
    public var ok: Bool
    public var data: AnyCodableValue?
    public var error: ControlSocketErrorPayload?

    public init(ok: Bool, data: AnyCodableValue? = nil, error: ControlSocketErrorPayload? = nil) {
        self.ok = ok
        self.data = data
        self.error = error
    }

    public static func success(_ data: AnyCodableValue) -> ControlSocketResponse {
        ControlSocketResponse(ok: true, data: data, error: nil)
    }

    public static func failure(code: String, message: String, hint: String = "") -> ControlSocketResponse {
        ControlSocketResponse(
            ok: false,
            data: nil,
            error: ControlSocketErrorPayload(code: code, message: message, hint: hint)
        )
    }
}

private struct ControlSocketRequest: Decodable {
    var method: String
    var params: [String: AnyCodableValue]?
}

@MainActor
public protocol SystemExtensionStatusProviding: AnyObject {
    var statusSummaryForDoctor: String { get }
    var isExtensionReadyForDoctor: Bool { get }
    func refreshStatusForDoctor() async
}

public extension SystemExtensionStatusProviding {
    var isExtensionReadyForDoctor: Bool { true }
    func refreshStatusForDoctor() async {}
}

/// Local Unix-domain JSON-Lines control server for `cmd/xdial` and local automation.
/// Enforces `0700` directory permissions, `0600` socket permissions, and `LOCAL_PEERCRED` UID matching.
public final class ControlSocketServer: @unchecked Sendable {
    public let socketURL: URL

    private let store: AppStore
    private let extensionStatusProvider: (any SystemExtensionStatusProviding)?
    private let stateQueue = DispatchQueue(label: "com.kafeifei.xdial.control-socket.state")
    private let acceptQueue = DispatchQueue(label: "com.kafeifei.xdial.control-socket.accept")
    private let clientQueue = DispatchQueue(
        label: "com.kafeifei.xdial.control-socket.client",
        attributes: .concurrent
    )

    private static let maxConcurrentClients = 16
    private static let readLineDeadlineNanoseconds: UInt64 = 10_000_000_000
    /// Upper bound for one request line. `library_import` carries a whole library document,
    /// so this must stay in sync with `maxControlReqBytes` in `cmd/xdial/control.go`.
    private static let maxRequestBytes = 8 * 1024 * 1024

    private var listenFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var isRunning = false
    private var activeClientFDs: Set<Int32> = []

    public init(
        socketURL: URL = BuildIdentity.controlSocketURL,
        store: AppStore,
        extensionStatusProvider: (any SystemExtensionStatusProviding)? = nil
    ) {
        self.socketURL = socketURL
        self.store = store
        self.extensionStatusProvider = extensionStatusProvider
    }

    deinit {
        stop()
    }

    public var running: Bool {
        stateQueue.sync { isRunning }
    }

    public func start() throws {
        try stateQueue.sync {
            if isRunning {
                return
            }

            let dirURL = socketURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            if Darwin.chmod(dirURL.path, 0o700) != 0 {
                throw ControlSocketError.chmodFailed(errno, dirURL.path)
            }

            let path = socketURL.path
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(path.utf8CString)
            guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
                throw ControlSocketError.socketPathTooLong(path)
            }

            Darwin.unlink(path)

            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw ControlSocketError.socketCreationFailed(errno)
            }

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
                for (index, byte) in pathBytes.enumerated() {
                    rawPtr.storeBytes(of: byte, toByteOffset: index, as: CChar.self)
                }
            }
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    Darwin.bind(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                let err = errno
                Darwin.close(fd)
                throw ControlSocketError.bindFailed(err, path)
            }

            guard Darwin.chmod(path, 0o600) == 0 else {
                let err = errno
                Darwin.close(fd)
                Darwin.unlink(path)
                throw ControlSocketError.chmodFailed(err, path)
            }

            guard Darwin.listen(fd, 16) == 0 else {
                let err = errno
                Darwin.close(fd)
                Darwin.unlink(path)
                throw ControlSocketError.listenFailed(err)
            }

            let currentFlags = Darwin.fcntl(fd, F_GETFL, 0)
            if currentFlags >= 0 {
                _ = Darwin.fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK)
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
            source.setEventHandler { [weak self] in
                self?.acceptPendingConnections(listenFD: fd)
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }

            self.listenFD = fd
            self.readSource = source
            self.isRunning = true
            source.resume()
        }
    }

    public func stop() {
        let fdsToShutdown: [Int32] = stateQueue.sync {
            guard isRunning else { return [] }
            isRunning = false
            readSource?.cancel()
            readSource = nil
            listenFD = -1
            Darwin.unlink(socketURL.path)
            return Array(activeClientFDs)
        }
        for fd in fdsToShutdown {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    // MARK: - Socket Accept & Peer Authentication

    private func acceptPendingConnections(listenFD: Int32) {
        while true {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    Darwin.accept(listenFD, sockaddrPtr, &length)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    break
                }
                break
            }

            let clientFlags = Darwin.fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 && (clientFlags & O_NONBLOCK) != 0 {
                _ = Darwin.fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            guard verifyPeerUID(clientFD: clientFD) else {
                Darwin.close(clientFD)
                continue
            }

            let admitted: Bool = stateQueue.sync {
                guard isRunning, activeClientFDs.count < Self.maxConcurrentClients else {
                    return false
                }
                activeClientFDs.insert(clientFD)
                return true
            }
            guard admitted else {
                Darwin.close(clientFD)
                continue
            }

            clientQueue.async { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.serveClient(clientFD: clientFD)
            }
        }
    }

    private func verifyPeerUID(clientFD: Int32) -> Bool {
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        let rc = Darwin.getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen)
        guard rc == 0, cred.cr_version == XUCRED_VERSION else {
            return false
        }
        return cred.cr_uid == Darwin.getuid()
    }

    private func serveClient(clientFD: Int32) {
        defer {
            stateQueue.sync {
                _ = activeClientFDs.remove(clientFD)
            }
            Darwin.close(clientFD)
        }

        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let maxRequestBytes = Self.maxRequestBytes
        var lineDeadlineNS: UInt64?
        // Bytes at the front of `buffer` already known to contain no newline, so a multi-megabyte
        // `library_import` line is scanned once instead of once per received chunk.
        var scannedCount = 0

        while true {
            if let newlineIndex = buffer[scannedCount...].firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: 0..<newlineIndex)
                buffer.removeSubrange(0...newlineIndex)
                scannedCount = 0
                lineDeadlineNS = nil
                if !lineData.isEmpty {
                    let responseData = processLineBlocking(lineData)
                    if !writeAll(responseData, to: clientFD) {
                        return
                    }
                }
                continue
            }
            scannedCount = buffer.count

            if buffer.count >= maxRequestBytes {
                let errData = encodeResponseLine(.failure(
                    code: "request_too_large",
                    message: "控制请求超过最大长度限制",
                    hint: "请发送不超过 8 MiB 的单行 JSON 请求"
                ))
                _ = writeAll(errData, to: clientFD)
                return
            }

            let nowNS = DispatchTime.now().uptimeNanoseconds
            if lineDeadlineNS == nil {
                lineDeadlineNS = nowNS &+ Self.readLineDeadlineNanoseconds
            }
            guard let deadlineNS = lineDeadlineNS else { return }
            if nowNS >= deadlineNS {
                if !buffer.isEmpty {
                    let errData = encodeResponseLine(.failure(
                        code: "request_timeout",
                        message: "读取控制请求超时（10s）",
                        hint: "请在 10 秒内发送完整的单行 JSON 请求"
                    ))
                    _ = writeAll(errData, to: clientFD)
                }
                return
            }

            let remainingNS = deadlineNS - nowNS
            let pollTimeoutMS = Int32(max(1, min(10_000, (remainingNS + 999_999) / 1_000_000)))
            var pfd = pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0)
            let pollResult = Darwin.poll(&pfd, 1, pollTimeoutMS)
            if pollResult < 0 {
                if errno == EINTR {
                    continue
                }
                return
            }
            if pollResult == 0 {
                if !buffer.isEmpty {
                    let errData = encodeResponseLine(.failure(
                        code: "request_timeout",
                        message: "读取控制请求超时（10s）",
                        hint: "请在 10 秒内发送完整的单行 JSON 请求"
                    ))
                    _ = writeAll(errData, to: clientFD)
                }
                return
            }

            let bytesRead = chunk.withUnsafeMutableBytes { raw in
                Darwin.recv(clientFD, raw.baseAddress, raw.count, 0)
            }
            if bytesRead > 0 {
                buffer.append(contentsOf: chunk[0..<bytesRead])
            } else if bytesRead == 0 {
                if !buffer.isEmpty && running {
                    let responseData = processLineBlocking(buffer)
                    _ = writeAll(responseData, to: clientFD)
                }
                return
            } else {
                if errno == EINTR {
                    continue
                }
                return
            }
        }
    }

    private func processLineBlocking(_ lineData: Data) -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ControlSocketResponse = .failure(code: "internal_error", message: "未收到响应")
            func set(_ next: ControlSocketResponse) {
                lock.lock()
                value = next
                lock.unlock()
            }
            func get() -> ControlSocketResponse {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let box = Box()

        Task { @MainActor [weak self] in
            if let self {
                box.set(await self.handleRequestData(lineData))
            } else {
                box.set(.failure(code: "server_stopped", message: "控制服务已停止"))
            }
            semaphore.signal()
        }

        // The request is not cancelled here: it keeps running on the main actor and usually still
        // completes (a connect waiting for the system extension, a slow gateway). Only the answer is
        // given up on, so the wording must not claim that the host is stuck.
        if semaphore.wait(timeout: .now() + 30) == .timedOut {
            return encodeResponseLine(.failure(
                code: "request_timeout",
                message: "宿主未能在 30 秒内完成该请求，操作仍在后台进行",
                hint: "请稍后用 xdial status 查看结果"
            ))
        }
        return encodeResponseLine(box.get())
    }

    private func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var totalWritten = 0
            while totalWritten < data.count {
                let written = Darwin.send(fd, base.advanced(by: totalWritten), data.count - totalWritten, 0)
                if written > 0 {
                    totalWritten += written
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private func encodeResponseLine(_ response: ControlSocketResponse) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var encoded = (try? encoder.encode(response)) ?? Data("{\"ok\":false}".utf8)
        encoded.append(0x0A)
        return encoded
    }

    // MARK: - RPC Dispatch

    @MainActor
    private func handleRequestData(_ data: Data) async -> ControlSocketResponse {
        let request: ControlSocketRequest
        do {
            request = try JSONDecoder().decode(ControlSocketRequest.self, from: data)
        } catch {
            return .failure(
                code: "invalid_json",
                message: "无法解析控制请求 JSON：\(error.localizedDescription)",
                hint: "请发送 {\"method\":\"status\",\"params\":{}} 格式的单行 JSON"
            )
        }

        let params = request.params ?? [:]
        if Self.methodsRequiringLibrary.contains(request.method), !store.isBootstrapped {
            return libraryNotLoadedResponse()
        }
        switch request.method {
        case "status":
            return .success(buildStatusPayload())

        case "connect":
            let scenarioID = stringParam("scenario_id", in: params)
            if let scenarioID, !store.library.scenarios.contains(where: { $0.id == scenarioID }) {
                return .failure(
                    code: "scenario_not_found",
                    message: "找不到场景 \(scenarioID)",
                    hint: "请检查 scenarios 列表中的场景 ID"
                )
            }
            do {
                try await store.connect(scenarioID: scenarioID)
                return .success(buildStatusPayload())
            } catch {
                return .failure(
                    code: "connect_failed",
                    message: error.localizedDescription,
                    hint: "请检查系统扩展授权状态或配置校验错误"
                )
            }

        case "disconnect":
            await store.disconnect()
            return .success(buildStatusPayload())

        case "switch":
            guard let scenarioID = stringParam("scenario_id", in: params), !scenarioID.isEmpty else {
                return .failure(
                    code: "missing_param",
                    message: "switch 请求缺少 params.scenario_id",
                    hint: "请传入目标场景 ID"
                )
            }
            guard store.library.scenarios.contains(where: { $0.id == scenarioID }) else {
                return .failure(
                    code: "scenario_not_found",
                    message: "找不到场景 \(scenarioID)",
                    hint: "可通过 status 或配置库查看可用场景"
                )
            }
            do {
                try await store.switchScenario(scenarioID)
                return .success(buildStatusPayload())
            } catch {
                return .failure(
                    code: "switch_failed",
                    message: error.localizedDescription,
                    hint: "请检查目标场景配置是否有效"
                )
            }

        case "select":
            guard let groupID = stringParam("group_id", in: params), !groupID.isEmpty else {
                return .failure(
                    code: "missing_param",
                    message: "select 请求缺少 params.group_id",
                    hint: "请传入线路组 ID"
                )
            }
            guard let outboundID = stringParam("outbound_id", in: params), !outboundID.isEmpty else {
                return .failure(
                    code: "missing_param",
                    message: "select 请求缺少 params.outbound_id",
                    hint: "请传入目标成员线路 ID"
                )
            }
            guard store.library.groups.contains(where: { $0.id == groupID }) ||
                  store.runtimeGroups.contains(where: { $0.tag == groupID }) else {
                return .failure(
                    code: "group_not_found",
                    message: "找不到线路组 \(groupID)",
                    hint: "请检查当前场景启用的线路组"
                )
            }
            do {
                try await store.selectOutbound(groupTag: groupID, outboundTag: outboundID)
                return .success(.object([
                    "group_id": .string(groupID),
                    "outbound_id": .string(outboundID)
                ]))
            } catch {
                return .failure(
                    code: "select_failed",
                    message: error.localizedDescription,
                    hint: "请确认隧道已连接且目标成员存在于该线路组"
                )
            }

        case "urltest":
            let requestedGroup = stringParam("group_id", in: params)
            let targetGroups: [String]
            if let requestedGroup, !requestedGroup.isEmpty {
                targetGroups = [requestedGroup]
            } else {
                let runtimeTargets = store.runtimeGroups
                    .filter { $0.type.lowercased() == XDialConstants.groupModeURLTest || !$0.members.isEmpty }
                    .map(\.tag)
                if !runtimeTargets.isEmpty {
                    targetGroups = runtimeTargets
                } else {
                    targetGroups = store.library.groups
                        .filter { $0.mode == XDialConstants.groupModeURLTest }
                        .map(\.id)
                }
            }
            guard !targetGroups.isEmpty else {
                return .failure(
                    code: "no_urltest_group",
                    message: "没有可测速的线路组",
                    hint: "请先创建一个线路组或传入 params.group_id"
                )
            }
            do {
                for groupID in targetGroups {
                    try await store.triggerURLTest(groupTag: groupID)
                }
                return .success(.object([
                    "tested_groups": .array(targetGroups.map { .string($0) })
                ]))
            } catch {
                return .failure(
                    code: "urltest_failed",
                    message: error.localizedDescription,
                    hint: "请确认隧道已处于连接状态且运行 Libbox 服务"
                )
            }

        case "logs":
            let requestedLimit = intParam("limit", in: params) ?? 100
            let limit = max(1, min(500, requestedLimit))
            let slice = Array(store.logs.suffix(limit))
            let formatter = ISO8601DateFormatter()
            let entries: [AnyCodableValue] = slice.map { entry in
                .object([
                    "timestamp": .string(formatter.string(from: entry.timestamp)),
                    "level": .int(Int64(entry.level)),
                    "message": .string(DiagnosticRedactor.redact(entry.message))
                ])
            }
            return .success(.object([
                "count": .int(Int64(entries.count)),
                "entries": .array(entries)
            ]))

        case "reload":
            guard store.isBootstrapped else {
                // The library never loaded. Re-reading the file alone would skip the migration and
                // recovery steps of the bootstrap, so run the whole bootstrap again and report what
                // it really ended with.
                await store.retryBootstrap()
                guard store.isBootstrapped else {
                    return .failure(
                        code: "reload_failed",
                        message: "配置库仍未加载：\(libraryNotLoadedReason())",
                        hint: "请根据原因修复后再执行 xdial reload，或在 XDial 应用里按提示恢复配置库"
                    )
                }
                return .success(buildStatusPayload())
            }
            do {
                try store.reloadFromDisk()
                return .success(buildStatusPayload())
            } catch {
                return .failure(
                    code: "reload_failed",
                    message: error.localizedDescription,
                    hint: "请检查配置库文件与钥匙串权限状态"
                )
            }

        case "doctor":
            return .success(await buildDoctorPayload())

        case "library_export":
            let exportedLibrary = store.library
            let exportedValue: AnyCodableValue
            do {
                exportedValue = try Self.jsonValue(of: exportedLibrary)
            } catch {
                return .failure(
                    code: "export_failed",
                    message: "导出配置库失败：\(error.localizedDescription)",
                    hint: "请查看 XDial 应用日志"
                )
            }
            let exportedRefs = Self.credentialRefs(of: exportedLibrary)
            let exportedMissingRefs = Self.missingCredentialRefs(exportedRefs, in: store.credentials)
            return .success(.object([
                "library": exportedValue,
                "credential_refs": .array(exportedRefs.map { .string($0) }),
                "missing_credential_refs": .array(exportedMissingRefs.map { .string($0) })
            ]))

        case "library_import":
            guard boolParam("replace", in: params) == true else {
                return .failure(
                    code: "replace_required",
                    message: "library_import 会整体替换宿主当前配置库，必须显式传入 params.replace=true",
                    hint: "建议先调用 library_export 备份当前配置库"
                )
            }
            guard let libraryValue = params["library"], case .object = libraryValue else {
                return .failure(
                    code: "missing_param",
                    message: "library_import 请求缺少 params.library（配置库 JSON 对象）",
                    hint: "请传入与 library_export 返回的 library 字段同构的 JSON 对象"
                )
            }
            var incomingCredentials: [String: String] = [:]
            if let credentialsValue = params["credentials"] {
                switch credentialsValue {
                case .null:
                    break
                case .object(let fields):
                    for (key, value) in fields {
                        guard case .string(let secret) = value else {
                            return .failure(
                                code: "invalid_param",
                                message: "params.credentials 中 \(key) 的值必须是字符串",
                                hint: "params.credentials 的格式为 {\"凭据键名\": \"明文\"}"
                            )
                        }
                        if !secret.isEmpty {
                            incomingCredentials[key] = secret
                        }
                    }
                default:
                    return .failure(
                        code: "invalid_param",
                        message: "params.credentials 必须是 JSON 对象",
                        hint: "params.credentials 的格式为 {\"凭据键名\": \"明文\"}"
                    )
                }
            }
            let importedLibrary: XDialLibrary
            do {
                importedLibrary = try Self.decodeLibrary(from: libraryValue)
            } catch {
                return .failure(
                    code: "invalid_library",
                    message: "无法解析 params.library：\(Self.describeDecodingFailure(error))",
                    hint: "请先用 xdial config check <file> 离线检查配置库 JSON"
                )
            }
            do {
                if incomingCredentials.isEmpty {
                    try store.saveLibrary(importedLibrary)
                } else {
                    var mergedCredentials = store.credentials
                    for (key, secret) in incomingCredentials {
                        mergedCredentials[key] = secret
                    }
                    try store.saveLibrary(importedLibrary, credentials: mergedCredentials)
                }
            } catch {
                return .failure(
                    code: "import_failed",
                    message: error.localizedDescription,
                    hint: "请根据错误信息修正后重试，可先用 xdial config check <file> 离线检查"
                )
            }
            let savedLibrary = store.library
            let savedRefs = Self.credentialRefs(of: savedLibrary)
            let savedMissingRefs = Self.missingCredentialRefs(savedRefs, in: store.credentials)
            var importPayload: [String: AnyCodableValue] = [:]
            if case .object(let statusFields) = buildStatusPayload() {
                importPayload = statusFields
            }
            importPayload["counts"] = .object([
                "sources": .int(Int64(savedLibrary.sources.count)),
                "lines": .int(Int64(savedLibrary.lines.count)),
                "groups": .int(Int64(savedLibrary.groups.count)),
                "rule_sets": .int(Int64(savedLibrary.ruleSets.count)),
                "scenarios": .int(Int64(savedLibrary.scenarios.count))
            ])
            importPayload["pending_runtime_changes"] = .bool(store.hasPendingRuntimeChanges)
            importPayload["credentials_updated"] = .int(Int64(incomingCredentials.count))
            importPayload["missing_credential_refs"] = .array(savedMissingRefs.map { .string($0) })
            return .success(.object(importPayload))

        default:
            return .failure(
                code: "unknown_method",
                message: "不支持的方法：\(request.method)",
                hint: "支持的方法：status, connect, disconnect, switch, select, urltest, logs, reload, doctor, library_export, library_import"
            )
        }
    }

    // MARK: - Library Availability

    /// Methods that read or act on the configuration library. Until it is loaded the store only holds
    /// a placeholder library, so these are refused up front instead of answering from the placeholder
    /// ("找不到场景") or failing somewhere deeper. `status`, `doctor`, `logs`, `reload` and `disconnect`
    /// stay available: they are how the caller finds out what is wrong, recovers, or stops a tunnel
    /// that is still running.
    private static let methodsRequiringLibrary: Set<String> = [
        "connect", "switch", "select", "urltest", "library_export", "library_import"
    ]

    /// Why the library is not loaded, in one line. Only meaningful while `!store.isBootstrapped`.
    @MainActor
    private func libraryNotLoadedReason() -> String {
        guard let failure = store.bootstrapFailure else {
            return "配置库仍在加载中"
        }
        let detail = DiagnosticRedactor.redact(failure.message)
        return detail.isEmpty ? failure.title : "\(failure.title)：\(detail)"
    }

    @MainActor
    private func libraryNotLoadedResponse() -> ControlSocketResponse {
        let stillLoading = store.bootstrapFailure == nil
        return .failure(
            code: "library_not_loaded",
            message: "配置库尚未加载，无法执行该操作：\(libraryNotLoadedReason())",
            hint: stillLoading
                ? "请稍后重试，可用 xdial status 查看 library_loaded"
                : "请先执行 xdial reload 重新加载，或在 XDial 应用里按提示恢复配置库"
        )
    }

    // MARK: - Library Transfer Helpers

    /// Re-encodes any `Encodable` model as a JSON tree so it can travel inside a control response.
    private static func jsonValue<Value: Encodable>(of value: Value) throws -> AnyCodableValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(AnyCodableValue.self, from: data)
    }

    /// Decodes a request-supplied JSON tree into the typed library model.
    private static func decodeLibrary(from value: AnyCodableValue) throws -> XDialLibrary {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(XDialLibrary.self, from: data)
    }

    /// Names the offending field in Chinese; `DecodingError.localizedDescription` is a generic English sentence.
    private static func describeDecodingFailure(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }
        func fieldPath(_ context: DecodingError.Context) -> String {
            var path = ""
            for key in context.codingPath {
                if let index = key.intValue {
                    path += "[\(index)]"
                } else if path.isEmpty {
                    path = key.stringValue
                } else {
                    path += ".\(key.stringValue)"
                }
            }
            return path.isEmpty ? "顶层" : path
        }
        switch decodingError {
        case .typeMismatch(_, let context):
            return "字段 \(fieldPath(context)) 的类型不正确"
        case .valueNotFound(_, let context):
            return "字段 \(fieldPath(context)) 不能为空"
        case .keyNotFound(let key, let context):
            return "\(fieldPath(context)) 缺少必填字段 \(key.stringValue)"
        case .dataCorrupted(let context):
            return "字段 \(fieldPath(context)) 的内容无效"
        @unknown default:
            return error.localizedDescription
        }
    }

    /// Sorted credential key names referenced by the library's lines. Never includes secret values.
    private static func credentialRefs(of library: XDialLibrary) -> [String] {
        var refs: Set<String> = []
        for line in library.lines {
            refs.formUnion(line.credentialRefs)
        }
        return refs.sorted()
    }

    /// Referenced key names that have no stored secret, so callers can warn before connecting.
    private static func missingCredentialRefs(_ refs: [String], in credentials: [String: String]) -> [String] {
        refs.filter { (credentials[$0] ?? "").isEmpty }
    }

    @MainActor
    private func buildStatusPayload() -> AnyCodableValue {
        let traffic = store.traffic
        let phaseText = phaseCode(store.connectionPhase)
        let activeScenario = store.activeScenario

        let groupValues: [AnyCodableValue] = store.runtimeGroups.map { grp in
            .object([
                "tag": .string(grp.tag),
                "type": .string(grp.type),
                "selectable": .bool(grp.selectable),
                "selected": .string(grp.selected),
                "members": .array(grp.members.map { member in
                    .object([
                        "tag": .string(member.tag),
                        "type": .string(member.type),
                        "url_test_time": .int(member.urlTestTime),
                        "url_test_delay_ms": .int(Int64(member.urlTestDelayMS))
                    ])
                })
            ])
        }

        // Static groups from the saved library, so callers can discover group IDs and members
        // (for `select`) even while disconnected, when `groups` (runtime data) is empty.
        let savedLibrary = store.library
        let libraryGroupValues: [AnyCodableValue] = savedLibrary.groups.map { group -> AnyCodableValue in
            let memberValues: [AnyCodableValue] = savedLibrary.effectiveGroupMembers(group).map { .string($0) }
            var selectedValue: AnyCodableValue = .null
            if let selected = group.selected, !selected.isEmpty {
                selectedValue = .string(selected)
            }
            return .object([
                "id": .string(group.id),
                "name": .string(group.name),
                "mode": .string(group.mode),
                "selected": selectedValue,
                "members": .array(memberValues)
            ])
        }

        let tailscaleValues: [AnyCodableValue] = store.tailscaleEndpoints.map { ts in
            .object([
                "endpoint_tag": .string(ts.endpointTag),
                "backend_state": .string(ts.backendState),
                "state_text": .string(ts.stateText),
                "auth_url": ts.authURL.map { .string(DiagnosticRedactor.redact($0)) } ?? .null,
                "network_name": ts.networkName.map { .string($0) } ?? .null,
                "magic_dns_suffix": ts.magicDNSSuffix.map { .string($0) } ?? .null,
                "self_ips": .array((ts.selfPeer?.tailscaleIPs ?? []).map { .string($0) }),
                "exit_node_id": ts.exitNode.map { .string($0.stableID) } ?? .null,
                "peers_count": .int(Int64(ts.peers.count))
            ])
        }

        let openConnectValues: [AnyCodableValue] = store.openConnectEndpoints.map { oc in
            .object([
                "endpoint_tag": .string(oc.endpointTag),
                "state": .string(oc.state),
                "state_text": .string(oc.stateText),
                "error": oc.error.map { .string(DiagnosticRedactor.redact($0)) } ?? .null,
                "ipv4": .array(oc.ipv4.map { .string($0) }),
                "ipv6": .array(oc.ipv6.map { .string($0) }),
                "dns": .array(oc.dns.map { .string($0) }),
                "mtu": .int(Int64(oc.mtu)),
                "has_auth_challenge": .bool(oc.authChallenge != nil)
            ])
        }

        let lastErr = (store.runtimeLastError ?? {
            if case .failed(let msg) = store.connectionPhase {
                return msg
            }
            return nil
        }()).map(DiagnosticRedactor.redact)

        // `active_scenario_id` is the scenario the user has SELECTED; `applied_scenario_id` is the one
        // the tunnel is actually RUNNING. They differ after selecting a scenario without applying it.
        var appliedScenarioValue: AnyCodableValue = .null
        if store.connectionPhase.isActive, let applied = store.appliedScenarioID, !applied.isEmpty {
            appliedScenarioValue = .string(applied)
        }

        // While the library is not loaded every library-derived field below describes a placeholder.
        // `library_loaded` says so, and `library_error` carries the reason (also while still loading).
        let libraryLoaded = store.isBootstrapped
        let libraryError: AnyCodableValue = libraryLoaded ? .null : .string(libraryNotLoadedReason())

        return .object([
            "app_version": .string(BuildIdentity.appMarketingVersion),
            "build_number": .string(BuildIdentity.appBuildNumber),
            "library_loaded": .bool(libraryLoaded),
            "library_error": libraryError,
            "phase": .string(phaseText),
            "active_scenario_id": .string(store.activeScenarioID),
            "active_scenario_name": .string(activeScenario?.name ?? ""),
            "applied_scenario_id": appliedScenarioValue,
            "scenarios": .array(store.library.scenarios.map { sc in
                .object([
                    "id": .string(sc.id),
                    "name": .string(sc.name)
                ])
            }),
            "has_pending_changes": .bool(store.hasPendingRuntimeChanges),
            "uplink_bps": .int(traffic.uplinkBytesPerSecond),
            "downlink_bps": .int(traffic.downlinkBytesPerSecond),
            "uplink_total": .int(traffic.uplinkTotalBytes),
            "downlink_total": .int(traffic.downlinkTotalBytes),
            "connections": .int(Int64(traffic.connectionsIn + traffic.connectionsOut)),
            "memory_bytes": .int(traffic.memoryBytes),
            "groups": .array(groupValues),
            "library_groups": .array(libraryGroupValues),
            "tailscale": .array(tailscaleValues),
            "openconnect": .array(openConnectValues),
            "last_error": lastErr.map { .string($0) } ?? .null
        ])
    }

    @MainActor
    private func buildDoctorPayload() async -> AnyCodableValue {
        await extensionStatusProvider?.refreshStatusForDoctor()
        let phaseText = phaseCode(store.connectionPhase)
        let activeExists = store.library.scenarios.contains(where: { $0.id == store.activeScenarioID })
        let extStateLabel = extensionStatusProvider?.statusSummaryForDoctor ?? "unchecked"
        let extReady = !BuildIdentity.tunnelBundleID.isEmpty && (extensionStatusProvider?.isExtensionReadyForDoctor ?? true)

        let checks: [AnyCodableValue] = [
            .object([
                "name": .string("library_bootstrapped"),
                "ok": .bool(store.isBootstrapped),
                "detail": .string(store.isBootstrapped ? "配置库已加载" : libraryNotLoadedReason())
            ]),
            .object([
                "name": .string("control_socket_listening"),
                "ok": .bool(running),
                "detail": .string(socketURL.path)
            ]),
            .object([
                "name": .string("active_scenario_valid"),
                "ok": .bool(activeExists),
                "detail": .string("active_scenario_id=\(store.activeScenarioID)")
            ]),
            .object([
                "name": .string("tunnel_extension_identity"),
                "ok": .bool(extReady),
                "detail": .string("\(BuildIdentity.tunnelBundleID) (\(extStateLabel))")
            ]),
            .object([
                "name": .string("last_error_clear"),
                "ok": .bool(store.runtimeLastError == nil),
                "detail": .string(store.runtimeLastError.map(DiagnosticRedactor.redact) ?? "无错误")
            ])
        ]

        return .object([
            "identity": .string(BuildIdentity.runtimeSubdirectoryName),
            "app_version": .string(BuildIdentity.appMarketingVersion),
            "build_number": .string(BuildIdentity.appBuildNumber),
            "app_bundle_id": .string(BuildIdentity.appBundleID),
            "tunnel_bundle_id": .string(BuildIdentity.tunnelBundleID),
            "phase": .string(phaseText),
            "has_pending_changes": .bool(store.hasPendingRuntimeChanges),
            "scenario_count": .int(Int64(store.library.scenarios.count)),
            "line_count": .int(Int64(store.library.lines.count)),
            "group_count": .int(Int64(store.library.groups.count)),
            "rule_set_count": .int(Int64(store.library.ruleSets.count)),
            "control_socket_path": .string(socketURL.path),
            "checks": .array(checks)
        ])
    }

    private func phaseCode(_ phase: TunnelConnectionPhase) -> String {
        switch phase {
        case .disconnected:
            return "disconnected"
        case .connecting:
            return "connecting"
        case .connected:
            return "connected"
        case .reasserting:
            return "reasserting"
        case .disconnecting:
            return "disconnecting"
        case .failed:
            return "failed"
        }
    }

    private func stringParam(_ key: String, in params: [String: AnyCodableValue]) -> String? {
        guard let value = params[key], case .string(let string) = value else {
            return nil
        }
        return string
    }

    private func boolParam(_ key: String, in params: [String: AnyCodableValue]) -> Bool? {
        guard let value = params[key], case .bool(let flag) = value else {
            return nil
        }
        return flag
    }

    private func intParam(_ key: String, in params: [String: AnyCodableValue]) -> Int? {
        guard let value = params[key], case .int(let intValue) = value else {
            return nil
        }
        return Int(intValue)
    }
}

/// Whether the control socket is up, for the user interface. Starting it can fail (a path that cannot be
/// created, a directory with the wrong owner), and the `xdial` command line then finds no host at all;
/// that has to be visible in the app instead of only surfacing as "宿主未运行" in a terminal.
@MainActor
@Observable
public final class ControlServiceStatus {
    public enum State: Equatable, Sendable {
        case notStarted
        case listening
        case failed(String)
    }

    public private(set) var state: State = .notStarted
    /// The user closed the notice about the current failure. The state itself stays on the diagnostics
    /// page; a failure of a later attempt is announced again.
    public private(set) var isFailureAcknowledged = false
    public let socketPath: String
    @ObservationIgnored private let server: ControlSocketServer

    public init(server: ControlSocketServer) {
        self.server = server
        self.socketPath = server.socketURL.path
    }

    /// Why the socket is not listening, when starting it failed.
    public var failureReason: String? {
        if case .failed(let reason) = state {
            return reason
        }
        return nil
    }

    /// The failure to announce: `failureReason` until the user closed the notice.
    public var unacknowledgedFailureReason: String? {
        isFailureAcknowledged ? nil : failureReason
    }

    public func acknowledgeFailure() {
        isFailureAcknowledged = true
    }

    /// Starts the listener (again) and records how that went.
    @discardableResult
    public func start() -> Bool {
        isFailureAcknowledged = false
        do {
            try server.start()
            state = .listening
            return true
        } catch {
            state = .failed(error.localizedDescription)
            return false
        }
    }

    public func stop() {
        server.stop()
        state = .notStarted
    }
}

/// Scrubs sensitive query parameters and key-value credentials from diagnostic RPC logs and errors.
public enum DiagnosticRedactor {
    private static let pattern: NSRegularExpression? = {
        let keys = "auth_?key|password|passwd|secret|access_?token|token|private_?key|preshared_?key|webvpn|cookie"
        return try? NSRegularExpression(
            pattern: "(?i)\\b(\(keys))(\\s*[:=]\\s*\"?)([^\"&\\s,;]+)",
            options: []
        )
    }()

    public static func redact(_ text: String) -> String {
        guard !text.isEmpty, let regex = pattern else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1$2[REDACTED]")
    }
}
