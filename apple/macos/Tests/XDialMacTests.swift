import AppKit
import Darwin
import Foundation
@preconcurrency import NetworkExtension
import XCTest
#if canImport(Libbox)
@preconcurrency import Libbox
#endif

final class ControlSocketServerTests: XCTestCase {
    private var tempDirectory: URL!
    private var socketDirectory: URL!
    private var socketURL: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-mac-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        // Keep Unix domain socket path well below macOS sun_path 104-byte limit.
        socketDirectory = URL(fileURLWithPath: "/tmp/xdial-t-\(UUID().uuidString.prefix(8))", isDirectory: true)
        socketURL = socketDirectory.appendingPathComponent("ctrl.sock", isDirectory: false)
    }

    override func tearDown() {
        if let socketDirectory {
            try? FileManager.default.removeItem(at: socketDirectory)
        }
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    @MainActor
    func testControlSocketPermissionsAndRPCRoundTrips() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("library.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        let backend = SimulatedTunnelBackend()
        let tunnelController = TunnelController(backend: backend)
        let core = MockMacCoreBridge()
        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: core,
            tunnelController: tunnelController
        )

        await store.bootstrap()
        try store.upsertLine(XDialLine(
            id: "hk-1",
            name: "香港 01",
            type: XDialConstants.lineTypeShadowsocks,
            server: "hk.example.com",
            serverPort: 8388
        ))
        try store.upsertGroup(XDialLineGroup(
            id: "auto-grp",
            name: "优选组",
            mode: XDialConstants.groupModeSelector,
            members: ["hk-1", XDialConstants.lineDirect],
            selected: XDialConstants.lineDirect
        ))
        try store.upsertScenario(XDialScenario(
            id: "work",
            name: "办公",
            icon: "briefcase",
            finalLineID: "auto-grp"
        ))

        let server = ControlSocketServer(socketURL: socketURL, store: store)
        try server.start()
        defer { server.stop() }
        XCTAssertTrue(server.running)

        // Verify directory 0700 and socket 0600 permissions.
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: socketDirectory.path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirMode, 0o700)

        let sockAttrs = try FileManager.default.attributesOfItem(atPath: socketURL.path)
        let sockMode = (sockAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(sockMode, 0o600)

        // 1. status
        let statusResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"status","params":{}}"#
        )
        XCTAssertEqual(statusResp["ok"] as? Bool, true)
        let statusData = try XCTUnwrap(statusResp["data"] as? [String: Any])
        XCTAssertEqual(statusData["phase"] as? String, "disconnected")
        XCTAssertEqual(statusData["active_scenario_id"] as? String, "default")
        XCTAssertEqual(statusData["library_loaded"] as? Bool, true)
        XCTAssertTrue(statusData["library_error"] is NSNull)

        // 2. connect
        let connectResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"connect","params":{"scenario_id":"default"}}"#
        )
        XCTAssertEqual(connectResp["ok"] as? Bool, true)
        let connectData = try XCTUnwrap(connectResp["data"] as? [String: Any])
        XCTAssertEqual(connectData["phase"] as? String, "connected")

        // 3. switch
        let switchResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"switch","params":{"scenario_id":"work"}}"#
        )
        XCTAssertEqual(switchResp["ok"] as? Bool, true)
        let switchData = try XCTUnwrap(switchResp["data"] as? [String: Any])
        XCTAssertEqual(switchData["active_scenario_id"] as? String, "work")
        XCTAssertEqual(switchData["active_scenario_name"] as? String, "办公")
        XCTAssertEqual(store.activeScenarioID, "work")

        // 4. select
        let selectResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"select","params":{"group_id":"auto-grp","outbound_id":"hk-1"}}"#
        )
        XCTAssertEqual(selectResp["ok"] as? Bool, true)
        let selectData = try XCTUnwrap(selectResp["data"] as? [String: Any])
        XCTAssertEqual(selectData["group_id"] as? String, "auto-grp")
        XCTAssertEqual(selectData["outbound_id"] as? String, "hk-1")

        // 5. logs
        let logsResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"logs","params":{"limit":10}}"#
        )
        XCTAssertEqual(logsResp["ok"] as? Bool, true)
        let logsData = try XCTUnwrap(logsResp["data"] as? [String: Any])
        XCTAssertEqual(logsData["count"] as? Int, 0)

        // 6. doctor
        let doctorResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"doctor","params":{}}"#
        )
        XCTAssertEqual(doctorResp["ok"] as? Bool, true)
        let doctorData = try XCTUnwrap(doctorResp["data"] as? [String: Any])
        XCTAssertEqual(doctorData["scenario_count"] as? Int, 2)
        XCTAssertEqual(doctorData["line_count"] as? Int, 1)
        let checks = try XCTUnwrap(doctorData["checks"] as? [[String: Any]])
        XCTAssertTrue(checks.contains(where: { ($0["name"] as? String) == "control_socket_listening" && ($0["ok"] as? Bool) == true }))
        XCTAssertTrue(checks.contains(where: { ($0["name"] as? String) == "library_bootstrapped" && ($0["ok"] as? Bool) == true }))

        // 7. disconnect
        let disconnectResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"disconnect","params":{}}"#
        )
        XCTAssertEqual(disconnectResp["ok"] as? Bool, true)
        let disconnectData = try XCTUnwrap(disconnectResp["data"] as? [String: Any])
        XCTAssertEqual(disconnectData["phase"] as? String, "disconnected")

        // 7b. reload picks up external disk modifications via ControlSocketServer RPC
        let externalWriter = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        var externalLib = try externalWriter.load()
        externalLib.settings.remoteDNSServer = "1.0.0.1"
        try externalWriter.save(externalLib)
        let reloadResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"reload","params":{}}"#
        )
        XCTAssertEqual(reloadResp["ok"] as? Bool, true)
        XCTAssertEqual(store.library.settings.remoteDNSServer, "1.0.0.1")

        // 8. unknown method returns structured error
        let unknownResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"non_existent","params":{}}"#
        )
        XCTAssertEqual(unknownResp["ok"] as? Bool, false)
        let errObj = try XCTUnwrap(unknownResp["error"] as? [String: Any])
        XCTAssertEqual(errObj["code"] as? String, "unknown_method")

        // 9. Real Go CLI (`build/xdial`) <-> Swift ControlSocketServer end-to-end check
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let cliBinary = repoRoot.appendingPathComponent("build/xdial")
        if FileManager.default.isExecutableFile(atPath: cliBinary.path) {
            let cliConnect = try await Self.runCLICommand(
                binary: cliBinary,
                socketPath: socketURL.path,
                args: ["connect", "work", "--json"]
            )
            XCTAssertEqual(cliConnect["schema_version"] as? Int, 1)
            XCTAssertEqual(cliConnect["ok"] as? Bool, true)
            let cliConnectData = try XCTUnwrap(cliConnect["data"] as? [String: Any])
            XCTAssertEqual(cliConnectData["phase"] as? String, "connected")
            XCTAssertEqual(cliConnectData["active_scenario_id"] as? String, "work")

            let cliDoctor = try await Self.runCLICommand(
                binary: cliBinary,
                socketPath: socketURL.path,
                args: ["doctor", "--json"]
            )
            XCTAssertEqual(cliDoctor["ok"] as? Bool, true)
            let cliDoctorData = try XCTUnwrap(cliDoctor["data"] as? [String: Any])
            XCTAssertEqual(cliDoctorData["host_running"] as? Bool, true)
        }
    }

    @MainActor
    func testDoctorReflectsExtensionApprovalAndStatusIncludesScenarios() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("library-ext.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: MockMacCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend())
        )
        await store.bootstrap()
        try store.upsertScenario(XDialScenario(
            id: "work",
            name: "办公",
            icon: "briefcase",
            finalLineID: XDialConstants.lineDirect
        ))

        let mockExt = MockSystemExtensionStatusProvider(summary: "等待系统设置审批", ready: false)
        let server = ControlSocketServer(
            socketURL: socketURL,
            store: store,
            extensionStatusProvider: mockExt
        )
        try server.start()
        defer { server.stop() }

        // 1. status lists scenarios (id and name)
        let statusResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"status","params":{}}"#
        )
        XCTAssertEqual(statusResp["ok"] as? Bool, true)
        let statusData = try XCTUnwrap(statusResp["data"] as? [String: Any])
        let scenarios = try XCTUnwrap(statusData["scenarios"] as? [[String: Any]])
        XCTAssertEqual(scenarios.count, store.library.scenarios.count)
        XCTAssertTrue(scenarios.contains(where: { ($0["id"] as? String) == "default" && ($0["name"] as? String) != nil }))
        XCTAssertTrue(scenarios.contains(where: { ($0["id"] as? String) == "work" && ($0["name"] as? String) == "办公" }))

        // 2. doctor reports tunnel_extension_identity ok=false when extension is awaiting approval
        let doctorUnreadyResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"doctor","params":{}}"#
        )
        XCTAssertEqual(doctorUnreadyResp["ok"] as? Bool, true)
        XCTAssertEqual(mockExt.refreshCallCount, 1)
        let unreadyData = try XCTUnwrap(doctorUnreadyResp["data"] as? [String: Any])
        let unreadyChecks = try XCTUnwrap(unreadyData["checks"] as? [[String: Any]])
        let unreadyExtCheck = try XCTUnwrap(unreadyChecks.first(where: { ($0["name"] as? String) == "tunnel_extension_identity" }))
        XCTAssertEqual(unreadyExtCheck["ok"] as? Bool, false)
        XCTAssertTrue((unreadyExtCheck["detail"] as? String)?.contains("等待系统设置审批") == true)

        // 3. doctor refreshes status and reports ok=true once extension becomes ready
        mockExt.onRefresh = { provider in
            provider.statusSummaryForDoctor = "已激活"
            provider.isExtensionReadyForDoctor = true
        }
        let doctorReadyResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"doctor","params":{}}"#
        )
        XCTAssertEqual(doctorReadyResp["ok"] as? Bool, true)
        XCTAssertEqual(mockExt.refreshCallCount, 2)
        let readyData = try XCTUnwrap(doctorReadyResp["data"] as? [String: Any])
        let readyChecks = try XCTUnwrap(readyData["checks"] as? [[String: Any]])
        let readyExtCheck = try XCTUnwrap(readyChecks.first(where: { ($0["name"] as? String) == "tunnel_extension_identity" }))
        XCTAssertEqual(readyExtCheck["ok"] as? Bool, true)
        XCTAssertTrue((readyExtCheck["detail"] as? String)?.contains("已激活") == true)
    }

    /// While the library is not loaded the store holds a placeholder. `status` must say so, the methods
    /// that need the library must refuse with `library_not_loaded`, and `reload` must run the bootstrap
    /// again and report what it really ended with.
    @MainActor
    func testLibraryNotLoadedIsReportedRefusedAndRecoveredByReload() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("library-unreadable.enc")
        try Data("this is not a library vault".utf8).write(to: vaultURL)
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: MockMacCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend())
        )
        let server = ControlSocketServer(socketURL: socketURL, store: store)
        try server.start()
        defer { server.stop() }

        // 1. Before the bootstrap has run at all: still loading, nothing to answer from.
        let loadingStatus = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"status","params":{}}"#
        )
        XCTAssertEqual(loadingStatus["ok"] as? Bool, true)
        let loadingData = try XCTUnwrap(loadingStatus["data"] as? [String: Any])
        XCTAssertEqual(loadingData["library_loaded"] as? Bool, false)
        XCTAssertFalse((loadingData["library_error"] as? String ?? "").isEmpty)

        // 2. The bootstrap fails on the unreadable file.
        await store.bootstrap()
        XCTAssertFalse(store.isBootstrapped)
        let failure = try XCTUnwrap(store.bootstrapFailure)

        let failedStatus = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"status","params":{}}"#
        )
        XCTAssertEqual(failedStatus["ok"] as? Bool, true)
        let failedData = try XCTUnwrap(failedStatus["data"] as? [String: Any])
        XCTAssertEqual(failedData["library_loaded"] as? Bool, false)
        XCTAssertTrue((failedData["library_error"] as? String)?.contains(failure.title) == true)

        // 3. Everything that needs the library is refused the same way, with the reason and the way out.
        let refusedRequests = [
            #"{"method":"connect","params":{}}"#,
            #"{"method":"connect","params":{"scenario_id":"default"}}"#,
            #"{"method":"switch","params":{"scenario_id":"default"}}"#,
            #"{"method":"select","params":{"group_id":"g","outbound_id":"o"}}"#,
            #"{"method":"urltest","params":{}}"#,
            #"{"method":"library_export","params":{}}"#,
            #"{"method":"library_import","params":{"replace":true,"library":{}}}"#
        ]
        for request in refusedRequests {
            let response = try await Self.sendSocketRequest(socketPath: socketURL.path, line: request)
            XCTAssertEqual(response["ok"] as? Bool, false, request)
            let error = try XCTUnwrap(response["error"] as? [String: Any], request)
            XCTAssertEqual(error["code"] as? String, "library_not_loaded", request)
            XCTAssertTrue((error["message"] as? String)?.contains(failure.title) == true, request)
            XCTAssertTrue((error["hint"] as? String)?.contains("xdial reload") == true, request)
        }

        // 4. Finding out what is wrong and stopping a tunnel stay possible.
        for request in [
            #"{"method":"doctor","params":{}}"#,
            #"{"method":"logs","params":{}}"#,
            #"{"method":"disconnect","params":{}}"#
        ] {
            let response = try await Self.sendSocketRequest(socketPath: socketURL.path, line: request)
            XCTAssertEqual(response["ok"] as? Bool, true, request)
        }
        let doctorResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"doctor","params":{}}"#
        )
        let doctorData = try XCTUnwrap(doctorResp["data"] as? [String: Any])
        let checks = try XCTUnwrap(doctorData["checks"] as? [[String: Any]])
        let libraryCheck = try XCTUnwrap(checks.first(where: { ($0["name"] as? String) == "library_bootstrapped" }))
        XCTAssertEqual(libraryCheck["ok"] as? Bool, false)
        XCTAssertTrue((libraryCheck["detail"] as? String)?.contains(failure.title) == true)

        // 5. reload re-runs the bootstrap; with the file still unreadable it says so instead of "ok".
        let failedReload = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"reload","params":{}}"#
        )
        XCTAssertEqual(failedReload["ok"] as? Bool, false)
        let reloadError = try XCTUnwrap(failedReload["error"] as? [String: Any])
        XCTAssertEqual(reloadError["code"] as? String, "reload_failed")
        XCTAssertFalse(store.isBootstrapped)

        // 6. Once the cause is gone, reload brings the library up and the refused methods work again.
        try FileManager.default.removeItem(at: vaultURL)
        let recoveredReload = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"reload","params":{}}"#
        )
        XCTAssertEqual(recoveredReload["ok"] as? Bool, true)
        let recoveredData = try XCTUnwrap(recoveredReload["data"] as? [String: Any])
        XCTAssertEqual(recoveredData["library_loaded"] as? Bool, true)
        XCTAssertTrue(recoveredData["library_error"] is NSNull)
        XCTAssertTrue(store.isBootstrapped)

        let connectResp = try await Self.sendSocketRequest(
            socketPath: socketURL.path,
            line: #"{"method":"connect","params":{"scenario_id":"default"}}"#
        )
        XCTAssertEqual(connectResp["ok"] as? Bool, true)
    }

    /// A control socket that cannot be started must leave a visible trace: the reason is kept, it is
    /// announced until the user closes the notice, and a failed retry is announced again.
    @MainActor
    func testControlServiceStatusKeepsStartFailureVisible() throws {
        let secretStore = InMemorySecretStore()
        let store = AppStore(
            libraryStore: LibraryStore(
                fileURL: tempDirectory.appendingPathComponent("library-service.enc"),
                legacyProfilesURL: nil,
                secretStore: secretStore,
                keychainAccessGroup: nil
            ),
            secretStore: secretStore,
            coreBridge: MockMacCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend())
        )

        // Longer than `sun_path` can hold: refused before anything is bound.
        let tooLongURL = socketDirectory.appendingPathComponent(
            String(repeating: "s", count: 120) + ".sock",
            isDirectory: false
        )
        let failing = ControlServiceStatus(server: ControlSocketServer(socketURL: tooLongURL, store: store))
        XCTAssertEqual(failing.state, .notStarted)
        XCTAssertEqual(failing.socketPath, tooLongURL.path)
        XCTAssertFalse(failing.start())
        let reason = try XCTUnwrap(failing.failureReason)
        XCTAssertTrue(reason.contains("路径过长"), reason)
        XCTAssertEqual(failing.unacknowledgedFailureReason, reason)

        failing.acknowledgeFailure()
        XCTAssertNil(failing.unacknowledgedFailureReason)
        XCTAssertEqual(failing.failureReason, reason, "closing the notice must not hide the state")

        XCTAssertFalse(failing.start())
        XCTAssertNotNil(failing.unacknowledgedFailureReason, "a failed retry is announced again")

        let working = ControlServiceStatus(server: ControlSocketServer(socketURL: socketURL, store: store))
        XCTAssertTrue(working.start())
        XCTAssertEqual(working.state, .listening)
        XCTAssertNil(working.failureReason)
        working.stop()
        XCTAssertEqual(working.state, .notStarted)
    }

    @MainActor
    private static func runCLICommand(binary: URL, socketPath: String, args: [String]) async throws -> [String: Any] {
        let outData = try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = binary
            proc.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["XDIAL_SOCKET"] = socketPath
            proc.environment = env
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                throw NSError(domain: "XDialCLITest", code: Int(proc.terminationStatus))
            }
            return pipe.fileHandleForReading.readDataToEndOfFile()
        }.value
        let obj = try JSONSerialization.jsonObject(with: outData)
        return try XCTUnwrap(obj as? [String: Any])
    }

    @MainActor
    private static func sendSocketRequest(socketPath: String, line: String) async throws -> [String: Any] {
        let jsonSlice = try await Task.detached(priority: .userInitiated) {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { Darwin.close(fd) }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(socketPath.utf8CString)
            withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
                for (i, b) in bytes.enumerated() {
                    rawPtr.storeBytes(of: b, toByteOffset: i, as: CChar.self)
                }
            }
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }

            let payload = Data((line + "\n").utf8)
            _ = payload.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress, payload.count, 0)
            }

            var responseData = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = buf.withUnsafeMutableBytes { raw in
                    Darwin.recv(fd, raw.baseAddress, raw.count, 0)
                }
                if n > 0 {
                    responseData.append(contentsOf: buf[0..<n])
                    if responseData.contains(0x0A) {
                        break
                    }
                } else {
                    break
                }
            }

            let lineEnd = responseData.firstIndex(of: 0x0A) ?? responseData.endIndex
            return responseData.subdata(in: 0..<lineEnd)
        }.value

        let object = try JSONSerialization.jsonObject(with: jsonSlice)
        return try XCTUnwrap(object as? [String: Any])
    }
}

