import CryptoKit
import Foundation
import NetworkExtension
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

    #if os(macOS)
    func testLegacyMacOSPreferencesReadOnlyAndIdentityScoped() throws {
        let single = Data("legacy-profile".utf8)
        let domains: [String: [String: Any]] = [
            "com.kafeifei.xdial": [
                "xdial.update.channel": "beta",
                "xdial.localSOCKSShare.enabled": true,
                "xdial.localSOCKSShare.port": 1088,
                "xdial.profile": single
            ],
            "com.kafeifei.xdial.debug": [
                "xdial.localSOCKSShare.port": 24301,
                "xdial.profile": "debug-profile"
            ],
            "com.kafeifei.xdial.app": ["xdial.localSOCKSShare.port": 12345]
        ]
        var reads: [String] = []
        func read(_ domain: String) -> [String: Any]? {
            reads.append(domain)
            return domains[domain]
        }
        let formal = LegacyMacOSPreferences(isDevelopment: false, home: tempDirectory, read: read)
        var summary = MigrationSummary(library: .defaultLibrary())
        formal.apply(to: &summary, using: LibboxCoreBridge())
        XCTAssertEqual(reads, ["com.kafeifei.xdial"])
        XCTAssertEqual(formal.singleProfile, single)
        XCTAssertEqual(formal.directory.lastPathComponent, ".xdial")
        XCTAssertEqual(summary.library.settings.updateChannel, "beta")
        XCTAssertEqual(summary.library.settings.localMixedPort, 1088)
        XCTAssertTrue(summary.warnings.isEmpty)

        reads = []
        let debug = LegacyMacOSPreferences(isDevelopment: true, home: tempDirectory, read: read)
        var debugSummary = MigrationSummary(library: .defaultLibrary())
        debug.apply(to: &debugSummary, using: LibboxCoreBridge())
        XCTAssertEqual(reads, ["com.kafeifei.xdial.debug"])
        XCTAssertEqual(debug.singleProfile, Data("debug-profile".utf8))
        XCTAssertEqual(debug.directory.lastPathComponent, ".xdial-debug")
        XCTAssertEqual(debugSummary.library.settings.updateChannel, "stable")
        XCTAssertNil(debugSummary.library.settings.localMixedPort)
    }

    func testLegacyMacOSPortRequiresOptInAndUsesOldDefault() {
        func migrated(_ values: [String: Any]) -> MigrationSummary {
            var summary = MigrationSummary(library: .defaultLibrary())
            LegacyMacOSPreferences(read: { _ in values }).apply(to: &summary, using: LibboxCoreBridge())
            return summary
        }
        let enabled = "xdial.localSOCKSShare.enabled"
        let port = "xdial.localSOCKSShare.port"
        XCTAssertNil(migrated([:]).library.settings.localMixedPort)
        XCTAssertNil(migrated([enabled: false, port: 1080]).library.settings.localMixedPort)
        XCTAssertEqual(migrated([enabled: true]).library.settings.localMixedPort, 5181)
        XCTAssertEqual(migrated([enabled: true, port: 80]).library.settings.localMixedPort, 5181)
        XCTAssertEqual(migrated([enabled: true, port: 65536]).library.settings.localMixedPort, 5181)
        let only = migrated(["xdial.connectionIngress.mode": "local-socks", enabled: false, port: 12080])
        XCTAssertEqual(only.library.settings.localMixedPort, 12080)
        XCTAssertTrue(only.warnings.first?.contains("接管系统流量") == true)
    }

    func testLegacyMacOSConflictingListenerDoesNotBreakMigratedLibrary() throws {
        var summary = MigrationSummary(library: .defaultLibrary())
        summary.library.lines = [
            XDialLine(id: "local", name: "Local", type: "socks", server: "localhost", serverPort: 5181)
        ]
        let core = LibboxCoreBridge()
        try core.validateLibrary(summary.library)
        LegacyMacOSPreferences(read: { _ in ["xdial.localSOCKSShare.enabled": true] })
            .apply(to: &summary, using: core)
        XCTAssertNil(summary.library.settings.localMixedPort)
        XCTAssertTrue(summary.warnings.first?.contains("5181") == true)
        try core.validateLibrary(summary.library)
    }
    #endif

    func testTunnelIPCRoundTrip() throws {
        let messages: [TunnelIPCMessage] = [
            .handshake,
            .reloadConfig(singBoxJSON: "{\"log\":{}}", scenarioID: "work"),
            .updateEnvelope(singBoxJSON: "{\"log\":{}}", scenarioID: "work", runtimeFingerprint: "fp-1"),
            .updateEnvelope(singBoxJSON: "{}", scenarioID: "work", runtimeFingerprint: nil),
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
            guard let impact = AppStoreError.blockedDeletionImpact(from: error) else {
                return XCTFail("Expected deletionBlocked, got \(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("用着，先"), error.localizedDescription)
            // Lines have no forced variant: the reference has to be detached first.
            XCTAssertFalse(impact.requiresForce)
            XCTAssertFalse(AppStoreError.isDeletionRequiringForce(error))
        }
        XCTAssertNotNil(store.lastError)
        XCTAssertNil(store.runtimeLastError)
        XCTAssertTrue(store.library.lines.contains(where: { $0.id == "hk-1" }))

        XCTAssertThrowsError(try store.deleteGroup(id: "group-hk")) { error in
            guard AppStoreError.blockedDeletionImpact(from: error) != nil else {
                return XCTFail("Expected deletionBlocked, got \(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("用着，先"), error.localizedDescription)
            XCTAssertFalse(AppStoreError.isDeletionRequiringForce(error))
        }
        XCTAssertNotNil(store.lastError)
        XCTAssertTrue(store.library.groups.contains(where: { $0.id == "group-hk" }))

        XCTAssertThrowsError(try store.deleteRuleSet(id: "rs-1")) { error in
            guard let impact = AppStoreError.blockedDeletionImpact(from: error) else {
                return XCTFail("Expected deletionBlocked, got \(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("的规则用着，先在场景里换掉它"), error.localizedDescription)
            // Rule sets can be force-deleted together with the rules that reference them.
            XCTAssertTrue(impact.requiresForce)
            XCTAssertTrue(AppStoreError.isDeletionRequiringForce(error))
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
            XCTAssertEqual(error.localizedDescription, "「Node A」还被「Node B」用着，先换掉它")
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

    // Real output of the current core: `xdial explain <library> <target> --scenario <id> --json`
    // (core/compiler/explain.go) on a library with the line hk-proxy「香港」, the inline rule set
    // rs-dev「开发」(github.com) and the remote rule sets rs-ads「广告」, rs-media「流媒体」.
    // Scenario work「办公」: rs-ads -> block, rs-dev -> hk-proxy, rs-media -> hk-proxy, final hk-proxy.
    // Scenario plain「普通」: rs-dev -> hk-proxy, final direct.
    static let goExplainRuleMatchedBehindARemoteSet = """
    {"target": "api.github.com", "parsed_host": "api.github.com", "scenario_id": "work", "scenario_name": "办公", "matched_rule_index": 1, "matched_rule_set_id": "rs-dev", "matched_rule_set_name": "开发", "matched_reason": "命中规则集「开发」域名后缀 github.com", "selected_line_id": "hk-proxy", "selected_line_name": "香港", "selected_line_type": "trojan", "is_fallback": false, "dns_server_tag": "dns-via-hk-proxy", "dns_perspective": "经出口「香港」隧道加密 DoH 解析", "candidate_remote_rule_sets": ["rs-ads"], "candidate_remote_rule_set_names": ["广告"]}
    """
    static let goExplainRuleMatched = """
    {"target": "api.github.com", "parsed_host": "api.github.com", "scenario_id": "plain", "scenario_name": "普通", "matched_rule_index": 0, "matched_rule_set_id": "rs-dev", "matched_rule_set_name": "开发", "matched_reason": "命中规则集「开发」域名后缀 github.com", "selected_line_id": "hk-proxy", "selected_line_name": "香港", "selected_line_type": "trojan", "is_fallback": false, "dns_server_tag": "dns-via-hk-proxy", "dns_perspective": "经出口「香港」隧道加密 DoH 解析"}
    """
    static let goExplainFallbackIP = """
    {"target": "8.8.8.8", "parsed_ip": "8.8.8.8", "scenario_id": "plain", "scenario_name": "普通", "matched_rule_index": -1, "matched_reason": "未命中任何规则，走场景兜底出口", "selected_line_id": "direct", "selected_line_name": "直连", "selected_line_type": "direct", "is_fallback": true, "dns_server_tag": "dns-direct", "dns_perspective": "直连本地 DNS（经物理网络默认接口）（目标为字面 IP，连接时无需 DNS 解析）"}
    """
    static let goExplainUncertain = """
    {"target": "example.org", "parsed_host": "example.org", "scenario_id": "work", "scenario_name": "办公", "matched_rule_index": -1, "matched_reason": "未命中本地可判定的规则；运行时可能命中远程规则集「广告」、「流媒体」，否则走兜底出口", "selected_line_id": "hk-proxy", "selected_line_name": "香港", "selected_line_type": "trojan", "is_fallback": false, "dns_server_tag": "dns-via-hk-proxy", "dns_perspective": "经出口「香港」隧道加密 DoH 解析", "candidate_remote_rule_sets": ["rs-ads", "rs-media"], "candidate_remote_rule_set_names": ["广告", "流媒体"]}
    """
    // The same verdict as an older core wrote it: IDs in the prose, no name fields.
    static let olderCoreExplainRuleMatchedBehindARemoteSet = """
    {"target": "api.github.com", "parsed_host": "api.github.com", "scenario_id": "work", "scenario_name": "办公", "matched_rule_index": 1, "matched_rule_set_id": "rs-dev", "matched_reason": "命中规则集 rs-dev 域名后缀 github.com", "selected_line_id": "hk-proxy", "selected_line_type": "trojan", "is_fallback": false, "dns_server_tag": "dns-via-hk-proxy", "dns_perspective": "经出口 hk-proxy 隧道加密 DoH 解析", "candidate_remote_rule_sets": ["rs-ads"]}
    """

    func testExplainReportDecodesRealGoExplainResultJSON() throws {
        let report = try JSONDecoder().decode(ExplainReport.self, from: Data(Self.goExplainRuleMatchedBehindARemoteSet.utf8))
        XCTAssertEqual(report.scenarioID, "work")
        XCTAssertEqual(report.scenarioName, "办公")
        XCTAssertEqual(report.targetKind, "domain")
        XCTAssertEqual(report.routeTargetID, "hk-proxy")
        XCTAssertEqual(report.routeTargetName, "香港", "核心给的出口名称优先")
        XCTAssertEqual(report.matchedRuleSetID, "rs-dev")
        XCTAssertEqual(report.matchedRuleSetName, "开发")
        XCTAssertEqual(report.matchedCondition, "命中规则集「开发」域名后缀 github.com")
        XCTAssertEqual(report.dnsServerTag, "dns-via-hk-proxy")
        XCTAssertEqual(report.dnsResolutionDescription, "经出口「香港」隧道加密 DoH 解析")
        XCTAssertTrue(report.coreProseUsesNames)
        XCTAssertFalse(report.isFallback)
        // A remote rule set ordered before the matching rule makes the verdict uncertain: a state of
        // its own, no longer a note with raw IDs.
        XCTAssertEqual(report.candidateRemoteRuleSetIDs, ["rs-ads"])
        XCTAssertEqual(report.candidateRemoteRuleSetNames, ["广告"])
        XCTAssertTrue(report.isUncertain)
        XCTAssertEqual(report.verdict, .uncertain)
        XCTAssertFalse(report.notes.contains(where: { $0.contains("rs-ads") }))
        XCTAssertEqual(report.uncertaintyExplanation?.contains("「广告」"), true)
        XCTAssertEqual(report.uncertainSummary, "不确定：可能命中远程规则集「广告」，否则走「香港」")

        let matched = try JSONDecoder().decode(ExplainReport.self, from: Data(Self.goExplainRuleMatched.utf8))
        XCTAssertEqual(matched.verdict, .ruleMatched)
        XCTAssertEqual(matched.verdictLabel, "规则命中")

        // Nothing matched, nothing in the way.
        let ipReport = try JSONDecoder().decode(ExplainReport.self, from: Data(Self.goExplainFallbackIP.utf8))
        XCTAssertEqual(ipReport.targetKind, "ip")
        XCTAssertEqual(ipReport.routeTargetID, "direct")
        XCTAssertEqual(ipReport.routeTargetName, "直连")
        XCTAssertTrue(ipReport.isFallback)
        XCTAssertEqual(ipReport.verdict, .fallback)
        XCTAssertNil(ipReport.uncertaintyExplanation)

        // The third state: nothing decidable offline matched, but remote rule sets are in the way.
        // `is_fallback` is false, the exit shown is only where the target ends if none of them hits.
        let uncertain = try JSONDecoder().decode(ExplainReport.self, from: Data(Self.goExplainUncertain.utf8))
        XCTAssertFalse(uncertain.isFallback)
        XCTAssertEqual(uncertain.verdict, .uncertain)
        XCTAssertEqual(uncertain.verdictLabel, "结果不确定")
        XCTAssertEqual(uncertain.candidateRemoteRuleSetsDescription, "「广告」「流媒体」")
        XCTAssertEqual(uncertain.uncertaintyExplanation?.contains("兜底出口"), true)
        XCTAssertEqual(uncertain.uncertainSummary, "不确定：可能命中远程规则集「广告」「流媒体」，否则走兜底出口「香港」")

        // A core that predates `is_fallback` must not call the uncertain verdict a fallback either.
        let legacyUncertain = try JSONDecoder().decode(
            ExplainReport.self,
            from: Data(Self.goExplainUncertain.replacingOccurrences(of: "\"is_fallback\": false, ", with: "").utf8)
        )
        XCTAssertFalse(legacyUncertain.isFallback)
        XCTAssertEqual(legacyUncertain.verdict, .uncertain)

        // An older core: IDs in the prose, no names; nothing claims the prose is readable.
        let older = try JSONDecoder().decode(ExplainReport.self, from: Data(Self.olderCoreExplainRuleMatchedBehindARemoteSet.utf8))
        XCTAssertFalse(older.coreProseUsesNames)
        XCTAssertEqual(older.routeTargetName, "hk-proxy")
        XCTAssertNil(older.matchedRuleSetName)

        // A report encoded by the app and decoded again keeps its names and does not pretend to be
        // a core payload.
        let reencoded = try JSONDecoder().decode(ExplainReport.self, from: JSONEncoder().encode(report))
        XCTAssertEqual(reencoded.routeTargetName, "香港")
        XCTAssertEqual(reencoded.candidateRemoteRuleSetNames, ["广告"])
        XCTAssertFalse(reencoded.coreProseUsesNames)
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

        XCTAssertTrue(store.isConnectInFlight)

        // Queue "beta" while "alpha" is still mid-flight. The queued call must not report back
        // before the request has really been carried out.
        var betaReturned = false
        let connectBetaTask = Task { @MainActor in
            try await store.connect(scenarioID: "beta")
            betaReturned = true
        }
        try await waitForCondition { store.queuedConnectWaiterCount == 1 }
        XCTAssertEqual(store.queuedConnectWaiterCount, 1)
        XCTAssertFalse(betaReturned)
        XCTAssertNil(store.appliedScenarioID)

        gatedBackend.shouldGateStart = false
        gatedBackend.releaseStartGate()
        try await connectAlphaTask.value
        try await connectBetaTask.value

        XCTAssertTrue(betaReturned)
        XCTAssertFalse(store.isConnectInFlight)
        XCTAssertEqual(store.appliedScenarioID, "beta")
        XCTAssertEqual(gatedBackend.activeScenarioID, "beta")
        XCTAssertTrue(store.connectionPhase.isConnected)

        // 2. disconnect() while a new connect("alpha") is gated must prevent stale connect completion from overwriting disconnected state.
        await store.disconnect()
        XCTAssertEqual(store.connectionPhase, .disconnected)

        gatedBackend.shouldGateStart = true
        let cancelledConnectTask = Task { @MainActor () -> Error? in
            do {
                try await store.connect(scenarioID: "alpha")
                return nil
            } catch {
                return error
            }
        }
        try await waitForCondition { gatedBackend.startGate != nil }
        XCTAssertTrue(store.isConnectInFlight)
        // A second caller queued behind the gated connect is cancelled by the disconnect as well.
        let queuedBehindCancelledTask = Task { @MainActor () -> Error? in
            do {
                try await store.connect(scenarioID: "beta")
                return nil
            } catch {
                return error
            }
        }
        try await waitForCondition { store.queuedConnectWaiterCount == 1 }
        await store.disconnect()
        XCTAssertFalse(store.isConnectInFlight)
        gatedBackend.shouldGateStart = false
        gatedBackend.releaseStartGate()
        let cancelledError = await cancelledConnectTask.value
        let queuedError = await queuedBehindCancelledTask.value

        for outcome in [cancelledError, queuedError] {
            guard let outcome else {
                XCTFail("A connect cancelled by disconnect() must not report success")
                continue
            }
            guard case AppStoreError.connectCancelledByDisconnect = outcome else {
                XCTFail("Expected connectCancelledByDisconnect, got \(outcome)")
                continue
            }
            XCTAssertTrue(AppStoreError.isUserCancellation(outcome))
        }
        XCTAssertEqual(store.connectionPhase, .disconnected)
        XCTAssertNil(store.appliedScenarioID)
        // The user disconnected on purpose: that is not an error to show.
        XCTAssertNil(store.lastError)

        // 3. Background -> external tunnel drop -> foreground scenePhase resync clears stale connected state.
        try await store.connect(scenarioID: "beta")
        XCTAssertTrue(store.connectionPhase.isConnected)
        await store.handleScenePhase(isActive: false)
        await gatedBackend.stopTunnel()
        await store.handleScenePhase(isActive: true)
        XCTAssertEqual(store.connectionPhase, .disconnected)
        XCTAssertNil(store.appliedScenarioID)
        await store.disconnect()
        store.prepareForHostExit()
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
        // and "beta" must still execute and connect cleanly. Both callers get the final outcome.
        let connectBetaTask = Task { @MainActor in
            try await store.connect(scenarioID: "beta")
        }
        try await waitForCondition { store.queuedConnectWaiterCount == 1 }
        XCTAssertEqual(store.queuedConnectWaiterCount, 1)
        gatedBackend.shouldGateStart = false
        gatedBackend.releaseStartGate()
        try await connectAlphaTask.value
        try await connectBetaTask.value

        XCTAssertEqual(store.appliedScenarioID, "beta")
        XCTAssertEqual(gatedBackend.activeScenarioID, "beta")
        XCTAssertTrue(store.connectionPhase.isConnected)
        XCTAssertFalse(store.isBusy)
        XCTAssertNil(store.lastError)
        await store.disconnect()
        store.prepareForHostExit()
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
        // No probe on `coordinator.onReconnectRequested` here: `AppStore.init` installs its own
        // handler and would replace it. An automatic reconnect is observed where it ends up, as
        // another start of the backend (`gatedBackend.startCount`).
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

        try await store.connect(scenarioID: "default")
        XCTAssertFalse(coordinator.explicitDisconnect)
        XCTAssertEqual(gatedBackend.startCount, 1)

        // Control: a drop nobody asked for IS followed by an automatic reconnect, and that shows up
        // as another backend start. This is what makes the "no reconnect" check below able to fail.
        gatedBackend.simulateUnexpectedDrop()
        try await waitForCondition {
            gatedBackend.startCount == 2 && store.connectionPhase.isConnected && !store.isConnectInFlight
        }
        XCTAssertEqual(gatedBackend.startCount, 2)
        XCTAssertTrue(store.connectionPhase.isConnected)
        XCTAssertFalse(coordinator.explicitDisconnect)

        // Clean external user stop (System Settings toggle OFF) sets explicitDisconnect and suppresses auto-reconnect.
        gatedBackend.simulateCleanExternalUserStop()
        try await waitForCondition {
            store.connectionPhase == .disconnected && coordinator.explicitDisconnect
        }
        XCTAssertEqual(store.connectionPhase, .disconnected)
        XCTAssertTrue(coordinator.explicitDisconnect)
        XCTAssertFalse(store.isAutomaticReconnectScheduled)
        // Bounded wait that ends early if a reconnect does get through (retry delay is 10 ms).
        try await waitForCondition(maxTicks: 30) { gatedBackend.startCount > 2 || store.isConnectInFlight }
        XCTAssertEqual(gatedBackend.startCount, 2)
        XCTAssertFalse(store.isConnectInFlight)
        XCTAssertEqual(store.connectionPhase, .disconnected)
        store.prepareForHostExit()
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
    private(set) var activeRuntimeFingerprint: String?
    var onPhaseChanged: (@MainActor (TunnelConnectionPhase) -> Void)?
    var onExternalUserDisconnect: (@MainActor () -> Void)?
    var shouldGateStart = false
    var startGate: CheckedContinuation<Void, Never>?
    var failNextStartError: Error?
    private var wasStoppedDuringGate = false
    /// The system refuses to start the next session with this error (`session.startTunnel` throws
    /// it). Handled by the production code: a real `NetworkExtensionTunnelBackend`
    /// (`beginStartAttempt` at every start, `requestSessionStart`), whose `lastDisconnectError`
    /// this backend reports.
    var refuseNextSessionStartWith: NSError?
    let sessionStarter = NetworkExtensionTunnelBackend()
    var lastDisconnectError: NSError? { sessionStarter.lastDisconnectError }

    // Knobs and counters for the fix-pack tests. Unlike `SimulatedTunnelBackend` this backend is
    // treated as a real one by `AppStore` (command streams, envelope refresh, auto-connect).
    var hasConfiguredProfile = false
    /// Report the applied runtime fingerprint in handshakes, like a current extension does.
    var reportsRuntimeFingerprint = false
    /// When set, handshakes report this fingerprint instead of the applied one.
    var handshakeFingerprintOverride: String?
    /// Apply a reload but answer with `nil`, as if the IPC response was lost on the way back.
    var losesReloadResponseAfterApplying = false
    var lastDisconnectProbe: TunnelLastDisconnectProbe = .unavailable
    private(set) var startCount = 0
    private(set) var reloadCount = 0
    private(set) var envelopeUpdateCount = 0
    private(set) var persistedSnapshotCount = 0
    private(set) var clearedStartSnapshotCount = 0

    func prepare() async {}

    func probeLastDisconnect() async -> TunnelLastDisconnectProbe {
        lastDisconnectProbe
    }

    func clearPendingStartSnapshot() async {
        clearedStartSnapshotCount += 1
    }

    func releaseStartGate() {
        let cont = startGate
        startGate = nil
        cont?.resume()
    }

    func startTunnel(singBoxJSON: String, scenarioID: String) async throws {
        try await startTunnel(singBoxJSON: singBoxJSON, scenarioID: scenarioID, runtimeFingerprint: nil)
    }

    func startTunnel(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async throws {
        _ = singBoxJSON
        startCount += 1
        _ = sessionStarter.beginStartAttempt()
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
        if let refusal = refuseNextSessionStartWith {
            refuseNextSessionStartWith = nil
            do {
                try sessionStarter.requestSessionStart { throw refusal }
            } catch {
                phase = sessionStarter.phase
                throw error
            }
        }
        if let error = failNextStartError {
            failNextStartError = nil
            phase = .failed(error.localizedDescription)
            throw error
        }
        activeScenarioID = scenarioID
        activeRuntimeFingerprint = runtimeFingerprint
        phase = .connected
    }

    func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String) async {
        await persistConfigurationSnapshot(singBoxJSON: singBoxJSON, scenarioID: scenarioID, runtimeFingerprint: nil)
    }

    func persistConfigurationSnapshot(singBoxJSON: String, scenarioID: String, runtimeFingerprint: String?) async {
        _ = (singBoxJSON, runtimeFingerprint)
        persistedSnapshotCount += 1
        activeScenarioID = scenarioID
    }

    /// Hold the next stops in `.disconnecting` until `releaseStopGate()`.
    var shouldGateStop = false
    var stopGate: CheckedContinuation<Void, Never>?

    func releaseStopGate() {
        let cont = stopGate
        stopGate = nil
        cont?.resume()
    }

    func stopTunnel() async {
        wasStoppedDuringGate = true
        activeScenarioID = nil
        activeRuntimeFingerprint = nil
        phase = .disconnecting
        if shouldGateStop {
            await withCheckedContinuation { cont in
                stopGate = cont
            }
        }
        phase = .disconnected
    }

    func simulateCleanExternalUserStop() {
        activeScenarioID = nil
        activeRuntimeFingerprint = nil
        onExternalUserDisconnect?()
        phase = .disconnected
    }

    /// The tunnel goes away without the user asking for it (crash, network loss).
    func simulateUnexpectedDrop() {
        activeScenarioID = nil
        activeRuntimeFingerprint = nil
        phase = .disconnected
    }

    func sendMessage(_ message: TunnelIPCMessage) async throws -> Data? {
        switch message {
        case .handshake:
            let fingerprint = reportsRuntimeFingerprint
                ? (handshakeFingerprintOverride ?? activeRuntimeFingerprint)
                : nil
            return try JSONEncoder().encode(TunnelHandshakeResponse(
                commandPort: 0,
                commandSecret: "",
                scenarioID: activeScenarioID ?? "",
                runtimeFingerprint: fingerprint,
                lastError: nil
            ))
        case .reloadConfig(_, let scenarioID, let runtimeFingerprint):
            reloadCount += 1
            activeScenarioID = scenarioID
            activeRuntimeFingerprint = runtimeFingerprint
            if losesReloadResponseAfterApplying {
                return nil
            }
            return try JSONEncoder().encode(TunnelReloadResponse(ok: true, scenarioID: scenarioID, error: nil))
        case .updateEnvelope(_, let scenarioID, let runtimeFingerprint):
            envelopeUpdateCount += 1
            activeScenarioID = scenarioID
            activeRuntimeFingerprint = runtimeFingerprint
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

// MARK: - Fix-pack test support

/// Core bridge whose behaviour tests can steer: compile failures and warnings, subscription
/// parsing / refreshing results, legacy migration outcome. Compiled JSON mirrors the parts of a real
/// sing-box document the store compares after a live switch (selector `default`, Tailscale
/// `exit_node`).
private final class ConfigurableCoreBridge: CoreDriving, @unchecked Sendable {
    struct State {
        var compileError: String?
        var validateError: String?
        var warnings: [String] = []
        var fingerprintSalt = ""
        /// Like the real compiler when Tailscale is the final exit: the exit node also changes DNS.
        var exitNodeChangesResolvers = false
        /// Like the real compiler: the secrets handed in end up in the compiled configuration.
        var includesCredentialsInConfig = false
        var compileCount = 0

        var migrateError: String?
        var migrationWarnings: [String] = []

        var importedLineCount = 0
        var importCreatesGroup = false
        var importCreatesScenario = false
        var importWarnings: [String] = []

        var refreshError: String?
        var refreshWarnings: [String] = []
        var refreshCount = 0
        var lastRefreshContent: Data?
        /// When set, a refresh blocks (off the main actor) until the semaphore is signalled.
        var refreshGate: DispatchSemaphore?

        /// When set, `explainTarget` answers with this core payload (decoded like the real bridge).
        var explainJSON: String?
    }

    private let lock = NSLock()
    private var storage = State()

    var state: State {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    @discardableResult
    func update<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }

    func validateLibrary(_ library: XDialLibrary) throws {
        _ = library
        if let message = state.validateError {
            throw CoreBridgeError.coreFailure(message)
        }
    }

    func compileScenario(
        _ library: XDialLibrary,
        credentials: [String: String],
        scenarioID: String,
        workingDir: String,
        includeLocalPort: Bool
    ) throws -> CompiledScenarioPayload {
        _ = workingDir
        let snapshot = update { state -> State in
            state.compileCount += 1
            return state
        }
        if let message = snapshot.compileError {
            throw CoreBridgeError.coreFailure(message)
        }
        guard let scenario = library.scenarios.first(where: { $0.id == scenarioID }) else {
            throw CoreBridgeError.coreFailure("找不到场景 \(scenarioID)")
        }

        var root: [String: Any] = [
            "scenario": scenarioID,
            "final": scenario.finalLineID,
            "rules": scenario.rules.map { "\($0.ruleSetID)->\($0.lineID):\($0.isEnabled)" },
            "dns": library.settings.remoteDNSServer ?? "",
            "ipv6": library.settings.ipv6Mode ?? "",
            "port": includeLocalPort ? (library.settings.localMixedPort.map { Int($0) } ?? 0) : -1
        ]
        root["outbounds"] = library.groups
            .filter { $0.mode == XDialConstants.groupModeSelector }
            .map { group -> [String: Any] in
                [
                    "tag": group.id,
                    "type": "selector",
                    "default": group.selected ?? "",
                    "outbounds": library.effectiveGroupMembers(group)
                ]
            }
        let tailscaleLines = library.lines.filter { $0.type == XDialConstants.lineTypeTailscale }
        root["endpoints"] = tailscaleLines.map { line -> [String: Any] in
            ["tag": line.id, "type": "tailscale", "exit_node": line.tailscale?.exitNode ?? ""]
        }
        if snapshot.includesCredentialsInConfig {
            root["secrets"] = credentials.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        }
        if snapshot.exitNodeChangesResolvers {
            root["accept_default_resolvers"] = tailscaleLines.contains {
                !($0.tailscale?.exitNode ?? "").isEmpty
            }
        }

        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        let json = String(decoding: data, as: UTF8.self)
        return CompiledScenarioPayload(
            scenarioID: scenarioID,
            scenarioName: scenario.name,
            runtimeFingerprint: "fp:\(snapshot.fingerprintSalt):\(json)",
            singBoxJSON: json,
            warnings: snapshot.warnings
        )
    }

    func explainTarget(_ library: XDialLibrary, scenarioID: String, target: String) throws -> ExplainReport {
        if let json = state.explainJSON {
            return try JSONDecoder().decode(ExplainReport.self, from: Data(json.utf8))
        }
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
        _ = content
        let snapshot = state
        let lines = (0..<snapshot.importedLineCount).map { index in
            XDialLine(
                id: "\(sourceID)-n\(index)",
                name: "Node \(index)",
                sourceID: sourceID,
                type: XDialConstants.lineTypeTrojan,
                server: "n\(index).example.com",
                serverPort: 443
            )
        }
        var groups: [XDialLineGroup] = []
        if snapshot.importCreatesGroup {
            groups.append(XDialLineGroup(
                id: "\(sourceID)-auto",
                name: "\(sourceName) 自动",
                mode: XDialConstants.groupModeURLTest,
                followSourceID: sourceID
            ))
            groups.append(XDialLineGroup(
                id: "\(sourceID)-select",
                name: "\(sourceName) 手动",
                mode: XDialConstants.groupModeSelector,
                followSourceID: sourceID
            ))
        }
        var scenario: XDialScenario?
        if snapshot.importCreatesScenario, !linesOnly {
            scenario = XDialScenario(
                id: XDialLibrary.ownedScenarioID(forSourceID: sourceID),
                name: "\(sourceName) 场景",
                finalLineID: groups.last?.id ?? XDialConstants.lineDirect
            )
        }
        return SubscriptionImportResult(
            source: XDialSource(
                id: sourceID,
                name: sourceName,
                kind: XDialConstants.sourceSubscription,
                url: sourceURL
            ),
            lines: lines,
            groups: groups,
            scenario: scenario,
            warnings: snapshot.importWarnings
        )
    }

    func refreshSubscription(
        library: XDialLibrary,
        credentials: [String: String],
        sourceID: String,
        content: Data
    ) throws -> SubscriptionRefreshResult {
        state.refreshGate?.wait()
        let snapshot = update { state -> State in
            if state.refreshError == nil {
                state.refreshCount += 1
                state.lastRefreshContent = content
            }
            return state
        }
        if let message = snapshot.refreshError {
            throw CoreBridgeError.coreFailure(message)
        }
        // Deliberately leaves `updated_at` alone: the store has to make sure it moves.
        var refreshed = library
        refreshed.lines.append(XDialLine(
            id: "\(sourceID)-r\(snapshot.refreshCount)",
            name: "Refreshed \(snapshot.refreshCount)",
            sourceID: sourceID,
            type: XDialConstants.lineTypeTrojan,
            server: "r\(snapshot.refreshCount).example.com",
            serverPort: 443
        ))
        return SubscriptionRefreshResult(
            library: refreshed,
            credentials: credentials,
            warnings: snapshot.refreshWarnings
        )
    }

    func migrateLegacyVault(encryptedData: Data, keyData: Data) throws -> MigrationSummary {
        _ = (encryptedData, keyData)
        let snapshot = state
        if let message = snapshot.migrateError {
            throw CoreBridgeError.coreFailure(message)
        }
        var library = XDialLibrary.defaultLibrary()
        library.lines.append(XDialLine(
            id: "migrated-line",
            name: "Migrated",
            type: XDialConstants.lineTypeTrojan,
            server: "a.example.com",
            serverPort: 443,
            credentialRef: "migrated-ref"
        ))
        return MigrationSummary(
            library: library,
            credentials: ["migrated-ref": "secret-value"],
            importedProfiles: 2,
            importedLines: 1,
            importedRuleSets: 0,
            importedScenarios: 1,
            warnings: snapshot.migrationWarnings
        )
    }
}

/// In-memory keychain that can be told to fail reads or writes of the credential blob (the library
/// key keeps working), and to run a hook right before a failing write.
private final class FlakySecretStore: SecretStoring, @unchecked Sendable {
    private let base = InMemorySecretStore()
    private let lock = NSLock()
    private var failsCredentialLoadsStorage = false
    private var failsCredentialSavesStorage = false
    private var failsLibraryMirrorSavesStorage = false
    private var failsLibraryMirrorLoadsStorage = false
    private var credentialLoadCountStorage = 0
    private var beforeFailingSaveStorage: (@Sendable () -> Void)?

    var failsCredentialLoads: Bool {
        get { withLock { failsCredentialLoadsStorage } }
        set { withLock { failsCredentialLoadsStorage = newValue } }
    }

    var failsCredentialSaves: Bool {
        get { withLock { failsCredentialSavesStorage } }
        set { withLock { failsCredentialSavesStorage = newValue } }
    }

    /// The keychain refuses to store the copy of the library (too large, locked, ...).
    var failsLibraryMirrorSaves: Bool {
        get { withLock { failsLibraryMirrorSavesStorage } }
        set { withLock { failsLibraryMirrorSavesStorage = newValue } }
    }

    /// The keychain cannot be read right now, so nobody can tell whether a copy exists.
    var failsLibraryMirrorLoads: Bool {
        get { withLock { failsLibraryMirrorLoadsStorage } }
        set { withLock { failsLibraryMirrorLoadsStorage = newValue } }
    }

    var credentialLoadCount: Int {
        withLock { credentialLoadCountStorage }
    }

    var beforeFailingSave: (@Sendable () -> Void)? {
        get { withLock { beforeFailingSaveStorage } }
        set { withLock { beforeFailingSaveStorage = newValue } }
    }

    /// What is really stored, bypassing fault injection.
    func storedCredentials() throws -> [String: String] {
        try base.loadCredentials()
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func isCredentialBlob(service: String, account: String) -> Bool {
        service == BuildIdentity.credentialKeychainService && account == BuildIdentity.credentialKeychainAccount
    }

    private func isLibraryMirror(service: String, account: String) -> Bool {
        service == BuildIdentity.libraryMirrorKeychainService
            && account == BuildIdentity.libraryMirrorKeychainAccount
    }

    func loadSecretData(service: String, account: String, accessGroup: String?) throws -> Data? {
        if isCredentialBlob(service: service, account: account) {
            let shouldFail = withLock { () -> Bool in
                credentialLoadCountStorage += 1
                return failsCredentialLoadsStorage
            }
            if shouldFail {
                // errSecInteractionNotAllowed: the keychain is locked.
                throw SecretStoreError.unexpectedStatus(-25308, operation: "读取")
            }
        }
        if isLibraryMirror(service: service, account: account), failsLibraryMirrorLoads {
            throw SecretStoreError.unexpectedStatus(-25308, operation: "读取")
        }
        return try base.loadSecretData(service: service, account: account, accessGroup: accessGroup)
    }

    func saveSecretData(_ data: Data, service: String, account: String, accessGroup: String?) throws {
        if isCredentialBlob(service: service, account: account), failsCredentialSaves {
            beforeFailingSave?()
            throw SecretStoreError.unexpectedStatus(-25308, operation: "写入")
        }
        if isLibraryMirror(service: service, account: account), failsLibraryMirrorSaves {
            // errSecAllocate: what an oversized item gets answered with.
            throw SecretStoreError.unexpectedStatus(-108, operation: "写入")
        }
        try base.saveSecretData(data, service: service, account: account, accessGroup: accessGroup)
    }

    func deleteSecret(service: String, account: String, accessGroup: String?) throws {
        try base.deleteSecret(service: service, account: account, accessGroup: accessGroup)
    }
}

/// Serves canned HTTP answers to an injected `URLSession`.
private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Registry {
        var responses: [String: (status: Int, body: Data)] = [:]
        var requestCounts: [String: Int] = [:]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var registry = Registry()

    static func setResponse(_ url: String, status: Int, body: String) {
        lock.lock()
        defer { lock.unlock() }
        registry.responses[url] = (status, Data(body.utf8))
    }

    static func requestCount(_ url: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return registry.requestCounts[url] ?? 0
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        registry = Registry()
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        _ = request
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let key = request.url?.absoluteString ?? ""
        Self.lock.lock()
        Self.registry.requestCounts[key, default: 0] += 1
        let canned = Self.registry.responses[key]
        Self.lock.unlock()

        guard let canned,
              let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: canned.status,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "text/plain"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: canned.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Wall clock a test can move.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(interval)
    }
}

/// Set from an Observation `onChange` callback, which may run on any thread.
private final class ObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    var isRaised: Bool {
        lock.lock()
        defer { lock.unlock() }
        return raised
    }

    func raise() {
        lock.lock()
        raised = true
        lock.unlock()
    }
}

/// Everything one store-level test needs, wired together.
@MainActor
private struct StoreHarness {
    let store: AppStore
    let vaultURL: URL
    let libraryStore: LibraryStore
    let bridge: ConfigurableCoreBridge
    let coordinator: NetworkRecoveryCoordinator
    let simulated: SimulatedTunnelBackend?
    let gated: GatedTunnelBackend?
}

// MARK: - Fix-pack tests (shared state layer + tunnel extension)

final class XDialSharedFixPackTests: XCTestCase {
    private var tempDirectory: URL!
    private var defaultsSuiteNames: [String] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-fixpack-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        StubURLProtocol.reset()
    }

    override func tearDown() {
        if let tempDirectory {
            // A test may have made a directory read-only on purpose.
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDirectory.path)
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        for suiteName in defaultsSuiteNames {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        defaultsSuiteNames.removeAll()
        StubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: Support

    /// Bounded polling instead of fixed sleeps: returns as soon as the condition holds.
    @MainActor
    private func pollUntil(
        maxTicks: Int = 500,
        intervalNanoseconds: UInt64 = 10_000_000,
        _ predicate: () -> Bool
    ) async -> Bool {
        for _ in 0..<maxTicks {
            if predicate() {
                return true
            }
            try? await Task.sleep(nanoseconds: intervalNanoseconds)
        }
        return predicate()
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "xdial-fixpack-\(UUID().uuidString)"
        defaultsSuiteNames.append(suiteName)
        return UserDefaults(suiteName: suiteName)!
    }

    private enum BackendKind {
        case simulated
        case gated
    }

    @MainActor
    private func makeHarness(
        _ name: String,
        backend backendKind: BackendKind = .simulated,
        bridge: ConfigurableCoreBridge = ConfigurableCoreBridge(),
        secretStore: any SecretStoring = InMemorySecretStore(),
        legacyProfilesURL: URL? = nil,
        urlSession: URLSession = .shared,
        clock: TestClock? = nil,
        defaults: UserDefaults? = nil,
        retryDelays: [TimeInterval] = [0.01],
        coordinator existingCoordinator: NetworkRecoveryCoordinator? = nil,
        simulatedBackend existingBackend: SimulatedTunnelBackend? = nil,
        mirrorsLibraryToKeychain: Bool = false,
        maximumKeychainMirrorBytes: Int = LibraryStore.defaultMaximumKeychainMirrorBytes
    ) -> StoreHarness {
        let vaultURL = tempDirectory.appendingPathComponent("\(name)/library.enc")
        let libraryStore = LibraryStore(
            fileURL: vaultURL,
            legacyProfilesURL: legacyProfilesURL,
            secretStore: secretStore,
            keychainAccessGroup: nil,
            mirrorsLibraryToKeychain: mirrorsLibraryToKeychain,
            maximumKeychainMirrorBytes: maximumKeychainMirrorBytes
        )
        let coordinator = existingCoordinator ?? NetworkRecoveryCoordinator(
            userDefaults: defaults ?? makeDefaults(),
            retryDelays: retryDelays,
            pathDebounceInterval: 0,
            wakeSettleDelay: 0
        )
        var simulated: SimulatedTunnelBackend?
        var gated: GatedTunnelBackend?
        let controller: TunnelController
        switch backendKind {
        case .simulated:
            // Passing a backend another store already drives models a host relaunch next to a
            // tunnel that keeps running.
            let backend = existingBackend ?? SimulatedTunnelBackend()
            simulated = backend
            controller = TunnelController(backend: backend)
        case .gated:
            let backend = GatedTunnelBackend()
            gated = backend
            controller = TunnelController(backend: backend)
        }
        let store: AppStore
        if let clock {
            store = AppStore(
                libraryStore: libraryStore,
                secretStore: secretStore,
                coreBridge: bridge,
                tunnelController: controller,
                recoveryCoordinator: coordinator,
                urlSession: urlSession,
                now: { clock.now }
            )
        } else {
            store = AppStore(
                libraryStore: libraryStore,
                secretStore: secretStore,
                coreBridge: bridge,
                tunnelController: controller,
                recoveryCoordinator: coordinator,
                urlSession: urlSession
            )
        }
        return StoreHarness(
            store: store,
            vaultURL: vaultURL,
            libraryStore: libraryStore,
            bridge: bridge,
            coordinator: coordinator,
            simulated: simulated,
            gated: gated
        )
    }

    private func trojanLine(_ id: String, sourceID: String? = nil, enabled: Bool = true) -> XDialLine {
        XDialLine(
            id: id,
            name: id.uppercased(),
            sourceID: sourceID,
            type: XDialConstants.lineTypeTrojan,
            enabled: enabled,
            server: "\(id).example.com",
            serverPort: 443
        )
    }

    private func writeLegacyVault(named name: String, withKey: Bool, into secretStore: InMemorySecretStore) throws -> (url: URL, bytes: Data) {
        let legacyURL = tempDirectory.appendingPathComponent("\(name)-legacy/profiles.enc")
        try FileManager.default.createDirectory(
            at: legacyURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let bytes = Data("legacy-vault-bytes-\(name)".utf8)
        try bytes.write(to: legacyURL)
        if withKey {
            try secretStore.saveSecretData(
                Data(repeating: 7, count: 32),
                service: BuildIdentity.legacyKeychainService,
                account: BuildIdentity.legacyKeychainAccount,
                accessGroup: nil
            )
        }
        return (legacyURL, bytes)
    }

    // MARK: 1-3 Bootstrap failure, recovery, migration report

    @MainActor
    func testBootstrapFailureStartsNothingAndBackupAndResetRecovers() async throws {
        // The previous launch left "connect automatically" armed.
        let defaults = makeDefaults()
        NetworkRecoveryCoordinator(userDefaults: defaults).recordUserConnectIntent()

        let secretStore = InMemorySecretStore()
        let h = makeHarness("unreadable", backend: .gated, secretStore: secretStore, defaults: defaults)
        let gated = try XCTUnwrap(h.gated)
        gated.hasConfiguredProfile = true

        let seedStore = LibraryStore(
            fileURL: h.vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        try seedStore.save(XDialLibrary.defaultLibrary())
        let corruptedBytes = Data("corrupted-ciphertext".utf8)
        try corruptedBytes.write(to: h.vaultURL)

        await h.store.bootstrap()
        XCTAssertFalse(h.store.isBootstrapped)
        let failure = try XCTUnwrap(h.store.bootstrapFailure)
        XCTAssertEqual(failure.kind, .libraryUnreadable)
        XCTAssertTrue(failure.canRetry)
        XCTAssertTrue(failure.canBackupAndReset)
        XCTAssertFalse(failure.canSkipLegacyMigration)
        XCTAssertFalse(failure.isPossiblyTransient)
        XCTAssertFalse(failure.title.isEmpty)
        XCTAssertEqual(LibraryRecoveryCopy.title(for: failure), "配置库读不出来")
        XCTAssertEqual(LibraryRecoveryCopy.actions(for: failure), [.backupAndReset])
        XCTAssertEqual(h.store.lastError, failure.message)

        // With only a placeholder library nothing may be started: no network monitoring, no
        // automatic connect, no start envelope, and a manual connect is refused.
        XCTAssertFalse(h.coordinator.isMonitoring)
        XCTAssertEqual(gated.startCount, 0)
        XCTAssertEqual(gated.persistedSnapshotCount, 0)
        do {
            try await h.store.connect()
            XCTFail("connect() must be refused while the library is not loaded")
        } catch {
            guard case AppStoreError.libraryNotLoaded = error else {
                return XCTFail("Expected libraryNotLoaded, got \(error)")
            }
        }
        XCTAssertEqual(gated.startCount, 0)
        XCTAssertThrowsError(try h.store.setCredential("pw", forRef: "line:x:secret"))
        XCTAssertEqual(try Data(contentsOf: h.vaultURL), corruptedBytes)

        // A retry of a deterministic failure fails the same way; the wrong recovery is rejected.
        await h.store.retryBootstrap()
        XCTAssertEqual(h.store.bootstrapFailure?.kind, .libraryUnreadable)
        do {
            try await h.store.skipLegacyMigrationAndStartFresh()
            XCTFail("Skipping the legacy migration does not apply to an unreadable library")
        } catch {
            guard case AppStoreError.recoveryNotApplicable = error else {
                return XCTFail("Expected recoveryNotApplicable, got \(error)")
            }
        }

        let backupResult = try await h.store.backupUnreadableLibraryAndReset()
        let backupURL = try XCTUnwrap(backupResult)
        XCTAssertEqual(try Data(contentsOf: backupURL), corruptedBytes)
        XCTAssertTrue(h.store.isBootstrapped)
        XCTAssertNil(h.store.bootstrapFailure)
        XCTAssertNil(h.store.lastError)
        XCTAssertEqual(h.store.library.scenarios.map(\.id), ["default"])
        XCTAssertTrue(h.store.lastNotice?.contains(backupURL.lastPathComponent) == true)

        // Now that a real library is loaded the runtime comes up, including the automatic connect
        // the previous launch asked for.
        XCTAssertTrue(h.coordinator.isMonitoring)
        let didAutoConnect = await pollUntil { h.store.connectionPhase.isConnected && !h.store.isConnectInFlight }
        XCTAssertTrue(didAutoConnect)
        XCTAssertEqual(gated.startCount, 1)

        // bootstrap() is idempotent: it does not reload over in-memory state.
        try h.store.upsertScenario(XDialScenario(id: "after-reset", name: "After", finalLineID: XDialConstants.lineDirect))
        await h.store.bootstrap()
        XCTAssertTrue(h.store.library.scenarios.contains { $0.id == "after-reset" })
        XCTAssertEqual(gated.startCount, 1)

        await h.store.disconnect()
        h.store.prepareForHostExit()
    }

    @MainActor
    func testLegacyMigrationFailureCanBeSkippedWithoutTouchingTheLegacyVault() async throws {
        let secretStore = InMemorySecretStore()
        let legacy = try writeLegacyVault(named: "skip", withKey: true, into: secretStore)
        let bridge = ConfigurableCoreBridge()
        bridge.update { $0.migrateError = "旧库格式无法识别" }

        let h = makeHarness("legacy-skip", bridge: bridge, secretStore: secretStore, legacyProfilesURL: legacy.url)
        await h.store.bootstrap()
        XCTAssertFalse(h.store.isBootstrapped)
        let failure = try XCTUnwrap(h.store.bootstrapFailure)
        XCTAssertEqual(failure.kind, .legacyMigration)
        XCTAssertTrue(failure.message.contains("旧库格式无法识别"))
        XCTAssertTrue(failure.canSkipLegacyMigration)
        XCTAssertFalse(failure.canBackupAndReset)
        XCTAssertFalse(failure.isPossiblyTransient)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.vaultURL.path))

        // Deterministic failures are not retried behind the user's back on activation.
        await h.store.handleHostDidBecomeActive()
        XCTAssertFalse(h.store.isBootstrapped)
        do {
            _ = try await h.store.backupUnreadableLibraryAndReset()
            XCTFail("There is no unreadable library to back up")
        } catch {
            guard case AppStoreError.recoveryNotApplicable = error else {
                return XCTFail("Expected recoveryNotApplicable, got \(error)")
            }
        }

        try await h.store.skipLegacyMigrationAndStartFresh()
        XCTAssertTrue(h.store.isBootstrapped)
        XCTAssertNil(h.store.bootstrapFailure)
        XCTAssertNil(h.store.migrationSummary)
        XCTAssertFalse(h.store.library.lines.contains { $0.id == "migrated-line" })
        XCTAssertEqual(try Data(contentsOf: legacy.url), legacy.bytes)

        // The next launch finds the new library and never tries the migration again.
        bridge.update { $0.migrateError = nil }
        let relaunch = makeHarness("legacy-skip", bridge: bridge, secretStore: secretStore, legacyProfilesURL: legacy.url)
        await relaunch.store.bootstrap()
        XCTAssertTrue(relaunch.store.isBootstrapped)
        XCTAssertNil(relaunch.store.migrationSummary)
        XCTAssertFalse(relaunch.store.library.lines.contains { $0.id == "migrated-line" })

        // A legacy vault whose key is gone is the same kind of failure.
        let keylessSecrets = InMemorySecretStore()
        let keylessLegacy = try writeLegacyVault(named: "keyless", withKey: false, into: keylessSecrets)
        let keyless = makeHarness("legacy-keyless", secretStore: keylessSecrets, legacyProfilesURL: keylessLegacy.url)
        await keyless.store.bootstrap()
        XCTAssertEqual(keyless.store.bootstrapFailure?.kind, .legacyMigration)
    }

    @MainActor
    func testCredentialReadFailureNeverContinuesWithEmptyCredentialsAndRetriesOnActivation() async throws {
        let secretStore = FlakySecretStore()
        let firstLaunch = makeHarness("keychain", secretStore: secretStore)
        await firstLaunch.store.bootstrap()
        try firstLaunch.store.upsertLine(trojanLine("n1"), secret: "pw-1")
        XCTAssertEqual(try secretStore.storedCredentials()["line:n1:secret"], "pw-1")

        // Next launch: the keychain is locked.
        secretStore.failsCredentialLoads = true
        let h = makeHarness("keychain", secretStore: secretStore)
        await h.store.bootstrap()
        XCTAssertFalse(h.store.isBootstrapped)
        let failure = try XCTUnwrap(h.store.bootstrapFailure)
        XCTAssertEqual(failure.kind, .credentialsUnreadable)
        XCTAssertTrue(failure.isPossiblyTransient)
        XCTAssertFalse(failure.canBackupAndReset)

        // Every write path is refused, so the stored secrets cannot be overwritten with an empty map.
        XCTAssertThrowsError(try h.store.setCredential("other", forRef: "line:n2:secret"))
        XCTAssertThrowsError(try h.store.upsertLine(trojanLine("n2"), secret: "pw-2"))
        XCTAssertEqual(try secretStore.storedCredentials(), ["line:n1:secret": "pw-1"])

        // Still locked: activation retries, fails again, and stays in the failure state.
        await h.store.handleHostDidBecomeActive()
        XCTAssertFalse(h.store.isBootstrapped)

        // Unlocked: the next activation loads everything.
        secretStore.failsCredentialLoads = false
        await h.store.handleScenePhase(isActive: true)
        XCTAssertTrue(h.store.isBootstrapped)
        XCTAssertNil(h.store.bootstrapFailure)
        XCTAssertNil(h.store.lastError)
        XCTAssertEqual(h.store.credentials["line:n1:secret"], "pw-1")
        XCTAssertTrue(h.store.library.lines.contains { $0.id == "n1" })

        // Concurrent callers share one bootstrap run.
        let concurrent = makeHarness("keychain", secretStore: secretStore)
        let loadsBefore = secretStore.credentialLoadCount
        async let first: Void = concurrent.store.bootstrap()
        async let second: Void = concurrent.store.bootstrap()
        _ = await (first, second)
        XCTAssertTrue(concurrent.store.isBootstrapped)
        XCTAssertEqual(secretStore.credentialLoadCount - loadsBefore, 1)
    }

    @MainActor
    func testMigrationSummaryIsPersistedWithoutSecretsUntilDismissed() async throws {
        let secretStore = InMemorySecretStore()
        let legacy = try writeLegacyVault(named: "report", withKey: true, into: secretStore)
        let bridge = ConfigurableCoreBridge()
        bridge.update { $0.migrationWarnings = ["规则 Claude App 已跳过"] }

        let firstLaunch = makeHarness("report", bridge: bridge, secretStore: secretStore, legacyProfilesURL: legacy.url)
        await firstLaunch.store.bootstrap()
        XCTAssertTrue(firstLaunch.store.isBootstrapped)
        let summary = try XCTUnwrap(firstLaunch.store.migrationSummary)
        XCTAssertEqual(summary.importedProfiles, 2)
        XCTAssertEqual(summary.importedLines, 1)
        XCTAssertEqual(summary.warnings, ["规则 Claude App 已跳过"])
        // The observable summary never carries the migrated plaintext secrets.
        XCTAssertTrue(summary.credentials.isEmpty)
        XCTAssertEqual(firstLaunch.store.credentials["migrated-ref"], "secret-value")
        let firstDate = try XCTUnwrap(firstLaunch.store.migrationSummaryDate)

        let reportURL = firstLaunch.libraryStore.migrationReportFileURL
        let reportText = try String(contentsOf: reportURL, encoding: .utf8)
        XCTAssertFalse(reportText.contains("secret-value"))
        XCTAssertFalse(reportText.contains("migrated-ref"))

        // The report is still there on the next launch (the notice alone would be gone).
        let secondLaunch = makeHarness("report", bridge: bridge, secretStore: secretStore, legacyProfilesURL: legacy.url)
        await secondLaunch.store.bootstrap()
        let restored = try XCTUnwrap(secondLaunch.store.migrationSummary)
        XCTAssertEqual(restored.importedProfiles, 2)
        XCTAssertEqual(restored.importedLines, 1)
        XCTAssertEqual(restored.importedScenarios, 1)
        XCTAssertEqual(restored.warnings, ["规则 Claude App 已跳过"])
        XCTAssertTrue(restored.credentials.isEmpty)
        XCTAssertEqual(restored.library, secondLaunch.store.library)
        let restoredDate = try XCTUnwrap(secondLaunch.store.migrationSummaryDate)
        XCTAssertEqual(restoredDate.timeIntervalSince1970, firstDate.timeIntervalSince1970, accuracy: 1.0)

        secondLaunch.store.dismissMigrationSummary()
        XCTAssertNil(secondLaunch.store.migrationSummary)
        XCTAssertNil(secondLaunch.store.migrationSummaryDate)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reportURL.path))

        let thirdLaunch = makeHarness("report", bridge: bridge, secretStore: secretStore, legacyProfilesURL: legacy.url)
        await thirdLaunch.store.bootstrap()
        XCTAssertTrue(thirdLaunch.store.isBootstrapped)
        XCTAssertNil(thirdLaunch.store.migrationSummary)
    }

    // MARK: 23 saveLibrary keeps disk, keychain and memory consistent

    @MainActor
    func testSaveLibraryRollsBackTheFileWhenTheKeychainWriteFails() async throws {
        let secretStore = FlakySecretStore()
        let h = makeHarness("rollback", secretStore: secretStore)
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("keep"), secret: "keep-pw")
        let libraryBefore = h.store.library
        let credentialsBefore = h.store.credentials

        // Whole-library replacement, the way the control socket's `library_import` does it.
        var replacement = libraryBefore
        replacement.lines.append(trojanLine("imported"))
        replacement.scenarios.append(XDialScenario(id: "imported-scn", name: "Imported", finalLineID: "imported"))
        var replacementCredentials = credentialsBefore
        replacementCredentials["line:imported:secret"] = "imported-pw"

        secretStore.failsCredentialSaves = true
        XCTAssertThrowsError(try h.store.saveLibrary(replacement, credentials: replacementCredentials)) { error in
            guard case SecretStoreError.unexpectedStatus = error else {
                return XCTFail("The original keychain error must be rethrown, got \(error)")
            }
        }

        // Memory, the library file and the keychain all still describe the previous configuration.
        XCTAssertEqual(h.store.library, libraryBefore)
        XCTAssertEqual(h.store.credentials, credentialsBefore)
        XCTAssertEqual(try secretStore.storedCredentials(), credentialsBefore)
        let reader = LibraryStore(
            fileURL: h.vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        XCTAssertEqual(try reader.load(), libraryBefore)
        // The store's own bookkeeping matches the file: no phantom "modified externally".
        XCTAssertFalse(h.libraryStore.hasExternalModification())
        XCTAssertFalse(h.store.reloadIfExternallyModified())

        // The same goes for single-object edits that carry a secret.
        XCTAssertThrowsError(try h.store.upsertLine(trojanLine("n2"), secret: "pw-2"))
        XCTAssertEqual(h.store.library, libraryBefore)
        XCTAssertEqual(try reader.load(), libraryBefore)

        // Once the keychain works again the very same save goes through.
        secretStore.failsCredentialSaves = false
        try h.store.saveLibrary(replacement, credentials: replacementCredentials)
        XCTAssertEqual(h.store.library, replacement)
        XCTAssertEqual(h.store.credentials, replacementCredentials)
        XCTAssertEqual(try secretStore.storedCredentials(), replacementCredentials)
        XCTAssertEqual(try reader.load(), replacement)
        XCTAssertNil(h.store.lastError)
    }

    @MainActor
    func testSaveLibraryFollowsWhatIsPersistedWhenTheRollbackFailsToo() async throws {
        let secretStore = FlakySecretStore()
        let h = makeHarness("rollback-fails", secretStore: secretStore)
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("keep"), secret: "keep-pw")
        let credentialsBefore = h.store.credentials

        var replacement = h.store.library
        replacement.lines.append(trojanLine("imported"))
        var replacementCredentials = credentialsBefore
        replacementCredentials["line:imported:secret"] = "imported-pw"

        // The keychain write fails and, right then, the library directory turns read-only, so the
        // rollback of the already written file fails as well.
        let directoryPath = h.vaultURL.deletingLastPathComponent().path
        secretStore.failsCredentialSaves = true
        secretStore.beforeFailingSave = {
            try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directoryPath)
        }
        var thrown: Error?
        do {
            try h.store.saveLibrary(replacement, credentials: replacementCredentials)
        } catch {
            thrown = error
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryPath)
        secretStore.beforeFailingSave = nil

        guard case AppStoreError.credentialSaveFailedLibraryNotRolledBack? = thrown as? AppStoreError else {
            return XCTFail("Expected credentialSaveFailedLibraryNotRolledBack, got \(String(describing: thrown))")
        }
        // The store mirrors what really is persisted: the new library with the old credentials.
        XCTAssertEqual(h.store.library, replacement)
        XCTAssertEqual(h.store.credentials, credentialsBefore)
        XCTAssertEqual(try secretStore.storedCredentials(), credentialsBefore)
        XCTAssertNotNil(h.store.lastError)
        let reader = LibraryStore(
            fileURL: h.vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil
        )
        XCTAssertEqual(try reader.load(), replacement)

        // Later saves work normally.
        secretStore.failsCredentialSaves = false
        try h.store.setCredential("imported-pw", forRef: "line:imported:secret")
        try h.store.upsertScenario(XDialScenario(id: "later", name: "Later", finalLineID: "imported"))
        XCTAssertEqual(try reader.load(), h.store.library)
    }

    // MARK: 29-32 Model helpers

    func testIPv6ModeFoldsLegacyValuesIntoTwoChoices() {
        XCTAssertEqual(XDialIPv6Mode.selectableModes, [.automatic, .ipv4Only])
        XCTAssertEqual(XDialIPv6Mode(storedValue: nil), .automatic)
        XCTAssertEqual(XDialIPv6Mode(storedValue: ""), .automatic)
        XCTAssertEqual(XDialIPv6Mode(storedValue: "auto"), .automatic)
        XCTAssertEqual(XDialIPv6Mode(storedValue: XDialIPv6Mode.legacyPreferIPv4StoredValue), .automatic)
        XCTAssertEqual(XDialIPv6Mode(storedValue: " IPv4_Only "), .ipv4Only)
        XCTAssertEqual(XDialIPv6Mode.displayName(forStoredValue: "prefer_ipv4"), XDialIPv6Mode.automatic.displayName)

        var settings = XDialSettings()
        settings.ipv6Mode = "prefer_ipv4"
        XCTAssertEqual(settings.normalizedIPv6Mode, .automatic)
        // Picking the mode already in effect must not rewrite the stored value (no phantom edit).
        settings.normalizedIPv6Mode = .automatic
        XCTAssertEqual(settings.ipv6Mode, "prefer_ipv4")
        settings.normalizedIPv6Mode = .ipv4Only
        XCTAssertEqual(settings.ipv6Mode, "ipv4_only")
        settings.normalizedIPv6Mode = .automatic
        XCTAssertEqual(settings.ipv6Mode, "auto")
    }

    @MainActor
    func testObjectIDHelpersAndCreateEntriesRejectCollisions() async throws {
        let h = makeHarness("ids")
        await h.store.bootstrap()
        try h.store.createLine(trojanLine("hk-1"), secret: "pw-hk")
        try h.store.createGroup(XDialLineGroup(
            id: "grp-hk",
            name: "香港",
            mode: XDialConstants.groupModeSelector,
            members: ["hk-1"]
        ))
        try h.store.createRuleSet(XDialRuleSet(id: "rs-ai", name: "AI", kind: XDialConstants.ruleSetInline, domainSuffixes: ["openai.com"]))
        try h.store.createSource(XDialSource(id: "src-a", name: "机场 A", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a"))
        try h.store.createScenario(XDialScenario(id: "work", name: "办公", finalLineID: "grp-hk"))

        // Lines and groups share one namespace, together with the engine's reserved IDs.
        XCTAssertFalse(h.store.isObjectIDAvailable("hk-1", kind: .line))
        XCTAssertFalse(h.store.isObjectIDAvailable("hk-1", kind: .group))
        XCTAssertFalse(h.store.isObjectIDAvailable("grp-hk", kind: .line))
        XCTAssertFalse(h.store.isObjectIDAvailable(XDialConstants.lineDirect, kind: .line))
        XCTAssertFalse(h.store.isObjectIDAvailable("tun-in", kind: .group))
        XCTAssertTrue(h.store.isObjectIDAvailable("hk-1", kind: .ruleSet))
        XCTAssertTrue(h.store.isObjectIDAvailable("hk-2", kind: .line))
        XCTAssertFalse(h.store.isObjectIDAvailable("work", kind: .scenario))

        // A second "new" object with a taken ID is rejected instead of silently replacing the first.
        let original = try XCTUnwrap(h.store.library.lines.first { $0.id == "hk-1" })
        XCTAssertThrowsError(try h.store.createLine(trojanLine("hk-1"))) { error in
            guard case AppStoreError.objectIDConflict(let kind, let id, let existing) = error else {
                return XCTFail("Expected objectIDConflict, got \(error)")
            }
            XCTAssertEqual(kind, .line)
            XCTAssertEqual(id, "hk-1")
            XCTAssertTrue(existing.contains("线路"))
        }
        XCTAssertThrowsError(try h.store.createGroup(XDialLineGroup(id: "hk-1", name: "撞名", mode: XDialConstants.groupModeSelector, members: ["hk-1"])))
        XCTAssertThrowsError(try h.store.createLine(trojanLine("grp-hk")))
        XCTAssertThrowsError(try h.store.createLine(trojanLine(XDialConstants.lineBlock)))
        XCTAssertThrowsError(try h.store.createRuleSet(XDialRuleSet(id: "rs-ai", name: "Other", kind: XDialConstants.ruleSetInline)))
        XCTAssertThrowsError(try h.store.createSource(XDialSource(id: "src-a", name: "Other")))
        XCTAssertThrowsError(try h.store.createScenario(XDialScenario(id: "work", name: "Other", finalLineID: XDialConstants.lineDirect)))
        XCTAssertEqual(h.store.library.lines.first { $0.id == "hk-1" }, original)
        XCTAssertEqual(h.store.credentials["line:hk-1:secret"], "pw-hk")
        XCTAssertEqual(h.store.library.scenarios.first { $0.id == "work" }?.name, "办公")
        // Editing an existing object still goes through upsert.
        var renamed = original
        renamed.name = "香港 1"
        try h.store.upsertLine(renamed)
        XCTAssertEqual(h.store.library.lines.first { $0.id == "hk-1" }?.name, "香港 1")

        // Suggested IDs are valid, derived from the name and never collide.
        XCTAssertEqual(XDialLibrary.slugifiedID(from: "  HK Premium #1 "), "hk-premium-1")
        XCTAssertEqual(XDialLibrary.slugifiedID(from: "香港节点"), "")
        XCTAssertEqual(h.store.suggestedObjectID(basedOn: "Work", kind: .scenario), "scn-work")
        XCTAssertEqual(h.store.suggestedObjectID(basedOn: "grp hk", kind: .group), "grp-hk-2")
        let cjkID = h.store.suggestedObjectID(basedOn: "香港节点", kind: .line)
        XCTAssertTrue(cjkID.hasPrefix("line-"))
        XCTAssertTrue(h.store.isObjectIDAvailable(cjkID, kind: .line))
        XCTAssertEqual(
            h.store.library.uniqueID(basedOn: "Work", kind: .scenario, additionallyReserved: ["scn-work"]),
            "scn-work-2"
        )
    }

    func testWireGuardReservedDecodesNumberArrayAndLegacyBase64AndEncodesNumbers() throws {
        let numberForm = Data(#"{"server":"wg.example.com","server_port":51820,"public_key":"pk","reserved":[1,2,3]}"#.utf8)
        let base64Form = Data(#"{"server":"wg.example.com","server_port":51820,"public_key":"pk","reserved":"AQID"}"#.utf8)
        let absentForm = Data(#"{"server":"wg.example.com","server_port":51820,"public_key":"pk"}"#.utf8)
        let nullForm = Data(#"{"server":"wg.example.com","server_port":51820,"public_key":"pk","reserved":null}"#.utf8)

        let fromNumbers = try JSONDecoder().decode(XDialWireGuardPeer.self, from: numberForm)
        let fromBase64 = try JSONDecoder().decode(XDialWireGuardPeer.self, from: base64Form)
        XCTAssertEqual(fromNumbers.reserved, [1, 2, 3])
        XCTAssertEqual(fromBase64.reserved, [1, 2, 3])
        XCTAssertEqual(fromNumbers, fromBase64)
        XCTAssertNil(try JSONDecoder().decode(XDialWireGuardPeer.self, from: absentForm).reserved)
        XCTAssertNil(try JSONDecoder().decode(XDialWireGuardPeer.self, from: nullForm).reserved)

        // Whatever was read, what is written is the documented number array.
        let encoded = try JSONEncoder().encode(fromBase64)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["reserved"] as? [Int], [1, 2, 3])
        XCTAssertNil(object["reserved"] as? String)
        XCTAssertEqual(try JSONDecoder().decode(XDialWireGuardPeer.self, from: encoded), fromNumbers)

        // Neither a number array nor base64: a decoding error, not silent data loss.
        let invalidForm = Data(#"{"server":"wg.example.com","server_port":51820,"public_key":"pk","reserved":"not base64!"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(XDialWireGuardPeer.self, from: invalidForm))
        let outOfRange = Data(#"{"server":"wg.example.com","server_port":51820,"public_key":"pk","reserved":[1,2,300]}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(XDialWireGuardPeer.self, from: outOfRange))

        // A whole library holding the legacy form still loads and re-saves in the new form.
        let libraryJSON = Data("""
        {
          "schema_version": 1,
          "lines": [{
            "id": "wg-1", "name": "WG", "type": "wireguard",
            "wireguard": {
              "local_address": ["10.0.0.2/32"],
              "private_key_ref": "line:wg-1:key",
              "peers": [{"server": "wg.example.com", "server_port": 51820, "public_key": "pk", "reserved": "AQID"}]
            }
          }],
          "scenarios": [{"id": "default", "name": "默认", "final_line_id": "direct"}]
        }
        """.utf8)
        let library = try JSONDecoder().decode(XDialLibrary.self, from: libraryJSON)
        XCTAssertEqual(library.lines.first?.wireguard?.peers.first?.reserved, [1, 2, 3])
        let reencoded = String(decoding: try JSONEncoder().encode(library), as: UTF8.self)
        XCTAssertTrue(reencoded.contains("\"reserved\":[1,2,3]"))
    }

    func testExplainReportHonoursExplicitFallbackFlagFromTheCore() throws {
        // The core says "this is the scenario's default exit" explicitly; the flag wins over any
        // guess based on the rule index or the wording of the reason.
        let explicitFallback = Data("""
        {
          "target": "example.org", "scenario_id": "work", "scenario_name": "办公",
          "matched_rule_index": 0, "matched_reason": "命中第 1 条场景规则",
          "selected_line_id": "direct", "selected_line_type": "direct",
          "dns_server_tag": "dns-direct", "dns_perspective": "直连解析",
          "is_fallback": true
        }
        """.utf8)
        XCTAssertTrue(try JSONDecoder().decode(ExplainReport.self, from: explicitFallback).isFallback)

        let explicitMatch = Data("""
        {
          "target": "example.org", "scenario_id": "work", "scenario_name": "办公",
          "matched_rule_index": -1, "matched_reason": "未命中显式规则，使用场景默认出口 (final)",
          "selected_line_id": "direct", "selected_line_type": "direct",
          "dns_server_tag": "dns-direct", "dns_perspective": "直连解析",
          "is_fallback": false
        }
        """.utf8)
        XCTAssertFalse(try JSONDecoder().decode(ExplainReport.self, from: explicitMatch).isFallback)

        // Older cores do not send the flag: fall back to the rule index.
        let legacyNoFlag = Data("""
        {
          "target": "example.org", "scenario_id": "work", "scenario_name": "办公",
          "matched_rule_index": -1, "matched_reason": "未命中显式规则，使用场景默认出口 (final)",
          "selected_line_id": "direct", "selected_line_type": "direct",
          "dns_server_tag": "dns-direct", "dns_perspective": "直连解析"
        }
        """.utf8)
        XCTAssertTrue(try JSONDecoder().decode(ExplainReport.self, from: legacyNoFlag).isFallback)
    }

    // MARK: 4-7 Subscriptions

    @MainActor
    func testSubscriptionAutoUpdateRefreshesDueSourcesAndBacksOffOnFailure() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = TestClock(start)
        let h = makeHarness("auto-update", urlSession: StubURLProtocol.makeSession(), clock: clock)
        await h.store.bootstrap()
        // Keep the built-in timer out of this test: the passes are driven explicitly.
        h.store.subscriptionAutoUpdateMinimumDelay = 3600

        let url = "https://sub.example/auto-\(UUID().uuidString)"
        try h.store.upsertSource(XDialSource(
            id: "sub-a",
            name: "机场 A",
            kind: XDialConstants.sourceSubscription,
            url: url,
            updatedAt: Int64(start.timeIntervalSince1970),
            autoUpdateIntervalMinutes: 60
        ))
        // Sources that cannot or should not auto-update never become due.
        try h.store.upsertSource(XDialSource(
            id: "sub-off",
            name: "不自动更新",
            kind: XDialConstants.sourceSubscription,
            url: "https://sub.example/off",
            updatedAt: 0,
            autoUpdateIntervalMinutes: 0
        ))
        try h.store.upsertSource(XDialSource(
            id: "sub-nourl",
            name: "没有地址",
            kind: XDialConstants.sourceSubscription,
            updatedAt: 0,
            autoUpdateIntervalMinutes: 30
        ))

        clock.advance(by: 600)
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(), start.addingTimeInterval(3600))
        XCTAssertTrue(h.store.subscriptionSourceIDsDueForAutoUpdate().isEmpty)
        let nothingDue = await h.store.runDueSubscriptionAutoUpdates()
        XCTAssertTrue(nothingDue.isEmpty)
        XCTAssertEqual(StubURLProtocol.requestCount(url), 0)

        // The interval elapsed: the source is refreshed in the background.
        clock.advance(by: 3001)
        XCTAssertEqual(h.store.subscriptionSourceIDsDueForAutoUpdate(), ["sub-a"])
        StubURLProtocol.setResponse(url, status: 200, body: "payload-1")
        let updated = await h.store.runDueSubscriptionAutoUpdates()
        XCTAssertEqual(updated, ["sub-a"])
        XCTAssertEqual(h.bridge.state.refreshCount, 1)
        XCTAssertEqual(h.bridge.state.lastRefreshContent, Data("payload-1".utf8))
        XCTAssertTrue(h.store.library.lines.contains { $0.id == "sub-a-r1" })
        XCTAssertEqual(
            h.store.library.sources.first { $0.id == "sub-a" }?.updatedAt,
            Int64(clock.now.timeIntervalSince1970)
        )
        XCTAssertEqual(h.store.lastNotice, "订阅「机场 A」已自动更新")
        XCTAssertFalse(h.store.isBusy)
        XCTAssertNil(h.store.lastError)
        XCTAssertTrue(h.store.subscriptionAutoUpdateErrors.isEmpty)
        XCTAssertTrue(h.store.subscriptionSourceIDsDueForAutoUpdate().isEmpty)
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(), clock.now.addingTimeInterval(3600))

        // A failing update stays out of the user's way, is reported per source and retried with
        // growing delays instead of hammering the server.
        clock.advance(by: 3601)
        StubURLProtocol.setResponse(url, status: 500, body: "<html>oops</html>")
        let failedOnce = await h.store.runDueSubscriptionAutoUpdates()
        XCTAssertTrue(failedOnce.isEmpty)
        XCTAssertEqual(h.bridge.state.refreshCount, 1)
        XCTAssertEqual(h.store.subscriptionAutoUpdateErrors["sub-a"], "服务器返回 500", "行里已有来源名，只放原因")
        XCTAssertEqual(h.store.subscriptionAutoUpdateFailure(sourceID: "sub-a"), "自动更新「机场 A」失败：服务器返回 500")
        XCTAssertNil(h.store.lastError)
        XCTAssertFalse(h.store.isBusy)
        XCTAssertTrue(h.store.subscriptionSourceIDsDueForAutoUpdate().isEmpty)
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(), clock.now.addingTimeInterval(300))

        clock.advance(by: 301)
        let failedTwice = await h.store.runDueSubscriptionAutoUpdates()
        XCTAssertTrue(failedTwice.isEmpty)
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(), clock.now.addingTimeInterval(600))

        clock.advance(by: 601)
        StubURLProtocol.setResponse(url, status: 200, body: "payload-2")
        h.bridge.update { $0.refreshWarnings = ["节点「x」已跳过"] }
        let recovered = await h.store.runDueSubscriptionAutoUpdates()
        XCTAssertEqual(recovered, ["sub-a"])
        XCTAssertEqual(h.store.lastNotice, "订阅「机场 A」已自动更新", "自动更新的警告只在提示槽里")
        XCTAssertTrue(h.store.subscriptionAutoUpdateErrors.isEmpty)
        XCTAssertTrue(h.store.library.lines.contains { $0.id == "sub-a-r2" })
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(), clock.now.addingTimeInterval(3600))

        // A manual refresh also moves the schedule, and says how many warnings it brought.
        clock.advance(by: 1800)
        _ = try await h.store.refreshSubscription(sourceID: "sub-a", content: Data("manual".utf8))
        XCTAssertEqual(h.store.lastNotice, "已刷新订阅「机场 A」，有 1 条警告")
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(), clock.now.addingTimeInterval(3600))

        XCTAssertEqual(AppStore.subscriptionAutoUpdateRetryDelay(failureCount: 1), 300)
        XCTAssertEqual(AppStore.subscriptionAutoUpdateRetryDelay(failureCount: 2), 600)
        XCTAssertEqual(AppStore.subscriptionAutoUpdateRetryDelay(failureCount: 4), 2400)
        XCTAssertEqual(AppStore.subscriptionAutoUpdateRetryDelay(failureCount: 50), 6 * 3600)
        h.store.prepareForHostExit()
    }

    @MainActor
    func testSubscriptionAutoUpdateTimerRunsByItself() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = TestClock(start.addingTimeInterval(7200))
        let h = makeHarness("auto-update-timer", urlSession: StubURLProtocol.makeSession(), clock: clock)
        await h.store.bootstrap()
        h.store.subscriptionAutoUpdateMinimumDelay = 0.02

        let url = "https://sub.example/timer-\(UUID().uuidString)"
        StubURLProtocol.setResponse(url, status: 200, body: "payload")
        // Saving an overdue source arms the timer; nobody calls the update pass explicitly.
        try h.store.upsertSource(XDialSource(
            id: "sub-t",
            name: "定时",
            kind: XDialConstants.sourceSubscription,
            url: url,
            updatedAt: Int64(start.timeIntervalSince1970),
            autoUpdateIntervalMinutes: 60
        ))
        let didUpdate = await pollUntil { h.store.library.lines.contains { $0.id == "sub-t-r1" } }
        XCTAssertTrue(didUpdate)
        XCTAssertEqual(StubURLProtocol.requestCount(url), 1)
        XCTAssertEqual(h.store.library.sources.first { $0.id == "sub-t" }?.updatedAt, Int64(clock.now.timeIntervalSince1970))
        h.store.prepareForHostExit()
    }

    @MainActor
    func testSubscriptionDownloadTreatsNonSuccessHTTPStatusAsFailure() async throws {
        let bridge = ConfigurableCoreBridge()
        bridge.update { $0.importedLineCount = 2 }
        let h = makeHarness("http-status", bridge: bridge, urlSession: StubURLProtocol.makeSession())
        await h.store.bootstrap()
        let sourcesBefore = h.store.library.sources.count

        let url = "https://sub.example/status-\(UUID().uuidString)"
        StubURLProtocol.setResponse(url, status: 404, body: "<html>Not Found</html>")
        do {
            _ = try await h.store.importSubscription(fromURL: url, name: "坏订阅")
            XCTFail("An HTTP 404 page must not be imported")
        } catch {
            XCTAssertEqual(error.localizedDescription, "服务器返回 404")
        }
        XCTAssertEqual(h.store.library.sources.count, sourcesBefore)
        XCTAssertFalse(h.store.isBusy)

        StubURLProtocol.setResponse(url, status: 200, body: "nodes")
        let imported = try await h.store.importSubscription(fromURL: url, name: "好订阅")
        let sourceID = imported.source.id
        XCTAssertEqual(imported.lines.count, 2)

        // An error page on refresh never reaches the parser, so the existing lines survive.
        StubURLProtocol.setResponse(url, status: 503, body: "<html>busy</html>")
        do {
            _ = try await h.store.refreshSubscription(sourceID: sourceID)
            XCTFail("An HTTP 503 page must not be parsed as a subscription")
        } catch {
            XCTAssertEqual(error.localizedDescription, "刷新「好订阅」失败：服务器返回 503", "两个来源同时失败也分得清")
        }
        XCTAssertEqual(bridge.state.refreshCount, 0)
        XCTAssertEqual(h.store.library.lines.filter { $0.sourceID == sourceID }.count, 2)
        XCTAssertFalse(h.store.isBusy)
    }

    @MainActor
    func testImportActivationOnlyAppliesToAFirstImport() async throws {
        // Library-level rules. A first, lines-only import points the default scenario at the import.
        var pristine = XDialLibrary.defaultLibrary()
        XCTAssertTrue(pristine.hasOnlyPristineDefaultScenario)
        pristine.lines.append(trojanLine("sub-x-n0", sourceID: "sub-x"))
        XCTAssertEqual(pristine.activateImportedSubscription(sourceID: "sub-x", hadOnlyPristineDefaultScenario: true), "default")
        XCTAssertEqual(pristine.scenarios.first?.finalLineID, "sub-x-n0")
        XCTAssertFalse(pristine.hasOnlyPristineDefaultScenario)

        // A first import that brought its own scenario selects that scenario.
        var pristineWithScenario = XDialLibrary.defaultLibrary()
        pristineWithScenario.lines.append(trojanLine("sub-x-n0", sourceID: "sub-x"))
        pristineWithScenario.scenarios.append(XDialScenario(
            id: XDialLibrary.ownedScenarioID(forSourceID: "sub-x"),
            name: "X 场景",
            finalLineID: "sub-x-n0"
        ))
        XCTAssertEqual(
            pristineWithScenario.activateImportedSubscription(sourceID: "sub-x", hadOnlyPristineDefaultScenario: true),
            "sub-x-scenario"
        )
        XCTAssertEqual(pristineWithScenario.settings.activeScenarioID, "sub-x-scenario")
        XCTAssertEqual(pristineWithScenario.scenarios.first { $0.id == "default" }?.finalLineID, XDialConstants.lineDirect)

        // Anything but a first import changes nothing, with or without a scenario of the import's own.
        var customised = XDialLibrary.defaultLibrary()
        customised.lines.append(trojanLine("sub-x-n0", sourceID: "sub-x"))
        var customisedBefore = customised
        XCTAssertNil(customised.activateImportedSubscription(sourceID: "sub-x", hadOnlyPristineDefaultScenario: false))
        XCTAssertEqual(customised, customisedBefore)
        customised.scenarios.append(XDialScenario(
            id: XDialLibrary.ownedScenarioID(forSourceID: "sub-x"),
            name: "X 场景",
            finalLineID: "sub-x-n0"
        ))
        customisedBefore = customised
        XCTAssertNil(customised.activateImportedSubscription(sourceID: "sub-x", hadOnlyPristineDefaultScenario: false))
        XCTAssertEqual(customised, customisedBefore)

        // Store-level: a first, lines-only import points the default scenario at the imported
        // selector group, in the same save as the import.
        let bridge = ConfigurableCoreBridge()
        bridge.update {
            $0.importedLineCount = 2
            $0.importCreatesGroup = true
            $0.importCreatesScenario = true
        }
        let h = makeHarness("activation", bridge: bridge)
        await h.store.bootstrap()
        XCTAssertTrue(h.store.hasOnlyPristineDefaultScenario)

        let linesOnly = try h.store.importSubscription(
            content: Data("nodes".utf8),
            sourceName: "机场一",
            linesOnly: true,
            activateAfterImport: true
        )
        let firstSourceID = linesOnly.source.id
        XCTAssertEqual(h.store.activeScenarioID, "default")
        XCTAssertEqual(h.store.activeScenario?.finalLineID, "\(firstSourceID)-select")
        XCTAssertTrue(h.store.lastNotice?.contains("已选用场景") == true)
        XCTAssertFalse(h.store.hasOnlyPristineDefaultScenario)

        // The library now is the user's own. Connected, so a moved selection would show up as a
        // pending scenario switch.
        try await h.store.connect()
        XCTAssertNil(h.store.pendingScenarioSwitch)
        let libraryScenarioBefore = h.store.activeScenario

        // A further import that brings its own scenario does NOT take the selection over, even with
        // the flag; the notice says the scenario exists and where to pick it.
        let second = try h.store.importSubscription(
            content: Data("nodes".utf8),
            sourceName: "机场二",
            activateAfterImport: true
        )
        let secondScenarioID = XDialLibrary.ownedScenarioID(forSourceID: second.source.id)
        let secondScenarioName = try XCTUnwrap(h.store.library.scenarios.first { $0.id == secondScenarioID }?.name)
        XCTAssertEqual(h.store.activeScenarioID, "default")
        XCTAssertEqual(h.store.activeScenario, libraryScenarioBefore)
        XCTAssertEqual(h.store.appliedScenarioID, "default")
        XCTAssertNil(h.store.pendingScenarioSwitch)
        XCTAssertTrue(h.store.lastNotice?.contains("已创建场景「\(secondScenarioName)」，可在场景列表中切换") == true)
        XCTAssertFalse(h.store.lastNotice?.contains("已选用场景") == true)

        // Same without the flag.
        let passive = try h.store.importSubscription(content: Data("nodes".utf8), sourceName: "机场三")
        XCTAssertEqual(h.store.activeScenarioID, "default")
        XCTAssertTrue(h.store.lastNotice?.contains("已创建场景") == true)

        // A lines-only import created no scenario and changes none: the notice claims no scenario
        // (round 6: it says where the new group is instead).
        let fourth = try h.store.importSubscription(
            content: Data("nodes".utf8),
            sourceName: "机场四",
            linesOnly: true,
            activateAfterImport: true
        )
        XCTAssertEqual(h.store.activeScenarioID, "default")
        XCTAssertEqual(h.store.activeScenario?.finalLineID, "\(firstSourceID)-select")
        XCTAssertFalse(h.store.lastNotice?.contains("已选用场景") == true)
        XCTAssertFalse(h.store.lastNotice?.contains("已创建场景") == true)
        let fourthGroup = try XCTUnwrap(AppStore.preferredGroup(ofSourceID: fourth.source.id, in: h.store.library))
        XCTAssertTrue(h.store.lastNotice?.hasSuffix("线路组「\(fourthGroup.name)」已建好，可在场景里选用") == true)

        // Two-step variant: same rule, decided by the state captured before the import.
        XCTAssertNil(try h.store.activateImportedSubscription(
            sourceID: passive.source.id,
            hadOnlyPristineDefaultScenario: false
        ))
        XCTAssertEqual(h.store.activeScenarioID, "default")
        XCTAssertNil(try h.store.activateImportedSubscription(sourceID: "no-such-source", hadOnlyPristineDefaultScenario: true))
        await h.store.disconnect()

        // A first import that brings its own scenario makes it the active one.
        let fresh = makeHarness("activation-full", bridge: bridge)
        await fresh.store.bootstrap()
        let full = try fresh.store.importSubscription(
            content: Data("nodes".utf8),
            sourceName: "机场一",
            activateAfterImport: true
        )
        let fullScenarioID = XDialLibrary.ownedScenarioID(forSourceID: full.source.id)
        XCTAssertEqual(fresh.store.activeScenarioID, fullScenarioID)
        XCTAssertTrue(fresh.store.lastNotice?.contains("已选用场景") == true)
        XCTAssertFalse(fresh.store.lastNotice?.contains("已创建场景") == true)

        // The two-step variant on a first import, for hosts that confirm first.
        let twoStep = makeHarness("activation-two-step", bridge: bridge)
        await twoStep.store.bootstrap()
        let wasPristine = twoStep.store.hasOnlyPristineDefaultScenario
        let imported = try twoStep.store.importSubscription(content: Data("nodes".utf8), sourceName: "机场一")
        XCTAssertEqual(twoStep.store.activeScenarioID, "default")
        XCTAssertTrue(twoStep.store.lastNotice?.contains("已创建场景") == true)
        let activated = try twoStep.store.activateImportedSubscription(
            sourceID: imported.source.id,
            hadOnlyPristineDefaultScenario: wasPristine
        )
        XCTAssertEqual(activated, XDialLibrary.ownedScenarioID(forSourceID: imported.source.id))
        XCTAssertEqual(twoStep.store.activeScenarioID, activated)
    }

    @MainActor
    func testSubscriptionWarningsAreSummarisedInNoticesAndKeptInFull() async throws {
        XCTAssertNil(WarningListFormatter.summary([]))
        XCTAssertEqual(WarningListFormatter.summary(["a"]), "a")
        XCTAssertEqual(WarningListFormatter.summary(["a", "b"]), "a；b")
        XCTAssertEqual(WarningListFormatter.summary(["a", "b", "c"]), "a；b 等共 3 条警告")

        let bridge = ConfigurableCoreBridge()
        let importWarnings = (1...5).map { "警告\($0)" }
        bridge.update {
            $0.importedLineCount = 1
            $0.importWarnings = importWarnings
        }
        let h = makeHarness("warnings", bridge: bridge)
        await h.store.bootstrap()

        let imported = try h.store.importSubscription(content: Data("nodes".utf8), sourceName: "带警告")
        // Round 5: the notice tells the result only; the warnings are in their own report.
        XCTAssertEqual(h.store.lastNotice, "已导入 1 条线路")
        let report = try XCTUnwrap(h.store.lastSubscriptionWarningReport)
        XCTAssertEqual(report.warnings, importWarnings)
        XCTAssertEqual(report.sourceID, imported.source.id)
        XCTAssertEqual(report.sourceName, "带警告")
        XCTAssertEqual(report.operation, .imported)
        XCTAssertEqual(report.summary, "警告1；警告2 等共 5 条警告")

        bridge.update { $0.refreshWarnings = ["刷新警告1", "刷新警告2", "刷新警告3"] }
        _ = try await h.store.refreshSubscription(sourceID: imported.source.id, content: Data("nodes".utf8))
        XCTAssertEqual(h.store.lastSubscriptionWarningReport?.operation, .refreshed)
        XCTAssertEqual(h.store.lastSubscriptionWarningReport?.warnings.count, 3)
        // A manual refresh says how many: the prompt slot may be showing missing passwords first.
        XCTAssertEqual(h.store.lastNotice, "已刷新订阅「带警告」，有 3 条警告")

        // A clean refresh replaces the stale report; it can also be dismissed by hand.
        bridge.update { $0.refreshWarnings = [] }
        _ = try await h.store.refreshSubscription(sourceID: imported.source.id, content: Data("nodes".utf8))
        XCTAssertNil(h.store.lastSubscriptionWarningReport)
        XCTAssertEqual(h.store.lastNotice, "已刷新订阅「带警告」")
        bridge.update { $0.refreshWarnings = ["又一条"] }
        _ = try await h.store.refreshSubscription(sourceID: imported.source.id, content: Data("nodes".utf8))
        XCTAssertNotNil(h.store.lastSubscriptionWarningReport)
        h.store.clearSubscriptionWarningReport()
        XCTAssertNil(h.store.lastSubscriptionWarningReport)
    }

    // MARK: 8-10 Pending state, start snapshot, compile warnings

    @MainActor
    func testPendingStateReportsWhenTheSavedConfigurationNoLongerCompiles() async throws {
        let h = makeHarness("pending-error")
        await h.store.bootstrap()
        try await h.store.connect()
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        XCTAssertNil(h.store.pendingRuntimeChangesError)

        h.bridge.update { $0.compileError = "线路组「香港」没有可用启用成员" }
        try h.store.updateSettings { $0.remoteDNSServer = "9.9.9.9" }
        // Not "nothing to apply": the saved configuration differs from what runs and cannot be applied.
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        XCTAssertTrue(h.store.pendingRuntimeChangesError?.contains("没有可用启用成员") == true)

        do {
            try await h.store.applyPendingChanges()
            XCTFail("Applying a configuration that does not compile must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("没有可用启用成员"))
        }
        // The tunnel keeps running the old configuration and the banner stays.
        XCTAssertTrue(h.store.connectionPhase.isConnected)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        XCTAssertNotNil(h.store.pendingRuntimeChangesError)

        h.bridge.update { $0.compileError = nil }
        try h.store.updateSettings { $0.remoteDNSServer = "8.8.4.4" }
        XCTAssertNil(h.store.pendingRuntimeChangesError)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        try await h.store.applyPendingChanges()
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        XCTAssertNil(h.store.lastError)

        await h.store.disconnect()
        XCTAssertNil(h.store.pendingRuntimeChangesError)
    }

    @MainActor
    func testDisconnectedCompileFailureWithdrawsTheStaleStartSnapshot() async throws {
        let h = makeHarness("stale-envelope", backend: .gated)
        let gated = try XCTUnwrap(h.gated)
        gated.hasConfiguredProfile = true
        await h.store.bootstrap()
        XCTAssertFalse(h.store.connectionPhase.isActive)

        // While disconnected every saved change refreshes the snapshot a system-initiated start uses.
        let didPersist = await pollUntil { gated.persistedSnapshotCount >= 1 }
        XCTAssertTrue(didPersist)
        try h.store.updateSettings { $0.remoteDNSServer = "9.9.9.9" }
        let didPersistAgain = await pollUntil { gated.persistedSnapshotCount >= 2 }
        XCTAssertTrue(didPersistAgain)
        XCTAssertEqual(gated.clearedStartSnapshotCount, 0)

        // The saved configuration stops compiling: the old snapshot must not stay around to be started.
        let persistedBefore = gated.persistedSnapshotCount
        h.bridge.update { $0.compileError = "场景引用的线路不存在" }
        try h.store.updateSettings { $0.remoteDNSServer = "8.8.4.4" }
        let didClear = await pollUntil { gated.clearedStartSnapshotCount == 1 }
        XCTAssertTrue(didClear)
        XCTAssertEqual(gated.persistedSnapshotCount, persistedBefore)
        XCTAssertEqual(gated.startCount, 0)
        h.store.prepareForHostExit()
    }

    @MainActor
    func testCompileWarningsAreKeptAndAnnouncedOnce() async throws {
        let h = makeHarness("compile-warnings")
        await h.store.bootstrap()
        let warnings = ["规则集 A 尚未缓存", "线路 B 已禁用", "线路 C 已禁用"]
        h.bridge.update { $0.warnings = warnings }

        try await h.store.connect()
        XCTAssertEqual(h.store.lastCompileWarnings, warnings)
        XCTAssertEqual(h.store.lastNotice, "已连接，但配置编译有警告：规则集 A 尚未缓存；线路 B 已禁用 等共 3 条警告")

        // The same warnings are not announced again on every reconnect, but stay readable.
        h.store.clearNotice()
        try await h.store.reconnect()
        XCTAssertNil(h.store.lastNotice)
        XCTAssertEqual(h.store.lastCompileWarnings, warnings)

        h.bridge.update { $0.warnings = [] }
        try await h.store.reconnect()
        XCTAssertTrue(h.store.lastCompileWarnings.isEmpty)
        await h.store.disconnect()
    }

    // MARK: 16, 26 Reload confirmation

    @MainActor
    func testReloadWithoutConfirmationIsNotReportedAsApplied() async throws {
        let h = makeHarness("reload-unconfirmed")
        let simulated = try XCTUnwrap(h.simulated)
        await h.store.bootstrap()
        try await h.store.connect()
        let appliedBefore = h.store.appliedRuntimeFingerprint

        // The reload request times out and the extension keeps running the old configuration.
        simulated.dropsReloadResponses = true
        try h.store.updateSettings { $0.remoteDNSServer = "9.9.9.9" }
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        do {
            try await h.store.applyPendingChanges()
            XCTFail("A reload nobody confirmed must not be reported as success")
        } catch {
            guard case TunnelControllerError.reloadUnconfirmed = error else {
                return XCTFail("Expected reloadUnconfirmed, got \(error)")
            }
        }
        XCTAssertEqual(h.store.appliedRuntimeFingerprint, appliedBefore)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        XCTAssertTrue(h.store.connectionPhase.isConnected)
        XCTAssertNotNil(h.store.lastError)

        simulated.dropsReloadResponses = false
        try await h.store.applyPendingChanges()
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        XCTAssertNotEqual(h.store.appliedRuntimeFingerprint, appliedBefore)
        XCTAssertEqual(simulated.activeRuntimeFingerprint, h.store.appliedRuntimeFingerprint)
        XCTAssertNil(h.store.lastError)
        await h.store.disconnect()
    }

    @MainActor
    func testReloadWhoseResponseWasLostIsConfirmedByHandshake() async throws {
        let backend = GatedTunnelBackend()
        backend.reportsRuntimeFingerprint = true
        let controller = TunnelController(backend: backend)
        _ = try await controller.connectOrReload(singBoxJSON: "{}", scenarioID: "work", runtimeFingerprint: "fp-1")
        XCTAssertTrue(controller.phase.isConnected)

        // Applied, but the answer never arrived: the follow-up handshake proves it.
        backend.losesReloadResponseAfterApplying = true
        let handshake = try await controller.connectOrReload(singBoxJSON: "{}", scenarioID: "work", runtimeFingerprint: "fp-2")
        XCTAssertEqual(handshake?.runtimeFingerprint, "fp-2")
        XCTAssertEqual(backend.reloadCount, 1)
        // No fake "fresh start" on top of a session that is still up.
        XCTAssertEqual(backend.startCount, 1)

        XCTAssertTrue(TunnelController.handshake(
            TunnelHandshakeResponse(commandPort: 1, commandSecret: "s", scenarioID: "work", runtimeFingerprint: "fp-2", lastError: nil),
            confirmsScenarioID: "work",
            runtimeFingerprint: "fp-2"
        ))
        XCTAssertFalse(TunnelController.handshake(
            TunnelHandshakeResponse(commandPort: 1, commandSecret: "s", scenarioID: "work", runtimeFingerprint: "fp-1", lastError: nil),
            confirmsScenarioID: "work",
            runtimeFingerprint: "fp-2"
        ))
        XCTAssertFalse(TunnelController.handshake(
            TunnelHandshakeResponse(commandPort: 1, commandSecret: "s", scenarioID: "other", runtimeFingerprint: "fp-2", lastError: nil),
            confirmsScenarioID: "work",
            runtimeFingerprint: "fp-2"
        ))
        await controller.disconnect()
    }

    @MainActor
    func testConnectSkipsTheEngineRestartWhenNothingChanged() async throws {
        let h = makeHarness("skip-reload")
        let simulated = try XCTUnwrap(h.simulated)
        await h.store.bootstrap()
        try h.store.upsertScenario(XDialScenario(id: "work", name: "办公", finalLineID: XDialConstants.lineDirect))
        try await h.store.connect(scenarioID: "default")
        XCTAssertEqual(simulated.reloadRequestCount, 0)

        // Same scenario, same configuration: tapping "connect" / "apply" again must not cut connections.
        try await h.store.connect(scenarioID: "default")
        try await h.store.applyPendingChanges()
        try await h.store.switchScenario("default")
        XCTAssertEqual(simulated.reloadRequestCount, 0)
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)

        // An explicit reconnect always restarts the engine.
        try await h.store.reconnect()
        XCTAssertEqual(simulated.reloadRequestCount, 1)

        // A real change, or another scenario, reloads.
        try h.store.updateSettings { $0.remoteDNSServer = "9.9.9.9" }
        try await h.store.applyPendingChanges()
        XCTAssertEqual(simulated.reloadRequestCount, 2)
        try await h.store.switchScenario("work")
        XCTAssertEqual(simulated.reloadRequestCount, 3)
        XCTAssertEqual(h.store.appliedScenarioID, "work")

        // When the extension no longer confirms the applied state, the reload is not skipped.
        simulated.simulateExternalStop(userInitiated: true)
        XCTAssertNil(h.store.appliedScenarioID)
        await h.store.disconnect()
    }

    // MARK: 11, 15, 18 Live switches

    @MainActor
    func testSelectorSwitchUpdatesTheExtensionEnvelopeWithoutReloading() async throws {
        let h = makeHarness("hot-selector")
        let simulated = try XCTUnwrap(h.simulated)
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("node-a"))
        try h.store.upsertLine(trojanLine("node-b"))
        try h.store.upsertGroup(XDialLineGroup(
            id: "sel",
            name: "手动",
            mode: XDialConstants.groupModeSelector,
            members: ["node-a", "node-b"],
            selected: "node-a"
        ))
        try h.store.upsertGroup(XDialLineGroup(
            id: "unused-sel",
            name: "没用到",
            mode: XDialConstants.groupModeSelector,
            members: ["node-a", "node-b"],
            selected: "node-a"
        ))
        try h.store.upsertScenario(XDialScenario(id: "pro", name: "Pro", finalLineID: "sel"))
        try await h.store.connect(scenarioID: "pro")
        let fingerprintBefore = try XCTUnwrap(h.store.appliedRuntimeFingerprint)

        try await h.store.selectOutbound(groupTag: "sel", outboundTag: "node-b")
        // No reload; the extension was handed the new configuration, so its handshake fingerprint
        // and cold-start snapshot agree with what is running.
        XCTAssertEqual(simulated.reloadRequestCount, 0)
        XCTAssertEqual(simulated.envelopeUpdateCount, 1)
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        let fingerprintAfter = try XCTUnwrap(h.store.appliedRuntimeFingerprint)
        XCTAssertNotEqual(fingerprintAfter, fingerprintBefore)
        XCTAssertEqual(simulated.activeRuntimeFingerprint, fingerprintAfter)
        XCTAssertTrue(simulated.lastSingBoxJSON?.contains("\"default\":\"node-b\"") == true)
        let handshake = try await h.store.tunnelController.requestHandshake()
        XCTAssertEqual(handshake?.runtimeFingerprint, fingerprintAfter)

        // The extension refuses the update: the switch stays "to be applied" instead of pretending.
        simulated.envelopeUpdateError = "扩展拒绝"
        try await h.store.selectOutbound(groupTag: "sel", outboundTag: "node-a")
        XCTAssertEqual(h.store.library.groups.first { $0.id == "sel" }?.selected, "node-a")
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        XCTAssertEqual(h.store.appliedRuntimeFingerprint, fingerprintAfter)
        simulated.envelopeUpdateError = nil
        try await h.store.applyPendingChanges()
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)

        // An unrelated edit that is already pending is not swept under the rug by a later switch.
        try h.store.updateSettings { $0.remoteDNSServer = "9.9.9.9" }
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        let updatesBefore = simulated.envelopeUpdateCount
        try await h.store.selectOutbound(groupTag: "sel", outboundTag: "node-b")
        XCTAssertEqual(simulated.envelopeUpdateCount, updatesBefore)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        await h.store.disconnect()
    }

    /// Round 2, item 21: the engine is switched first; when saving the choice then fails, the engine
    /// is switched back so the two never silently disagree. Only when that fails too is the
    /// configuration left "to be applied" with an error saying so.
    @MainActor
    func testSelectorSwitchWhoseSaveFailsPutsTheEngineBack() async throws {
        let h = makeHarness("hot-selector-save-fails", backend: .gated)
        let gated = try XCTUnwrap(h.gated)
        gated.reportsRuntimeFingerprint = true
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("node-a"))
        try h.store.upsertLine(trojanLine("node-b"))
        try h.store.upsertGroup(XDialLineGroup(
            id: "sel",
            name: "手动",
            mode: XDialConstants.groupModeSelector,
            members: ["node-a", "node-b"],
            selected: "node-a"
        ))
        try h.store.upsertScenario(XDialScenario(id: "pro", name: "Pro", finalLineID: "sel"))
        try await h.store.connect(scenarioID: "pro")
        XCTAssertTrue(h.store.connectionPhase.isConnected)
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)

        var commands: [CommandStreamManager.LiveSwitchCommand] = []
        var refuseRevert = false
        h.store.commandStreams.liveSwitchHandlerForTesting = { command in
            commands.append(command)
            if refuseRevert, command == .selectOutbound(groupTag: "sel", outboundTag: "node-a") {
                throw CoreBridgeError.coreFailure("引擎拒绝")
            }
        }

        // The library file cannot be written: no new file can be created next to it.
        let vaultDirectory = h.vaultURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vaultDirectory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultDirectory.path)
        }

        do {
            try await h.store.selectOutbound(groupTag: "sel", outboundTag: "node-b")
            XCTFail("The save was expected to fail")
        } catch {}
        XCTAssertEqual(commands, [
            .selectOutbound(groupTag: "sel", outboundTag: "node-b"),
            .selectOutbound(groupTag: "sel", outboundTag: "node-a"),
        ])
        XCTAssertEqual(h.store.library.groups.first { $0.id == "sel" }?.selected, "node-a")
        XCTAssertFalse(h.store.hasPendingRuntimeChanges, "Engine and library agree again")
        XCTAssertFalse(h.store.lastError?.contains("没能切回") == true)

        // The engine refuses to go back as well: say so and leave it "to be applied".
        commands.removeAll()
        refuseRevert = true
        do {
            try await h.store.selectOutbound(groupTag: "sel", outboundTag: "node-b")
            XCTFail("The save was expected to fail")
        } catch {}
        XCTAssertEqual(commands.count, 2)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        XCTAssertTrue(h.store.lastError?.contains("没能切回") == true, h.store.lastError ?? "")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultDirectory.path)
        h.store.commandStreams.liveSwitchHandlerForTesting = nil
        await h.store.disconnect()
    }

    func testCompiledConfigComparatorOnlyIgnoresTheSwitchedField() {
        let base = #"{"outbounds":[{"tag":"sel","type":"selector","default":"a"},{"tag":"other","type":"selector","default":"a"}],"dns":{"final":"x"}}"#
        let switched = #"{"outbounds":[{"tag":"sel","type":"selector","default":"b"},{"tag":"other","type":"selector","default":"a"}],"dns":{"final":"x"}}"#
        let otherSwitched = #"{"outbounds":[{"tag":"sel","type":"selector","default":"a"},{"tag":"other","type":"selector","default":"b"}],"dns":{"final":"x"}}"#
        let dnsChanged = #"{"outbounds":[{"tag":"sel","type":"selector","default":"b"},{"tag":"other","type":"selector","default":"a"}],"dns":{"final":"y"}}"#
        XCTAssertTrue(CompiledConfigComparator.differOnlyInSelectorDefault(base, switched, selectorTag: "sel"))
        XCTAssertFalse(CompiledConfigComparator.differOnlyInSelectorDefault(base, otherSwitched, selectorTag: "sel"))
        XCTAssertFalse(CompiledConfigComparator.differOnlyInSelectorDefault(base, dnsChanged, selectorTag: "sel"))
        XCTAssertFalse(CompiledConfigComparator.differOnlyInSelectorDefault(base, "not json", selectorTag: "sel"))

        let noExit = #"{"endpoints":[{"tag":"ts","type":"tailscale","accept_default_resolvers":false}],"route":{"rules":[]}}"#
        let withExit = #"{"endpoints":[{"tag":"ts","type":"tailscale","accept_default_resolvers":false,"exit_node":"100.64.0.2"}],"route":{"rules":[]}}"#
        let withExitAndDNS = #"{"endpoints":[{"tag":"ts","type":"tailscale","accept_default_resolvers":true,"exit_node":"100.64.0.2"}],"route":{"rules":[]}}"#
        XCTAssertTrue(CompiledConfigComparator.differOnlyInTailscaleExitNode(noExit, withExit, endpointTag: "ts"))
        XCTAssertFalse(CompiledConfigComparator.differOnlyInTailscaleExitNode(noExit, withExitAndDNS, endpointTag: "ts"))
        XCTAssertFalse(CompiledConfigComparator.differOnlyInTailscaleExitNode(noExit, withExit, endpointTag: "other"))
    }

    @MainActor
    func testTailscaleExitNodeIsSwitchedByStableIDAndStoredAsAddress() async throws {
        let exitA = TailscalePeerSnapshot(
            stableID: "nABC123",
            hostName: "exit-a",
            dnsName: "exit-a.tail1234.ts.net.",
            tailscaleIPs: ["fd7a:115c:a1e0::2/128", "100.64.0.2/32"],
            online: true,
            isExitNodeOption: true
        )
        let exitB = TailscalePeerSnapshot(
            stableID: "nDEF456",
            hostName: "exit-b",
            dnsName: "exit-b.tail1234.ts.net.",
            online: true,
            isExitNodeOption: true
        )
        // The engine configuration only understands an address / host name, never a StableID.
        XCTAssertEqual(exitA.exitNodeConfigurationValue, "100.64.0.2")
        XCTAssertEqual(exitB.exitNodeConfigurationValue, "exit-b.tail1234.ts.net")
        XCTAssertTrue(exitA.matchesStoredExitNode("100.64.0.2"))
        XCTAssertTrue(exitA.matchesStoredExitNode("100.64.0.2/32"))
        XCTAssertTrue(exitA.matchesStoredExitNode("FD7A:115C:A1E0::2"))
        XCTAssertTrue(exitA.matchesStoredExitNode("exit-a.tail1234.ts.net"))
        XCTAssertTrue(exitA.matchesStoredExitNode("nABC123"))
        XCTAssertFalse(exitA.matchesStoredExitNode("100.64.0.3"))
        XCTAssertFalse(exitA.matchesStoredExitNode(""))
        XCTAssertFalse(exitA.matchesStoredExitNode(nil))

        let h = makeHarness("tailscale-exit")
        let simulated = try XCTUnwrap(h.simulated)
        await h.store.bootstrap()
        try h.store.upsertLine(XDialLine(id: "ts", name: "Tailscale", type: XDialConstants.lineTypeTailscale))
        try h.store.upsertScenario(XDialScenario(id: "ts-scn", name: "TS", finalLineID: "ts"))
        func storedExitNode() -> String? {
            h.store.library.lines.first { $0.id == "ts" }?.tailscale?.exitNode
        }
        let snapshot = TailscaleRuntimeSnapshot(endpointTag: "ts", backendState: "Running", peers: [exitA, exitB])
        XCTAssertEqual(snapshot.peer(matchingStoredExitNode: "100.64.0.2")?.stableID, "nABC123")
        XCTAssertEqual(snapshot.peer(stableID: "nDEF456")?.hostName, "exit-b")

        // Without a live snapshot there is nothing to resolve a StableID against.
        XCTAssertFalse(h.store.hasLiveTailscaleSnapshot(endpointTag: "ts"))
        do {
            try await h.store.setTailscaleExitNode(endpointTag: "ts", stableID: "nABC123")
            XCTFail("A StableID cannot be stored as an engine configuration value")
        } catch {
            guard case AppStoreError.tailscaleExitNodeUnresolvable = error else {
                return XCTFail("Expected tailscaleExitNodeUnresolvable, got \(error)")
            }
        }
        XCTAssertNil(storedExitNode())

        try await h.store.connect(scenarioID: "ts-scn")
        h.store.commandStreams.replaceTailscaleSnapshotsForTesting([snapshot])
        XCTAssertTrue(h.store.hasLiveTailscaleSnapshot(endpointTag: "ts"))
        XCTAssertFalse(h.store.hasLiveTailscaleSnapshot(endpointTag: "other"))

        try await h.store.setTailscaleExitNode(endpointTag: "ts", stableID: "nABC123")
        XCTAssertEqual(storedExitNode(), "100.64.0.2")
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        XCTAssertEqual(simulated.envelopeUpdateCount, 1)
        XCTAssertEqual(simulated.reloadRequestCount, 0)
        XCTAssertEqual(simulated.activeRuntimeFingerprint, h.store.appliedRuntimeFingerprint)

        // A peer without an address is stored by its MagicDNS name.
        try await h.store.setTailscaleExitNode(endpointTag: "ts", stableID: "nDEF456")
        XCTAssertEqual(storedExitNode(), "exit-b.tail1234.ts.net")
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)

        // Unknown node: rejected, nothing is saved.
        do {
            try await h.store.setTailscaleExitNode(endpointTag: "ts", stableID: "nUNKNOWN")
            XCTFail("An unknown StableID must be rejected")
        } catch {
            guard case AppStoreError.tailscaleExitNodeUnresolvable = error else {
                return XCTFail("Expected tailscaleExitNodeUnresolvable, got \(error)")
            }
        }
        XCTAssertEqual(storedExitNode(), "exit-b.tail1234.ts.net")

        // The address of a known peer is switched live as well.
        try await h.store.setTailscaleExitNode(endpointTag: "ts", stableID: "100.64.0.2")
        XCTAssertEqual(storedExitNode(), "100.64.0.2")
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)

        // A literal address of no known peer can only be saved; it takes effect with the next reload.
        try await h.store.setTailscaleExitNode(endpointTag: "ts", stableID: "100.64.0.9")
        XCTAssertEqual(storedExitNode(), "100.64.0.9")
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        try await h.store.applyPendingChanges()
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)

        // Clearing.
        try await h.store.setTailscaleExitNode(endpointTag: "ts", stableID: "")
        XCTAssertNil(storedExitNode())
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)

        // When the exit node also changes other parts of the configuration (DNS resolvers, LAN
        // bypass), the live switch is not equivalent to a reload: it stays pending.
        h.bridge.update { $0.exitNodeChangesResolvers = true }
        try await h.store.reconnect()
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        let updatesBefore = simulated.envelopeUpdateCount
        try await h.store.setTailscaleExitNode(endpointTag: "ts", stableID: "nABC123")
        XCTAssertEqual(storedExitNode(), "100.64.0.2")
        XCTAssertEqual(simulated.envelopeUpdateCount, updatesBefore)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)

        do {
            try await h.store.setTailscaleExitNode(endpointTag: "no-such-line", stableID: "")
            XCTFail("An unknown Tailscale line must be rejected")
        } catch {
            guard case AppStoreError.tailscaleExitNodeUnresolvable = error else {
                return XCTFail("Expected tailscaleExitNodeUnresolvable, got \(error)")
            }
        }

        // Once the tunnel is down the sheet has no live state to act on.
        await h.store.disconnect()
        XCTAssertFalse(h.store.hasLiveTailscaleSnapshot(endpointTag: "ts"))
    }

    // MARK: 12-14, 21 OpenConnect

    @MainActor
    func testOpenConnectChallengeSurvivesStreamSuspensionAndAutoPresentsOnce() async throws {
        let challenge = OpenConnectAuthChallengeSnapshot(id: "ch-1", message: "请输入验证码")
        let pending = OpenConnectRuntimeSnapshot(endpointTag: "oc-a", state: "authenticating", authChallenge: challenge)
        let healthy = OpenConnectRuntimeSnapshot(endpointTag: "oc-b", state: "connected")
        let idleHandshake = TunnelHandshakeResponse(commandPort: 0, commandSecret: "", scenarioID: "default", lastError: nil)

        // Stream level: a suspension keeps exactly the endpoints that wait for the user.
        let streams = CommandStreamManager()
        streams.replaceOpenConnectSnapshotsForTesting([pending, healthy])
        XCTAssertTrue(streams.hasPendingOpenConnectChallenge)
        streams.suspendPreservingPendingAuthentication()
        XCTAssertEqual(streams.openConnectEndpoints.map(\.endpointTag), ["oc-a"])
        streams.connect(handshake: idleHandshake, preservingPendingAuthentication: true)
        XCTAssertEqual(streams.openConnectEndpoints.first?.authChallenge?.id, "ch-1")
        // Attaching to a freshly started service voids the old challenge.
        streams.connect(handshake: idleHandshake)
        XCTAssertTrue(streams.openConnectEndpoints.isEmpty)
        XCTAssertFalse(streams.hasPendingOpenConnectChallenge)
        streams.replaceOpenConnectSnapshotsForTesting([pending])
        streams.disconnect()
        XCTAssertTrue(streams.openConnectEndpoints.isEmpty)

        // Store level, against a backend that reports what it is running.
        let h = makeHarness("oc-challenge", backend: .gated)
        let gated = try XCTUnwrap(h.gated)
        gated.reportsRuntimeFingerprint = true
        await h.store.bootstrap()
        try await h.store.connect()
        h.store.commandStreams.replaceOpenConnectSnapshotsForTesting([pending, healthy])
        XCTAssertEqual(h.store.activeOpenConnectChallenge?.challenge.id, "ch-1")

        // The sheet pops up by itself once per challenge; "later" is respected by every window.
        XCTAssertTrue(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-a", challengeID: "ch-1"))
        h.store.markOpenConnectAuthPresented(endpointTag: "oc-a", challengeID: "ch-1")
        XCTAssertFalse(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-a", challengeID: "ch-1"))
        XCTAssertTrue(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-a", challengeID: "ch-2"))
        XCTAssertTrue(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-b", challengeID: "ch-1"))
        XCTAssertFalse(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-a", challengeID: ""))

        // A trip to an authenticator app and back: the challenge (and the sheet state) is still there.
        await h.store.handleScenePhase(isActive: false)
        XCTAssertEqual(h.store.activeOpenConnectChallenge?.challenge.id, "ch-1")
        XCTAssertEqual(h.store.openConnectEndpoints.map(\.endpointTag), ["oc-a"])
        await h.store.handleScenePhase(isActive: true)
        XCTAssertEqual(h.store.activeOpenConnectChallenge?.challenge.id, "ch-1")
        XCTAssertFalse(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-a", challengeID: "ch-1"))

        h.store.clearOpenConnectAuthPresentation(endpointTag: "oc-b")
        XCTAssertFalse(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-a", challengeID: "ch-1"))
        h.store.clearOpenConnectAuthPresentation(endpointTag: "oc-a")
        XCTAssertTrue(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-a", challengeID: "ch-1"))
        h.store.markOpenConnectAuthPresented(endpointTag: "oc-a", challengeID: "ch-1")

        // The extension turns out to run something else (it was restarted behind our back): the
        // old challenge belongs to a service that no longer exists.
        gated.handshakeFingerprintOverride = "fp-of-another-service"
        await h.store.handleScenePhase(isActive: false)
        await h.store.handleScenePhase(isActive: true)
        XCTAssertNil(h.store.activeOpenConnectChallenge)
        gated.handshakeFingerprintOverride = nil

        // A reload rebuilds the service: presentation marks start over.
        try await h.store.reconnect()
        XCTAssertTrue(h.store.shouldAutoPresentOpenConnectAuth(endpointTag: "oc-a", challengeID: "ch-1"))

        await h.store.disconnect()
        XCTAssertNil(h.store.activeOpenConnectChallenge)
        h.store.prepareForHostExit()
    }

    func testOpenConnectBrowserResultsAreShapedPerCompletionMode() throws {
        // Callback mode (Fortinet style): the redirect URL alone, matched by case-sensitive prefix.
        let callback = OpenConnectBrowserRequestSnapshot(
            url: "https://vpn.example.com/saml/start",
            callbackURLPrefixes: ["http://127.0.0.1:8020/"]
        )
        XCTAssertEqual(callback.completionMode, .callback)
        let callbackResult = try callback.callbackResult(redirectURL: "  http://127.0.0.1:8020/?id=abc  ")
        XCTAssertEqual(callbackResult.finalURL, "http://127.0.0.1:8020/?id=abc")
        XCTAssertTrue(callbackResult.cookies.isEmpty)
        XCTAssertTrue(callbackResult.headers.isEmpty)
        XCTAssertTrue(callback.matchesCallbackPrefix("http://127.0.0.1:8020/x"))
        XCTAssertFalse(callback.matchesCallbackPrefix("HTTP://127.0.0.1:8020/x"))
        XCTAssertThrowsError(try callback.callbackResult(redirectURL: "https://vpn.example.com/done")) { error in
            guard case OpenConnectBrowserAuthError.callbackURLMismatch = error else {
                return XCTFail("Expected callbackURLMismatch, got \(error)")
            }
        }
        XCTAssertThrowsError(try callback.cookieResult(cookies: [(name: "webvpn", value: "x")]))
        XCTAssertNil(callback.earlyCookieResult(cookies: [(name: "acSamlv2Error", value: "1")]))

        // Cookie mode (AnyConnect SSO): the server's final URL verbatim plus exactly the cookies it
        // named, under the names it used.
        let cookies = OpenConnectBrowserRequestSnapshot(
            url: "https://vpn.example.com/+CSCOE+/saml/sp/login",
            finalURL: "https://vpn.example.com/+CSCOE+/saml_ac_login.html",
            cookieNames: ["acSamlv2Token"],
            earlyCookieNames: ["acSamlv2Error"]
        )
        XCTAssertEqual(cookies.completionMode, .cookies)
        let cookieResult = try cookies.cookieResult(cookies: [
            (name: "JSESSIONID", value: "unrelated"),
            (name: "acsamlv2token", value: "token-value"),
            (name: "webvpn", value: "also-unrelated")
        ])
        XCTAssertEqual(cookieResult.finalURL, "https://vpn.example.com/+CSCOE+/saml_ac_login.html")
        XCTAssertEqual(cookieResult.cookies, [.init(name: "acSamlv2Token", value: "token-value")])
        XCTAssertTrue(cookieResult.headers.isEmpty)
        XCTAssertEqual(cookieResult.cookieTuples.map { "\($0.0)=\($0.1)" }, ["acSamlv2Token=token-value"])
        XCTAssertThrowsError(try cookies.cookieResult(cookies: [(name: "webvpn", value: "x")])) { error in
            XCTAssertEqual(error as? OpenConnectBrowserAuthError, .missingCookies(["acSamlv2Token"]))
        }
        XCTAssertThrowsError(try cookies.cookieResult(cookies: [(name: "acSamlv2Token", value: "")]))
        // The SSO error cookie ends the flow at once, with an empty final URL.
        let early = try XCTUnwrap(cookies.earlyCookieResult(cookies: [
            (name: "acSamlv2Error", value: "1"),
            (name: "acSamlv2Token", value: "ignored")
        ]))
        XCTAssertEqual(early.finalURL, "")
        XCTAssertEqual(early.cookies, [.init(name: "acSamlv2Error", value: "1")])
        XCTAssertNil(cookies.earlyCookieResult(cookies: [(name: "acSamlv2Token", value: "token")]))
        XCTAssertTrue(cookies.hasReachedFinalURL("https://vpn.example.com/+CSCOE+/saml_ac_login.html"))
        XCTAssertTrue(cookies.hasReachedFinalURL("https://VPN.example.com/+CSCOE+/saml_ac_login.html?state=1#x"))
        XCTAssertFalse(cookies.hasReachedFinalURL("https://vpn.example.com/+CSCOE+/logon.html"))
        XCTAssertThrowsError(try cookies.headerResult(headers: [(name: "saml-username", value: "u")]))

        // Header mode (GlobalProtect): requested response headers only, no URL, no cookies.
        let headers = OpenConnectBrowserRequestSnapshot(
            url: "https://gp.example.com/SAML20/SP/ACS",
            headerNames: ["saml-username", "prelogin-cookie", "portal-userauthcookie"]
        )
        XCTAssertEqual(headers.completionMode, .headers)
        let headerResult = try headers.headerResult(headers: [
            (name: "Content-Type", value: "text/html"),
            (name: "SAML-Username", value: "alice"),
            (name: "Prelogin-Cookie", value: "cookie-value"),
            (name: "portal-userauthcookie", value: "")
        ])
        XCTAssertEqual(headerResult.finalURL, "")
        XCTAssertTrue(headerResult.cookies.isEmpty)
        XCTAssertEqual(headerResult.headers, [
            .init(name: "saml-username", value: "alice"),
            .init(name: "prelogin-cookie", value: "cookie-value")
        ])
        XCTAssertThrowsError(try headers.headerResult(headers: [(name: "Content-Type", value: "text/html")])) { error in
            guard case OpenConnectBrowserAuthError.missingHeaders = error else {
                return XCTFail("Expected missingHeaders, got \(error)")
            }
        }

        // Requests upstream would reject are not offered a manual completion at all.
        XCTAssertEqual(OpenConnectBrowserRequestSnapshot(url: "https://x.example").completionMode, .unsupported)
        XCTAssertEqual(
            OpenConnectBrowserRequestSnapshot(url: "https://x.example", finalURL: "https://x.example/done").completionMode,
            .unsupported
        )
        XCTAssertEqual(
            OpenConnectBrowserRequestSnapshot(
                url: "https://x.example",
                headerNames: ["saml-username"],
                callbackURLPrefixes: ["http://127.0.0.1:"]
            ).completionMode,
            .unsupported
        )
    }

    @MainActor
    func testBrokenOpenConnectEndpointIsReloadedOncePerError() async throws {
        let h = makeHarness("oc-reload")
        let simulated = try XCTUnwrap(h.simulated)
        await h.store.bootstrap()
        try await h.store.connect()

        func setEndpoint(state: String, error: String?, challenge: OpenConnectAuthChallengeSnapshot? = nil) {
            h.store.commandStreams.replaceOpenConnectSnapshotsForTesting([
                OpenConnectRuntimeSnapshot(endpointTag: "oc", state: state, error: error, authChallenge: challenge)
            ])
        }
        func reloadCountSettles(at expected: Int) async -> Bool {
            let reached = await pollUntil { simulated.reloadRequestCount == expected && !h.store.isConnectInFlight }
            // Give a wrongly scheduled extra reload the chance to show up.
            let overshot = await pollUntil(maxTicks: 15) { simulated.reloadRequestCount > expected }
            return reached && !overshot
        }

        setEndpoint(state: "failed", error: "authentication failed")
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        let reloadedOnce = await reloadCountSettles(at: 1)
        XCTAssertTrue(reloadedOnce)

        // Same endpoint, same error (wrong password): further wakes do not reload again and again.
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        let stillOnce = await reloadCountSettles(at: 1)
        XCTAssertTrue(stillOnce)

        // A different error is a new situation.
        setEndpoint(state: "failed", error: "server unreachable")
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        let reloadedTwice = await reloadCountSettles(at: 2)
        XCTAssertTrue(reloadedTwice)

        // After a recovery in between the same error counts again.
        setEndpoint(state: "connected", error: nil)
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        setEndpoint(state: "failed", error: "server unreachable")
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        let reloadedThrice = await reloadCountSettles(at: 3)
        XCTAssertTrue(reloadedThrice)

        // While the user is being asked to authenticate nothing is reloaded under them.
        setEndpoint(
            state: "failed",
            error: "needs authentication",
            challenge: OpenConnectAuthChallengeSnapshot(id: "ch-1")
        )
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        let untouched = await reloadCountSettles(at: 3)
        XCTAssertTrue(untouched)
        await h.store.disconnect()
    }

    // MARK: 17, 19, 20, 24, 27, 28, 35 Recovery

    @MainActor
    func testSystemExtensionApprovalWordingParksAutomaticReconnect() async throws {
        let rawDetail = "请在“系统设置 → 通用 → 登录项与扩展 / 隐私与安全性”中允许 XDial 网络扩展。"
        // The raw sentence carries none of the terminal keywords, which is why the installer now
        // wraps it: otherwise every retry resubmitted the activation request.
        XCTAssertFalse(NetworkRecoveryCoordinator.classifyFailure(rawDetail).isTerminal)
        let message = NetworkRecoveryCoordinator.systemExtensionApprovalPendingMessage(detail: rawDetail)
        XCTAssertTrue(message.contains(rawDetail))
        XCTAssertTrue(NetworkRecoveryCoordinator.classifyFailure(message).isTerminal)
        XCTAssertTrue(NetworkRecoveryCoordinator.classifyFailure(
            NetworkRecoveryCoordinator.systemExtensionApprovalPendingMessage(detail: "")
        ).isTerminal)
        XCTAssertTrue(NetworkRecoveryCoordinator.classifyFailure("系统扩展请求失败：The operation couldn’t be completed.").isTerminal)

        let coordinator = NetworkRecoveryCoordinator(
            userDefaults: makeDefaults(),
            retryDelays: [0.01, 0.01],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0
        )
        coordinator.recordUserConnectIntent()
        var reconnects = 0
        var parkedReasons: [String] = []
        coordinator.onReconnectRequested = { reconnects += 1 }
        coordinator.onParked = { parkedReasons.append($0) }
        coordinator.handleUnexpectedTunnelDrop(lastError: message)
        XCTAssertTrue(coordinator.isParked)
        XCTAssertEqual(parkedReasons, [message])
        XCTAssertFalse(coordinator.hasScheduledReconnect)
        let retried = await pollUntil(maxTicks: 15) { reconnects > 0 }
        XCTAssertFalse(retried)
    }

    @MainActor
    func testReconnectAttemptIsNotCancelledByTimerCancellationAndIsNeverDoubled() async throws {
        let coordinator = NetworkRecoveryCoordinator(
            userDefaults: makeDefaults(),
            retryDelays: [0.01, 0.01, 0.01],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0
        )
        coordinator.recordUserConnectIntent()
        var started = 0
        var finished = 0
        var sawCancellation = false
        var releases: [CheckedContinuation<Void, Never>] = []
        coordinator.onReconnectRequested = {
            started += 1
            await withCheckedContinuation { releases.append($0) }
            sawCancellation = sawCancellation || Task.isCancelled
            finished += 1
        }

        coordinator.handleUnexpectedTunnelDrop(lastError: "network down")
        let firstStarted = await pollUntil { started == 1 && releases.count == 1 }
        XCTAssertTrue(firstStarted)
        XCTAssertTrue(coordinator.hasScheduledReconnect)

        // Another drop is reported while the attempt is still running: its timer replaces (cancels)
        // the previous one. The running attempt must neither be cancelled nor doubled.
        coordinator.handleUnexpectedTunnelDrop(lastError: "network down again")
        let doubled = await pollUntil(maxTicks: 20) { started > 1 }
        XCTAssertFalse(doubled)
        XCTAssertEqual(finished, 0)

        releases.removeFirst().resume()
        // The request that arrived meanwhile is replayed once the first attempt reported back.
        let replayed = await pollUntil { finished == 1 && started == 2 && releases.count == 1 }
        XCTAssertTrue(replayed)
        XCTAssertFalse(sawCancellation)

        coordinator.recordUserDisconnectIntent()
        releases.removeFirst().resume()
        let drained = await pollUntil { finished == 2 }
        XCTAssertTrue(drained)
        XCTAssertFalse(sawCancellation)
        XCTAssertFalse(coordinator.hasScheduledReconnect)
    }

    @MainActor
    func testRetryPendingAtSleepIsMadeUpAfterWake() async throws {
        let coordinator = NetworkRecoveryCoordinator(
            userDefaults: makeDefaults(),
            retryDelays: [60],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0
        )
        coordinator.recordUserConnectIntent()
        var reconnects = 0
        coordinator.onReconnectRequested = { reconnects += 1 }

        coordinator.handleUnexpectedTunnelDrop(lastError: "network down")
        XCTAssertTrue(coordinator.hasScheduledReconnect)
        // The lid closes before the retry fires. Its timer is cancelled, the intent is kept.
        coordinator.handleSimulatedWillSleep()
        XCTAssertTrue(coordinator.hasScheduledReconnect)
        XCTAssertEqual(reconnects, 0)
        coordinator.handleSimulatedDidWake()
        let reconnected = await pollUntil { reconnects == 1 }
        XCTAssertTrue(reconnected)

        // A user disconnect while asleep wins: nothing is made up after wake.
        coordinator.recordUserConnectIntent()
        coordinator.handleUnexpectedTunnelDrop(lastError: "network down")
        coordinator.handleSimulatedWillSleep()
        coordinator.recordUserDisconnectIntent()
        XCTAssertFalse(coordinator.hasScheduledReconnect)
        coordinator.handleSimulatedDidWake()
        let reconnectedAgain = await pollUntil(maxTicks: 15) { reconnects > 1 }
        XCTAssertFalse(reconnectedAgain)
    }

    @MainActor
    func testConnectSurvivesCancellationOfItsCallerAndDisconnectCancelsIt() async throws {
        let h = makeHarness("caller-cancel", backend: .gated)
        let gated = try XCTUnwrap(h.gated)
        await h.store.bootstrap()

        // The task that asked for the connect goes away (a SwiftUI view disappearing, a superseded
        // retry): the tunnel start is not torn down half way.
        gated.shouldGateStart = true
        let caller = Task { @MainActor in
            try await h.store.connect()
        }
        let gatedStart = await pollUntil { gated.startGate != nil }
        XCTAssertTrue(gatedStart)
        XCTAssertTrue(h.store.isConnectInFlight)
        caller.cancel()
        gated.shouldGateStart = false
        gated.releaseStartGate()
        let connected = await pollUntil { h.store.connectionPhase.isConnected && !h.store.isConnectInFlight }
        XCTAssertTrue(connected)
        XCTAssertEqual(h.store.appliedScenarioID, "default")
        XCTAssertNil(h.store.lastError)
        _ = try? await caller.value
        await h.store.disconnect()

        // toggleConnection() while a connect is in flight means "stop", not "connect once more".
        gated.shouldGateStart = true
        let inFlight = Task { @MainActor () -> Error? in
            do {
                try await h.store.connect()
                return nil
            } catch {
                return error
            }
        }
        let gatedAgain = await pollUntil { gated.startGate != nil }
        XCTAssertTrue(gatedAgain)
        let startsBefore = gated.startCount
        try await h.store.toggleConnection()
        XCTAssertFalse(h.store.isConnectInFlight)
        gated.shouldGateStart = false
        gated.releaseStartGate()
        let outcome = await inFlight.value
        XCTAssertTrue(outcome.map(AppStoreError.isUserCancellation) ?? false)
        XCTAssertEqual(gated.startCount, startsBefore)
        XCTAssertEqual(h.store.connectionPhase, .disconnected)
        XCTAssertTrue(h.coordinator.explicitDisconnect)
        h.store.prepareForHostExit()
    }

    /// Round 3, item 14: the core's names are used as they come; only an older core's prose, which
    /// names things by ID, is rewritten.
    @MainActor
    func testExplainUsesTheCoresNamesAndRewritesOnlyOlderProse() async throws {
        let bridge = ConfigurableCoreBridge()
        let h = makeHarness("explain-names", bridge: bridge)
        await h.store.bootstrap()
        // The library names things differently from the payload: the payload's names must win.
        var hk = trojanLine("hk-proxy")
        hk.name = "香港（库里）"
        try h.store.upsertLine(hk)
        var next = h.store.library
        next.ruleSets.append(XDialRuleSet(id: "rs-dev", name: "开发（库里）", domainSuffixes: ["github.com"]))
        next.ruleSets.append(XDialRuleSet(id: "rs-ads", name: "广告（库里）", kind: XDialConstants.ruleSetRemote, url: "https://example.com/ads.srs"))
        next.scenarios.append(XDialScenario(
            id: "work",
            name: "办公",
            rules: [XDialScenarioRule(ruleSetID: "rs-ads", lineID: "block"), XDialScenarioRule(ruleSetID: "rs-dev", lineID: "hk-proxy")],
            finalLineID: "hk-proxy"
        ))
        try h.store.saveLibrary(next)

        bridge.update { $0.explainJSON = XDialSharedTests.goExplainRuleMatchedBehindARemoteSet }
        let current = try h.store.explain(target: "api.github.com", scenarioID: "work")
        XCTAssertEqual(current.matchedCondition, "命中规则集「开发」域名后缀 github.com")
        XCTAssertEqual(current.dnsResolutionDescription, "经出口「香港」隧道加密 DoH 解析")
        XCTAssertEqual(current.routeTargetName, "香港")
        XCTAssertEqual(current.matchedRuleSetName, "开发")
        XCTAssertEqual(current.candidateRemoteRuleSetNames, ["广告"])

        // An older core: the app puts the names in from the library.
        bridge.update { $0.explainJSON = XDialSharedTests.olderCoreExplainRuleMatchedBehindARemoteSet }
        let older = try h.store.explain(target: "api.github.com", scenarioID: "work")
        XCTAssertEqual(older.matchedCondition, "命中规则集「开发（库里）」域名后缀 github.com")
        XCTAssertEqual(older.dnsResolutionDescription, "经出口「香港（库里）」隧道加密 DoH 解析")
        XCTAssertEqual(older.routeTargetName, "香港（库里）")
        XCTAssertEqual(older.matchedRuleSetName, "开发（库里）")
        XCTAssertEqual(older.candidateRemoteRuleSetNames, ["广告（库里）"])
        h.store.prepareForHostExit()
    }

    /// Round 3, item 9: the engine refusing the configuration when the tunnel starts is shown as a
    /// Chinese sentence naming the line, with the engine's own words kept as the detail.
    @MainActor
    func testAnEngineErrorFromTheTunnelIsShownInWordsNamingTheLine() async throws {
        let h = makeHarness("engine-words", backend: .gated)
        let gated = try XCTUnwrap(h.gated)
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("node-a"))
        try h.store.upsertScenario(XDialScenario(id: "pro", name: "Pro", finalLineID: "node-a"))
        gated.failNextStartError = TunnelControllerError.startFailed(
            "start or reload service: start outbound/trojan[node-a]: dial tcp: lookup node-a.example: no such host"
        )
        do {
            try await h.store.connect(scenarioID: "pro")
            XCTFail("The start was expected to fail")
        } catch {}
        let shown = try XCTUnwrap(h.store.lastError)
        XCTAssertTrue(shown.contains("引擎拒绝了这份配置：线路「NODE-A」（Trojan）无法使用，请检查它的设置"), shown)
        XCTAssertTrue(shown.hasSuffix("\n引擎原文：dial tcp: lookup node-a.example: no such host"), shown)
        XCTAssertFalse(shown.contains("start outbound/"), shown)
        XCTAssertEqual(h.store.runtimeLastError, shown)
        h.store.prepareForHostExit()
    }

    /// Round 3, item 1: a connect queued behind a disconnect that is still settling counts as in
    /// flight (`isConnectInFlight`, `isConnecting` is still false). Toggling then means "stop and
    /// drop that connect", never "queue one more".
    @MainActor
    func testToggleWhileAConnectWaitsBehindADisconnectCancelsItInsteadOfQueueingAnother() async throws {
        let h = makeHarness("toggle-behind-disconnect", backend: .gated)
        let gated = try XCTUnwrap(h.gated)
        await h.store.bootstrap()
        try await h.store.connect()
        XCTAssertTrue(h.store.connectionPhase.isConnected)
        let startsBefore = gated.startCount

        // The stop hangs in "disconnecting".
        gated.shouldGateStop = true
        let stopping = Task { @MainActor in await h.store.disconnect() }
        let held = await pollUntil { gated.stopGate != nil }
        XCTAssertTrue(held)
        XCTAssertTrue(h.store.isDisconnecting)
        XCTAssertFalse(h.store.connectionPhase.isActive)

        // "Connect" meanwhile waits for the stop to land.
        let queued = Task { @MainActor () -> Error? in
            do {
                try await h.store.connect()
                return nil
            } catch {
                return error
            }
        }
        let waiting = await pollUntil { h.store.isConnectInFlight }
        XCTAssertTrue(waiting)

        // The button again: stop, and the queued connect is cancelled.
        gated.shouldGateStop = false
        try await h.store.toggleConnection()
        gated.releaseStopGate()
        await stopping.value
        let outcome = await queued.value
        XCTAssertTrue(outcome.map(AppStoreError.isUserCancellation) ?? false, "\(String(describing: outcome))")
        XCTAssertFalse(h.store.isConnectInFlight)

        // Nothing starts afterwards.
        let startedAgain = await pollUntil(maxTicks: 15) { gated.startCount > startsBefore }
        XCTAssertFalse(startedAgain)
        XCTAssertEqual(h.store.connectionPhase, .disconnected)
        XCTAssertFalse(h.store.isDisconnecting)
        XCTAssertTrue(h.coordinator.explicitDisconnect)
        h.store.prepareForHostExit()
    }

    @MainActor
    func testAutomaticReconnectStateIsObservableAndGivingUpIsReported() async throws {
        // A retry is armed: observable, and disconnect() cancels it for good.
        let armed = makeHarness("reconnect-armed", retryDelays: [60])
        let armedBackend = try XCTUnwrap(armed.simulated)
        await armed.store.bootstrap()
        try await armed.store.connect()
        XCTAssertFalse(armed.store.isAutomaticReconnectScheduled)
        armedBackend.simulateExternalStop(userInitiated: false)
        XCTAssertTrue(armed.store.isAutomaticReconnectScheduled)
        XCTAssertFalse(armed.store.isConnectInFlight)
        await armed.store.disconnect()
        XCTAssertFalse(armed.store.isAutomaticReconnectScheduled)
        XCTAssertTrue(armed.coordinator.explicitDisconnect)

        // The user switching the VPN off in System Settings is not an "unexpected drop".
        try await armed.store.connect()
        armedBackend.simulateExternalStop(userInitiated: true)
        XCTAssertFalse(armed.store.isAutomaticReconnectScheduled)
        XCTAssertTrue(armed.coordinator.explicitDisconnect)

        // Giving up (terminal error) tells the user instead of going quiet.
        let h = makeHarness("reconnect-parked", retryDelays: [0.01])
        let simulated = try XCTUnwrap(h.simulated)
        await h.store.bootstrap()
        try await h.store.connect()
        h.bridge.update { $0.compileError = "配置校验失败：线路 hk-1 不存在" }
        simulated.simulateExternalStop(userInitiated: false)
        let parked = await pollUntil { h.store.automaticReconnectStoppedReason != nil }
        XCTAssertTrue(parked)
        XCTAssertTrue(h.coordinator.isParked)
        XCTAssertTrue(h.store.automaticReconnectStoppedReason?.contains("校验失败") == true)
        XCTAssertTrue(h.store.lastError?.hasPrefix("已停止自动重连：") == true)
        XCTAssertEqual(h.store.lastError, h.store.runtimeLastError)
        XCTAssertFalse(h.store.isAutomaticReconnectScheduled)
        XCTAssertFalse(h.store.connectionPhase.isConnected)

        // A manual connect starts over.
        h.bridge.update { $0.compileError = nil }
        try await h.store.connect()
        XCTAssertNil(h.store.automaticReconnectStoppedReason)
        XCTAssertNil(h.store.lastError)
        XCTAssertFalse(h.coordinator.isParked)

        // Running out of retries on a transient error is reported the same way.
        h.bridge.update { $0.compileError = "network is unreachable" }
        simulated.simulateExternalStop(userInitiated: false)
        let exhausted = await pollUntil { h.store.automaticReconnectStoppedReason != nil }
        XCTAssertTrue(exhausted)
        XCTAssertTrue(h.store.lastError?.contains("network is unreachable") == true)
        await h.store.disconnect()
        XCTAssertNil(h.store.automaticReconnectStoppedReason)
    }

    @MainActor
    func testCommandStreamReconnectNeverGivesUpAndReportsUnavailability() async throws {
        XCTAssertEqual(AppStore.commandStreamReconnectDelay(attempt: 0), 1)
        XCTAssertEqual(AppStore.commandStreamReconnectDelay(attempt: 1), 2)
        XCTAssertEqual(AppStore.commandStreamReconnectDelay(attempt: 4), 16)
        XCTAssertEqual(AppStore.commandStreamReconnectDelay(attempt: 5), 30)
        XCTAssertEqual(AppStore.commandStreamReconnectDelay(attempt: 500), 30)
        XCTAssertEqual(AppStore.commandStreamReconnectDelay(attempt: 3, baseDelay: 0.5, maxDelay: 2), 2)

        let h = makeHarness("stream-reconnect", backend: .gated)
        let gated = try XCTUnwrap(h.gated)
        gated.reportsRuntimeFingerprint = true
        await h.store.bootstrap()
        h.store.commandStreamReconnectBaseDelay = 0.002
        h.store.commandStreamReconnectMaxDelay = 0.01
        try await h.store.connect()
        XCTAssertFalse(h.store.isCommandStreamUnavailable)

        // The stream drops and (this backend never offers a command port) cannot come back.
        h.store.commandStreams.onUnexpectedDisconnect?()
        let flagged = await pollUntil { h.store.isCommandStreamUnavailable }
        XCTAssertTrue(flagged)
        XCTAssertGreaterThan(h.store.streamReconnectAttempt, AppStore.commandStreamUnavailableThreshold)
        // It keeps trying well past the point where it used to give up for good.
        let keptTrying = await pollUntil { h.store.streamReconnectAttempt >= 12 }
        XCTAssertTrue(keptTrying)
        XCTAssertTrue(h.store.connectionPhase.isConnected)

        // The stream being back clears the flag.
        h.store.commandStreams.onConnected?()
        XCTAssertFalse(h.store.isCommandStreamUnavailable)

        // The tunnel going away ends the loop.
        await h.store.disconnect()
        XCTAssertFalse(h.store.isCommandStreamUnavailable)
        XCTAssertEqual(h.store.streamReconnectAttempt, 0)
        let attemptsAfterStop = await pollUntil(maxTicks: 15) { h.store.streamReconnectAttempt > 0 }
        XCTAssertFalse(attemptsAfterStop)
        h.store.prepareForHostExit()
    }

    @MainActor
    func testLaunchAfterTheUserSwitchedTheTunnelOffDoesNotReconnect() async throws {
        let boot = BootIdentity(sessionUUID: "boot-1", bootTime: 1_000)
        let loginSession = LoginSessionIdentity.auditSession(100_010)

        func recordPreviousProcess(
            in defaults: UserDefaults,
            loginSession recordedSession: LoginSessionIdentity = loginSession
        ) {
            let previous = NetworkRecoveryCoordinator(
                userDefaults: defaults,
                bootIdentityProvider: { boot },
                hostBuild: "100",
                loginSessionProvider: { recordedSession }
            )
            previous.recordUserConnectIntent()
            previous.recordObservedTunnelState(online: true)
        }

        // Coordinator-level decision table.
        let tableDefaults = makeDefaults()
        recordPreviousProcess(in: tableDefaults)
        let sameBoot = NetworkRecoveryCoordinator(
            userDefaults: tableDefaults,
            bootIdentityProvider: { boot },
            hostBuild: "100",
            loginSessionProvider: { loginSession }
        )
        let rebooted = NetworkRecoveryCoordinator(
            userDefaults: tableDefaults,
            bootIdentityProvider: { BootIdentity(sessionUUID: "boot-2", bootTime: 900_000) },
            hostBuild: "100",
            loginSessionProvider: { loginSession }
        )
        let updatedApp = NetworkRecoveryCoordinator(
            userDefaults: tableDefaults,
            bootIdentityProvider: { boot },
            hostBuild: "101",
            loginSessionProvider: { loginSession }
        )
        XCTAssertEqual(sameBoot.previousObservedTunnelRecord?.online, true)
        XCTAssertTrue(sameBoot.previousProcessSawTunnelOnlineThisBoot)
        XCTAssertTrue(sameBoot.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .cleanStop))
        XCTAssertFalse(sameBoot.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: true, lastDisconnect: .cleanStop))
        XCTAssertFalse(sameBoot.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .error("crash")))
        XCTAssertFalse(sameBoot.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .unavailable))
        // After a reboot or an app update the tunnel being down says nothing about the user's wish.
        XCTAssertFalse(rebooted.previousProcessSawTunnelOnlineThisBoot)
        XCTAssertFalse(rebooted.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .cleanStop))
        XCTAssertFalse(updatedApp.previousProcessSawTunnelOnlineThisBoot)
        XCTAssertTrue(BootIdentity(sessionUUID: nil, bootTime: 1_000).isSameBoot(as: BootIdentity(sessionUUID: nil, bootTime: 1_030)))
        XCTAssertFalse(BootIdentity(sessionUUID: nil, bootTime: 1_000).isSameBoot(as: BootIdentity(sessionUUID: nil, bootTime: 9_000)))
        XCTAssertFalse(BootIdentity().isSameBoot(as: BootIdentity()))

        // Store-level: the tunnel was up when the app last ran, is down now, and it was a clean stop.
        let cleanDefaults = makeDefaults()
        recordPreviousProcess(in: cleanDefaults)
        let cleanCoordinator = NetworkRecoveryCoordinator(
            userDefaults: cleanDefaults,
            retryDelays: [0.01],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0,
            bootIdentityProvider: { boot },
            hostBuild: "100",
            loginSessionProvider: { loginSession }
        )
        XCTAssertFalse(cleanCoordinator.explicitDisconnect)
        let clean = makeHarness("launch-clean-stop", backend: .gated, coordinator: cleanCoordinator)
        let cleanBackend = try XCTUnwrap(clean.gated)
        cleanBackend.hasConfiguredProfile = true
        cleanBackend.lastDisconnectProbe = .cleanStop
        await clean.store.bootstrap()
        XCTAssertTrue(clean.store.isBootstrapped)
        XCTAssertTrue(cleanCoordinator.explicitDisconnect)
        let reconnectedBehindTheUsersBack = await pollUntil(maxTicks: 30) { cleanBackend.startCount > 0 }
        XCTAssertFalse(reconnectedBehindTheUsersBack)
        clean.store.prepareForHostExit()

        // Same situation, but the tunnel died with an error: bring it back.
        let crashDefaults = makeDefaults()
        recordPreviousProcess(in: crashDefaults)
        let crashCoordinator = NetworkRecoveryCoordinator(
            userDefaults: crashDefaults,
            retryDelays: [0.01],
            pathDebounceInterval: 0,
            wakeSettleDelay: 0,
            bootIdentityProvider: { boot },
            hostBuild: "100",
            loginSessionProvider: { loginSession }
        )
        let crashed = makeHarness("launch-crash", backend: .gated, coordinator: crashCoordinator)
        let crashedBackend = try XCTUnwrap(crashed.gated)
        crashedBackend.hasConfiguredProfile = true
        crashedBackend.lastDisconnectProbe = .error("provider crashed")
        await crashed.store.bootstrap()
        XCTAssertFalse(crashCoordinator.explicitDisconnect)
        let reconnected = await pollUntil { crashed.store.connectionPhase.isConnected && !crashed.store.isConnectInFlight }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(crashedBackend.startCount, 1)
        await crashed.store.disconnect()
        crashed.store.prepareForHostExit()
    }

    /// Same boot, same build and a clean stop, but the user logged out and back in (macOS) in
    /// between: the logout may have stopped the tunnel, so it is not taken as the user's wish.
    @MainActor
    func testLaunchInAnotherLoginSessionStillReconnects() async throws {
        let boot = BootIdentity(sessionUUID: "boot-1", bootTime: 1_000)
        let firstLogin = LoginSessionIdentity.auditSession(100_010)
        let secondLogin = LoginSessionIdentity.auditSession(100_027)

        func recordPreviousProcess(in defaults: UserDefaults, loginSession: LoginSessionIdentity) {
            let previous = NetworkRecoveryCoordinator(
                userDefaults: defaults,
                bootIdentityProvider: { boot },
                hostBuild: "100",
                loginSessionProvider: { loginSession }
            )
            previous.recordUserConnectIntent()
            previous.recordObservedTunnelState(online: true)
        }
        func launch(in defaults: UserDefaults, loginSession: LoginSessionIdentity) -> NetworkRecoveryCoordinator {
            NetworkRecoveryCoordinator(
                userDefaults: defaults,
                retryDelays: [0.01],
                pathDebounceInterval: 0,
                wakeSettleDelay: 0,
                bootIdentityProvider: { boot },
                hostBuild: "100",
                loginSessionProvider: { loginSession }
            )
        }

        // Identity comparison: only two positively known, equal sessions count as the same.
        XCTAssertTrue(firstLogin.isConfirmedSameSession(as: .auditSession(100_010)))
        XCTAssertFalse(firstLogin.isConfirmedSameSession(as: secondLogin))
        XCTAssertFalse(firstLogin.isConfirmedSameSession(as: .unknown))
        XCTAssertFalse(LoginSessionIdentity.unknown.isConfirmedSameSession(as: .unknown))
        XCTAssertFalse(LoginSessionIdentity.notApplicable.isConfirmedSameSession(as: firstLogin))
        XCTAssertTrue(LoginSessionIdentity.notApplicable.isConfirmedSameSession(as: .notApplicable))
        // This process does run in a login session, and it reads the same one every time.
        let current = LoginSessionIdentity.current()
        XCTAssertNotEqual(current, .unknown)
        XCTAssertNotEqual(current, .notApplicable)
        XCTAssertTrue(current.isConfirmedSameSession(as: LoginSessionIdentity.current()))

        // Coordinator-level decision table.
        let tableDefaults = makeDefaults()
        recordPreviousProcess(in: tableDefaults, loginSession: firstLogin)
        let sameSession = launch(in: tableDefaults, loginSession: firstLogin)
        XCTAssertEqual(sameSession.previousObservedTunnelRecord?.loginSession, firstLogin)
        XCTAssertTrue(sameSession.previousProcessSharedThisLoginSession)
        XCTAssertTrue(sameSession.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .cleanStop))

        let loggedOutAndIn = launch(in: tableDefaults, loginSession: secondLogin)
        XCTAssertTrue(loggedOutAndIn.previousProcessSawTunnelOnlineThisBoot)
        XCTAssertFalse(loggedOutAndIn.previousProcessSharedThisLoginSession)
        XCTAssertFalse(loggedOutAndIn.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .cleanStop))

        let unreadableNow = launch(in: tableDefaults, loginSession: .unknown)
        XCTAssertFalse(unreadableNow.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .cleanStop))

        let unknownThenDefaults = makeDefaults()
        recordPreviousProcess(in: unknownThenDefaults, loginSession: .unknown)
        let unreadableThen = launch(in: unknownThenDefaults, loginSession: firstLogin)
        XCTAssertFalse(unreadableThen.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .cleanStop))

        // A record written before the field existed carries no session: nothing is concluded.
        let legacyDefaults = makeDefaults()
        recordPreviousProcess(in: legacyDefaults, loginSession: firstLogin)
        let observedKey = try XCTUnwrap(
            legacyDefaults.dictionaryRepresentation().keys.first { $0.hasPrefix("xdial.v3.observedTunnel.") }
        )
        var legacyRecord = try JSONDecoder().decode(
            ObservedTunnelRecord.self,
            from: try XCTUnwrap(legacyDefaults.data(forKey: observedKey))
        )
        legacyRecord.loginSession = nil
        var legacyJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyRecord)) as? [String: Any]
        )
        legacyJSON.removeValue(forKey: "loginSession")
        legacyDefaults.set(try JSONSerialization.data(withJSONObject: legacyJSON), forKey: observedKey)
        let afterUpgradeOfTheRecordFormat = launch(in: legacyDefaults, loginSession: firstLogin)
        XCTAssertEqual(afterUpgradeOfTheRecordFormat.previousObservedTunnelRecord?.online, true)
        XCTAssertNil(afterUpgradeOfTheRecordFormat.previousObservedTunnelRecord?.loginSession)
        XCTAssertTrue(afterUpgradeOfTheRecordFormat.previousProcessSawTunnelOnlineThisBoot)
        XCTAssertFalse(afterUpgradeOfTheRecordFormat.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .cleanStop))

        // Platforms without login sessions keep the previous behaviour.
        let singleSessionDefaults = makeDefaults()
        recordPreviousProcess(in: singleSessionDefaults, loginSession: .notApplicable)
        let singleSession = launch(in: singleSessionDefaults, loginSession: .notApplicable)
        XCTAssertTrue(singleSession.shouldTreatLaunchStateAsUserDisconnect(isTunnelActiveNow: false, lastDisconnect: .cleanStop))

        // Store-level: clean stop, same boot, same build, but another login session. The tunnel is
        // brought back and the user's "keep me connected" intent is left alone.
        let storeDefaults = makeDefaults()
        recordPreviousProcess(in: storeDefaults, loginSession: firstLogin)
        let coordinator = launch(in: storeDefaults, loginSession: secondLogin)
        XCTAssertFalse(coordinator.explicitDisconnect)
        let h = makeHarness("launch-other-login-session", backend: .gated, coordinator: coordinator)
        let backend = try XCTUnwrap(h.gated)
        backend.hasConfiguredProfile = true
        backend.lastDisconnectProbe = .cleanStop
        await h.store.bootstrap()
        XCTAssertFalse(coordinator.explicitDisconnect)
        let reconnected = await pollUntil { h.store.connectionPhase.isConnected && !h.store.isConnectInFlight }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(backend.startCount, 1)
        await h.store.disconnect()
        h.store.prepareForHostExit()
    }

    // MARK: 22 Automatic reloads

    @MainActor
    func testAutomaticReloadReappliesTheRunningScenarioAndWaitsWhileBusy() async throws {
        let h = makeHarness("auto-reload")
        let simulated = try XCTUnwrap(h.simulated)
        await h.store.bootstrap()
        try h.store.upsertScenario(XDialScenario(id: "work", name: "办公", finalLineID: XDialConstants.lineDirect))
        try h.store.upsertSource(XDialSource(id: "sub-a", name: "机场 A", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a"))
        try await h.store.connect(scenarioID: "default")
        let defaultName = try XCTUnwrap(h.store.library.scenarios.first { $0.id == "default" }?.name)

        // Another scenario is selected but not applied yet.
        try h.store.selectScenario("work")
        XCTAssertEqual(h.store.activeScenarioID, "work")
        XCTAssertEqual(h.store.appliedScenarioID, "default")
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        XCTAssertEqual(h.store.pendingScenarioSwitch?.running, defaultName)
        XCTAssertEqual(h.store.pendingScenarioSwitch?.target, "办公")

        // The underlay gains IPv6, which changes the compiled configuration.
        h.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: false))
        h.bridge.update { $0.fingerprintSalt = "ipv6-on" }
        h.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: true))
        let reloaded = await pollUntil { simulated.reloadRequestCount == 1 && !h.store.isConnectInFlight }
        XCTAssertTrue(reloaded)
        // The reload re-applied what was running. It did not switch to the merely selected scenario
        // and did not touch the selection either.
        XCTAssertEqual(simulated.activeScenarioID, "default")
        XCTAssertEqual(h.store.appliedScenarioID, "default")
        XCTAssertEqual(h.store.activeScenarioID, "work")
        XCTAssertNotNil(h.store.pendingScenarioSwitch)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)

        // While the store is busy (a subscription refresh in flight) the event is remembered, not lost.
        let refreshGate = DispatchSemaphore(value: 0)
        h.bridge.update { $0.refreshGate = refreshGate }
        let refresh = Task { @MainActor in
            try await h.store.refreshSubscription(sourceID: "sub-a", content: Data("nodes".utf8))
        }
        let busy = await pollUntil { h.store.isBusy }
        XCTAssertTrue(busy)
        h.bridge.update { $0.fingerprintSalt = "ipv6-off" }
        h.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: false))
        let reloadedWhileBusy = await pollUntil(maxTicks: 20) { simulated.reloadRequestCount > 1 }
        XCTAssertFalse(reloadedWhileBusy)
        refreshGate.signal()
        _ = try await refresh.value
        let reloadedOnceIdle = await pollUntil { simulated.reloadRequestCount == 2 && !h.store.isConnectInFlight }
        XCTAssertTrue(reloadedOnceIdle)
        XCTAssertEqual(h.store.appliedScenarioID, "default")
        XCTAssertEqual(h.store.activeScenarioID, "work")

        // Applying is what finally switches scenarios.
        try await h.store.applyPendingChanges()
        XCTAssertEqual(h.store.appliedScenarioID, "work")
        XCTAssertNil(h.store.pendingScenarioSwitch)
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        await h.store.disconnect()
        XCTAssertNil(h.store.pendingScenarioSwitch)
    }

    /// Saved but not yet applied edits must not go live through a reload nobody asked for.
    @MainActor
    func testAutomaticReloadDoesNotApplySavedButUnappliedEdits() async throws {
        let h = makeHarness("auto-reload-pending")
        let simulated = try XCTUnwrap(h.simulated)
        h.bridge.update { $0.includesCredentialsInConfig = true }
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("node-a"), secret: "pw-applied")
        try h.store.upsertLine(trojanLine("node-b"))
        try h.store.upsertGroup(XDialLineGroup(
            id: "sel",
            name: "手动",
            mode: XDialConstants.groupModeSelector,
            members: ["node-a", "node-b"],
            selected: "node-a"
        ))
        try h.store.upsertScenario(XDialScenario(id: "main", name: "主场景", finalLineID: "sel"))
        try h.store.updateSettings { $0.remoteDNSServer = "https://dns-applied.example/dns-query" }
        try await h.store.connect(scenarioID: "main")
        let appliedJSON = try XCTUnwrap(simulated.lastSingBoxJSON)
        XCTAssertTrue(appliedJSON.contains("dns-applied.example"))
        XCTAssertTrue(appliedJSON.contains("pw-applied"))
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)

        func automaticReload(salt: String, hasIPv6: Bool, expectedReloads: Int) async -> Bool {
            // The underlay's IPv6 availability flips, which changes what the same library compiles to.
            h.bridge.update { $0.fingerprintSalt = salt }
            h.coordinator.handleSimulatedPathUpdate(
                UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: hasIPv6)
            )
            return await pollUntil { simulated.reloadRequestCount == expectedReloads && !h.store.isConnectInFlight }
        }
        h.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: false))

        // The user saves edits (a setting, a secret, a group member) and has not applied them.
        try h.store.updateSettings { $0.remoteDNSServer = "https://dns-edited.example/dns-query" }
        try h.store.setCredential("pw-edited", forRef: "line:node-a:secret")
        try h.store.upsertLine(trojanLine("node-c"))
        try h.store.upsertGroup(XDialLineGroup(
            id: "sel",
            name: "手动",
            mode: XDialConstants.groupModeSelector,
            members: ["node-a", "node-b", "node-c"],
            selected: "node-a"
        ))
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)

        let firstReload = await automaticReload(salt: "ipv6-on", hasIPv6: true, expectedReloads: 1)
        XCTAssertTrue(firstReload)
        // The extension was handed the configuration that was running, under its new fingerprint...
        XCTAssertEqual(simulated.lastSingBoxJSON, appliedJSON)
        XCTAssertEqual(simulated.activeRuntimeFingerprint, "fp:ipv6-on:\(appliedJSON)")
        XCTAssertEqual(h.store.appliedRuntimeFingerprint, "fp:ipv6-on:\(appliedJSON)")
        // ...and the edits are still saved and still waiting to be applied.
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        XCTAssertNil(h.store.pendingRuntimeChangesError)
        XCTAssertEqual(h.store.library.settings.remoteDNSServer, "https://dns-edited.example/dns-query")
        XCTAssertEqual(h.store.credentials["line:node-a:secret"], "pw-edited")
        XCTAssertEqual(h.store.library.groups.first { $0.id == "sel" }?.members?.count, 3)

        // The forced reload after an OpenConnect endpoint broke goes the same way.
        h.store.commandStreams.replaceOpenConnectSnapshotsForTesting([
            OpenConnectRuntimeSnapshot(endpointTag: "oc", state: "failed", error: "session lost", authChallenge: nil)
        ])
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        let forcedReload = await pollUntil { simulated.reloadRequestCount == 2 && !h.store.isConnectInFlight }
        XCTAssertTrue(forcedReload)
        XCTAssertEqual(simulated.lastSingBoxJSON, appliedJSON)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        h.store.commandStreams.replaceOpenConnectSnapshotsForTesting([])

        // A live member switch is part of what runs: with other edits pending the extension is not
        // told (a reload has to sort that out), but an automatic reload keeps the chosen member
        // instead of switching back, and still leaves the other edits alone.
        try await h.store.selectOutbound(groupTag: "sel", outboundTag: "node-b")
        XCTAssertEqual(simulated.envelopeUpdateCount, 0)
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        let reloadAfterSwitch = await automaticReload(salt: "ipv6-off", hasIPv6: false, expectedReloads: 3)
        XCTAssertTrue(reloadAfterSwitch)
        let switchedJSON = try XCTUnwrap(simulated.lastSingBoxJSON)
        XCTAssertTrue(switchedJSON.contains("\"default\":\"node-b\""))
        XCTAssertTrue(switchedJSON.contains("dns-applied.example"))
        XCTAssertTrue(switchedJSON.contains("pw-applied"))
        XCTAssertFalse(switchedJSON.contains("node-c"))
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)

        // Applying is what puts the edits in effect.
        try await h.store.applyPendingChanges()
        let editedJSON = try XCTUnwrap(simulated.lastSingBoxJSON)
        XCTAssertTrue(editedJSON.contains("dns-edited.example"))
        XCTAssertTrue(editedJSON.contains("pw-edited"))
        XCTAssertTrue(editedJSON.contains("node-c"))
        XCTAssertTrue(editedJSON.contains("\"default\":\"node-b\""))
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        let reloadsAfterApply = simulated.reloadRequestCount

        // A live switch that was handed to the extension (nothing else pending) also survives an
        // automatic reload, together with the edits made after it staying out.
        try await h.store.selectOutbound(groupTag: "sel", outboundTag: "node-a")
        XCTAssertEqual(simulated.envelopeUpdateCount, 1)
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        try h.store.updateSettings { $0.remoteDNSServer = "https://dns-later.example/dns-query" }
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)
        let reloadAfterSyncedSwitch = await automaticReload(
            salt: "ipv6-on-again",
            hasIPv6: true,
            expectedReloads: reloadsAfterApply + 1
        )
        XCTAssertTrue(reloadAfterSyncedSwitch)
        let syncedJSON = try XCTUnwrap(simulated.lastSingBoxJSON)
        XCTAssertTrue(syncedJSON.contains("\"default\":\"node-a\""))
        XCTAssertTrue(syncedJSON.contains("dns-edited.example"))
        XCTAssertFalse(syncedJSON.contains("dns-later.example"))
        XCTAssertTrue(h.store.hasPendingRuntimeChanges)

        // Disconnecting forgets the snapshot: the next connect is from the current library.
        await h.store.disconnect()
        try await h.store.connect()
        XCTAssertTrue(simulated.lastSingBoxJSON?.contains("dns-later.example") == true)
        XCTAssertFalse(h.store.hasPendingRuntimeChanges)
        await h.store.disconnect()
    }

    /// A host relaunched next to a running tunnel applied nothing itself. As long as its library
    /// provably is what runs, it still learns the snapshot, so later edits stay out of automatic
    /// reloads. With edits already pending at launch there is nothing to learn it from, and the
    /// reload falls back to the current library (documented limitation).
    @MainActor
    func testRelaunchedHostKeepsLaterEditsOutOfAutomaticReloads() async throws {
        // One keychain for all three launches (it holds the library key).
        let secretStore = InMemorySecretStore()
        let first = makeHarness("auto-reload-relaunch", secretStore: secretStore)
        let backend = try XCTUnwrap(first.simulated)
        await first.store.bootstrap()
        try first.store.updateSettings { $0.remoteDNSServer = "https://dns-applied.example/dns-query" }
        try await first.store.connect()
        let appliedJSON = try XCTUnwrap(backend.lastSingBoxJSON)
        first.store.prepareForHostExit()

        // Relaunch: same vault, same (still running) tunnel, nothing pending.
        let second = makeHarness(
            "auto-reload-relaunch",
            bridge: first.bridge,
            secretStore: secretStore,
            coordinator: first.coordinator,
            simulatedBackend: backend
        )
        await second.store.bootstrap()
        XCTAssertTrue(second.store.isBootstrapped)
        XCTAssertTrue(second.store.connectionPhase.isConnected)
        XCTAssertFalse(second.store.hasPendingRuntimeChanges)
        second.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: false))

        try second.store.updateSettings { $0.remoteDNSServer = "https://dns-edited.example/dns-query" }
        XCTAssertTrue(second.store.hasPendingRuntimeChanges)
        second.bridge.update { $0.fingerprintSalt = "ipv6-on" }
        second.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: true))
        let reloaded = await pollUntil { backend.reloadRequestCount == 1 && !second.store.isConnectInFlight }
        XCTAssertTrue(reloaded)
        XCTAssertEqual(backend.lastSingBoxJSON, appliedJSON)
        XCTAssertTrue(second.store.hasPendingRuntimeChanges)
        second.store.prepareForHostExit()

        // Relaunch with the edit already pending: no snapshot can be derived, so the automatic
        // reload compiles the current library and the edit goes live with it.
        let third = makeHarness(
            "auto-reload-relaunch",
            bridge: first.bridge,
            secretStore: secretStore,
            coordinator: first.coordinator,
            simulatedBackend: backend
        )
        await third.store.bootstrap()
        XCTAssertTrue(third.store.isBootstrapped)
        XCTAssertTrue(third.store.hasPendingRuntimeChanges)
        third.bridge.update { $0.fingerprintSalt = "ipv6-off" }
        third.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: false))
        let reloadedFromCurrentLibrary = await pollUntil {
            backend.reloadRequestCount == 2 && !third.store.isConnectInFlight
        }
        XCTAssertTrue(reloadedFromCurrentLibrary)
        XCTAssertTrue(backend.lastSingBoxJSON?.contains("dns-edited.example") == true)
        XCTAssertFalse(third.store.hasPendingRuntimeChanges)
        await third.store.disconnect()
        third.store.prepareForHostExit()
    }

    // MARK: R2-7 Postponed OpenConnect authentication

    /// After a cancel the gateway keeps asking with NEW challenge IDs (every 1-60 s). None of those
    /// may bring the sheet back by itself; a next step after a SUBMIT still must.
    @MainActor
    func testCancelledOpenConnectAuthIsNotPresentedAgainUntilTheUserAsks() async throws {
        let h = makeHarness("oc-defer")
        let simulated = try XCTUnwrap(h.simulated)
        await h.store.bootstrap()
        try await h.store.connect()

        func setEndpoints(_ endpoints: [OpenConnectRuntimeSnapshot]) {
            h.store.commandStreams.replaceOpenConnectSnapshotsForTesting(endpoints)
        }
        func pending(_ tag: String, _ challengeID: String) -> OpenConnectRuntimeSnapshot {
            OpenConnectRuntimeSnapshot(
                endpointTag: tag,
                state: "auth-pending",
                authChallenge: OpenConnectAuthChallengeSnapshot(id: challengeID, message: "请输入验证码")
            )
        }
        func shouldPresent(_ tag: String, _ challengeID: String) -> Bool {
            h.store.shouldAutoPresentOpenConnectAuth(endpointTag: tag, challengeID: challengeID)
        }

        // The ordinary multi-step login is untouched: step 1 presents, is submitted, and the
        // gateway's next step (a new challenge ID) presents itself.
        setEndpoints([pending("oc-a", "step-1"), pending("oc-b", "b-1")])
        XCTAssertTrue(shouldPresent("oc-a", "step-1"))
        h.store.markOpenConnectAuthPresented(endpointTag: "oc-a", challengeID: "step-1")
        // (The simulated backend has no engine to hand the answer to; only the bookkeeping matters.)
        try? await h.store.submitOpenConnectForm(endpointTag: "oc-a", challengeID: "step-1", values: ["password": "pw"])
        setEndpoints([pending("oc-a", "step-2"), pending("oc-b", "b-1")])
        XCTAssertFalse(h.store.isOpenConnectAuthDeferred(endpointTag: "oc-a"))
        XCTAssertTrue(shouldPresent("oc-a", "step-2"))
        h.store.markOpenConnectAuthPresented(endpointTag: "oc-a", challengeID: "step-2")

        // The user cancels. Views that asked are told the answer changed.
        let deferralChanged = ObservationFlag()
        withObservationTracking {
            _ = h.store.isOpenConnectAuthDeferred(endpointTag: "oc-a")
        } onChange: {
            deferralChanged.raise()
        }
        try? await h.store.cancelOpenConnectAuth(endpointTag: "oc-a", challengeID: "step-2")
        XCTAssertTrue(deferralChanged.isRaised)
        XCTAssertTrue(h.store.isOpenConnectAuthDeferred(endpointTag: "oc-a"))
        XCTAssertEqual(h.store.deferredOpenConnectAuthEndpointTags, ["oc-a"])

        // The gateway asks again and again, each time with a new ID: none of them presents itself.
        for challengeID in ["retry-1", "retry-2", "retry-3"] {
            setEndpoints([pending("oc-a", challengeID), pending("oc-b", "b-1")])
            XCTAssertFalse(shouldPresent("oc-a", challengeID), "\(challengeID) popped up after a cancel")
        }
        // Other endpoints are not affected, and the challenge is still there to be opened by hand.
        XCTAssertTrue(shouldPresent("oc-b", "b-1"))
        XCTAssertFalse(h.store.isOpenConnectAuthDeferred(endpointTag: "oc-b"))
        XCTAssertEqual(h.store.activeOpenConnectChallenge?.challenge.id, "retry-3")

        // The post-wake health check does not reload the tunnel for an endpoint that is only
        // "broken" because the user said "not now".
        setEndpoints([OpenConnectRuntimeSnapshot(endpointTag: "oc-a", state: "error", error: "authentication canceled")])
        h.store.reloadBrokenOpenConnectEndpointsIfNeeded()
        let reloadedForPostponedEndpoint = await pollUntil(maxTicks: 20) { simulated.reloadRequestCount > 0 }
        XCTAssertFalse(reloadedForPostponedEndpoint)

        // A reload nobody asked for (the underlay gained IPv6) rebuilds the service, which means new
        // challenges, but it is not the user changing their mind.
        h.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: false))
        h.bridge.update { $0.fingerprintSalt = "ipv6-on" }
        h.coordinator.handleSimulatedPathUpdate(UnderlaySnapshot(isSatisfied: true, primaryInterface: "en0", hasGlobalIPv6: true))
        let reloadedAutomatically = await pollUntil { simulated.reloadRequestCount == 1 && !h.store.isConnectInFlight }
        XCTAssertTrue(reloadedAutomatically)
        XCTAssertTrue(h.store.isOpenConnectAuthDeferred(endpointTag: "oc-a"))
        setEndpoints([pending("oc-a", "after-reload")])
        XCTAssertFalse(shouldPresent("oc-a", "after-reload"))

        // "Continue" on the status card: the pending challenge presents again, and so do the steps
        // that follow it.
        h.store.clearOpenConnectAuthPresentation(endpointTag: "oc-a")
        XCTAssertFalse(h.store.isOpenConnectAuthDeferred(endpointTag: "oc-a"))
        XCTAssertTrue(h.store.deferredOpenConnectAuthEndpointTags.isEmpty)
        XCTAssertTrue(shouldPresent("oc-a", "after-reload"))
        h.store.markOpenConnectAuthPresented(endpointTag: "oc-a", challengeID: "after-reload")
        XCTAssertFalse(shouldPresent("oc-a", "after-reload"))
        XCTAssertTrue(shouldPresent("oc-a", "next-step"))

        // Closing the sheet by hand is "not now" as well; answering a challenge ends it.
        h.store.deferOpenConnectAuth(endpointTag: "oc-a")
        XCTAssertFalse(shouldPresent("oc-a", "next-step"))
        try? await h.store.submitOpenConnectBrowserResult(
            endpointTag: "oc-a",
            challengeID: "next-step",
            finalURL: "https://vpn.example/done"
        )
        XCTAssertFalse(h.store.isOpenConnectAuthDeferred(endpointTag: "oc-a"))
        XCTAssertTrue(shouldPresent("oc-a", "next-step"))

        // The endpoint gets connected without the user (stored cookie, approved elsewhere).
        h.store.deferOpenConnectAuth(endpointTag: "oc-a")
        h.store.deferOpenConnectAuth(endpointTag: "oc-b")
        setEndpoints([
            OpenConnectRuntimeSnapshot(endpointTag: "oc-a", state: "connecting"),
            pending("oc-b", "b-2")
        ])
        XCTAssertEqual(h.store.deferredOpenConnectAuthEndpointTags, ["oc-a", "oc-b"])
        setEndpoints([
            OpenConnectRuntimeSnapshot(endpointTag: "oc-a", state: "connected"),
            pending("oc-b", "b-2")
        ])
        XCTAssertEqual(h.store.deferredOpenConnectAuthEndpointTags, ["oc-b"])

        // Without an endpoint the "all" form of continue clears everything.
        h.store.clearOpenConnectAuthPresentation()
        XCTAssertTrue(h.store.deferredOpenConnectAuthEndpointTags.isEmpty)

        // The user reconnecting (or applying) starts over...
        h.store.deferOpenConnectAuth(endpointTag: "oc-b")
        try await h.store.reconnect()
        XCTAssertTrue(h.store.deferredOpenConnectAuthEndpointTags.isEmpty)
        XCTAssertTrue(shouldPresent("oc-b", "b-2"))

        // ...and so does the tunnel going down.
        h.store.deferOpenConnectAuth(endpointTag: "oc-b")
        h.store.markOpenConnectAuthPresented(endpointTag: "oc-b", challengeID: "b-2")
        await h.store.disconnect()
        XCTAssertTrue(h.store.deferredOpenConnectAuthEndpointTags.isEmpty)
        XCTAssertFalse(h.store.isOpenConnectAuthDeferred(endpointTag: "oc-b"))
        XCTAssertTrue(shouldPresent("oc-b", "b-2"))
        h.store.deferOpenConnectAuth(endpointTag: "")
        XCTAssertTrue(h.store.deferredOpenConnectAuthEndpointTags.isEmpty)
    }

    // MARK: R2-8 A line and all its secrets in one save

    @MainActor
    func testLineAndAllItsSecretsAreSavedInOneAtomicStep() async throws {
        let secretStore = FlakySecretStore()
        let h = makeHarness("line-credentials", secretStore: secretStore)
        await h.store.bootstrap()

        // Tailscale auth key and WireGuard keys have no dedicated parameter: they go in by reference.
        var tailscale = XDialLine(id: "ts", name: "Tailnet", type: XDialConstants.lineTypeTailscale)
        tailscale.tailscale = XDialTailscaleOptions(hostname: "apple-tv", authKeyRef: "line:ts:authkey")
        try h.store.createLine(tailscale, credentials: ["line:ts:authkey": "tskey-auth-1"])

        var wireguard = XDialLine(
            id: "wg",
            name: "WireGuard",
            type: XDialConstants.lineTypeWireGuard,
            server: "wg.example.com",
            serverPort: 51820
        )
        wireguard.wireguard = XDialWireGuardOptions(
            localAddress: ["10.0.0.2/32"],
            privateKeyRef: "line:wg:private",
            peers: [
                XDialWireGuardPeer(
                    server: "wg.example.com",
                    serverPort: 51820,
                    publicKey: "peer-public-key",
                    preSharedKeyRef: "line:wg:peer0:psk"
                )
            ]
        )
        try h.store.createLine(wireguard, credentials: [
            "line:wg:private": "private-key-1",
            "line:wg:peer0:psk": "psk-1"
        ])
        XCTAssertEqual(h.store.library.lines.map(\.id), ["ts", "wg"])
        XCTAssertEqual(h.store.credentials["line:ts:authkey"], "tskey-auth-1")
        XCTAssertEqual(h.store.credentials["line:wg:private"], "private-key-1")
        XCTAssertEqual(h.store.credentials["line:wg:peer0:psk"], "psk-1")
        XCTAssertEqual(try secretStore.storedCredentials(), h.store.credentials)
        XCTAssertEqual(try h.libraryStore.load(), h.store.library)

        let libraryBefore = h.store.library
        let credentialsBefore = h.store.credentials

        // "Create" still refuses a taken ID, before anything is written.
        XCTAssertThrowsError(try h.store.createLine(tailscale, credentials: ["line:ts:authkey": "tskey-auth-other"])) { error in
            guard case AppStoreError.objectIDConflict = error else {
                return XCTFail("Expected objectIDConflict, got \(error)")
            }
        }
        // A secret under a name no field of the line points at would be silently unused: rejected.
        var typo = XDialLine(id: "ts-2", name: "Tailnet 2", type: XDialConstants.lineTypeTailscale)
        typo.tailscale = XDialTailscaleOptions(authKeyRef: "line:ts-2:authkey")
        XCTAssertThrowsError(try h.store.createLine(typo, credentials: ["line:ts-2:auth-key": "tskey"])) { error in
            guard case AppStoreError.lineCredentialNotReferenced(let lineID, let reference) = error else {
                return XCTFail("Expected lineCredentialNotReferenced, got \(error)")
            }
            XCTAssertEqual(lineID, "ts-2")
            XCTAssertEqual(reference, "line:ts-2:auth-key")
            XCTAssertEqual(h.store.lastError, error.localizedDescription)
        }
        // Another line's secret cannot be deleted through this line either.
        XCTAssertThrowsError(try h.store.createLine(typo, credentials: [
            "line:ts-2:authkey": "tskey",
            "line:wg:private": ""
        ]))
        XCTAssertEqual(h.store.library, libraryBefore)
        XCTAssertEqual(h.store.credentials, credentialsBefore)
        XCTAssertEqual(try secretStore.storedCredentials(), credentialsBefore)

        // The keychain refuses the write: neither the line nor any of its secrets is left behind,
        // in memory, on disk or in the keychain.
        secretStore.failsCredentialSaves = true
        XCTAssertThrowsError(try h.store.createLine(typo, credentials: ["line:ts-2:authkey": "tskey-auth-2"]))
        XCTAssertEqual(h.store.library, libraryBefore)
        XCTAssertEqual(h.store.credentials, credentialsBefore)
        XCTAssertEqual(try secretStore.storedCredentials(), credentialsBefore)
        XCTAssertEqual(try h.libraryStore.load(), libraryBefore)
        secretStore.failsCredentialSaves = false
        try h.store.createLine(typo, credentials: ["line:ts-2:authkey": "tskey-auth-2"])
        XCTAssertEqual(h.store.credentials["line:ts-2:authkey"], "tskey-auth-2")

        // Update: one secret replaced, one deleted (empty value), the untouched one stays.
        try h.store.upsertLine(wireguard, credentials: [
            "line:wg:private": "private-key-2",
            "line:wg:peer0:psk": ""
        ])
        XCTAssertEqual(h.store.credentials["line:wg:private"], "private-key-2")
        XCTAssertNil(h.store.credentials["line:wg:peer0:psk"])
        XCTAssertEqual(h.store.credentials["line:ts:authkey"], "tskey-auth-1")
        XCTAssertEqual(try secretStore.storedCredentials(), h.store.credentials)

        // The usual "field cleared, secret removed" edit: the new line no longer references it.
        var withoutAuthKey = tailscale
        withoutAuthKey.tailscale?.authKeyRef = nil
        try h.store.upsertLine(withoutAuthKey, credentials: ["line:ts:authkey": ""])
        XCTAssertNil(h.store.credentials["line:ts:authkey"])
        XCTAssertNil(h.store.library.lines.first { $0.id == "ts" }?.tailscale?.authKeyRef)
        // ...but a new value for a reference the line dropped is a mistake.
        XCTAssertThrowsError(try h.store.upsertLine(withoutAuthKey, credentials: ["line:ts:authkey": "tskey-auth-3"]))

        // A credential another line still shares survives this line letting go of it.
        var shared = trojanLine("shared-a")
        shared.credentialRef = "shared:secret"
        try h.store.createLine(shared, credentials: ["shared:secret": "shared-pw"])
        var sharedToo = trojanLine("shared-b")
        sharedToo.credentialRef = "shared:secret"
        try h.store.createLine(sharedToo, credentials: [:])
        var released = shared
        released.credentialRef = nil
        try h.store.upsertLine(released, credentials: ["shared:secret": ""])
        XCTAssertEqual(h.store.credentials["shared:secret"], "shared-pw")

        // An empty dictionary just saves the line; the fixed-parameter forms work as before and
        // can be mixed with references set by hand.
        var renamed = wireguard
        renamed.name = "WireGuard 2"
        try h.store.upsertLine(renamed, credentials: [:])
        XCTAssertEqual(h.store.library.lines.first { $0.id == "wg" }?.name, "WireGuard 2")
        XCTAssertEqual(h.store.credentials["line:wg:private"], "private-key-2")
        try h.store.createLine(trojanLine("classic"), secret: "classic-pw", obfsPassword: "classic-obfs")
        XCTAssertEqual(h.store.credentials["line:classic:secret"], "classic-pw")
        XCTAssertEqual(h.store.credentials["line:classic:obfs"], "classic-obfs")
        let classic = try XCTUnwrap(h.store.library.lines.first { $0.id == "classic" })
        XCTAssertEqual(classic.credentialRef, "line:classic:secret")
        XCTAssertEqual(classic.obfsPasswordRef, "line:classic:obfs")
        try h.store.upsertLine(classic, secret: "", totpSecret: nil)
        XCTAssertEqual(h.store.credentials["line:classic:secret"], "classic-pw")
        XCTAssertEqual(try secretStore.storedCredentials(), h.store.credentials)
    }

    // MARK: Subscription auto-update interval floor

    /// Editors only offer 15 minutes or more, but a library can hold less (older builds, the CLI,
    /// an import): such a source still is not refreshed more often than every 15 minutes.
    @MainActor
    func testSubscriptionAutoUpdateIntervalHasAFifteenMinuteFloor() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = TestClock(start)
        let h = makeHarness("auto-update-floor", urlSession: StubURLProtocol.makeSession(), clock: clock)
        await h.store.bootstrap()
        // Keep the built-in timer out of this test.
        h.store.subscriptionAutoUpdateMinimumDelay = 3600

        try h.store.upsertSource(XDialSource(
            id: "sub-fast",
            name: "每分钟",
            kind: XDialConstants.sourceSubscription,
            url: "https://sub.example/fast-\(UUID().uuidString)",
            updatedAt: Int64(start.timeIntervalSince1970),
            autoUpdateIntervalMinutes: 1
        ))
        try h.store.upsertSource(XDialSource(
            id: "sub-hourly",
            name: "每小时",
            kind: XDialConstants.sourceSubscription,
            url: "https://sub.example/hourly-\(UUID().uuidString)",
            updatedAt: Int64(start.timeIntervalSince1970),
            autoUpdateIntervalMinutes: 60
        ))
        XCTAssertEqual(AppStore.subscriptionAutoUpdateMinimumInterval, 15 * 60)
        // Stored as 1 minute, run as 15; an interval above the floor is taken as it is.
        XCTAssertEqual(h.store.library.sources.first { $0.id == "sub-fast" }?.autoUpdateIntervalMinutes, 1)
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(forSourceID: "sub-fast"), start.addingTimeInterval(15 * 60))
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(forSourceID: "sub-hourly"), start.addingTimeInterval(60 * 60))
        XCTAssertEqual(h.store.nextSubscriptionAutoUpdateDate(), start.addingTimeInterval(15 * 60))
        XCTAssertNil(h.store.nextSubscriptionAutoUpdateDate(forSourceID: "no-such-source"))

        // Two minutes in, the stored interval has long passed and nothing is due.
        clock.advance(by: 120)
        XCTAssertTrue(h.store.subscriptionSourceIDsDueForAutoUpdate().isEmpty)
        clock.advance(by: 13 * 60 - 1)
        XCTAssertTrue(h.store.subscriptionSourceIDsDueForAutoUpdate().isEmpty)
        clock.advance(by: 2)
        XCTAssertEqual(h.store.subscriptionSourceIDsDueForAutoUpdate(), ["sub-fast"])
    }

    // MARK: R2-5 Keychain copy of the library (tvOS keeps the file in purgeable storage)

    private func keychainMirrorPayload(in secretStore: any SecretStoring) throws -> Data? {
        try secretStore.loadSecretData(
            service: BuildIdentity.libraryMirrorKeychainService,
            account: BuildIdentity.libraryMirrorKeychainAccount,
            accessGroup: nil
        )
    }

    /// What the system does to `Library/Caches` when storage runs low: the library file, its lock
    /// file and everything next to it are gone. The keychain is not touched.
    private func purgeCacheDirectory(of harness: StoreHarness) throws {
        try FileManager.default.removeItem(at: harness.vaultURL.deletingLastPathComponent())
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.vaultURL.path))
    }

    func testKeychainMirrorPayloadIsCompressedSealedAndTamperEvident() throws {
        let key = SymmetricKey(size: .bits256)
        var library = XDialLibrary.defaultLibrary()
        for index in 0..<400 {
            library.lines.append(trojanLine("node-\(index)", sourceID: "sub-a"))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let plaintext = try encoder.encode(library)

        let payload = try LibraryStore.makeKeychainMirrorPayload(plaintext: plaintext, key: key)
        // Compressed before sealing, so it really is much smaller than the library it holds.
        XCTAssertLessThan(payload.count, plaintext.count / 4)
        XCTAssertEqual(try LibraryStore.openKeychainMirrorPayload(payload, key: key), plaintext)
        XCTAssertEqual(LibraryStore.keychainMirrorPlaintextDigest(of: payload), Data(SHA256.hash(data: plaintext)))
        XCTAssertFalse(String(decoding: payload, as: UTF8.self).contains("node-1"))

        func assertUnreadable(_ candidate: Data, key candidateKey: SymmetricKey = key, _ what: String) {
            XCTAssertThrowsError(try LibraryStore.openKeychainMirrorPayload(candidate, key: candidateKey), what) { error in
                guard case LibraryStoreError.corruptedVault = error else {
                    return XCTFail("\(what): expected corruptedVault, got \(error)")
                }
            }
        }
        assertUnreadable(payload, key: SymmetricKey(size: .bits256), "wrong key")
        var flippedBody = payload
        flippedBody[flippedBody.count - 5] ^= 0xFF
        assertUnreadable(flippedBody, "tampered ciphertext")
        var flippedDigest = payload
        flippedDigest[10] ^= 0xFF
        assertUnreadable(flippedDigest, "tampered header")
        assertUnreadable(Data(payload.prefix(payload.count / 2)), "truncated")
        assertUnreadable(Data("not a mirror at all".utf8), "garbage")
        assertUnreadable(Data(), "empty")
        // A library FILE is not accepted as a keychain copy (different format and AAD).
        let libraryFile = try XCTUnwrap(AES.GCM.seal(plaintext, using: key, authenticating: LibraryStore.vaultAAD).combined)
        assertUnreadable(libraryFile, "library file")
    }

    @MainActor
    func testPurgedLibraryFileIsRestoredFromTheKeychainMirror() async throws {
        let secretStore = InMemorySecretStore()
        let first = makeHarness("mirror-restore", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await first.store.bootstrap()
        XCTAssertEqual(first.store.libraryKeychainMirrorStatus, .upToDate)
        XCTAssertNil(first.store.libraryStorageWarning)
        XCTAssertNil(first.store.lastNotice)
        try first.store.upsertSource(XDialSource(
            id: "sub-a",
            name: "机场 A",
            kind: XDialConstants.sourceSubscription,
            url: "https://sub.example/a?token=long-secret-token"
        ))
        try first.store.upsertLine(trojanLine("node-a", sourceID: "sub-a"), secret: "pw-a")
        try first.store.upsertScenario(XDialScenario(id: "main", name: "主场景", finalLineID: "node-a"))
        try first.store.selectScenario("main")
        let savedLibrary = first.store.library
        XCTAssertEqual(first.store.libraryKeychainMirrorStatus, .upToDate)
        let mirrored = try XCTUnwrap(try keychainMirrorPayload(in: secretStore))
        XCTAssertNotEqual(mirrored, try Data(contentsOf: first.vaultURL))
        first.store.prepareForHostExit()

        try purgeCacheDirectory(of: first)

        let second = makeHarness("mirror-restore", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await second.store.bootstrap()
        XCTAssertTrue(second.store.isBootstrapped)
        XCTAssertNil(second.store.bootstrapFailure)
        // Everything is back: not the empty default library a missing file used to produce.
        XCTAssertEqual(second.store.library, savedLibrary)
        XCTAssertEqual(second.store.activeScenarioID, "main")
        XCTAssertEqual(second.store.credentials["line:node-a:secret"], "pw-a")
        XCTAssertEqual(second.store.lastNotice, "配置库文件被系统清理，已从备份恢复")
        XCTAssertEqual(second.store.libraryKeychainMirrorStatus, .upToDate)
        XCTAssertNil(second.store.libraryStorageWarning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.vaultURL.path))

        // The restored file is an ordinary library file: it can be edited, and a store that knows
        // nothing about keychain copies reads it.
        try second.store.upsertLine(trojanLine("node-b"))
        let plainStore = LibraryStore(
            fileURL: second.vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil,
            mirrorsLibraryToKeychain: false
        )
        XCTAssertEqual(try plainStore.load(), second.store.library)
        XCTAssertEqual(plainStore.keychainMirrorStatus, .notApplicable)
        let libraryAfterEdit = second.store.library
        second.store.prepareForHostExit()

        // An ordinary relaunch restores nothing and announces nothing.
        let third = makeHarness("mirror-restore", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await third.store.bootstrap()
        XCTAssertNil(third.store.lastNotice)
        XCTAssertEqual(third.store.library, libraryAfterEdit)
        third.store.prepareForHostExit()

        // Store-level view of the same thing.
        try purgeCacheDirectory(of: third)
        let restoringStore = LibraryStore(
            fileURL: third.vaultURL,
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil,
            mirrorsLibraryToKeychain: true
        )
        let restored = try restoringStore.loadOrInitialize(using: ConfigurableCoreBridge())
        XCTAssertTrue(restored.restoredFromKeychainMirror)
        XCTAssertFalse(restored.createdDefault)
        XCTAssertNil(restored.migrationSummary)
        XCTAssertEqual(restored.library, libraryAfterEdit)
        let reloaded = try restoringStore.loadOrInitialize(using: ConfigurableCoreBridge())
        XCTAssertFalse(reloaded.restoredFromKeychainMirror)

        // A library that predates the keychain copy gets one the first time it is loaded.
        let upgradeSecrets = InMemorySecretStore()
        let before = makeHarness("mirror-upgrade", secretStore: upgradeSecrets)
        await before.store.bootstrap()
        try before.store.upsertLine(trojanLine("old-node"))
        let libraryBeforeUpgrade = before.store.library
        before.store.prepareForHostExit()
        XCTAssertNil(try keychainMirrorPayload(in: upgradeSecrets))
        let upgraded = makeHarness("mirror-upgrade", secretStore: upgradeSecrets, mirrorsLibraryToKeychain: true)
        await upgraded.store.bootstrap()
        XCTAssertEqual(upgraded.store.libraryKeychainMirrorStatus, .upToDate)
        XCTAssertNotNil(try keychainMirrorPayload(in: upgradeSecrets))
        upgraded.store.prepareForHostExit()
        try purgeCacheDirectory(of: upgraded)
        let afterPurge = makeHarness("mirror-upgrade", secretStore: upgradeSecrets, mirrorsLibraryToKeychain: true)
        await afterPurge.store.bootstrap()
        XCTAssertEqual(afterPurge.store.library, libraryBeforeUpgrade)
        afterPurge.store.prepareForHostExit()
    }

    @MainActor
    func testUnreadableKeychainMirrorIsAFailureNotASilentReset() async throws {
        let secretStore = InMemorySecretStore()
        let first = makeHarness("mirror-corrupt", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await first.store.bootstrap()
        try first.store.upsertLine(trojanLine("node-a"), secret: "pw-a")
        first.store.prepareForHostExit()

        var damaged = try XCTUnwrap(try keychainMirrorPayload(in: secretStore))
        damaged[damaged.count - 5] ^= 0xFF
        try secretStore.saveSecretData(
            damaged,
            service: BuildIdentity.libraryMirrorKeychainService,
            account: BuildIdentity.libraryMirrorKeychainAccount,
            accessGroup: nil
        )
        try purgeCacheDirectory(of: first)

        let second = makeHarness("mirror-corrupt", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await second.store.bootstrap()
        XCTAssertFalse(second.store.isBootstrapped)
        let failure = try XCTUnwrap(second.store.bootstrapFailure)
        XCTAssertEqual(failure.kind, .libraryUnreadable)
        XCTAssertTrue(failure.canBackupAndReset)
        XCTAssertTrue(failure.message.contains("钥匙串中的配置库备份"))
        // No empty library was created behind the user's back, and the copy was left as it is.
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.vaultURL.path))
        XCTAssertEqual(try keychainMirrorPayload(in: secretStore), damaged)
        await second.store.retryBootstrap()
        XCTAssertEqual(second.store.bootstrapFailure?.kind, .libraryUnreadable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.vaultURL.path))

        // "Back up and reset": the unreadable copy is set aside as a file, a fresh library is
        // created, and the keychain copy now is that fresh library.
        let backupResult = try await second.store.backupUnreadableLibraryAndReset()
        let backupURL = try XCTUnwrap(backupResult)
        XCTAssertTrue(backupURL.lastPathComponent.contains("keychain-mirror"))
        XCTAssertEqual(try Data(contentsOf: backupURL), damaged)
        XCTAssertTrue(second.store.isBootstrapped)
        XCTAssertNil(second.store.bootstrapFailure)
        XCTAssertTrue(second.store.library.lines.isEmpty)
        XCTAssertEqual(second.store.libraryKeychainMirrorStatus, .upToDate)
        let freshLibrary = second.store.library
        second.store.prepareForHostExit()

        // The bad copy does not come back: after another purge the fresh library is restored.
        try purgeCacheDirectory(of: second)
        let third = makeHarness("mirror-corrupt", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await third.store.bootstrap()
        XCTAssertTrue(third.store.isBootstrapped)
        XCTAssertEqual(third.store.library, freshLibrary)
        XCTAssertEqual(third.store.lastNotice, "配置库文件被系统清理，已从备份恢复")
        third.store.prepareForHostExit()

        // A damaged FILE next to a healthy copy: "back up and reset" still resets. Both the file
        // and the copy it replaces are kept as backups, and the keychain copy follows the reset.
        let fileSecrets = InMemorySecretStore()
        let healthy = makeHarness("mirror-corrupt-file", secretStore: fileSecrets, mirrorsLibraryToKeychain: true)
        await healthy.store.bootstrap()
        try healthy.store.upsertLine(trojanLine("node-a"))
        healthy.store.prepareForHostExit()
        let healthyCopy = try XCTUnwrap(try keychainMirrorPayload(in: fileSecrets))
        let corruptedBytes = Data("corrupted-ciphertext".utf8)
        try corruptedBytes.write(to: healthy.vaultURL)
        let broken = makeHarness("mirror-corrupt-file", secretStore: fileSecrets, mirrorsLibraryToKeychain: true)
        await broken.store.bootstrap()
        XCTAssertEqual(broken.store.bootstrapFailure?.kind, .libraryUnreadable)
        let fileBackupResult = try await broken.store.backupUnreadableLibraryAndReset()
        let fileBackupURL = try XCTUnwrap(fileBackupResult)
        XCTAssertEqual(try Data(contentsOf: fileBackupURL), corruptedBytes)
        let setAside = try FileManager.default.contentsOfDirectory(atPath: broken.vaultURL.deletingLastPathComponent().path)
            .filter { $0.contains("keychain-mirror") }
        XCTAssertEqual(setAside.count, 1)
        XCTAssertEqual(
            try Data(contentsOf: broken.vaultURL.deletingLastPathComponent().appendingPathComponent(setAside[0])),
            healthyCopy
        )
        XCTAssertTrue(broken.store.isBootstrapped)
        XCTAssertTrue(broken.store.library.lines.isEmpty)
        let resetLibrary = broken.store.library
        broken.store.prepareForHostExit()
        try purgeCacheDirectory(of: broken)
        let afterReset = makeHarness("mirror-corrupt-file", secretStore: fileSecrets, mirrorsLibraryToKeychain: true)
        await afterReset.store.bootstrap()
        XCTAssertEqual(afterReset.store.library, resetLibrary)
        afterReset.store.prepareForHostExit()

        // "Skip the legacy migration and start fresh" writes the copy as well, so a later purge
        // restores that library instead of running into the failing migration again.
        let legacySecrets = InMemorySecretStore()
        let legacy = try writeLegacyVault(named: "mirror-skip", withKey: true, into: legacySecrets)
        let bridge = ConfigurableCoreBridge()
        bridge.update { $0.migrateError = "旧库格式无法识别" }
        let migrating = makeHarness(
            "mirror-legacy-skip",
            bridge: bridge,
            secretStore: legacySecrets,
            legacyProfilesURL: legacy.url,
            mirrorsLibraryToKeychain: true
        )
        await migrating.store.bootstrap()
        XCTAssertEqual(migrating.store.bootstrapFailure?.kind, .legacyMigration)
        XCTAssertNil(try keychainMirrorPayload(in: legacySecrets))
        try await migrating.store.skipLegacyMigrationAndStartFresh()
        XCTAssertTrue(migrating.store.isBootstrapped)
        XCTAssertEqual(migrating.store.libraryKeychainMirrorStatus, .upToDate)
        try migrating.store.upsertLine(trojanLine("node-a"))
        let skippedLibrary = migrating.store.library
        migrating.store.prepareForHostExit()
        try purgeCacheDirectory(of: migrating)
        let afterSkip = makeHarness(
            "mirror-legacy-skip",
            bridge: bridge,
            secretStore: legacySecrets,
            legacyProfilesURL: legacy.url,
            mirrorsLibraryToKeychain: true
        )
        await afterSkip.store.bootstrap()
        XCTAssertTrue(afterSkip.store.isBootstrapped)
        XCTAssertEqual(afterSkip.store.library, skippedLibrary)
        afterSkip.store.prepareForHostExit()
    }

    @MainActor
    func testKeychainMirrorWriteFailureNeverFailsASave() async throws {
        let secretStore = FlakySecretStore()
        secretStore.failsLibraryMirrorSaves = true
        let h = makeHarness("mirror-write-fails", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await h.store.bootstrap()
        // Creating the library worked; only its keychain copy did not, and that is visible.
        XCTAssertTrue(h.store.isBootstrapped)
        XCTAssertNil(h.store.bootstrapFailure)
        XCTAssertNotNil(h.store.libraryKeychainMirrorStatus.failureMessage)
        let warning = try XCTUnwrap(h.store.libraryStorageWarning)
        XCTAssertTrue(warning.contains("配置仅保存在可能被系统清理的缓存目录"))

        try h.store.upsertLine(trojanLine("node-a"), secret: "pw-a")
        XCTAssertNil(h.store.lastError)
        XCTAssertTrue(h.store.library.lines.contains { $0.id == "node-a" })
        XCTAssertEqual(try secretStore.storedCredentials()["line:node-a:secret"], "pw-a")
        XCTAssertEqual(try h.libraryStore.load(), h.store.library)
        XCTAssertNil(try keychainMirrorPayload(in: secretStore))
        XCTAssertNotNil(h.store.libraryStorageWarning)

        // The keychain takes the copy again: the next save writes it and the warning clears.
        secretStore.failsLibraryMirrorSaves = false
        try h.store.upsertLine(trojanLine("node-b"))
        XCTAssertEqual(h.store.libraryKeychainMirrorStatus, .upToDate)
        XCTAssertNil(h.store.libraryStorageWarning)
        XCTAssertNotNil(try keychainMirrorPayload(in: secretStore))

        // A failed write leaves the previous copy in place; the next launch brings it up to date
        // without waiting for a save.
        secretStore.failsLibraryMirrorSaves = true
        try h.store.upsertLine(trojanLine("node-c"))
        XCTAssertNotNil(h.store.libraryStorageWarning)
        let libraryWithC = h.store.library
        h.store.prepareForHostExit()
        secretStore.failsLibraryMirrorSaves = false
        let relaunched = makeHarness("mirror-write-fails", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await relaunched.store.bootstrap()
        XCTAssertEqual(relaunched.store.libraryKeychainMirrorStatus, .upToDate)
        XCTAssertNil(relaunched.store.libraryStorageWarning)
        relaunched.store.prepareForHostExit()
        try purgeCacheDirectory(of: relaunched)
        let restored = makeHarness("mirror-write-fails", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await restored.store.bootstrap()
        XCTAssertEqual(restored.store.library, libraryWithC)
        restored.store.prepareForHostExit()

        // A library too large for a keychain item: saved all the same, and the reason is spelled out.
        let tinyLimit = makeHarness(
            "mirror-too-large",
            secretStore: InMemorySecretStore(),
            mirrorsLibraryToKeychain: true,
            maximumKeychainMirrorBytes: 64
        )
        await tinyLimit.store.bootstrap()
        XCTAssertTrue(tinyLimit.store.isBootstrapped)
        XCTAssertTrue(tinyLimit.store.libraryStorageWarning?.contains("过大") == true)
        try tinyLimit.store.upsertLine(trojanLine("node-a"))
        XCTAssertEqual(try tinyLimit.libraryStore.load(), tinyLimit.store.library)
        tinyLimit.store.prepareForHostExit()

        // Stores that keep no copy (macOS, iOS) write nothing to the keychain and report nothing.
        let plainSecrets = InMemorySecretStore()
        let plain = makeHarness("mirror-off", secretStore: plainSecrets)
        await plain.store.bootstrap()
        try plain.store.upsertLine(trojanLine("node-a"))
        XCTAssertEqual(plain.store.libraryKeychainMirrorStatus, .notApplicable)
        XCTAssertNil(plain.store.libraryStorageWarning)
        XCTAssertNil(try keychainMirrorPayload(in: plainSecrets))
        // This is the macOS test target: mirroring is a tvOS default only.
        XCTAssertFalse(LibraryStore.mirrorsLibraryToKeychainByDefault)
        plain.store.prepareForHostExit()
    }

    /// A keychain that cannot be read right now says nothing about whether a copy exists: the
    /// launch fails (and is retried) instead of answering a purge with an empty library.
    @MainActor
    func testUnavailableKeychainDoesNotTurnAPurgeIntoAFreshLibrary() async throws {
        let secretStore = FlakySecretStore()
        let first = makeHarness("mirror-locked", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await first.store.bootstrap()
        try first.store.upsertLine(trojanLine("node-a"))
        let savedLibrary = first.store.library
        first.store.prepareForHostExit()
        try purgeCacheDirectory(of: first)

        secretStore.failsLibraryMirrorLoads = true
        let second = makeHarness("mirror-locked", secretStore: secretStore, mirrorsLibraryToKeychain: true)
        await second.store.bootstrap()
        XCTAssertFalse(second.store.isBootstrapped)
        let failure = try XCTUnwrap(second.store.bootstrapFailure)
        XCTAssertTrue(failure.isPossiblyTransient)
        XCTAssertFalse(failure.canBackupAndReset)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.vaultURL.path))

        secretStore.failsLibraryMirrorLoads = false
        await second.store.handleHostDidBecomeActive()
        XCTAssertTrue(second.store.isBootstrapped)
        XCTAssertEqual(second.store.library, savedLibrary)
        XCTAssertEqual(second.store.lastNotice, "配置库文件被系统清理，已从备份恢复")
        second.store.prepareForHostExit()
    }

    // MARK: R2-6 Command channel endpoint

    func testCommandEndpointNeedsALoopbackPortWhereTheUnixSocketCannotWork() {
        // Port 0 is libbox's "unix socket at <base path>/command.sock".
        XCTAssertTrue(CommandStreamManager.isUsableCommandEndpoint(port: 29100, secret: "s", allowsUnixSocketFallback: false))
        XCTAssertFalse(CommandStreamManager.isUsableCommandEndpoint(port: 0, secret: "s", allowsUnixSocketFallback: false))
        XCTAssertTrue(CommandStreamManager.isUsableCommandEndpoint(port: 0, secret: "s", allowsUnixSocketFallback: true))
        XCTAssertTrue(CommandStreamManager.isUsableCommandEndpoint(port: 29100, secret: "s", allowsUnixSocketFallback: true))
        XCTAssertFalse(CommandStreamManager.isUsableCommandEndpoint(port: 29100, secret: "", allowsUnixSocketFallback: true))
        XCTAssertFalse(CommandStreamManager.isUsableCommandEndpoint(port: -1, secret: "s", allowsUnixSocketFallback: true))
        // macOS (this test target) never falls back; tvOS follows the same rule, only iOS differs.
        XCTAssertFalse(CommandStreamManager.platformAllowsUnixSocketFallback)

        // Why tvOS cannot fall back: its base path sits under Library/Caches of the app group
        // container, which pushes the socket path past what `sockaddr_un` can hold. iOS fits.
        let sunPathCapacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        let container = "/private/var/mobile/Containers/Shared/AppGroup/\(UUID().uuidString)"
        let tvSocketPath = "\(container)/Library/Caches/command.sock"
        let iosSocketPath = "\(container)/command.sock"
        XCTAssertGreaterThanOrEqual(tvSocketPath.utf8.count + 1, sunPathCapacity)
        XCTAssertLessThan(iosSocketPath.utf8.count + 1, sunPathCapacity)
    }

    // MARK: 33-34 Deletion cascade and impact previews

    /// The invariants `core/model` validation enforces on group and scenario references.
    private func assertReferencesAreConsistent(
        _ library: XDialLibrary,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let lineIDs = Set(library.lines.map(\.id))
        let groupIDs = Set(library.groups.map(\.id))
        let ruleSetIDs = Set(library.ruleSets.map(\.id))
        func isKnownTarget(_ id: String) -> Bool {
            id == XDialConstants.lineDirect || id == XDialConstants.lineBlock
                || lineIDs.contains(id) || groupIDs.contains(id)
        }
        for group in library.groups {
            for member in group.members ?? [] {
                XCTAssertTrue(isKnownTarget(member), "线路组 \(group.id) 引用了不存在的成员 \(member)", file: file, line: line)
            }
            let effective = library.effectiveGroupMembers(group)
            if let selected = group.selected, !selected.isEmpty, !effective.isEmpty {
                XCTAssertTrue(effective.contains(selected), "线路组 \(group.id) 的选中项 \(selected) 不在成员中", file: file, line: line)
            }
        }
        for scenario in library.scenarios {
            XCTAssertTrue(isKnownTarget(scenario.finalLineID), "场景 \(scenario.id) 默认出口悬空", file: file, line: line)
            for rule in scenario.rules {
                XCTAssertTrue(isKnownTarget(rule.lineID), "场景 \(scenario.id) 规则出口 \(rule.lineID) 悬空", file: file, line: line)
                XCTAssertTrue(ruleSetIDs.contains(rule.ruleSetID), "场景 \(scenario.id) 规则集 \(rule.ruleSetID) 悬空", file: file, line: line)
            }
        }
        for entry in library.lines {
            if let detour = entry.detourTargetID {
                XCTAssertTrue(isKnownTarget(detour), "线路 \(entry.id) 前置代理 \(detour) 悬空", file: file, line: line)
            }
        }
        for ruleSet in library.ruleSets {
            if let detour = ruleSet.downloadDetour, !detour.isEmpty {
                XCTAssertTrue(isKnownTarget(detour), "规则集 \(ruleSet.id) 下载出口 \(detour) 悬空", file: file, line: line)
            }
        }
    }

    @MainActor
    func testDeletingASourceAlsoDropsNestedReferencesToItsGroups() async throws {
        let h = makeHarness("delete-source")
        await h.store.bootstrap()

        try h.store.upsertSource(XDialSource(id: "src-a", name: "机场 A", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a"))
        try h.store.upsertLine(trojanLine("a1", sourceID: "src-a"), secret: "a1-pw")
        try h.store.upsertLine(trojanLine("a2", sourceID: "src-a"))
        try h.store.upsertLine(trojanLine("mine"), secret: "mine-pw")
        try h.store.upsertGroup(XDialLineGroup(id: "src-a-auto", name: "A 自动", mode: XDialConstants.groupModeURLTest, followSourceID: "src-a"))
        try h.store.upsertGroup(XDialLineGroup(id: "src-a-select", name: "A 手动", mode: XDialConstants.groupModeSelector, followSourceID: "src-a"))
        // Groups of the user's own that NEST the source's groups: the part the old cascade missed.
        try h.store.upsertGroup(XDialLineGroup(
            id: "nested",
            name: "嵌套",
            mode: XDialConstants.groupModeSelector,
            members: ["src-a-auto", "src-a-select", "mine"],
            selected: "src-a-select"
        ))
        try h.store.upsertGroup(XDialLineGroup(
            id: "holder",
            name: "混合",
            mode: XDialConstants.groupModeSelector,
            members: ["a1", "mine"],
            selected: "a1"
        ))
        try h.store.upsertGroup(XDialLineGroup(id: "only-source", name: "只含机场", mode: XDialConstants.groupModeSelector, members: ["src-a-auto"]))
        try h.store.upsertGroup(XDialLineGroup(id: "chain", name: "链式", mode: XDialConstants.groupModeSelector, members: ["only-source"]))
        try h.store.upsertRuleSet(XDialRuleSet(id: "rs-own", name: "自建规则", kind: XDialConstants.ruleSetInline, domainSuffixes: ["example.com"]))
        try h.store.upsertRuleSet(XDialRuleSet(id: "rs-src", name: "机场规则", sourceID: "src-a", kind: XDialConstants.ruleSetInline, domains: ["example.org"]))
        try h.store.upsertRuleSet(XDialRuleSet(
            id: "rs-remote",
            name: "远程规则",
            kind: XDialConstants.ruleSetRemote,
            url: "https://rules.example/set.srs",
            format: "binary",
            downloadDetour: "a1"
        ))
        var jump = trojanLine("jump")
        jump.extra = ["detour": .string("src-a-select")]
        try h.store.upsertLine(jump)
        try h.store.upsertScenario(XDialScenario(
            id: "main",
            name: "主场景",
            rules: [XDialScenarioRule(ruleSetID: "rs-own", lineID: "holder")],
            finalLineID: "nested"
        ))
        try h.store.upsertScenario(XDialScenario(
            id: "side",
            name: "副场景",
            rules: [
                XDialScenarioRule(ruleSetID: "rs-src", lineID: XDialConstants.lineDirect),
                XDialScenarioRule(ruleSetID: "rs-own", lineID: "a2")
            ],
            finalLineID: "chain"
        ))
        try h.store.upsertScenario(XDialScenario(
            id: XDialLibrary.ownedScenarioID(forSourceID: "src-a"),
            name: "机场 A 场景",
            finalLineID: "src-a-select"
        ))
        try h.store.selectScenario("main")
        let libraryBefore = h.store.library

        // The preview tells a host UI everything it needs for the confirmation dialog.
        let impact = h.store.sourceDeletionImpact(sourceID: "src-a")
        XCTAssertTrue(impact.exists)
        XCTAssertEqual(impact.kind, .source)
        XCTAssertEqual(impact.objectName, "机场 A")
        XCTAssertEqual(impact.removedLines.map(\.id), ["a1", "a2"])
        XCTAssertEqual(impact.removedGroups.map(\.id), ["src-a-auto", "src-a-select", "only-source", "chain"])
        XCTAssertEqual(impact.emptiedGroups.map(\.id), ["only-source", "chain"])
        XCTAssertEqual(impact.removedRuleSets.map(\.id), ["rs-src"])
        XCTAssertEqual(impact.removedScenarios.map(\.id), ["src-a-scenario"])
        XCTAssertEqual(impact.affectedScenarios, [
            .init(id: "side", name: "副场景", resetsFinalLineToDirect: true, removedRuleCount: 2)
        ])
        XCTAssertEqual(impact.affectedLines.map(\.id), ["jump"])
        XCTAssertEqual(impact.affectedRuleSets.map(\.id), ["rs-remote"])
        XCTAssertEqual(impact.prunedGroups, [
            .init(id: "nested", name: "嵌套", removedMemberIDs: ["src-a-auto", "src-a-select"], selectionChanges: true, newSelected: "mine"),
            .init(id: "holder", name: "混合", removedMemberIDs: ["a1"], selectionChanges: true, newSelected: "mine")
        ])
        XCTAssertTrue(impact.isBlocked)
        XCTAssertTrue(impact.supportsForce)
        XCTAssertTrue(impact.requiresForce)
        XCTAssertFalse(impact.isIsolated)
        XCTAssertFalse(impact.summaryLines.isEmpty)
        XCTAssertEqual(h.store.library.sourceDeletionImpact(sourceID: "src-a"), impact)

        // A plain delete is rejected with a typed error the UI can act on without reading its text.
        XCTAssertThrowsError(try h.store.deleteSource(id: "src-a")) { error in
            XCTAssertEqual(AppStoreError.blockedDeletionImpact(from: error), impact)
            XCTAssertTrue(AppStoreError.isDeletionRequiringForce(error))
            XCTAssertTrue(error.localizedDescription.contains("用着，先换掉它"), error.localizedDescription)
            XCTAssertEqual(h.store.lastError, error.localizedDescription)
        }
        XCTAssertEqual(h.store.library, libraryBefore)

        // The forced delete leaves no dangling reference anywhere (this used to fail core validation
        // with "引用了不存在的成员" because nested group members were left behind).
        try h.store.deleteSource(id: "src-a", forceCascade: true)
        let library = h.store.library
        assertReferencesAreConsistent(library)
        XCTAssertFalse(library.sources.contains { $0.id == "src-a" })
        XCTAssertEqual(Set(library.lines.map(\.id)), ["mine", "jump"])
        XCTAssertEqual(library.groups.map(\.id), ["nested", "holder"])
        let nested = try XCTUnwrap(library.groups.first { $0.id == "nested" })
        XCTAssertEqual(nested.members, ["mine"])
        XCTAssertEqual(nested.selected, "mine")
        let holder = try XCTUnwrap(library.groups.first { $0.id == "holder" })
        XCTAssertEqual(holder.members, ["mine"])
        XCTAssertEqual(holder.selected, "mine")
        XCTAssertEqual(library.ruleSets.map(\.id), ["rs-own", "rs-remote"])
        XCTAssertNil(library.ruleSets.first { $0.id == "rs-remote" }?.downloadDetour)
        XCTAssertNil(library.lines.first { $0.id == "jump" }?.detourTargetID)
        XCTAssertEqual(library.scenarios.map(\.id).sorted(), ["default", "main", "side"])
        let main = try XCTUnwrap(library.scenarios.first { $0.id == "main" })
        XCTAssertEqual(main.finalLineID, "nested")
        XCTAssertEqual(main.rules.map(\.lineID), ["holder"])
        let side = try XCTUnwrap(library.scenarios.first { $0.id == "side" })
        XCTAssertEqual(side.finalLineID, XDialConstants.lineDirect)
        XCTAssertTrue(side.rules.isEmpty)
        XCTAssertEqual(library.settings.activeScenarioID, "main")
        // Secrets of removed lines go, the others stay.
        XCTAssertNil(h.store.credentials["line:a1:secret"])
        XCTAssertEqual(h.store.credentials["line:mine:secret"], "mine-pw")

        XCTAssertFalse(h.store.sourceDeletionImpact(sourceID: "src-a").exists)
        XCTAssertFalse(h.store.sourceDeletionImpact(sourceID: "src-a").isBlocked)
    }

    @MainActor
    func testPlainSourceDeleteCleansNestedGroupReferencesWithoutForce() async throws {
        let h = makeHarness("delete-source-plain")
        await h.store.bootstrap()
        try h.store.upsertSource(XDialSource(id: "src-b", name: "机场 B", kind: XDialConstants.sourceSubscription, url: "https://sub.example/b"))
        try h.store.upsertLine(trojanLine("b1", sourceID: "src-b"))
        try h.store.upsertLine(trojanLine("mine"))
        try h.store.upsertGroup(XDialLineGroup(id: "src-b-auto", name: "B 自动", mode: XDialConstants.groupModeURLTest, followSourceID: "src-b"))
        try h.store.upsertGroup(XDialLineGroup(
            id: "mix",
            name: "混合",
            mode: XDialConstants.groupModeSelector,
            members: ["src-b-auto", "mine"],
            selected: "src-b-auto"
        ))
        try h.store.upsertScenario(XDialScenario(id: "main", name: "主场景", finalLineID: "mix"))

        // Nothing that survives points at what goes away except group memberships, which are simply
        // dropped: no force needed, and nothing of the user's own is removed.
        let impact = h.store.sourceDeletionImpact(sourceID: "src-b")
        XCTAssertFalse(impact.isBlocked)
        XCTAssertFalse(impact.requiresForce)
        XCTAssertTrue(impact.emptiedGroups.isEmpty)
        XCTAssertTrue(impact.affectedScenarios.isEmpty)
        XCTAssertEqual(impact.prunedGroups.map(\.id), ["mix"])

        try h.store.deleteSource(id: "src-b")
        assertReferencesAreConsistent(h.store.library)
        let mix = try XCTUnwrap(h.store.library.groups.first { $0.id == "mix" })
        XCTAssertEqual(mix.members, ["mine"])
        XCTAssertEqual(mix.selected, "mine")
        XCTAssertEqual(h.store.library.scenarios.first { $0.id == "main" }?.finalLineID, "mix")
    }

    @MainActor
    func testLineGroupAndRuleSetDeletionImpactsAndTypedRejections() async throws {
        let h = makeHarness("delete-impacts")
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("x"))
        try h.store.upsertLine(trojanLine("y"))
        try h.store.upsertLine(trojanLine("solo"))
        try h.store.upsertLine(trojanLine("loose"))
        try h.store.upsertGroup(XDialLineGroup(id: "pair", name: "一对", mode: XDialConstants.groupModeSelector, members: ["x", "y"], selected: "x"))
        try h.store.upsertGroup(XDialLineGroup(id: "single", name: "独苗", mode: XDialConstants.groupModeSelector, members: ["solo"], selected: "solo"))
        try h.store.upsertGroup(XDialLineGroup(id: "outer", name: "外层", mode: XDialConstants.groupModeSelector, members: ["single", "pair"], selected: "single"))
        try h.store.upsertGroup(XDialLineGroup(id: "spare", name: "闲置", mode: XDialConstants.groupModeSelector, members: ["solo"]))
        try h.store.upsertRuleSet(XDialRuleSet(id: "rs-1", name: "规则一", kind: XDialConstants.ruleSetInline, domainSuffixes: ["example.com"]))
        try h.store.upsertRuleSet(XDialRuleSet(id: "rs-free", name: "没人用", kind: XDialConstants.ruleSetInline, domainSuffixes: ["example.net"]))
        try h.store.upsertScenario(XDialScenario(
            id: "main",
            name: "主场景",
            rules: [
                XDialScenarioRule(ruleSetID: "rs-1", lineID: "single"),
                XDialScenarioRule(ruleSetID: "rs-1", lineID: XDialConstants.lineDirect)
            ],
            finalLineID: "pair"
        ))

        // Line: a membership is dropped and the selection falls back to the next usable member.
        let xImpact = h.store.lineDeletionImpact(lineID: "x")
        XCTAssertFalse(xImpact.isBlocked)
        XCTAssertFalse(xImpact.supportsForce)
        XCTAssertEqual(xImpact.prunedGroups, [
            .init(id: "pair", name: "一对", removedMemberIDs: ["x"], selectionChanges: true, newSelected: "y")
        ])
        try h.store.deleteLine(id: "x")
        XCTAssertEqual(h.store.library.groups.first { $0.id == "pair" }?.members, ["y"])
        XCTAssertEqual(h.store.library.groups.first { $0.id == "pair" }?.selected, "y")
        assertReferencesAreConsistent(h.store.library)

        // Line: removing the last usable member of a group a scenario uses is refused, and there is
        // no forced variant to offer.
        let soloImpact = h.store.lineDeletionImpact(lineID: "solo")
        XCTAssertTrue(soloImpact.isBlocked)
        XCTAssertFalse(soloImpact.requiresForce)
        XCTAssertEqual(soloImpact.unusableGroups.map(\.id), ["single"])
        XCTAssertThrowsError(try h.store.deleteLine(id: "solo")) { error in
            XCTAssertEqual(AppStoreError.blockedDeletionImpact(from: error), soloImpact)
            XCTAssertFalse(AppStoreError.isDeletionRequiringForce(error))
            XCTAssertTrue(error.localizedDescription.hasSuffix("就没有可用成员了"), error.localizedDescription)
        }
        XCTAssertTrue(h.store.library.lines.contains { $0.id == "solo" })

        // Line: an unreferenced one is an isolated delete.
        let looseImpact = h.store.lineDeletionImpact(lineID: "loose")
        XCTAssertFalse(looseImpact.isBlocked)
        XCTAssertTrue(looseImpact.isIsolated)
        XCTAssertTrue(looseImpact.summaryLines.isEmpty)
        XCTAssertFalse(h.store.lineDeletionImpact(lineID: "nope").exists)

        // Group: referenced by a scenario rule and nested in another group.
        let singleImpact = h.store.groupDeletionImpact(groupID: "single")
        XCTAssertTrue(singleImpact.isBlocked)
        XCTAssertFalse(singleImpact.requiresForce)
        XCTAssertEqual(singleImpact.affectedScenarios, [
            .init(id: "main", name: "主场景", resetsFinalLineToDirect: false, removedRuleCount: 1)
        ])
        XCTAssertEqual(singleImpact.prunedGroups.map(\.id), ["outer"])
        XCTAssertTrue(singleImpact.blockedMessage?.contains("「外层」") == true, singleImpact.blockedMessage ?? "")
        XCTAssertThrowsError(try h.store.deleteGroup(id: "single")) { error in
            XCTAssertEqual(AppStoreError.blockedDeletionImpact(from: error), singleImpact)
            XCTAssertFalse(AppStoreError.isDeletionRequiringForce(error))
        }
        XCTAssertFalse(h.store.groupDeletionImpact(groupID: "spare").isBlocked)
        try h.store.deleteGroup(id: "spare")
        XCTAssertFalse(h.store.library.groups.contains { $0.id == "spare" })

        // Rule set: referenced rules can be removed with it by forcing.
        let ruleSetImpact = h.store.ruleSetDeletionImpact(ruleSetID: "rs-1")
        XCTAssertTrue(ruleSetImpact.isBlocked)
        XCTAssertTrue(ruleSetImpact.requiresForce)
        XCTAssertEqual(ruleSetImpact.affectedScenarios, [
            .init(id: "main", name: "主场景", resetsFinalLineToDirect: false, removedRuleCount: 2)
        ])
        XCTAssertThrowsError(try h.store.deleteRuleSet(id: "rs-1")) { error in
            XCTAssertTrue(AppStoreError.isDeletionRequiringForce(error))
        }
        XCTAssertFalse(h.store.ruleSetDeletionImpact(ruleSetID: "rs-free").isBlocked)
        try h.store.deleteRuleSet(id: "rs-free")
        try h.store.deleteRuleSet(id: "rs-1", removeReferencingRules: true)
        XCTAssertTrue(h.store.library.ruleSets.isEmpty)
        XCTAssertEqual(h.store.library.scenarios.first { $0.id == "main" }?.rules.count, 0)
        assertReferencesAreConsistent(h.store.library)

        // Errors that are not a rejected delete are told apart.
        XCTAssertNil(AppStoreError.blockedDeletionImpact(from: CoreBridgeError.coreFailure("x")))
        XCTAssertFalse(AppStoreError.isDeletionRequiringForce(AppStoreError.connectCancelledByDisconnect))
    }
}

// MARK: - Round 8: a session start the system refuses

extension XDialSharedFixPackTests {
    /// The real backend keeps the system's refusal (`requestSessionStart`) and forgets it when the
    /// next start begins.
    @MainActor
    func testRound8TheBackendKeepsARefusedStartsErrorUntilTheNextStart() throws {
        let backend = NetworkExtensionTunnelBackend()
        var phases: [TunnelConnectionPhase] = []
        backend.onPhaseChanged = { phases.append($0) }
        let refusal = NSError(domain: NEVPNErrorDomain, code: NEVPNError.Code.configurationInvalid.rawValue,
                              userInfo: [NSLocalizedDescriptionKey: "VPN 配置无效"])
        XCTAssertThrowsError(try backend.requestSessionStart { throw refusal }) { error in
            guard case TunnelControllerError.startFailed(let text)? = error as? TunnelControllerError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(text, "VPN 配置无效")
        }
        XCTAssertTrue(backend.lastDisconnectError === refusal)
        XCTAssertEqual(phases, [.failed("VPN 配置无效")])
        XCTAssertEqual(NetworkRecoveryCoordinator.isTerminalSystemError(try XCTUnwrap(backend.lastDisconnectError)), true)

        _ = backend.beginStartAttempt()
        XCTAssertNil(backend.lastDisconnectError, "下一次启动开始时忘掉上一次的错误")
        // A start the system accepts leaves nothing behind.
        XCTAssertNoThrow(try backend.requestSessionStart {})
        XCTAssertNil(backend.lastDisconnectError)
    }

    /// An automatic reconnection whose session start the system refuses as "configuration invalid"
    /// (in the app's language: words no keyword matches) stops by the error's code, not after all
    /// retries.
    @MainActor
    func testRound8AReconnectTheSystemRefusesAsInvalidStopsAtOnce() async throws {
        let h = makeHarness("round8-refused-start", backend: .gated, retryDelays: [0.01, 0.01, 0.01])
        let gated = try XCTUnwrap(h.gated)
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("node-a"))
        try h.store.upsertScenario(XDialScenario(id: "pro", name: "Pro", finalLineID: "node-a"))
        try await h.store.connect(scenarioID: "pro")
        XCTAssertEqual(gated.startCount, 1)

        let refusal = NSError(domain: NEVPNErrorDomain, code: NEVPNError.Code.configurationInvalid.rawValue,
                              userInfo: [NSLocalizedDescriptionKey: "VPN 配置无效"])
        // By its words alone it would be retried (control).
        XCTAssertEqual(NetworkRecoveryCoordinator.classifyFailure("启动隧道失败：VPN 配置无效"), .transient("启动隧道失败：VPN 配置无效"))
        gated.refuseNextSessionStartWith = refusal
        gated.simulateUnexpectedDrop()
        _ = await pollUntil { h.coordinator.isParked && !h.store.isConnectInFlight }
        XCTAssertEqual(gated.startCount, 2)
        XCTAssertEqual(h.coordinator.parkedTerminalReason, "启动隧道失败：VPN 配置无效")
        // Bounded wait that ends early if another retry does get through.
        _ = await pollUntil(maxTicks: 30) { gated.startCount > 2 || h.store.isConnectInFlight }
        XCTAssertEqual(gated.startCount, 2, "不再自动重试")
        h.store.prepareForHostExit()
    }

    /// The error of a refused start does not explain the failure of the next one.
    @MainActor
    func testRound8ARefusedStartsErrorIsNotTakenForTheNextFailure() async throws {
        let h = makeHarness("round8-stale-refusal", backend: .gated, retryDelays: [0.01, 0.01, 0.01])
        let gated = try XCTUnwrap(h.gated)
        await h.store.bootstrap()
        try h.store.upsertLine(trojanLine("node-a"))
        try h.store.upsertScenario(XDialScenario(id: "pro", name: "Pro", finalLineID: "node-a"))
        try await h.store.connect(scenarioID: "pro")

        // Retry 1: refused with a passing error (retried); retry 2: the core refuses the
        // configuration (terminal by its words).
        gated.refuseNextSessionStartWith = NSError(domain: NEVPNErrorDomain, code: NEVPNError.Code.connectionFailed.rawValue,
                                                   userInfo: [NSLocalizedDescriptionKey: "VPN 连接失败"])
        gated.failNextStartError = TunnelControllerError.startFailed("生成的 sing-box 配置校验未通过: x")
        gated.simulateUnexpectedDrop()
        _ = await pollUntil { h.coordinator.isParked && !h.store.isConnectInFlight }
        XCTAssertEqual(gated.startCount, 3)
        XCTAssertNil(gated.lastDisconnectError, "第三次启动开始时已忘掉第二次的系统错误")
        XCTAssertEqual(h.coordinator.parkedTerminalReason.map { $0.contains("校验") }, true,
                       String(describing: h.coordinator.parkedTerminalReason))
        h.store.prepareForHostExit()
    }
}

// MARK: - Round 10: one subscription warning report per source

extension XDialSharedFixPackTests {
    /// Two sources updating by themselves: one's once-only warning is not pushed out by the other's
    /// update, and a manual refresh or import of another source does not clear it either.
    @MainActor
    func testSubscriptionWarningsAreKeptPerSourceAcrossAutomaticUpdates() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = TestClock(start)
        let h = makeHarness("warnings-per-source", urlSession: StubURLProtocol.makeSession(), clock: clock)
        await h.store.bootstrap()
        h.store.subscriptionAutoUpdateMinimumDelay = 3600

        let urlA = "https://sub.example/r10-a-\(UUID().uuidString)"
        let urlB = "https://sub.example/r10-b-\(UUID().uuidString)"
        try h.store.upsertSource(XDialSource(id: "sub-a", name: "机场 A", kind: XDialConstants.sourceSubscription, url: urlA,
                                             updatedAt: Int64(start.timeIntervalSince1970), autoUpdateIntervalMinutes: 60))
        try h.store.upsertSource(XDialSource(id: "sub-b", name: "机场 B", kind: XDialConstants.sourceSubscription, url: urlB,
                                             updatedAt: Int64(start.timeIntervalSince1970) + 1800, autoUpdateIntervalMinutes: 60))
        StubURLProtocol.setResponse(urlA, status: 200, body: "a")
        StubURLProtocol.setResponse(urlB, status: 200, body: "b")

        // A updates by itself and says something only this once.
        clock.advance(by: 3601)
        h.bridge.update { $0.refreshWarnings = ["场景「家」原兜底出口已不可用，已回退为直连"] }
        let first = await h.store.runDueSubscriptionAutoUpdates()
        XCTAssertEqual(first, ["sub-a"])
        // Half an hour later B updates by itself, with a warning of its own.
        clock.advance(by: 1800)
        h.bridge.update { $0.refreshWarnings = ["节点「x」的传输方式不受支持，已跳过"] }
        let second = await h.store.runDueSubscriptionAutoUpdates()
        XCTAssertEqual(second, ["sub-b"])
        XCTAssertEqual(h.store.subscriptionWarningReports.map(\.sourceID), ["sub-b", "sub-a"])
        XCTAssertEqual(h.store.subscriptionWarningReports.last?.warnings, ["场景「家」原兜底出口已不可用，已回退为直连"])
        XCTAssertEqual(h.store.lastSubscriptionWarningReport?.sourceName, "机场 B")
        XCTAssertEqual(h.store.lastSubscriptionWarningReport?.operation, .autoUpdated)

        // A manual refresh of B without warnings clears B's only; so does an import of a new source.
        h.bridge.update { $0.refreshWarnings = [] }
        _ = try await h.store.refreshSubscription(sourceID: "sub-b", content: Data("b".utf8))
        XCTAssertEqual(h.store.subscriptionWarningReports.map(\.sourceID), ["sub-a"])
        h.bridge.update {
            $0.importedLineCount = 1
            $0.importWarnings = []
        }
        _ = try h.store.importSubscription(content: Data("nodes".utf8), sourceName: "文本节点")
        XCTAssertEqual(h.store.lastSubscriptionWarningReport?.sourceID, "sub-a")

        // The banner's "关闭" dismisses the report it shows.
        h.store.clearSubscriptionWarningReport()
        XCTAssertNil(h.store.lastSubscriptionWarningReport)
        h.store.prepareForHostExit()
    }
}
