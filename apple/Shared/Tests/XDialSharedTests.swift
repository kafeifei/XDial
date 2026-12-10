import CryptoKit
import Foundation
import XCTest

final class XDialSharedTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-shared-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    func testModelsDecodeGoSnakeCasePayloadWithOmittedFields() throws {
        let goJSON = """
        {
          "schema_version": 1,
          "lines": [
            {
              "id": "vless-1",
              "name": "HK VLESS",
              "type": "vless",
              "server": "hk.example.com",
              "server_port": 443,
              "uuid": "11111111-1111-1111-1111-111111111111",
              "tls": {
                "enabled": true,
                "server_name": "hk.example.com",
                "reality": {
                  "enabled": true,
                  "public_key": "pub",
                  "short_id": "abcd"
                }
              },
              "extra": {
                "packet_encoding": "xudp",
                "custom_flag": true
              }
            }
          ],
          "scenarios": [
            {
              "id": "work",
              "name": "办公",
              "final_line_id": "direct"
            }
          ]
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(XDialLibrary.self, from: goJSON)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.lines.count, 1)
        XCTAssertEqual(decoded.lines[0].serverPort, 443)
        XCTAssertEqual(decoded.lines[0].tls?.reality?.shortID, "abcd")
        XCTAssertEqual(decoded.lines[0].extra?["packet_encoding"], .string("xudp"))
        XCTAssertEqual(decoded.lines[0].extra?["custom_flag"], .bool(true))
        XCTAssertEqual(decoded.scenarios[0].rules, [])
        XCTAssertEqual(decoded.scenarios[0].finalLineID, "direct")
    }

    func testLibraryStoreEncryptsAndRefusesToOverwriteOnMissingKeyOrCorruption() throws {
        let vaultURL = tempDirectory.appendingPathComponent("library.enc")
        let secretStore = InMemorySecretStore()
        let store = LibraryStore(fileURL: vaultURL, legacyProfilesURL: nil, secretStore: secretStore, keychainAccessGroup: nil)

        var lib = XDialLibrary.defaultLibrary()
        lib.lines.append(XDialLine(id: "ss-1", name: "Tokyo", type: "shadowsocks", server: "1.2.3.4", serverPort: 8388))
        try store.save(lib)

        let rawData = try Data(contentsOf: vaultURL)
        XCTAssertFalse(String(data: rawData, encoding: .utf8)?.contains("Tokyo") ?? false)

        let loaded = try store.load()
        XCTAssertEqual(loaded, lib)

        // Missing key must fail rather than overwriting existing file.
        let storeWithMissingKey = LibraryStore(fileURL: vaultURL, legacyProfilesURL: nil, secretStore: InMemorySecretStore(), keychainAccessGroup: nil)
        XCTAssertThrowsError(try storeWithMissingKey.loadOrInitialize(using: MockCoreBridge())) { error in
            guard case LibraryStoreError.missingEncryptionKey = error else {
                return XCTFail("Expected missingEncryptionKey, got \(error)")
            }
        }

        // Corrupted vault must throw without silently replacing with empty library.
        try Data("corrupted-bytes".utf8).write(to: vaultURL)
        XCTAssertThrowsError(try store.load()) { error in
            guard case LibraryStoreError.corruptedVault = error else {
                return XCTFail("Expected corruptedVault, got \(error)")
            }
        }
    }

    func testLibraryStoreMigratesLegacyVaultReadOnly() throws {
        let vaultURL = tempDirectory.appendingPathComponent("v3/library.enc")
        let legacyURL = tempDirectory.appendingPathComponent("configuration/profiles.enc")
        try FileManager.default.createDirectory(at: legacyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacyCiphertext = Data("legacy-encrypted-profiles".utf8)
        try legacyCiphertext.write(to: legacyURL)

        let legacyKey = Data(repeating: 0xAB, count: 32)
        let secretStore = InMemorySecretStore(rawEntries: [
            (
                service: BuildIdentity.legacyKeychainService,
                account: BuildIdentity.legacyKeychainAccount,
                accessGroup: nil,
                data: legacyKey
            )
        ])
        let store = LibraryStore(fileURL: vaultURL, legacyProfilesURL: legacyURL, secretStore: secretStore, keychainAccessGroup: nil)

        let result = try store.loadOrInitialize(using: MockCoreBridge())
        XCTAssertNotNil(result.migrationSummary)
        XCTAssertEqual(result.migrationSummary?.importedProfiles, 2)
        XCTAssertEqual(result.library.lines.first?.id, "migrated-line")
        XCTAssertEqual(try secretStore.loadCredentials()["migrated-ref"], "secret-value")
        // Legacy file must remain untouched.
        XCTAssertEqual(try Data(contentsOf: legacyURL), legacyCiphertext)
    }

    func testTunnelIPCRoundTrip() throws {
        let messages: [TunnelIPCMessage] = [
            .handshake,
            .reloadConfig(singBoxJSON: "{\"log\":{}}", scenarioID: "work"),
            .status
        ]
        for msg in messages {
            let data = try msg.encoded()
            let decoded = try TunnelIPCMessage.decode(from: data)
            XCTAssertEqual(decoded, msg)
        }
    }

    @MainActor
    func testAppStoreFullLifecycleWithMocks() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("library.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(fileURL: vaultURL, legacyProfilesURL: nil, secretStore: secretStore, keychainAccessGroup: nil)
        let simulatedBackend = SimulatedTunnelBackend()
        let tunnelController = TunnelController(backend: simulatedBackend)
        let mockCore = MockCoreBridge()

        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: mockCore,
            tunnelController: tunnelController
        )

        await store.bootstrap()
        XCTAssertTrue(store.isBootstrapped)
        XCTAssertEqual(store.activeScenarioID, "default")

        let line = XDialLine(
            id: "oc-corp",
            name: "公司 VPN",
            type: XDialConstants.lineTypeOpenConnect,
            server: "vpn.corp.example.com"
        )
        try store.upsertLine(line, secret: "corp-pass", totpSecret: "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(store.credentials["line:oc-corp:secret"], "corp-pass")
        XCTAssertEqual(store.credentials["line:oc-corp:totp"], "JBSWY3DPEHPK3PXP")

        let workScenario = XDialScenario(id: "work", name: "办公场景", finalLineID: "oc-corp")
        try store.upsertScenario(workScenario)

        try await store.connect(scenarioID: "default")
        XCTAssertTrue(store.connectionPhase.isConnected)
        XCTAssertEqual(simulatedBackend.activeScenarioID, "default")

        try await store.switchScenario("work")
        XCTAssertEqual(simulatedBackend.activeScenarioID, "work")
        XCTAssertEqual(store.activeScenarioID, "work")

        let report = try store.explain(target: "git.corp.internal")
        XCTAssertEqual(report.routeTargetID, "oc-corp")

        await store.disconnect()
        XCTAssertEqual(store.connectionPhase, .disconnected)
    }

    @MainActor
    func testAppStoreRefusesToOverwriteVaultWhenBootstrapFails() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("corrupted-library.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(fileURL: vaultURL, legacyProfilesURL: nil, secretStore: secretStore, keychainAccessGroup: nil)
        try libraryStore.save(XDialLibrary.defaultLibrary())

        let corruptedBytes = Data("corrupted-ciphertext-do-not-overwrite".utf8)
        try corruptedBytes.write(to: vaultURL)

        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: MockCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend())
        )
        await store.bootstrap()
        XCTAssertFalse(store.isBootstrapped)
        XCTAssertNotNil(store.lastError)

        XCTAssertThrowsError(try store.upsertScenario(XDialScenario(id: "new", name: "ShouldFail")))
        XCTAssertEqual(try Data(contentsOf: vaultURL), corruptedBytes)
    }

    func testMigrationSummaryDecodesGoNestedReportSchema() throws {
        let payload = """
        {
          "library": {
            "schema_version": 1,
            "scenarios": [{"id": "default", "name": "默认", "final_line_id": "direct"}]
          },
          "credentials": {"cred:1": "pw"},
          "report": {
            "sources": 4,
            "lines": 288,
            "rule_sets": 132,
            "scenarios": 10,
            "skipped": [{"name": "规则 Claude App", "reason": "已跳过"}]
          }
        }
        """.data(using: .utf8)!
        let summary = try JSONDecoder().decode(MigrationSummary.self, from: payload)
        XCTAssertEqual(summary.importedProfiles, 4)
        XCTAssertEqual(summary.importedLines, 288)
        XCTAssertEqual(summary.importedRuleSets, 132)
        XCTAssertEqual(summary.importedScenarios, 10)
        XCTAssertEqual(summary.warnings, ["规则 Claude App：已跳过"])
    }

    func testTunnelEnvelopeStoreEncryptsAndScrubsLegacyPlaintext() throws {
        let sharedURL = tempDirectory.appendingPathComponent("shared/envelope.enc")
        let key = SymmetricKey(size: .bits256)
        let sampleJSON = "{\"log\":{\"level\":\"info\"}}"
        try TunnelEnvelopeStore.saveSharedEnvelope(
            singBoxJSON: sampleJSON,
            scenarioID: "work",
            fileURL: sharedURL,
            keyProvider: { key }
        )

        let rawSharedData = try Data(contentsOf: sharedURL)
        XCTAssertFalse(String(data: rawSharedData, encoding: .utf8)?.contains("level") ?? false)

        let loadedShared = try TunnelEnvelopeStore.loadSharedEnvelope(
            fileURL: sharedURL,
            keyProvider: { key }
        )
        XCTAssertEqual(loadedShared?.scenarioID, "work")
        XCTAssertEqual(loadedShared?.singBoxJSON, sampleJSON)

        let wrongKey = SymmetricKey(size: .bits256)
        XCTAssertThrowsError(
            try TunnelEnvelopeStore.loadSharedEnvelope(fileURL: sharedURL, keyProvider: { wrongKey })
        )

        let workingDir = tempDirectory.appendingPathComponent("ext/working", isDirectory: true)
        let localJSON = "{\"outbounds\":[{\"tag\":\"direct\"}]}"
        try TunnelEnvelopeStore.saveExtensionLocalEnvelope(
            singBoxJSON: localJSON,
            scenarioID: "home",
            in: workingDir
        )
        let envelopeFileURL = workingDir.appendingPathComponent("last_envelope.enc")
        XCTAssertTrue(FileManager.default.fileExists(atPath: envelopeFileURL.path))
        let rawLocalData = try Data(contentsOf: envelopeFileURL)
        XCTAssertFalse(String(data: rawLocalData, encoding: .utf8)?.contains("outbounds") ?? false)

        let loadedLocal = TunnelEnvelopeStore.loadExtensionLocalEnvelope(in: workingDir)
        XCTAssertEqual(loadedLocal?.scenarioID, "home")
        XCTAssertEqual(loadedLocal?.singBoxJSON, localJSON)

        let legacyWorkingDir = tempDirectory.appendingPathComponent("legacy/working", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyWorkingDir, withIntermediateDirectories: true)
        let legacyJSONURL = legacyWorkingDir.appendingPathComponent("last_sing_box.json")
        let legacyScenarioURL = legacyWorkingDir.appendingPathComponent("last_scenario_id.txt")
        let legacyJSON = "{\"migrated\":true}"
        try Data(legacyJSON.utf8).write(to: legacyJSONURL)
        try Data("corp\n".utf8).write(to: legacyScenarioURL)

        let migrated = TunnelEnvelopeStore.loadExtensionLocalEnvelope(in: legacyWorkingDir)
        XCTAssertEqual(migrated?.scenarioID, "corp")
        XCTAssertEqual(migrated?.singBoxJSON, legacyJSON)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyJSONURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyScenarioURL.path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: legacyWorkingDir.appendingPathComponent("last_envelope.enc").path
            )
        )
    }

    func testLibraryStoreCASDetectsExternalModificationAndReloadRecovers() throws {
        let vaultURL = tempDirectory.appendingPathComponent("cas-library.enc")
        let secretStore = InMemorySecretStore()
        let storeA = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        let storeB = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )

        let lib1 = XDialLibrary.defaultLibrary()
        try storeA.save(lib1)
        let loadedB = try storeB.load()
        XCTAssertEqual(loadedB, lib1)

        var lib2 = lib1
        lib2.settings.remoteDNSServer = "9.9.9.9"
        try storeA.save(lib2)

        var lib3 = loadedB
        lib3.settings.remoteDNSServer = "8.8.8.8"
        XCTAssertThrowsError(try storeB.save(lib3)) { error in
            guard case LibraryStoreError.externalModificationDetected = error else {
                return XCTFail("Expected externalModificationDetected, got \(error)")
            }
        }

        let reloaded = try storeB.reload()
        XCTAssertEqual(reloaded, lib2)

        try storeB.save(lib3)
        XCTAssertEqual(try storeA.reload(), lib3)
    }

    @MainActor
    func testNetworkRecoveryCoordinatorBackoffTerminalAndEpochReset() async throws {
        let suiteName = "xdial-recovery-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = NetworkRecoveryCoordinator(
            userDefaults: defaults,
            retryDelays: [0.01, 0.01, 0.01],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0
        )

        var reconnectCount = 0
        var parkedReasons: [String] = []
        var wakeCount = 0
        coordinator.onReconnectRequested = {
            reconnectCount += 1
        }
        coordinator.onParked = { reason in
            parkedReasons.append(reason)
        }
        coordinator.onSystemWake = {
            wakeCount += 1
        }

        // explicitDisconnect suppresses unexpected drop retries.
        XCTAssertTrue(coordinator.explicitDisconnect)
        coordinator.handleUnexpectedTunnelDrop(lastError: "socket closed")
        XCTAssertEqual(coordinator.attemptCount, 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reconnectCount, 0)

        // Establish baseline en0 underlay and user connect intent.
        coordinator.handleSimulatedPathUpdate(
            UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: false)
        )
        coordinator.recordUserConnectIntent()
        XCTAssertFalse(coordinator.explicitDisconnect)

        // 3-step transient backoff -> parked on 4th drop.
        for expectedAttempt in 1...3 {
            let before = reconnectCount
            coordinator.handleUnexpectedTunnelDrop(lastError: "transient network timeout")
            XCTAssertEqual(coordinator.attemptCount, expectedAttempt)
            XCTAssertFalse(coordinator.isParked)
            try await waitForCondition { reconnectCount == before + 1 }
            XCTAssertEqual(reconnectCount, before + 1)
        }

        coordinator.handleUnexpectedTunnelDrop(lastError: "still unreachable")
        XCTAssertTrue(coordinator.isParked)
        XCTAssertNil(coordinator.parkedTerminalReason)
        XCTAssertEqual(parkedReasons.last, "still unreachable")

        // Network epoch change (en0 -> en1) unparks, resets attemptCount, and triggers reconnect.
        let reconnectsBeforeEpoch = reconnectCount
        coordinator.handleSimulatedPathUpdate(
            UnderlaySnapshot(isSatisfied: true, primaryInterface: "en1", hasGlobalIPv6: false)
        )
        XCTAssertFalse(coordinator.isParked)
        XCTAssertEqual(coordinator.attemptCount, 0)
        try await waitForCondition { reconnectCount == reconnectsBeforeEpoch + 1 }
        XCTAssertEqual(reconnectCount, reconnectsBeforeEpoch + 1)

        // Terminal error parks immediately without retrying.
        coordinator.recordTunnelConnected()
        let parkedBeforeTerminal = parkedReasons.count
        coordinator.handleUnexpectedTunnelDrop(lastError: "authentication failed")
        XCTAssertTrue(coordinator.isParked)
        XCTAssertEqual(coordinator.parkedTerminalReason, "authentication failed")
        XCTAssertEqual(coordinator.attemptCount, 0)
        XCTAssertEqual(parkedReasons.count, parkedBeforeTerminal + 1)

        // willSleep suppresses retries and didWake triggers wake callback + reconnect.
        coordinator.recordUserConnectIntent()
        let reconnectsBeforeSleep = reconnectCount
        coordinator.handleSimulatedWillSleep()
        XCTAssertTrue(coordinator.isSleeping)
        coordinator.handleUnexpectedTunnelDrop(lastError: "sleep interface down")
        XCTAssertEqual(coordinator.attemptCount, 0)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(reconnectCount, reconnectsBeforeSleep)

        coordinator.handleSimulatedDidWake()
        XCTAssertFalse(coordinator.isSleeping)
        XCTAssertEqual(wakeCount, 1)
        try await waitForCondition { reconnectCount == reconnectsBeforeSleep + 1 }
        XCTAssertEqual(reconnectCount, reconnectsBeforeSleep + 1)
    }

    @MainActor
    private func waitForCondition(
        maxTicks: Int = 300,
        intervalNanoseconds: UInt64 = 10_000_000,
        _ predicate: () -> Bool
    ) async throws {
        for _ in 0..<maxTicks {
            if predicate() {
                return
            }
            try await Task.sleep(nanoseconds: intervalNanoseconds)
        }
    }

    @MainActor
    func testAppStorePendingRuntimeChangesAndSafeReferenceDeletion() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("appstore-wave4b.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        let simulatedBackend = SimulatedTunnelBackend()
        let tunnelController = TunnelController(backend: simulatedBackend)
        let mockCore = MockCoreBridge()

        let suiteName = "xdial-appstore-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let coordinator = NetworkRecoveryCoordinator(
            userDefaults: defaults,
            retryDelays: [0.01],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0
        )

        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: mockCore,
            tunnelController: tunnelController,
            recoveryCoordinator: coordinator
        )

        await store.bootstrap()
        XCTAssertTrue(store.isBootstrapped)

        let hkLine = XDialLine(
            id: "hk-1",
            name: "HK Node",
            type: XDialConstants.lineTypeShadowsocks,
            server: "hk.example.com",
            serverPort: 8388
        )
        try store.upsertLine(hkLine, secret: "pw-hk")

        let hkGroup = XDialLineGroup(
            id: "group-hk",
            name: "香港节点",
            mode: XDialConstants.groupModeSelector,
            members: ["hk-1"]
        )
        try store.upsertGroup(hkGroup)

        let ruleSet = XDialRuleSet(
            id: "rs-1",
            name: "AI 规则集",
            kind: XDialConstants.ruleSetInline,
            domainSuffixes: ["openai.com"]
        )
        try store.upsertRuleSet(ruleSet)

        var workScenario = XDialScenario(
            id: "work",
            name: "办公",
            icon: "briefcase",
            rules: [XDialScenarioRule(ruleSetID: "rs-1", lineID: "group-hk")],
            finalLineID: XDialConstants.lineDirect
        )
        try store.upsertScenario(workScenario)

        // selectScenario while disconnected updates activeScenarioID without starting tunnel.
        try store.selectScenario("work")
        XCTAssertEqual(store.activeScenarioID, "work")
        XCTAssertFalse(store.connectionPhase.isConnected)

        try await store.connect(scenarioID: "work")
        XCTAssertTrue(store.connectionPhase.isConnected)
        XCTAssertEqual(store.appliedScenarioID, "work")
        XCTAssertFalse(store.hasPendingRuntimeChanges)
        XCTAssertNotNil(store.appliedRuntimeFingerprint)

        // Cosmetic edits (renaming active scenario) do NOT mark runtime dirty.
        workScenario.name = "办公新名字"
        try store.upsertScenario(workScenario)
        XCTAssertFalse(store.hasPendingRuntimeChanges)

        // Runtime-affecting edits mark hasPendingRuntimeChanges = true until applyPendingChanges().
        workScenario.finalLineID = "hk-1"
        try store.upsertScenario(workScenario)
        XCTAssertTrue(store.hasPendingRuntimeChanges)

        try await store.applyPendingChanges()
        XCTAssertFalse(store.hasPendingRuntimeChanges)

        try store.updateSettings { $0.remoteDNSServer = "8.8.8.8" }
        XCTAssertTrue(store.hasPendingRuntimeChanges)

        try await store.applyPendingChanges()
        XCTAssertFalse(store.hasPendingRuntimeChanges)

        // Safe reference deletion rejects referenced line, group, and rule-set with Chinese errors.
        XCTAssertThrowsError(try store.deleteLine(id: "hk-1")) { error in
            guard case CoreBridgeError.coreFailure(let message) = error else {
                return XCTFail("Expected coreFailure, got \(error)")
            }
            XCTAssertTrue(message.contains("无法删除线路"))
        }
        XCTAssertNotNil(store.lastError)
        XCTAssertNil(store.runtimeLastError)
        XCTAssertTrue(store.library.lines.contains(where: { $0.id == "hk-1" }))

        XCTAssertThrowsError(try store.deleteGroup(id: "group-hk")) { error in
            guard case CoreBridgeError.coreFailure(let message) = error else {
                return XCTFail("Expected coreFailure, got \(error)")
            }
            XCTAssertTrue(message.contains("无法删除线路组"))
        }
        XCTAssertNotNil(store.lastError)
        XCTAssertTrue(store.library.groups.contains(where: { $0.id == "group-hk" }))

        XCTAssertThrowsError(try store.deleteRuleSet(id: "rs-1")) { error in
            guard case CoreBridgeError.coreFailure(let message) = error else {
                return XCTFail("Expected coreFailure, got \(error)")
            }
            XCTAssertTrue(message.contains("无法删除规则集"))
        }
        XCTAssertNotNil(store.lastError)
        XCTAssertTrue(store.library.ruleSets.contains(where: { $0.id == "rs-1" }))

        // deleteSource removes an unreferenced subscription source and all its owned items & credentials.
        let unusedSource = XDialSource(
            id: "sub-unused",
            name: "Unused Airport",
            kind: XDialConstants.sourceSubscription,
            url: "https://example.com/sub"
        )
        try store.upsertSource(unusedSource)
        let subLine = XDialLine(
            id: "sub-line-1",
            name: "Sub Node",
            sourceID: "sub-unused",
            type: XDialConstants.lineTypeTrojan,
            server: "sub.example.com",
            serverPort: 443,
            credentialRef: "cred:sub1"
        )
        try store.upsertLine(subLine, secret: "secret1")
        try store.upsertGroup(
            XDialLineGroup(
                id: "sub-group-1",
                name: "Sub Group",
                mode: XDialConstants.groupModeSelector,
                followSourceID: "sub-unused"
            )
        )
        try store.upsertRuleSet(
            XDialRuleSet(
                id: "sub-rs-1",
                name: "Sub RS",
                sourceID: "sub-unused",
                kind: XDialConstants.ruleSetInline,
                domains: ["example.org"]
            )
        )

        try store.deleteSource(id: "sub-unused")
        XCTAssertFalse(store.library.sources.contains(where: { $0.id == "sub-unused" }))
        XCTAssertFalse(store.library.lines.contains(where: { $0.id == "sub-line-1" }))
        XCTAssertFalse(store.library.groups.contains(where: { $0.id == "sub-group-1" }))
        XCTAssertFalse(store.library.ruleSets.contains(where: { $0.id == "sub-rs-1" }))
        XCTAssertNil(store.credentials["cred:sub1"])

        await store.disconnect()
        XCTAssertFalse(store.hasPendingRuntimeChanges)
        XCTAssertNil(store.appliedRuntimeFingerprint)
        XCTAssertNil(store.appliedScenarioID)
    }

    @MainActor
    func testConvergenceLiveSelectOutboundSharedCredentialsDetourRefAndPortZeroHandshake() async throws {
        // 1. CommandStreamManager must ignore port-0 handshakes without failing or firing onUnexpectedDisconnect.
        let streamManager = CommandStreamManager()
        var unexpectedDisconnectCount = 0
        streamManager.onUnexpectedDisconnect = {
            unexpectedDisconnectCount += 1
        }
        streamManager.connect(handshake: TunnelHandshakeResponse(
            commandPort: 0,
            commandSecret: "",
            scenarioID: "default",
            lastError: nil
        ))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(streamManager.isConnected)
        XCTAssertNil(streamManager.lastError)
        XCTAssertEqual(unexpectedDisconnectCount, 0)

        // 2. AppStore live selectOutbound fingerprint sync, shared credential safety, detour reference protection, and last-scenario guard.
        let vaultURL = tempDirectory.appendingPathComponent("appstore-convergence.enc")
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
            coreBridge: MockCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend())
        )
        await store.bootstrap()

        // Sole remaining scenario cannot be deleted.
        XCTAssertThrowsError(try store.deleteScenario(id: "default"))

        let lineA = XDialLine(
            id: "node-a",
            name: "Node A",
            type: XDialConstants.lineTypeTrojan,
            server: "a.example.com",
            serverPort: 443,
            credentialRef: "shared:cred"
        )
        let lineB = XDialLine(
            id: "node-b",
            name: "Node B",
            type: XDialConstants.lineTypeTrojan,
            server: "b.example.com",
            serverPort: 443,
            credentialRef: "shared:cred",
            extra: ["detour": .string("node-a")]
        )
        try store.upsertLine(lineA, secret: "shared-pw")
        try store.upsertLine(lineB)
        try store.upsertGroup(XDialLineGroup(
            id: "grp-ab",
            name: "AB Group",
            mode: XDialConstants.groupModeSelector,
            members: ["node-a", "node-b"],
            selected: "node-a"
        ))
        try store.upsertScenario(XDialScenario(
            id: "pro",
            name: "Pro",
            finalLineID: "grp-ab"
        ))

        // Deleting node-a must fail because node-b references it via extra["detour"].
        XCTAssertThrowsError(try store.deleteLine(id: "node-a")) { error in
            XCTAssertTrue(error.localizedDescription.contains("前置代理"))
        }

        try await store.connect(scenarioID: "pro")
        XCTAssertFalse(store.hasPendingRuntimeChanges)

        // Live selectOutbound updates group.selected on disk AND keeps hasPendingRuntimeChanges == false.
        try await store.selectOutbound(groupTag: "grp-ab", outboundTag: "node-b")
        XCTAssertEqual(store.library.groups.first(where: { $0.id == "grp-ab" })?.selected, "node-b")
        XCTAssertFalse(store.hasPendingRuntimeChanges)

        // Removing node-b from group and deleting node-b must preserve shared:cred because node-a still uses it.
        try store.upsertGroup(XDialLineGroup(
            id: "grp-ab",
            name: "AB Group",
            mode: XDialConstants.groupModeSelector,
            members: ["node-a"],
            selected: "node-a"
        ))
        try store.deleteLine(id: "node-b")
        XCTAssertEqual(store.credentials["shared:cred"], "shared-pw")

        await store.disconnect()
    }

    func testExplainReportDecodesRealGoExplainResultJSON() throws {
        let goLayer2JSON = """
        {
          "target": "https://api.github.com/repos",
          "parsed_host": "api.github.com",
          "parsed_port": 443,
          "scenario_id": "work",
          "scenario_name": "办公",
          "matched_rule_index": 0,
          "matched_rule_set_id": "rs-dev",
          "matched_reason": "命中第 1 条场景规则（规则集 rs-dev：匹配 domain_suffix github.com）",
          "selected_line_id": "hk-proxy",
          "selected_line_type": "vless",
          "dns_server_tag": "dns-via-hk-proxy",
          "dns_perspective": "经出口线路 hk-proxy 加密远端解析（DoH）",
          "candidate_remote_rule_sets": ["rs-remote-ads"]
        }
        """.data(using: .utf8)!

        let report = try JSONDecoder().decode(ExplainReport.self, from: goLayer2JSON)
        XCTAssertEqual(report.scenarioID, "work")
        XCTAssertEqual(report.targetKind, "domain")
        XCTAssertEqual(report.routeTargetID, "hk-proxy")
        XCTAssertEqual(report.matchedRuleSetID, "rs-dev")
        XCTAssertEqual(report.matchedCondition, "命中第 1 条场景规则（规则集 rs-dev：匹配 domain_suffix github.com）")
        XCTAssertEqual(report.dnsServerTag, "dns-via-hk-proxy")
        XCTAssertEqual(report.dnsResolutionDescription, "经出口线路 hk-proxy 加密远端解析（DoH）")
        XCTAssertFalse(report.isFallback)
        XCTAssertTrue(report.notes.contains(where: { $0.contains("rs-remote-ads") }))

        let goFallbackIPJSON = """
        {
          "target": "8.8.8.8",
          "parsed_ip": "8.8.8.8",
          "scenario_id": "work",
          "scenario_name": "办公",
          "matched_rule_index": -1,
          "matched_reason": "未命中显式规则，使用场景默认出口 (final)",
          "selected_line_id": "direct",
          "selected_line_type": "direct",
          "dns_server_tag": "none",
          "dns_perspective": "目标为字面量 IP，无需 DNS 解析"
        }
        """.data(using: .utf8)!

        let ipReport = try JSONDecoder().decode(ExplainReport.self, from: goFallbackIPJSON)
        XCTAssertEqual(ipReport.targetKind, "ip")
        XCTAssertEqual(ipReport.routeTargetID, "direct")
        XCTAssertTrue(ipReport.isFallback)
    }

    func testLibraryStoreEnforces0600PermissionsAndBlocksUnloadedOverwrite() throws {
        let vaultURL = tempDirectory.appendingPathComponent("perm-library.enc")
        let secretStore = InMemorySecretStore()
        let storeA = LibraryStore(fileURL: vaultURL, legacyProfilesURL: nil, secretStore: secretStore, keychainAccessGroup: nil)
        try storeA.save(XDialLibrary.defaultLibrary())

        let attrs = try FileManager.default.attributesOfItem(atPath: vaultURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(mode & 0o777, 0o600)

        // A brand-new LibraryStore instance that never called load() must refuse to overwrite an existing vault.
        let unloadedStore = LibraryStore(fileURL: vaultURL, legacyProfilesURL: nil, secretStore: secretStore, keychainAccessGroup: nil)
        XCTAssertThrowsError(try unloadedStore.save(XDialLibrary.defaultLibrary())) { error in
            guard case LibraryStoreError.externalModificationDetected = error else {
                return XCTFail("Expected externalModificationDetected on unloaded overwrite, got \(error)")
            }
        }
    }

    @MainActor
    func testAppStoreConnectCancellationRapidSwitchAndScenePhase() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("concurrency-library.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(fileURL: vaultURL, legacyProfilesURL: nil, secretStore: secretStore, keychainAccessGroup: nil)
        let gatedBackend = GatedTunnelBackend()
        let tunnelController = TunnelController(backend: gatedBackend)
        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: MockCoreBridge(),
            tunnelController: tunnelController
        )

        await store.bootstrap()
        try store.upsertScenario(XDialScenario(id: "alpha", name: "Alpha", finalLineID: "direct"))
        try store.upsertScenario(XDialScenario(id: "beta", name: "Beta", finalLineID: "direct"))

        // 1. Rapid connect("alpha") + connect("beta") while "alpha" is gated converges deterministically to "beta".
        gatedBackend.shouldGateStart = true
        let connectAlphaTask = Task { @MainActor in
            try await store.connect(scenarioID: "alpha")
        }
        try await waitForCondition { gatedBackend.startGate != nil }
        XCTAssertNotNil(gatedBackend.startGate)

        // Queue "beta" while "alpha" is still mid-flight.
        try await store.connect(scenarioID: "beta")
        gatedBackend.shouldGateStart = false
        gatedBackend.releaseStartGate()
        try await connectAlphaTask.value

        XCTAssertEqual(store.appliedScenarioID, "beta")
        XCTAssertEqual(gatedBackend.activeScenarioID, "beta")
        XCTAssertTrue(store.connectionPhase.isConnected)

        // 2. disconnect() while a new connect("alpha") is gated must prevent stale connect completion from overwriting disconnected state.
        await store.disconnect()
        XCTAssertEqual(store.connectionPhase, .disconnected)

        gatedBackend.shouldGateStart = true
        let cancelledConnectTask = Task { @MainActor in
            try? await store.connect(scenarioID: "alpha")
        }
        try await waitForCondition { gatedBackend.startGate != nil }
        await store.disconnect()
        gatedBackend.shouldGateStart = false
        gatedBackend.releaseStartGate()
        await cancelledConnectTask.value

        XCTAssertEqual(store.connectionPhase, .disconnected)
        XCTAssertNil(store.appliedScenarioID)

        // 3. Background -> external tunnel drop -> foreground scenePhase resync clears stale connected state.
        try await store.connect(scenarioID: "beta")
        XCTAssertTrue(store.connectionPhase.isConnected)
        await store.handleScenePhase(isActive: false)
        await gatedBackend.stopTunnel()
        await store.handleScenePhase(isActive: true)
        XCTAssertEqual(store.connectionPhase, .disconnected)
        XCTAssertNil(store.appliedScenarioID)
    }

    @MainActor
    func testAppStoreQueuedConnectSurvivesInFlightFailure() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("queued-failure-library.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(fileURL: vaultURL, legacyProfilesURL: nil, secretStore: secretStore, keychainAccessGroup: nil)
        let gatedBackend = GatedTunnelBackend()
        let tunnelController = TunnelController(backend: gatedBackend)
        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: MockCoreBridge(),
            tunnelController: tunnelController
        )

        await store.bootstrap()
        try store.upsertScenario(XDialScenario(id: "alpha", name: "Alpha", finalLineID: "direct"))
        try store.upsertScenario(XDialScenario(id: "beta", name: "Beta", finalLineID: "direct"))

        gatedBackend.shouldGateStart = true
        gatedBackend.failNextStartError = TunnelControllerError.startFailed("simulated alpha start failure")
        let connectAlphaTask = Task { @MainActor in
            try await store.connect(scenarioID: "alpha")
        }
        try await waitForCondition { gatedBackend.startGate != nil }
        XCTAssertNotNil(gatedBackend.startGate)
        XCTAssertTrue(store.isBusy)

        // Queue "beta" while "alpha" is mid-flight; "alpha" will fail when released,
        // and "beta" must still execute and connect cleanly.
        try await store.connect(scenarioID: "beta")
        gatedBackend.shouldGateStart = false
        gatedBackend.releaseStartGate()
        try await connectAlphaTask.value

        XCTAssertEqual(store.appliedScenarioID, "beta")
        XCTAssertEqual(gatedBackend.activeScenarioID, "beta")
        XCTAssertTrue(store.connectionPhase.isConnected)
        XCTAssertFalse(store.isBusy)
        XCTAssertNil(store.lastError)
    }

    func testTunnelIPCAndEnvelopeRuntimeFingerprintBackwardCompatibility() throws {
        // Legacy reloadConfig without runtime_fingerprint decodes with nil fingerprint.
        let legacyReloadJSON = Data(#"{"type":"reload_config","sing_box_json":"{}","scenario_id":"work"}"#.utf8)
        let decodedLegacyReload = try TunnelIPCMessage.decode(from: legacyReloadJSON)
        XCTAssertEqual(decodedLegacyReload, .reloadConfig(singBoxJSON: "{}", scenarioID: "work", runtimeFingerprint: nil))

        // ReloadConfig with runtime_fingerprint round-trips cleanly.
        let reloadWithFP = TunnelIPCMessage.reloadConfig(
            singBoxJSON: #"{"log":{}}"#,
            scenarioID: "work",
            runtimeFingerprint: "fp-work-123"
        )
        let encodedReload = try reloadWithFP.encoded()
        XCTAssertEqual(try TunnelIPCMessage.decode(from: encodedReload), reloadWithFP)

        // Legacy handshake without runtime_fingerprint decodes cleanly.
        let legacyHandshakeJSON = Data(#"{"command_port":29100,"command_secret":"sec","scenario_id":"work"}"#.utf8)
        let legacyHandshake = try JSONDecoder().decode(TunnelHandshakeResponse.self, from: legacyHandshakeJSON)
        XCTAssertEqual(legacyHandshake.scenarioID, "work")
        XCTAssertNil(legacyHandshake.runtimeFingerprint)

        let handshakeWithFP = TunnelHandshakeResponse(
            commandPort: 29100,
            commandSecret: "sec",
            scenarioID: "work",
            runtimeFingerprint: "fp-work-123",
            lastError: nil
        )
        let decodedHandshake = try JSONDecoder().decode(
            TunnelHandshakeResponse.self,
            from: try JSONEncoder().encode(handshakeWithFP)
        )
        XCTAssertEqual(decodedHandshake, handshakeWithFP)

        // Envelope backward compatibility + runtimeFingerprint persistence.
        let legacyEnvelopeJSON = Data(#"{"schema_version":1,"scenario_id":"work","sing_box_json":"{}","updated_at":1700000000000}"#.utf8)
        let legacyEnvelope = try JSONDecoder().decode(TunnelStartEnvelope.self, from: legacyEnvelopeJSON)
        XCTAssertNil(legacyEnvelope.runtimeFingerprint)

        let sharedURL = tempDirectory.appendingPathComponent("shared-fp/envelope.enc")
        let key = SymmetricKey(size: .bits256)
        try TunnelEnvelopeStore.saveSharedEnvelope(
            singBoxJSON: #"{"log":{}}"#,
            scenarioID: "work",
            runtimeFingerprint: "fp-shared-999",
            fileURL: sharedURL,
            keyProvider: { key }
        )
        let loadedShared = try TunnelEnvelopeStore.loadSharedEnvelope(fileURL: sharedURL, keyProvider: { key })
        XCTAssertEqual(loadedShared?.runtimeFingerprint, "fp-shared-999")

        let workingDir = tempDirectory.appendingPathComponent("local-fp/working", isDirectory: true)
        try TunnelEnvelopeStore.saveExtensionLocalEnvelope(
            singBoxJSON: #"{"log":{}}"#,
            scenarioID: "work",
            runtimeFingerprint: "fp-local-999",
            in: workingDir
        )
        let loadedLocal = TunnelEnvelopeStore.loadExtensionLocalEnvelope(in: workingDir)
        XCTAssertEqual(loadedLocal?.runtimeFingerprint, "fp-local-999")
    }

    @MainActor
    func testExternalModificationReloadSelectOutboundValidationAndOpenConnectCookie() async throws {
        let vaultURL = tempDirectory.appendingPathComponent("convergent-fixes.enc")
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        let externalWriter = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )

        let suiteName = "xdial-clean-stop-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let coordinator = NetworkRecoveryCoordinator(
            userDefaults: defaults,
            retryDelays: [0.01],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0
        )
        var reconnectTriggered = 0
        coordinator.onReconnectRequested = {
            reconnectTriggered += 1
        }

        let gatedBackend = GatedTunnelBackend()
        let tunnelController = TunnelController(backend: gatedBackend)
        let store = AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: MockCoreBridge(),
            tunnelController: tunnelController,
            recoveryCoordinator: coordinator
        )
        await store.bootstrap()
        XCTAssertFalse(libraryStore.hasExternalModification())

        // External writer modifies library.enc -> reloadIfExternallyModified picks up changes.
        var externalLib = try externalWriter.load()
        externalLib.settings.remoteDNSServer = "9.9.9.9"
        try externalWriter.save(externalLib)
        XCTAssertTrue(libraryStore.hasExternalModification())
        store.reloadIfExternallyModified()
        XCTAssertEqual(store.library.settings.remoteDNSServer, "9.9.9.9")
        XCTAssertFalse(libraryStore.hasExternalModification())

        // OpenConnect cookieRef upsert & credential pruning.
        let ocLine = XDialLine(
            id: "oc-sso",
            name: "SSO AnyConnect",
            type: XDialConstants.lineTypeOpenConnect,
            server: "sso.corp.example.com"
        )
        try store.upsertLine(ocLine, secret: "pw", totpSecret: "totp", openConnectCookie: "webvpn-cookie-xyz")
        XCTAssertEqual(store.credentials["line:oc-sso:cookie"], "webvpn-cookie-xyz")
        XCTAssertEqual(
            store.library.lines.first(where: { $0.id == "oc-sso" })?.openconnect?.cookieRef,
            "line:oc-sso:cookie"
        )
        try store.deleteLine(id: "oc-sso")
        XCTAssertNil(store.credentials["line:oc-sso:cookie"])

        // selectOutbound validation: missing group, non-selector group, disabled or non-member outbound.
        let enabledLine = XDialLine(id: "n-enabled", name: "Enabled", type: "trojan", server: "a.com", serverPort: 443)
        let disabledLine = XDialLine(id: "n-disabled", name: "Disabled", type: "trojan", enabled: false, server: "b.com", serverPort: 443)
        try store.upsertLine(enabledLine)
        try store.upsertLine(disabledLine)
        try store.upsertGroup(XDialLineGroup(
            id: "grp-sel",
            name: "Selector",
            mode: XDialConstants.groupModeSelector,
            members: ["n-enabled", "n-disabled"],
            selected: "n-enabled"
        ))
        try store.upsertGroup(XDialLineGroup(
            id: "grp-auto",
            name: "Auto",
            mode: XDialConstants.groupModeURLTest,
            members: ["n-enabled"]
        ))

        do {
            try await store.selectOutbound(groupTag: "missing-grp", outboundTag: "n-enabled")
            XCTFail("Expected missing group error")
        } catch {}

        do {
            try await store.selectOutbound(groupTag: "grp-auto", outboundTag: "n-enabled")
            XCTFail("Expected non-selector group error")
        } catch {}

        do {
            try await store.selectOutbound(groupTag: "grp-sel", outboundTag: "n-disabled")
            XCTFail("Expected disabled member rejection")
        } catch {}

        // Clean external user stop (System Settings toggle OFF) sets explicitDisconnect and suppresses auto-reconnect.
        try await store.connect(scenarioID: "default")
        XCTAssertFalse(coordinator.explicitDisconnect)
        gatedBackend.simulateCleanExternalUserStop()
        try await waitForCondition {
            store.connectionPhase == .disconnected && coordinator.explicitDisconnect
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(store.connectionPhase, .disconnected)
        XCTAssertTrue(coordinator.explicitDisconnect)
        XCTAssertEqual(reconnectTriggered, 0)
    }

    func testScenarioReferencedGroupsClosureExcludesUnrelatedGroups() {
        let twNode = XDialLine(id: "tw-1", name: "TW 1", type: XDialConstants.lineTypeSOCKS, server: "198.51.100.10", serverPort: 1080)
        let usNode = XDialLine(id: "us-1", name: "US 1", type: XDialConstants.lineTypeSOCKS, server: "198.51.100.11", serverPort: 1080)
        let detourLeaf = XDialLine(
            id: "corp-jump",
            name: "Corp Jump",
            type: XDialConstants.lineTypeSOCKS,
            server: "198.51.100.12",
            serverPort: 1080,
            extra: ["detour": .string("grp-us")]
        )
        let tsEndpoint = XDialLine(id: "us-ts", name: "US Tailscale", type: XDialConstants.lineTypeTailscale)

        let grpTW = XDialLineGroup(id: "grp-tw", name: "Taiwan", mode: XDialConstants.groupModeURLTest, members: ["tw-1"])
        let grpUS = XDialLineGroup(id: "grp-us", name: "Proxies US", mode: XDialConstants.groupModeSelector, members: ["us-1"])
        let grpNested = XDialLineGroup(id: "grp-nested", name: "Nested", mode: XDialConstants.groupModeSelector, members: ["grp-tw"])

        let rsCorp = XDialRuleSet(id: "rs-corp", name: "Corp", kind: XDialConstants.ruleSetInline, domainSuffixes: ["corp.example"])
        let rsRemote = XDialRuleSet(
            id: "rs-remote",
            name: "Remote",
            kind: XDialConstants.ruleSetRemote,
            url: "https://rules.example/set.srs",
            format: "binary",
            downloadDetour: "grp-tw"
        )

        let lib = XDialLibrary(
            lines: [twNode, usNode, detourLeaf, tsEndpoint],
            groups: [grpTW, grpUS, grpNested],
            ruleSets: [rsCorp, rsRemote],
            scenarios: [
                // Endpoint + direct only (like US Tailscale/OpenConnect scenario): references ZERO groups
                XDialScenario(
                    id: "us-direct-ts",
                    name: "US",
                    rules: [XDialScenarioRule(ruleSetID: "rs-corp", lineID: "us-ts")],
                    finalLineID: XDialConstants.lineDirect
                ),
                // References grp-nested (which pulls in grp-tw) and detourLeaf (which detours via grp-us)
                XDialScenario(
                    id: "chained",
                    name: "Chained",
                    rules: [
                        XDialScenarioRule(ruleSetID: "rs-corp", lineID: "corp-jump"),
                        XDialScenarioRule(ruleSetID: "rs-corp", lineID: "grp-nested", enabled: false)
                    ],
                    finalLineID: "grp-nested"
                ),
                // Remote rule-set download_detour pulls in grp-tw even when finalLineID is direct
                XDialScenario(
                    id: "remote-detour",
                    name: "Remote Detour",
                    rules: [XDialScenarioRule(ruleSetID: "rs-remote", lineID: XDialConstants.lineDirect)],
                    finalLineID: XDialConstants.lineDirect
                )
            ],
            settings: XDialSettings(activeScenarioID: "us-direct-ts")
        )

        XCTAssertTrue(lib.referencedGroups(forScenarioID: "us-direct-ts").isEmpty)
        XCTAssertEqual(lib.referencedGroups(forScenarioID: "chained").map(\.id), ["grp-us", "grp-nested", "grp-tw"])
        XCTAssertEqual(lib.referencedGroups(forScenarioID: "remote-detour").map(\.id), ["grp-tw"])
    }
}

@MainActor
private final class GatedTunnelBackend: TunnelBackendControlling {
    private(set) var phase: TunnelConnectionPhase = .disconnected {
        didSet { onPhaseChanged?(phase) }
    }
    private(set) var activeScenarioID: String?
    var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)?
    var onExternalUserDisconnect: (@MainActor () -> Void)?
    var shouldGateStart = false
    var startGate: CheckedContinuation<Void, Never>?
    var failNextStartError: Error?
    private var wasStoppedDuringGate = false

    func prepare() async {}

    func releaseStartGate() {
        let cont = startGate
        startGate = nil
        cont?.resume()
    }

    func startTunnel(singBoxJSON: String, scenarioID: String) async throws {
        _ = singBoxJSON
        wasStoppedDuringGate = false
        phase = .connecting
        if shouldGateStart {
            await withCheckedContinuation { cont in
                startGate = cont
            }
        }
        guard !wasStoppedDuringGate else {
            phase = .disconnected
            return
        }
        if let error = failNextStartError {
            failNextStartError = nil
            phase = .failed(error.localizedDescription)
            throw error
        }
        activeScenarioID = scenarioID
        phase = .connected
    }

    func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String) async {
        _ = singBoxJSON
        activeScenarioID = scenarioID
    }

    func stopTunnel() async {
        wasStoppedDuringGate = true
        activeScenarioID = nil
        phase = .disconnecting
        phase = .disconnected
    }

    func simulateCleanExternalUserStop() {
        activeScenarioID = nil
        onExternalUserDisconnect?()
        phase = .disconnected
    }

    func sendMessage(_ message: TunnelIPCMessage) async throws -> Data? {
        switch message {
        case .handshake:
            return try JSONEncoder().encode(TunnelHandshakeResponse(
                commandPort: 0,
                commandSecret: "",
                scenarioID: activeScenarioID ?? "",
                lastError: nil
            ))
        case .reloadConfig(_, let scenarioID, _):
            activeScenarioID = scenarioID
            return try JSONEncoder().encode(TunnelReloadResponse(ok: true, scenarioID: scenarioID, error: nil))
        case .status:
            return try JSONEncoder().encode(TunnelStatusResponse(
                scenarioID: activeScenarioID ?? "",
                running: phase.isConnected,
                lastError: nil
            ))
        case .wake:
            return Data("{\"ok\":true}".utf8)
        }
    }
}

private final class MockCoreBridge: CoreDriving, Sendable {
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
        _ = (credentials, workingDir)
        let scenario = library.scenarios.first(where: { $0.id == scenarioID })
        let name = scenario?.name ?? scenarioID
        let rulesPart = (scenario?.rules ?? [])
            .map { "\($0.ruleSetID)->\($0.lineID):\($0.isEnabled):\($0.invert ?? false)" }
            .joined(separator: "|")
        let finalLineID = scenario?.finalLineID ?? ""
        let groupsPart = library.groups
            .map { "\($0.id)=\($0.selected ?? "")" }
            .joined(separator: ",")
        let dns = library.settings.remoteDNSServer ?? ""
        let port = includeLocalPort ? (library.settings.localMixedPort.map(String.init) ?? "") : "noport"
        let fingerprint = "fp:\(scenarioID):\(finalLineID):\(groupsPart):\(rulesPart):\(dns):\(port)"
        return CompiledScenarioPayload(
            scenarioID: scenarioID,
            scenarioName: name,
            runtimeFingerprint: fingerprint,
            singBoxJSON: "{\"scenario\":\"\(scenarioID)\"}"
        )
    }

    func explainTarget(_ library: XDialLibrary, scenarioID: String, target: String) throws -> ExplainReport {
        let scenario = library.scenarios.first(where: { $0.id == scenarioID })
        let targetID = scenario?.finalLineID ?? XDialConstants.lineDirect
        return ExplainReport(
            scenarioID: scenarioID,
            target: target,
            routeTargetID: targetID,
            routeTargetName: library.displayName(forTargetID: targetID),
            dnsServerTag: "dns-\(targetID)",
            isFallback: true
        )
    }

    func parseSubscription(
        content: Data,
        sourceID: String,
        sourceName: String,
        sourceURL: String,
        linesOnly: Bool
    ) throws -> SubscriptionImportResult {
        _ = (content, linesOnly)
        return SubscriptionImportResult(
            source: XDialSource(id: sourceID, name: sourceName, kind: XDialConstants.sourceSubscription, url: sourceURL)
        )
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
        var lib = XDialLibrary.defaultLibrary()
        lib.lines.append(XDialLine(id: "migrated-line", name: "Migrated", type: "trojan", server: "a.example.com", serverPort: 443, credentialRef: "migrated-ref"))
        return MigrationSummary(
            library: lib,
            credentials: ["migrated-ref": "secret-value"],
            importedProfiles: 2,
            importedLines: 1,
            importedRuleSets: 0,
            importedScenarios: 1
        )
    }
}