final class UpdateReleaseModelTests: XCTestCase {
    private let sampleManifestJSON = """
    {
      "schema_version": 1,
      "bundle_id": "com.kafeifei.xdial.app",
      "channels": {
        "stable": {
          "latest_version": "3.1.0",
          "download_url": "https://updates.xdial.app/v3/XDial-3.1.0.dmg",
          "sha256": "abc123",
          "release_notes": "Stability fixes",
          "withdrawn_versions": [
            {
              "version": "3.0.9",
              "rollback_target": "3.0.8",
              "reason": "Critical DNS regression",
              "rollback_download_url": "https://updates.xdial.app/v3/XDial-3.0.8.dmg",
              "rollback_sha256": "deadbeef"
            }
          ]
        },
        "beta": {
          "latest_version": "3.2.0-beta.1",
          "download_url": "https://updates.xdial.app/v3/XDial-3.2.0-beta.1.dmg",
          "sha256": "beta123"
        }
      }
    }
    """.data(using: .utf8)!

    func testStableAndBetaChannelUpgrades() throws {
        let manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: sampleManifestJSON)

        let stableUpgrade = manifest.evaluate(
            currentVersion: "3.0.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false
        )
        guard case .updateAvailable(let cur, let target, _, _, _, let ch) = stableUpgrade else {
            return XCTFail("Expected updateAvailable, got \(stableUpgrade)")
        }
        XCTAssertEqual(cur, "3.0.0")
        XCTAssertEqual(target, "3.1.0")
        XCTAssertEqual(ch, .stable)

