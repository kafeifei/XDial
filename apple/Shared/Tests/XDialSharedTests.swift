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
        _ = (credentials, workingDir, includeLocalPort)
        let name = library.scenarios.first(where: { $0.id == scenarioID })?.name ?? scenarioID
        return CompiledScenarioPayload(
            scenarioID: scenarioID,
            scenarioName: name,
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