        let stableUpToDate = manifest.evaluate(
            currentVersion: "3.1.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false
        )
        XCTAssertEqual(stableUpToDate, .upToDate(currentVersion: "3.1.0", channel: .stable))

        let betaUpgrade = manifest.evaluate(
            currentVersion: "3.1.0",
            channel: .beta,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false
        )
        guard case .updateAvailable(_, let betaTarget, _, _, _, let betaCh) = betaUpgrade else {
            return XCTFail("Expected beta updateAvailable, got \(betaUpgrade)")
        }
        XCTAssertEqual(betaTarget, "3.2.0-beta.1")
        XCTAssertEqual(betaCh, .beta)
    }

    func testWithdrawnVersionTriggersRollbackTarget() throws {
        let manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: sampleManifestJSON)

        let decision = manifest.evaluate(
            currentVersion: "3.0.9",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false
        )
        guard case .rollbackRequired(let current, let rollbackTarget, let reason, let url, let sha, _) = decision else {
            return XCTFail("Expected rollbackRequired, got \(decision)")
        }
        XCTAssertEqual(current, "3.0.9")
        XCTAssertEqual(rollbackTarget, "3.0.8")
        XCTAssertEqual(reason, "Critical DNS regression")
        XCTAssertEqual(url?.absoluteString, "https://updates.xdial.app/v3/XDial-3.0.8.dmg")
        XCTAssertEqual(sha, "deadbeef")
        XCTAssertTrue(decision.isRollbackRequired)
    }

    func testIdentityIsolationBlocksDebugAndMismatchedBundleIDs() throws {
        let manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: sampleManifestJSON)

        let debugIsolated = manifest.evaluate(
            currentVersion: "3.0.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.debug",
            isDevelopmentIdentity: true
        )
        guard case .identityIsolated(let curID, let manID, _) = debugIsolated else {
            return XCTFail("Expected identityIsolated for debug identity, got \(debugIsolated)")
        }
        XCTAssertEqual(curID, "com.kafeifei.xdial.debug")
        XCTAssertEqual(manID, "com.kafeifei.xdial.app")
        XCTAssertFalse(debugIsolated.requiresAction)

        let mismatchIsolated = manifest.evaluate(
            currentVersion: "3.0.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.other",
            isDevelopmentIdentity: false
        )
        guard case .identityIsolated = mismatchIsolated else {
            return XCTFail("Expected identityIsolated for bundle mismatch, got \(mismatchIsolated)")
        }
    }

    func testBetaChannelSelectsNewerStableRelease() throws {
        let json = """
        {
          "schema_version": 1,
          "bundle_id": "com.kafeifei.xdial.app",
          "channels": {
            "stable": {
              "latest_version": "3.3.0",
              "build_number": 330,
              "download_url": "https://updates.xdial.app/v3/XDial-3.3.0.dmg",
              "sha256": "stable330"
            },
            "beta": {
              "latest_version": "3.2.0-beta.1",
              "build_number": 320,
              "download_url": "https://updates.xdial.app/v3/XDial-3.2.0-beta.1.dmg",
              "sha256": "beta320"
            }
          }
        }
        """.data(using: .utf8)!

        let manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: json)
        let decision = manifest.evaluate(
            currentVersion: "3.1.0",
            channel: .beta,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false
        )
        guard case .updateAvailable(_, let target, let downloadURL, let sha, _, let channel) = decision else {
            return XCTFail("Expected beta to select newer stable updateAvailable, got \(decision)")
        }
        XCTAssertEqual(target, "3.3.0")
        XCTAssertEqual(downloadURL?.absoluteString, "https://updates.xdial.app/v3/XDial-3.3.0.dmg")
        XCTAssertEqual(sha, "stable330")
        XCTAssertEqual(channel, .beta)
    }

    func testBuildNumberDowngradeRejectedAndSameSemVerHigherBuildOffered() throws {
        let json = """
        {
          "schema_version": 1,
          "bundle_id": "com.kafeifei.xdial.app",
          "channels": {
            "stable": {
              "latest_version": "3.1.0",
              "build_number": 200,
              "download_url": "https://updates.xdial.app/v3/XDial-3.1.0.dmg",
              "sha256": "abc200"
            }
          }
        }
        """.data(using: .utf8)!

        let manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: json)

        let downgraded = manifest.evaluate(
            currentVersion: "3.0.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false,
            currentBuildNumber: 250
        )
        XCTAssertEqual(downgraded, .upToDate(currentVersion: "3.0.0", channel: .stable))

        let sameSemVerNewerBuild = manifest.evaluate(
            currentVersion: "3.1.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false,
            currentBuildNumber: 150
        )
        guard case .updateAvailable(let cur, let target, _, _, _, let ch) = sameSemVerNewerBuild else {
            return XCTFail("Expected updateAvailable for higher build_number, got \(sameSemVerNewerBuild)")
        }
        XCTAssertEqual(cur, "3.1.0")
        XCTAssertEqual(target, "3.1.0")
        XCTAssertEqual(ch, .stable)

        let sameBuild = manifest.evaluate(
            currentVersion: "3.1.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false,
            currentBuildNumber: 200
        )
        XCTAssertEqual(sameBuild, .upToDate(currentVersion: "3.1.0", channel: .stable))
    }

    func testMalformedManifestMissingRequiredFieldsThrows() {
        let missingSchema = """
        {
          "bundle_id": "com.kafeifei.xdial.app",
          "channels": {}
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(UpdateReleaseManifest.self, from: missingSchema))

        let missingBundleID = """
        {
          "schema_version": 1,
          "channels": {}
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(UpdateReleaseManifest.self, from: missingBundleID))

        let emptyBundleID = """
        {
          "schema_version": 1,
          "bundle_id": "   ",
          "channels": {}
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(UpdateReleaseManifest.self, from: emptyBundleID))

        let unsupportedSchema = """
        {
          "schema_version": 2,
          "bundle_id": "com.kafeifei.xdial.app",
          "channels": {}
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(UpdateReleaseManifest.self, from: unsupportedSchema))
    }

    @MainActor
    func testVerifySHA256ValidatesDigests() {
        let payload = Data("hello".utf8)
        let validLower = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        let validUpper = "2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824"
        let wrongDigest = "0000000000000000000000000000000000000000000000000000000000000000"

        XCTAssertTrue(UpdateReleaseManager.verifySHA256(of: payload, expectedHex: validLower))
        XCTAssertTrue(UpdateReleaseManager.verifySHA256(of: payload, expectedHex: " \(validUpper)\n"))
        XCTAssertFalse(UpdateReleaseManager.verifySHA256(of: payload, expectedHex: wrongDigest))
        XCTAssertFalse(UpdateReleaseManager.verifySHA256(of: payload, expectedHex: "not-a-sha256"))
    }

    func testNonHTTPSDownloadURLAndNegativeSemVerAreRejected() throws {
        XCTAssertNil(SemanticVersion(parsing: "-1.0.0"))
        XCTAssertNil(SemanticVersion(parsing: "+3.1.0"))
        XCTAssertNil(SemanticVersion(parsing: "3.-1.0"))

        let insecureFeedJSON = """
        {
          "schema_version": 1,
          "bundle_id": "com.kafeifei.xdial.app",
          "channels": {
            "stable": {
              "latest_version": "3.5.0",
              "download_url": "http://insecure.example.com/XDial-3.5.0.dmg",
              "sha256": "abc"
            }
          }
        }
        """.data(using: .utf8)!
        let manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: insecureFeedJSON)
        let decision = manifest.evaluate(
            currentVersion: "3.0.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false
        )
        XCTAssertEqual(decision, .upToDate(currentVersion: "3.0.0", channel: .stable))
    }

    @MainActor
    func testLiveSingleChannelManifestDecodingAndChannelURLs() throws {
        XCTAssertEqual(
            UpdateReleaseManager.manifestURL(for: .stable).absoluteString,
            "https://saymiao.github.io/xdial-updates/stable.json"
        )
        XCTAssertEqual(
            UpdateReleaseManager.manifestURL(for: .beta).absoluteString,
            "https://saymiao.github.io/xdial-updates/beta.json"
        )

        let liveSingleChannelJSON = """
        {
          "version": "3.1.2",
          "build": 312,
          "downloadURL": "https://saymiao.github.io/xdial-updates/XDial-3.1.2.dmg",
          "sha256": "abc123def456",
          "notes": "Hotfix release"
        }
        """.data(using: .utf8)!

        let manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: liveSingleChannelJSON)
        let decision = manifest.evaluate(
            currentVersion: "3.1.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false,
            currentBuildNumber: 310
        )
        guard case .updateAvailable(let cur, let target, let url, let sha, let notes, let ch) = decision else {
            return XCTFail("Expected updateAvailable from live single-channel JSON, got \(decision)")
        }
        XCTAssertEqual(cur, "3.1.0")
        XCTAssertEqual(target, "3.1.2")
        XCTAssertEqual(url?.absoluteString, "https://saymiao.github.io/xdial-updates/XDial-3.1.2.dmg")
        XCTAssertEqual(decision.actionDownloadURL?.absoluteString, "https://saymiao.github.io/xdial-updates/XDial-3.1.2.dmg")
        XCTAssertEqual(sha, "abc123def456")
        XCTAssertEqual(notes, "Hotfix release")
        XCTAssertEqual(ch, .stable)
    }
}

final class HostSingleInstanceLockTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-lock-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    func testSecondInstanceLockFailsUntilFirstReleases() {
        let lockURL = tempDirectory
            .appendingPathComponent("run", isDirectory: true)
            .appendingPathComponent("host.lock", isDirectory: false)

        let first = HostSingleInstanceLock()
        let second = HostSingleInstanceLock()
        defer {
            second.release()
            first.release()
        }

        XCTAssertTrue(first.tryAcquire(lockURL: lockURL))
        XCTAssertFalse(second.tryAcquire(lockURL: lockURL))

        first.release()
        XCTAssertTrue(second.tryAcquire(lockURL: lockURL))
    }
}

final class BrandAndScenarioIconTests: XCTestCase {
    private let menuBarPixels = 128
    private var unit: CGFloat { CGFloat(menuBarPixels) / MenuBarStatusIcon.designGrid }
    private let holes: [(CGFloat, CGFloat)] = [
        (11.9, 5.75), (9.16, 3.65), (5.75, 4.1),
        (3.65, 6.84), (4.1, 10.25), (6.84, 12.35),
    ]

    func testPrimaryAndDockIconsUseSlateRotaryDialInsideRoundedTile() throws {
        let primary = try render(AppIcon.primary(size: 128, connected: true))
        XCTAssertLessThan(primary.colorAt(x: 1, y: 1)?.alphaComponent ?? 1, 0.05)
        XCTAssertLessThan(primary.colorAt(x: 126, y: 126)?.alphaComponent ?? 1, 0.05)

        let tile = try XCTUnwrap(primary.colorAt(x: 20, y: 20)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(tile.alphaComponent, 0.99)
        XCTAssertLessThan(tile.brightnessComponent, 0.45)
        XCTAssertGreaterThan(tile.blueComponent, tile.redComponent + 0.06)

        let dialCenter = try XCTUnwrap(primary.colorAt(x: 64, y: 64)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(dialCenter.brightnessComponent, 0.9)

        // Connection state must use luminance rather than success green.
        for connected in [false, true] {
            let bmp = try render(AppIcon.primary(size: 128, connected: connected))
            for y in 0..<bmp.pixelsHigh {
                for x in 0..<bmp.pixelsWide {
                    guard let c = bmp.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else {
                        continue
                    }
                    let isPineGreen = c.greenComponent > c.redComponent + 0.08
                        && c.greenComponent > c.blueComponent + 0.025
                    XCTAssertFalse(isPineGreen, "Rotary dial icon must not use green tinting")
                }
            }
        }

        // Dock gear badge + shadow must stay strictly inside the 824/1024 rounded tile.
        let dock = try render(AppIcon.dock(size: 128, connected: true))
        for (x, y) in [(122, 6), (118, 60), (60, 4), (124, 124), (4, 4)] {
            XCTAssertLessThan(dock.colorAt(x: x, y: y)?.alphaComponent ?? 1, 0.02)
        }
        let badge = try XCTUnwrap(dock.colorAt(x: 93, y: 93)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(badge.brightnessComponent, 0.85)
    }

    func testMenuBarStatusIconStatesPulseAndBadges() throws {
        XCTAssertEqual(
            MenuBarStatusIcon.image(connection: .connected, badge: .none, menuBarTone: .light).size,
            NSSize(width: 20, height: 20)
        )
        XCTAssertTrue(MenuBarStatusIcon.image(connection: .connected, badge: .none, menuBarTone: .light).isTemplate)
        XCTAssertTrue(MenuBarStatusIcon.image(connection: .disconnected, badge: .error, menuBarTone: .dark).isTemplate)
        XCTAssertFalse(MenuBarStatusIcon.image(connection: .connected, badge: .update, menuBarTone: .dark).isTemplate)
        XCTAssertEqual(MenuBarStatusIcon.Badge.resolve(hasError: true, updateAvailable: true), .error)

        let disconnected = try renderMenuBar(.disconnected, badge: .none)
        XCTAssertEqual(alpha(disconnected, x: 8, y: 1.8), 0.45, accuracy: 0.05)
        XCTAssertLessThan(alpha(disconnected, x: 8, y: 8), 0.05)
        for (x, y) in holes {
            XCTAssertEqual(alpha(disconnected, x: x, y: y), 0.45, accuracy: 0.05)
        }

        let connected = try renderMenuBar(.connected, badge: .none)
        XCTAssertGreaterThan(alpha(connected, x: 8, y: 8), 0.9)
        for (x, y) in holes {
            XCTAssertLessThan(alpha(connected, x: x, y: y), 0.1)
        }
        XCTAssertLessThan(alpha(connected, x: 10.97, y: 10.97), 0.1)

        let frame0 = try renderMenuBar(.connecting, badge: .none, animationFrame: 0)
        let frameHalf = try renderMenuBar(.connecting, badge: .none, animationFrame: MenuBarStatusIcon.animationFramesPerCycle / 2)
        XCTAssertEqual(alpha(frame0, x: 11.9, y: 5.75), 0.25, accuracy: 0.05)
        XCTAssertGreaterThan(alpha(frameHalf, x: 11.9, y: 5.75), 0.95)
    }

    func testScenarioIconCatalogResolvesLegacyKeysAndAutoNames() {
        XCTAssertEqual(
            ScenarioIconCatalog.symbolName(for: XDialScenario(id: "1", name: "公司办公", icon: nil)),
            "building.2"
        )
        XCTAssertEqual(
            ScenarioIconCatalog.symbolName(for: XDialScenario(id: "2", name: "全季", icon: nil)),
            "bed.double"
        )
        XCTAssertEqual(
            ScenarioIconCatalog.symbolName(for: XDialScenario(id: "3", name: "自定义", icon: "office")),
            "building.2"
        )
        XCTAssertEqual(
            ScenarioIconCatalog.symbolName(for: XDialScenario(id: "4", name: "自定义", icon: "regional")),
            "globe.asia.australia"
        )
        XCTAssertEqual(
            ScenarioIconCatalog.symbolName(for: XDialScenario(id: "5", name: "默认直连", icon: "direct")),
            "arrow.left.arrow.right"
        )
    }

    private func render(_ image: NSImage) throws -> NSBitmapImageRep {
        let pixels = Int(image.size.width)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw CocoaError(.coderInvalidValue)
        }
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(
            in: NSRect(origin: .zero, size: image.size),
            from: NSRect(origin: .zero, size: image.size),
            operation: .copy,
            fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    private func renderMenuBar(
        _ connection: MenuBarStatusIcon.ConnectionState,
        badge: MenuBarStatusIcon.Badge,
        tone: MenuBarStatusIcon.MenuBarTone = .light,
        animationFrame: Int = 0
    ) throws -> NSBitmapImageRep {
        let image = MenuBarStatusIcon.image(
            connection: connection,
            badge: badge,
            menuBarTone: tone,
            animationFrame: animationFrame
        )
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: menuBarPixels,
            pixelsHigh: menuBarPixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw CocoaError(.coderInvalidValue)
        }
        bitmap.size = NSSize(width: menuBarPixels, height: menuBarPixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(
            in: NSRect(x: 0, y: 0, width: menuBarPixels, height: menuBarPixels),
            from: .zero,
            operation: .sourceOver,
            fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    private func alpha(_ bitmap: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> CGFloat {
        bitmap.colorAt(x: Int(x * unit), y: Int(y * unit))?.usingColorSpace(.sRGB)?.alphaComponent ?? 0
    }
}

@MainActor
private final class MockSystemExtensionStatusProvider: SystemExtensionStatusProviding {
    var statusSummaryForDoctor: String
    var isExtensionReadyForDoctor: Bool
    var refreshCallCount: Int = 0
    var onRefresh: (@MainActor (MockSystemExtensionStatusProvider) -> Void)?

    init(summary: String, ready: Bool) {
        self.statusSummaryForDoctor = summary
        self.isExtensionReadyForDoctor = ready
    }

    func refreshStatusForDoctor() async {
        refreshCallCount += 1
        onRefresh?(self)
    }
}

private final class MockMacCoreBridge: CoreDriving, Sendable {
    func validateLibrary(_ library: XDialLibrary) throws {
        _ = library
    }

    func compileScenario(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        includeLocalPort: Bool
    ) throws -> CompiledScenarioPayload {
        _ = (credentials, workingDir, includeLocalPort)
        let name = library.scenarios.first(where: { $0.id == scenarioID })?.name ?? scenarioID
        return CompiledScenarioPayload(scenarioID: scenarioID, scenarioName: name, singBoxJSON: "{}")
    }

    func explainTarget(_ library: XDialLibrary, scenarioID: String, target: String) throws -> ExplainReport {
        ExplainReport(scenarioID: scenarioID, target: target, routeTargetID: XDialConstants.lineDirect)
    }

    func parseSubscription(
        content: Data,
        sourceID: String,
        sourceName: String,
        sourceURL: String,
        linesOnly: Bool
    ) throws -> SubscriptionImportResult {
        _ = (content, linesOnly)
        return SubscriptionImportResult(source: XDialSource(id: sourceID, name: sourceName, url: sourceURL))
    }

    func refreshSubscription(
        library: XDialLibrary,
        credentials: [String: String],
        sourceID: String,
        content: Data
    ) throws -> SubscriptionRefreshResult {
        _ = (sourceID, content)
        return SubscriptionRefreshResult(library: library, credentials: credentials)
    }

    func migrateLegacyVault(encryptedData: Data, keyData: Data) throws -> MigrationSummary {
        _ = (encryptedData, keyData)
        return MigrationSummary(library: XDialLibrary.defaultLibrary())
    }
}

#if canImport(Libbox)
private final class DummyServerHandler: NSObject, LibboxCommandServerHandlerProtocol, @unchecked Sendable {
    func serviceStop() throws {}
    func serviceReload() throws {}
    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let s = LibboxSystemProxyStatus()
        s.available = false
        s.enabled = false
        return s
    }
    func setSystemProxyEnabled(_ enabled: Bool) throws { _ = enabled }
    func triggerNativeCrash() throws {}
    func writeDebugMessage(_ message: String?) { _ = message }
    func connectSSHAgent(_ ret0_: UnsafeMutablePointer<Int32>?) throws {
        _ = ret0_
        throw NSError(domain: "test", code: 1)
    }
}

final class LibboxCommandStreamE2ETests: XCTestCase {
    @MainActor
    func testLiveLibboxCommandServerAndClientStreamRoundTrip() async throws {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-libbox-e2e-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let bridge = LibboxCoreBridge()
        var lib = XDialLibrary.defaultLibrary()
        lib.lines.append(XDialLine(
            id: "hk-socks",
            name: "HK SOCKS",
            type: XDialConstants.lineTypeSOCKS,
            server: "127.0.0.1",
            serverPort: 19999
        ))
        lib.groups.append(XDialLineGroup(
            id: "auto-grp",
            name: "优选组",
            mode: XDialConstants.groupModeSelector,
            members: ["hk-socks", XDialConstants.lineDirect],
            selected: XDialConstants.lineDirect
        ))
        lib.scenarios = [
            XDialScenario(id: "work", name: "办公", icon: "briefcase", finalLineID: "auto-grp")
        ]
        lib.settings.activeScenarioID = "work"
        lib.settings.localMixedPort = 0

        let compiled = try bridge.compileScenario(
            lib,
            credentials: [:],
            scenarioID: "work",
            workingDir: "",
            includeLocalPort: false
        )

        // Strip TUN inbound so we exercise real LibboxCommandServer + ExtensionPlatformInterface + CommandStreamManager
        // without opening a host utun device.
        var configObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(compiled.singBoxJSON.utf8)) as? [String: Any]
        )
        configObj["inbounds"] = []
        let nonTunData = try JSONSerialization.data(withJSONObject: configObj)
        let nonTunJSON = try XCTUnwrap(String(data: nonTunData, encoding: .utf8))

        var listenPort: Int32 = 0
        var portErr: NSError?
        XCTAssertTrue(LibboxAvailablePort(39100, &listenPort, &portErr))
        XCTAssertNil(portErr)
        let secret = LibboxRandomHex(32)?.value ?? "0123456789abcdef0123456789abcdef"

        let setup = LibboxSetupOptions()
        setup.basePath = workDir.path
        setup.workingPath = workDir.appendingPathComponent("working").path
        setup.tempPath = workDir.appendingPathComponent("tmp").path
        setup.commandServerListenPort = listenPort
        setup.commandServerSecret = secret
        setup.crashReportSource = "test"
        setup.logMaxLines = 200
        var setupErr: NSError?
        XCTAssertTrue(LibboxSetup(setup, &setupErr))
        XCTAssertNil(setupErr)

        let dummyProvider = NEPacketTunnelProvider()
        let platform = ExtensionPlatformInterface(provider: dummyProvider)
        let handler = DummyServerHandler()
        var srvErr: NSError?
        let server = try XCTUnwrap(LibboxNewCommandServer(handler, platform, &srvErr))
        XCTAssertNil(srvErr)

        try server.start()
        defer {
            platform.stopMonitoring()
            try? server.closeService()
            server.close()
        }

        try server.startOrReloadService(nonTunJSON, options: LibboxOverrideOptions())

        let streamManager = CommandStreamManager()
        defer { streamManager.disconnect() }

        streamManager.connect(handshake: TunnelHandshakeResponse(
            commandPort: Int(listenPort),
            commandSecret: secret,
            scenarioID: "work",
            lastError: nil
        ))

        for _ in 0..<40 {
            if streamManager.isConnected && !streamManager.groups.isEmpty {
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        XCTAssertTrue(streamManager.isConnected, "CommandStreamManager failed to connect: \(streamManager.lastError ?? "nil")")
        let groupSnap = try XCTUnwrap(streamManager.groups.first(where: { $0.tag == "auto-grp" }))
        XCTAssertEqual(groupSnap.selected, XDialConstants.lineDirect)

        try await streamManager.selectOutbound(groupTag: "auto-grp", outboundTag: "hk-socks")

        for _ in 0..<30 {
            if streamManager.groups.first(where: { $0.tag == "auto-grp" })?.selected == "hk-socks" {
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        XCTAssertEqual(
            streamManager.groups.first(where: { $0.tag == "auto-grp" })?.selected,
            "hk-socks"
        )
        XCTAssertFalse(streamManager.logs.isEmpty, "Expected real sing-box logs over LibboxCommandClient stream")
    }
}

final class RealLibboxCoreBridgeContractTests: XCTestCase {
    /// Reproduces the "delete a source whose groups are nested in the user's own groups" failure
    /// against the real Go validator: the library the old cascade produced is rejected, the one the
    /// current cascade produces is accepted (`saveLibrary` validates with the real core).
    @MainActor
    func testRealGoValidationAcceptsSourceDeleteWithNestedGroupReferences() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-real-delete-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bridge = LibboxCoreBridge()
        let secretStore = InMemorySecretStore()
        let store = AppStore(
            libraryStore: LibraryStore(
                fileURL: tempDir.appendingPathComponent("library.enc"),
                legacyProfilesURL: nil,
                secretStore: secretStore,
                keychainAccessGroup: nil
            ),
            secretStore: secretStore,
            coreBridge: bridge,
            tunnelController: TunnelController(backend: SimulatedTunnelBackend())
        )
        await store.bootstrap()
        XCTAssertTrue(store.isBootstrapped)

        func socks(_ id: String, sourceID: String? = nil) -> XDialLine {
            XDialLine(
                id: id,
                name: id,
                sourceID: sourceID,
                type: XDialConstants.lineTypeSOCKS,
                server: "198.51.100.10",
                serverPort: 1080
            )
        }
        try store.upsertSource(XDialSource(
            id: "src-a",
            name: "机场 A",
            kind: XDialConstants.sourceSubscription,
            url: "https://sub.example.com/a"
        ))
        try store.upsertLine(socks("a1", sourceID: "src-a"))
        try store.upsertLine(socks("mine"))
        try store.upsertGroup(XDialLineGroup(
            id: "src-a-auto",
            name: "A 自动",
            mode: XDialConstants.groupModeURLTest,
            followSourceID: "src-a"
        ))
        try store.upsertGroup(XDialLineGroup(
            id: "nested",
            name: "嵌套",
            mode: XDialConstants.groupModeSelector,
            members: ["src-a-auto", "mine"],
            selected: "src-a-auto"
        ))
        try store.upsertGroup(XDialLineGroup(
            id: "only-source",
            name: "只含机场",
            mode: XDialConstants.groupModeSelector,
            members: ["src-a-auto"]
        ))
        try store.upsertScenario(XDialScenario(id: "main", name: "主场景", finalLineID: "nested"))
        try store.upsertScenario(XDialScenario(id: "side", name: "副场景", finalLineID: "only-source"))

        // What the old cascade left behind: the source's groups are gone but still listed as members.
        var oldOutcome = store.library
        oldOutcome.sources.removeAll { $0.id == "src-a" }
        oldOutcome.lines.removeAll { $0.sourceID == "src-a" }
        oldOutcome.groups.removeAll { $0.followSourceID == "src-a" }
        for index in oldOutcome.groups.indices {
            oldOutcome.groups[index].members?.removeAll { $0 == "a1" }
        }
        XCTAssertThrowsError(try bridge.validateLibrary(oldOutcome)) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("不存在的成员"),
                "Unexpected validation error: \(error.localizedDescription)"
            )
        }

        // A plain delete would have to remove a group of the user's own: it asks for force.
        XCTAssertThrowsError(try store.deleteSource(id: "src-a")) { error in
            XCTAssertTrue(AppStoreError.isDeletionRequiringForce(error))
        }
        XCTAssertTrue(store.library.sources.contains { $0.id == "src-a" })

        try store.deleteSource(id: "src-a", forceCascade: true)
        XCTAssertNoThrow(try bridge.validateLibrary(store.library))
        XCTAssertEqual(store.library.groups.map(\.id), ["nested"])
        XCTAssertEqual(store.library.groups.first?.members, ["mine"])
        XCTAssertEqual(store.library.groups.first?.selected, "mine")
        XCTAssertEqual(store.library.scenarios.first { $0.id == "main" }?.finalLineID, "nested")
        XCTAssertEqual(store.library.scenarios.first { $0.id == "side" }?.finalLineID, XDialConstants.lineDirect)

        // Deleting a line whose group membership carried the selection passes real validation too.
        try store.upsertLine(socks("other"))
        try store.upsertGroup(XDialLineGroup(
            id: "nested",
            name: "嵌套",
            mode: XDialConstants.groupModeSelector,
            members: ["mine", "other"],
            selected: "other"
        ))
        try store.deleteLine(id: "other")
        XCTAssertEqual(store.library.groups.first?.members, ["mine"])
        XCTAssertEqual(store.library.groups.first?.selected, "mine")
        XCTAssertNoThrow(try bridge.validateLibrary(store.library))
    }

    @MainActor
    func testRealGoCoreBridgeExplainCompileImportAndCacheContracts() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-real-bridge-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bridge = LibboxCoreBridge()
        let vaultURL = tempDir.appendingPathComponent("library.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: bridge,
            tunnelController: TunnelController(backend: SimulatedTunnelBackend())
        )
        await store.bootstrap()

        // 1. Real Go ImportSubscriptionToLibrary (uppercase VMESS:// + SS SIP002) -> Swift Codable decode
        let vmessPayload = Data(#"{"v":"2","ps":"HK VMess","add":"hk.example.com","port":"443","id":"11111111-1111-1111-1111-111111111111","aid":"0","net":"ws","type":"none","host":"hk.example.com","path":"/ws","tls":"tls"}"#.utf8)
            .base64EncodedString()
        let uriSub = Data("VMESS://\(vmessPayload)\n".utf8)
        let importedSource = try await store.importSubscriptionAsync(
            content: uriSub,
            name: "测试机场",
            sourceURL: "https://sub.example.com/v1"
        )
        XCTAssertEqual(importedSource.name, "测试机场")
        let hkLine = try XCTUnwrap(store.library.lines.first(where: { $0.name == "HK VMess" }))
        XCTAssertEqual(hkLine.type, XDialConstants.lineTypeVMess)

        // 2. Add Tailscale line, inline rule-sets (domain + pure-IP), and scenario with inverted rules
        try store.upsertLine(XDialLine(
            id: "ts-corp",
            name: "公司 Tailnet",
            type: XDialConstants.lineTypeTailscale,
            tailscale: XDialTailscaleOptions(stateDirectory: tempDir.appendingPathComponent("ts").path, domains: ["corp.internal"])
        ))
        try store.upsertRuleSet(XDialRuleSet(
            id: "rs-github",
            name: "GitHub 域名",
            kind: XDialConstants.ruleSetInline,
            domainSuffixes: ["github.com"]
        ))
        try store.upsertRuleSet(XDialRuleSet(
            id: "rs-cn",
            name: "国内域名",
            kind: XDialConstants.ruleSetInline,
            domainSuffixes: ["cn"]
        ))
        try store.upsertRuleSet(XDialRuleSet(
            id: "rs-corp-cidr",
            name: "办公内网段",
            kind: XDialConstants.ruleSetInline,
            ipCIDRs: ["10.88.0.0/16"]
        ))
        try store.upsertScenario(XDialScenario(
            id: "dev",
            name: "开发分流",
            rules: [
                XDialScenarioRule(ruleSetID: "rs-github", lineID: hkLine.id),
                XDialScenarioRule(ruleSetID: "rs-cn", lineID: hkLine.id, invert: true),
                XDialScenarioRule(ruleSetID: "rs-corp-cidr", lineID: "ts-corp")
            ],
            finalLineID: XDialConstants.lineDirect
        ))

        // 3. Real Go CompileScenarioWithCache + CheckSingBoxConfig + ComputeRuntimeFingerprint
        let cacheDir = tempDir.appendingPathComponent("rs-cache", isDirectory: true)
        let remoteRuleJSON = Data(#"{"version":1,"rules":[{"domain_suffix":["openai.com"]}]}"#.utf8)
        let cachedMeta = try bridge.cacheRemoteRuleSet(
            cacheDir: cacheDir.path,
            url: "https://rules.example.com/openai.json",
            formatHint: "source",
            content: remoteRuleJSON,
            maxBytes: 1024 * 1024
        )
        XCTAssertTrue(cachedMeta.hasDomain)
        XCTAssertFalse(cachedMeta.hasIP)

        let compiled = try bridge.compileScenarioWithCache(
            store.library,
            credentials: store.credentials,
            scenarioID: "dev",
            workingDir: tempDir.path,
            ruleSetCacheDir: cacheDir.path,
            includeLocalPort: false
        )
        XCTAssertFalse(compiled.runtimeFingerprint.isEmpty)
        XCTAssertTrue(compiled.singBoxJSON.contains(".ts.net"))
        let fp = try bridge.computeRuntimeFingerprint(
            store.library,
            credentials: store.credentials,
            scenarioID: "dev",
            workingDir: tempDir.path,
            ruleSetCacheDir: cacheDir.path,
            includeLocalPort: false
        )
        XCTAssertEqual(fp, compiled.runtimeFingerprint)

        // 4. Real Go ExplainTarget -> Swift ExplainReport + AppStore name enrichment
        let tsReport = try await store.explainAsync(target: "nas.tailnet.ts.net", scenarioID: "dev")
        XCTAssertEqual(tsReport.routeTargetID, "ts-corp")
        XCTAssertEqual(tsReport.routeTargetName, "公司 Tailnet")
        XCTAssertFalse(tsReport.isFallback)

        let ghReport = try store.explain(target: "https://api.github.com/v1", scenarioID: "dev")
        XCTAssertEqual(ghReport.routeTargetID, hkLine.id)
        XCTAssertEqual(ghReport.routeTargetName, "HK VMess")
        XCTAssertEqual(ghReport.matchedRuleSetID, "rs-github")
        XCTAssertEqual(ghReport.matchedRuleSetName, "GitHub 域名")
        XCTAssertFalse(ghReport.isFallback)

        let cnFallbackReport = try store.explain(target: "baidu.cn", scenarioID: "dev")
        XCTAssertEqual(cnFallbackReport.routeTargetID, XDialConstants.lineDirect)
        XCTAssertTrue(cnFallbackReport.isFallback)

        // Raw IP literal does NOT falsely trigger pure-domain `!cn` rule — falls through to final direct!
        let ipFallbackReport = try store.explain(target: "223.5.5.5", scenarioID: "dev")
        XCTAssertEqual(ipFallbackReport.targetKind, "ip")
        XCTAssertEqual(ipFallbackReport.routeTargetID, XDialConstants.lineDirect)
        XCTAssertTrue(ipFallbackReport.isFallback)
    }
}
#endif

final class ExtensionPlatformSockaddrSafetyTests: XCTestCase {
    func testUnalignedAndTrimmedSockaddrFormatting() throws {
        // 1-byte misaligned raw storage to guard against alignment assumptions on packed getifaddrs buffers.
        let rawStorage = UnsafeMutableRawBufferPointer.allocate(byteCount: 128, alignment: 16)
        defer { rawStorage.deallocate() }
        rawStorage.initializeMemory(as: UInt8.self, repeating: 0xAA)

        // 1. Misaligned IPv4 address (198.51.100.42) + BSD trimmed sa_len = 7 /24 netmask (255.255.255)
        // Notice byte offset 7 of the mask (just past sa_len = 7) is poisoned with 0xFF to prove we honor sa_len!
        let v4AddrBase = rawStorage.baseAddress!.advanced(by: 1)
        let v4AddrBytes: [UInt8] = [16, UInt8(AF_INET), 0, 0, 198, 51, 100, 42, 0, 0, 0, 0, 0, 0, 0, 0]
        for (i, b) in v4AddrBytes.enumerated() {
            v4AddrBase.storeBytes(of: b, toByteOffset: i, as: UInt8.self)
        }

        let v4MaskBase = rawStorage.baseAddress!.advanced(by: 19)
        let v4MaskBytes: [UInt8] = [7, UInt8(AF_INET), 0, 0, 255, 255, 255, 255]
        for (i, b) in v4MaskBytes.enumerated() {
            v4MaskBase.storeBytes(of: b, toByteOffset: i, as: UInt8.self)
        }

        let v4AddrPtr = v4AddrBase.assumingMemoryBound(to: sockaddr.self)
        let v4MaskPtr = v4MaskBase.assumingMemoryBound(to: sockaddr.self)
        XCTAssertEqual(
            ExtensionPlatformInterface.formatIPv4CIDR(addr: v4AddrPtr, mask: v4MaskPtr),
            "198.51.100.42/24"
        )

        // 2. Misaligned IPv6 address (2001:db8::42) + BSD trimmed sa_len = 16 /64 netmask (poisoned past byte 16)
        let v6AddrBase = rawStorage.baseAddress!.advanced(by: 33)
        var v6AddrBytes = [UInt8](repeating: 0, count: 28)
        v6AddrBytes[0] = 28
        v6AddrBytes[1] = UInt8(AF_INET6)
        v6AddrBytes[8] = 0x20
        v6AddrBytes[9] = 0x01
        v6AddrBytes[10] = 0x0d
        v6AddrBytes[11] = 0xb8
        v6AddrBytes[23] = 0x42
        for (i, b) in v6AddrBytes.enumerated() {
            v6AddrBase.storeBytes(of: b, toByteOffset: i, as: UInt8.self)
        }

        let v6MaskBase = rawStorage.baseAddress!.advanced(by: 65)
        var v6MaskBytes = [UInt8](repeating: 0xFF, count: 28)
        v6MaskBytes[0] = 16 // Trimmed at 16 bytes (8-byte header + 8 bytes of 0xFF = /64)
        v6MaskBytes[1] = UInt8(AF_INET6)
        v6MaskBytes[2] = 0
        v6MaskBytes[3] = 0
        for (i, b) in v6MaskBytes.enumerated() {
            v6MaskBase.storeBytes(of: b, toByteOffset: i, as: UInt8.self)
        }

        let v6AddrPtr = v6AddrBase.assumingMemoryBound(to: sockaddr.self)
        let v6MaskPtr = v6MaskBase.assumingMemoryBound(to: sockaddr.self)
        XCTAssertEqual(
            ExtensionPlatformInterface.formatIPv6CIDR(addr: v6AddrPtr, mask: v6MaskPtr),
            "2001:db8::42/64"
        )
        let headerBytes = ExtensionPlatformInterface.readIPv6HeaderBytes(addr: v6AddrPtr)
        XCTAssertEqual(headerBytes?.first, 0x20)
        XCTAssertEqual(headerBytes?.second, 0x01)

        // 3. Truncated malformed sockaddr lengths return nil safely instead of reading out of bounds
        v4AddrBase.storeBytes(of: UInt8(6), toByteOffset: 0, as: UInt8.self)
        XCTAssertNil(ExtensionPlatformInterface.formatIPv4Address(addr: v4AddrPtr))
        v6AddrBase.storeBytes(of: UInt8(12), toByteOffset: 0, as: UInt8.self)
        XCTAssertNil(ExtensionPlatformInterface.formatIPv6Address(addr: v6AddrPtr))
        XCTAssertNil(ExtensionPlatformInterface.readIPv6HeaderBytes(addr: v6AddrPtr))

        #if canImport(Libbox)
        // 4. Live host getInterfaces() round-trip through ExtensionPlatformInterface
        let platform = ExtensionPlatformInterface(provider: NEPacketTunnelProvider())
        let iter = try platform.getInterfaces()
        while iter.hasNext() {
            if let iface = iter.next() {
                XCTAssertFalse(iface.name.isEmpty)
                let addrIter = iface.addresses
                while addrIter?.hasNext() == true {
                    let cidr = addrIter?.next() ?? ""
                    XCTAssertTrue(cidr.contains("/"), "Expected CIDR string, got \(cidr)")
                }
            }
        }
        #endif
    }
}

final class MacLegacyReplacementTests: XCTestCase {
    private typealias Installer = AppInstallLocationHelper

    func testRejectsInstallTargetPointingAtDownloadEvenWhenLinkIsBroken() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let target = root.appendingPathComponent("XDial.app")
        let download = root.appendingPathComponent("Download.app")
        try manager.createDirectory(at: download, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        XCTAssertNoThrow(try Installer.requireRealTarget(target))
        try manager.createSymbolicLink(at: target, withDestinationURL: download)
        XCTAssertThrowsError(try Installer.requireRealTarget(target))
        try manager.removeItem(at: download)
        XCTAssertThrowsError(try Installer.requireRealTarget(target))
    }

    func testOnlyKnownLegacyReleaseNeedsOutgoingCommands() throws {
        XCTAssertTrue(try Installer.needsLegacyCleanup(version: "0.9.0", development: false))
        XCTAssertTrue(try Installer.needsLegacyCleanup(version: "0.9.12", development: false))
        XCTAssertFalse(try Installer.needsLegacyCleanup(version: "3.0.0", development: false))
        XCTAssertFalse(try Installer.needsLegacyCleanup(version: "0.9.12", development: true))
        for version in ["0.8.12", "0.9.", "0.9.x", "0.9.1.2", "2.0", ""] {
            XCTAssertThrowsError(try Installer.needsLegacyCleanup(version: version, development: false))
        }
    }

    func testUnsignedLookalikeRejectedEvenWithMatchingPlist() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).app")
        let contents = url.appendingPathComponent("Contents")
        let bin = contents.appendingPathComponent("MacOS")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let info = ["CFBundleIdentifier": BuildIdentity.appBundleID,
                    "CFBundleVersion": "1234", "CFBundleShortVersionString": "0.9.12",
                    "CFBundleExecutable": BuildIdentity.tunnelDisplayName, "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
        let exe = bin.appendingPathComponent(BuildIdentity.tunnelDisplayName)
        XCTAssertTrue(FileManager.default.createFile(atPath: exe.path, contents: Data("#!/bin/sh\nexit 0\n".utf8),
                                                     attributes: [.posixPermissions: 0o755]))
        XCTAssertThrowsError(try Installer.verifiedBundle(at: url))
    }

    func testLegacyCleanupOrderAndAbsentDaemon() throws {
        var loaded = true
        var actions = [String]()
        try Installer.cleanLegacyServices(daemonLoaded: { loaded }) { action in
            actions.append(action.rawValue)
            if action == .daemon { loaded = false }
        }
        XCTAssertEqual(actions, ["--remove-owned-network-configurations", "--prepare-helper-for-replacement"])
        actions.removeAll()
        try Installer.cleanLegacyServices(daemonLoaded: { false }) { actions.append($0.rawValue) }
        XCTAssertEqual(actions, ["--remove-owned-network-configurations"])
        XCTAssertFalse(try Installer.legacyDaemonLoaded(bundleID: "org.example.xdial.test.\(UUID().uuidString)"))
    }

    func testLegacyCleanupStopsAtFirstFailureAndChecksOutstandingDaemon() {
        enum Failure: Error { case failed }
        XCTAssertThrowsError(try Installer.cleanLegacyServices(daemonLoaded: { throw Failure.failed }) { _ in
            XCTFail("A failed status query is not a missing service")
        })
        for step in [Installer.LegacyAction.network, .daemon] {
            var actions = [Installer.LegacyAction]()
            XCTAssertThrowsError(try Installer.cleanLegacyServices(daemonLoaded: { true }) { action in
                actions.append(action)
                if action == step { throw Failure.failed }
            }) { error in
                XCTAssertTrue(error.localizedDescription.contains("旧版和配置仍在"))
            }
            XCTAssertEqual(actions, step == .network ? [.network] : [.network, .daemon])
        }
        XCTAssertThrowsError(try Installer.cleanLegacyServices(daemonLoaded: { true }) { _ in })
    }

    func testLegacySwapFailureLeavesOriginalInPlace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = root.appendingPathComponent("XDial.app")
        let staged = root.appendingPathComponent("Staging.app")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = target.appendingPathComponent("marker")
        try Data("old".utf8).write(to: file)
        XCTAssertThrowsError(try Installer.swapLegacyBundle(at: target, with: staged))
        XCTAssertEqual(try Data(contentsOf: file), Data("old".utf8))
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        try Data("new".utf8).write(to: staged.appendingPathComponent("marker"))
        try Installer.swapLegacyBundle(at: target, with: staged)
        XCTAssertEqual(try Data(contentsOf: file), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("marker")), Data("old".utf8))
    }
}

final class MacHostPolishInvariantsTests: XCTestCase {
    @MainActor
    func testDockCarrierProtocolLaunchPolicyAndSpuriousQuitSuppression() {
        let config = NSWorkspace.OpenConfiguration()
        ApplicationLaunchPolicy.configure(config)
        XCTAssertFalse(config.addsToRecentItems)
        XCTAssertFalse(config.activates)
        XCTAssertTrue(config.createsNewApplicationInstance)

        XCTAssertEqual(
            SettingsDockProxyProtocol.hostPID(in: ["app", "--settings-dock-host-pid=4242"]),
            4242
        )
        XCTAssertNil(SettingsDockProxyProtocol.hostPID(in: ["app", "--other"]))

        // Build-number downgrade guard blocks older builds unless explicitly overridden.
        let rejected = AppInstallLocationHelper.shouldRejectDowngrade(
            installedBuildString: "1796865711",
            candidateBuildString: "1796757845",
            allowOverride: false
        )
        XCTAssertEqual(rejected?.installed, 1796865711)
        XCTAssertEqual(rejected?.candidate, 1796757845)
        XCTAssertNil(AppInstallLocationHelper.shouldRejectDowngrade(
            installedBuildString: "1796757845",
            candidateBuildString: "1796865711",
            allowOverride: false
        ))
        XCTAssertNil(AppInstallLocationHelper.shouldRejectDowngrade(
            installedBuildString: "1796865711",
            candidateBuildString: "1796757845",
            allowOverride: true
        ))

        // Spurious MenuBarExtra scene-removal termination is cancelled when user did not request quit.
        MacHostTerminationPolicy.shared.resetForTesting()
        defer { MacHostTerminationPolicy.shared.resetForTesting() }
        let delegate = MacHostAppDelegate()
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)

        // A confirmed install must finish exchanging bundles before even a normal quit.
        MacHostTerminationPolicy.shared.installing = true
        MacHostTerminationPolicy.shared.markExplicitQuitRequested()
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
        MacHostTerminationPolicy.shared.installing = false
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateNow)
    }

    func testDiagnosticRedactorAndWrappedReleaseManifest() throws {
        let rawLog = "fetch https://sub.example.com/api?token=sec123&flag=1 authkey=tskey-auth-999 password: \"hunter2\""
        let scrubbed = DiagnosticRedactor.redact(rawLog)
        XCTAssertFalse(scrubbed.contains("sec123"))
        XCTAssertFalse(scrubbed.contains("tskey-auth-999"))
        XCTAssertFalse(scrubbed.contains("hunter2"))
        XCTAssertTrue(scrubbed.contains("flag=1"))

        let nullBetaJSON = Data("""
        {
          "schemaVersion": 1,
          "channel": "beta",
          "release": null
        }
        """.utf8)
        let nullBetaManifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: nullBetaJSON)
        XCTAssertEqual(
            nullBetaManifest.evaluate(
                currentVersion: "3.0.0",
                channel: .beta,
                appBundleID: "com.kafeifei.xdial.app",
                isDevelopmentIdentity: false
            ),
            .channelUnavailable(.beta)
        )

        let wrappedStableJSON = Data("""
        {
          "schemaVersion": 1,
          "channel": "stable",
          "release": {
            "version": "3.1.0",
            "buildNumber": 1800000000,
            "downloadURL": "https://updates.xdial.app/XDial-3.1.0.zip",
            "releaseNotes": "Dock carrier polish"
          }
        }
        """.utf8)
        let wrappedManifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: wrappedStableJSON)
        let decision = wrappedManifest.evaluate(
            currentVersion: "3.0.0",
            channel: .stable,
            appBundleID: "com.kafeifei.xdial.app",
            isDevelopmentIdentity: false,
            currentBuildNumber: 1790000000
        )
        if case .updateAvailable(_, let target, _, _, _, _) = decision {
            XCTAssertEqual(target, "3.1.0")
        } else {
            XCTFail("Expected updateAvailable from wrapped release feed, got \(decision)")
        }
    }
}
