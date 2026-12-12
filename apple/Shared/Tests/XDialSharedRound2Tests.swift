import Foundation
import NetworkExtension
import Security
import XCTest

/// Second round of shared-layer fixes: readable core errors, unreadable credentials, orphaned
/// secrets, auto-update timestamps, withdrawn start snapshots, attempt ownership of start / stop,
/// and the shared helpers the host UIs use (default ports, exit availability, display names).
final class XDialSharedRound2Tests: XCTestCase {
    private var tempDirectory: URL!
    private var defaultsSuiteNames: [String] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-round2-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        for suiteName in defaultsSuiteNames {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        defaultsSuiteNames.removeAll()
        super.tearDown()
    }

    /// A store on the real core bridge and a simulated tunnel; network requests always fail.
    @MainActor
    private func makeStore(
        _ name: String,
        secretStore: InMemorySecretStore = InMemorySecretStore(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> AppStore {
        let suiteName = "xdial-round2-\(UUID().uuidString)"
        defaultsSuiteNames.append(suiteName)
        let libraryStore = LibraryStore(
            fileURL: tempDirectory.appendingPathComponent("\(name)/library.enc"),
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil,
            mirrorsLibraryToKeychain: false
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineURLProtocol.self]
        return AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: LibboxCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend()),
            recoveryCoordinator: NetworkRecoveryCoordinator(
                userDefaults: UserDefaults(suiteName: suiteName)!,
                retryDelays: [0.01],
                pathDebounceInterval: 0,
                wakeSettleDelay: 0
            ),
            urlSession: URLSession(configuration: configuration),
            now: now
        )
    }

    private func trojan(_ id: String, _ name: String, ref: String) -> XDialLine {
        XDialLine(
            id: id,
            name: name,
            type: XDialConstants.lineTypeTrojan,
            server: "\(id).example.com",
            serverPort: 443,
            credentialRef: ref
        )
    }

    // MARK: Item 9 — core errors in the user's words

    func testCoreErrorsAreNamedByWhatTheUserKnows() {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [
            trojan("hk-01-a8f3", "香港 01", ref: "hk:pw"),
            trojan("jp-02-b9c4", "日本 02", ref: "jp:pw")
        ]
        library.ruleSets = [XDialRuleSet(id: "rs-ads", name: "广告", kind: XDialConstants.ruleSetInline, domainSuffixes: ["ads.example"])]
        library.scenarios.append(XDialScenario(
            id: "work",
            name: "办公",
            rules: [
                XDialScenarioRule(ruleSetID: "rs-ads", lineID: XDialConstants.lineBlock),
                XDialScenarioRule(ruleSetID: "rs-ads", lineID: "hk-01-a8f3")
            ],
            finalLineID: "jp-02-b9c4"
        ))

        // One issue, addressed by position, with a quoted ID.
        let single = CoreErrorHumanizer.humanize(
            "scenarios[1].final_line_id: 兜底出口线路 \"jp-02-b9c4\" 已停用",
            library: library
        )
        XCTAssertEqual(single, "场景「办公」的兜底出口：兜底出口线路「日本 02」已停用")

        // Several issues joined by "; ", nested positions, and an index that is not in the library.
        let several = CoreErrorHumanizer.humanize(
            "lines[1].server_port: 端口不能为空; scenarios[1].rules[1].line_id: 出口 \"hk-01-a8f3\" 已停用; lines[9].name: 名称不能为空",
            library: library
        )
        XCTAssertEqual(several, """
        配置有 3 个问题：
        • 线路「日本 02」的端口：端口不能为空
        • 场景「办公」的第 2 条规则的出口：出口「香港 01」已停用
        • 第 10 条线路的名称：名称不能为空
        """)

        // Several lines are handled one by one; the ID of something deleted is left out (round 4:
        // it has no name, and the ID means nothing to the user).
        let multiline = CoreErrorHumanizer.humanize(
            "lines[0].server: 服务器不能为空\nscenarios[1].rules[0].rule_set_id: 规则集 \"rs-missing\" 不存在",
            library: library
        )
        XCTAssertEqual(multiline, """
        配置有 2 个问题：
        • 线路「香港 01」的服务器地址：服务器不能为空
        • 场景「办公」的第 1 条规则的规则集：规则集不存在
        """)
        // Quoted values that are not about a missing object stay.
        XCTAssertEqual(
            CoreErrorHumanizer.humanize("rule_sets[0].ip_cidrs[0]: 无效的 CIDR 或 IP \"10.0.0.0/33\"", library: library)?
                .contains("\"10.0.0.0/33\""),
            true
        )

        // Nothing to improve: left alone.
        XCTAssertNil(CoreErrorHumanizer.humanize("sing-box 启动失败：端口被占用", library: library))

        // The bridge error keeps the core's own text for logs.
        let raw = "scenarios[1].final_line_id: 兜底出口线路 \"jp-02-b9c4\" 已停用"
        let error = CoreBridgeError.describing(raw, library: library)
        XCTAssertEqual(error.errorDescription, single)
        XCTAssertEqual(error.rawCoreMessage, raw)
        XCTAssertEqual(CoreBridgeError.describing("别的错误", library: library).errorDescription, "别的错误")
    }

    // MARK: Item 1 — the helpers host editors share

    func testDefaultPortsFollowTheTypeOnlyWhileUntouched() {
        XCTAssertEqual(XDialEditorValidation.defaultPort(forLineType: XDialConstants.lineTypeSSH), 22)
        XCTAssertEqual(XDialEditorValidation.defaultPort(forLineType: XDialConstants.lineTypeSOCKS), 1080)
        for type in [
            XDialConstants.lineTypeVLESS, XDialConstants.lineTypeTrojan, XDialConstants.lineTypeHysteria2,
            XDialConstants.lineTypeTUIC, XDialConstants.lineTypeAnyTLS
        ] {
            XCTAssertEqual(XDialEditorValidation.defaultPort(forLineType: type), 443, type)
        }
        for type in [
            XDialConstants.lineTypeShadowsocks, XDialConstants.lineTypeVMess, XDialConstants.lineTypeHTTP,
            XDialConstants.lineTypeOpenConnect, XDialConstants.lineTypeTailscale, XDialConstants.lineTypeWireGuard
        ] {
            XCTAssertNil(XDialEditorValidation.defaultPort(forLineType: type), type)
            XCTAssertEqual(XDialEditorValidation.defaultPortText(forLineType: type), "", type)
        }
        // The pre-fill follows a type change; what the user typed does not.
        XCTAssertEqual(XDialEditorValidation.portTextAfterTypeChange("443", from: "trojan", to: "ssh"), "22")
        XCTAssertEqual(XDialEditorValidation.portTextAfterTypeChange("", from: "shadowsocks", to: "socks"), "1080")
        XCTAssertEqual(XDialEditorValidation.portTextAfterTypeChange("8443", from: "trojan", to: "ssh"), "8443")
        XCTAssertEqual(XDialEditorValidation.portTextAfterTypeChange("22", from: "ssh", to: "vmess"), "")
        // A pre-fill is not a fallback: an empty port is still a problem.
        var line = trojan("t", "T", ref: "t:pw")
        line.serverPort = nil
        let problems = XDialEditorValidation.lineProblems(line, credentials: ["t:pw": "pw"], in: .defaultLibrary())
        XCTAssertTrue(problems.contains { $0.field == .port })
    }

    func testExitAvailabilityIsOneJudgementForEveryPicker() {
        var library = XDialLibrary.defaultLibrary()
        var off = trojan("off", "停用的", ref: "off:pw")
        off.enabled = false
        library.lines = [trojan("on", "可用的", ref: "on:pw"), off]
        library.groups = [
            XDialLineGroup(id: "g-ok", name: "有成员", members: ["off", "on"]),
            XDialLineGroup(id: "g-direct", name: "只有直连", members: [XDialConstants.lineDirect]),
            XDialLineGroup(id: "g-dead", name: "全停用", members: ["off", XDialConstants.lineBlock, "gone"]),
            XDialLineGroup(id: "g-nest-dead", name: "嵌套全停用", members: ["g-dead"]),
            XDialLineGroup(id: "g-nest-ok", name: "嵌套可用", members: ["g-dead", "g-ok"]),
            XDialLineGroup(id: "g-loop-a", name: "环 A", members: ["g-loop-b"]),
            XDialLineGroup(id: "g-loop-b", name: "环 B", members: ["g-loop-a"])
        ]
        XCTAssertTrue(library.exitAvailability(forTargetID: XDialConstants.lineDirect).isAvailable)
        XCTAssertTrue(library.exitAvailability(forTargetID: XDialConstants.lineBlock).isAvailable)
        XCTAssertTrue(library.exitAvailability(forTargetID: "on").isAvailable)
        XCTAssertEqual(library.exitAvailability(forTargetID: "off"), .unavailable(reason: "已停用"))
        XCTAssertEqual(library.exitAvailability(forTargetID: "gone").reason, "已不存在")
        XCTAssertTrue(library.groupHasUsableMember("g-ok"))
        XCTAssertTrue(library.groupHasUsableMember("g-direct"))
        XCTAssertFalse(library.groupHasUsableMember("g-dead"))
        XCTAssertFalse(library.groupHasUsableMember("g-nest-dead"))
        XCTAssertTrue(library.groupHasUsableMember("g-nest-ok"))
        XCTAssertFalse(library.groupHasUsableMember("g-loop-a"))
        XCTAssertEqual(library.exitAvailability(forTargetID: "g-dead"), .unavailable(reason: "没有可用成员"))
        XCTAssertNil(library.exitAvailability(forTargetID: "g-nest-ok").reason)
    }

    func testDisplayNamesForRawValues() {
        XCTAssertEqual(XDialConstants.tailscaleBackendStateDisplayName("Running"), "已连接")
        XCTAssertEqual(XDialConstants.tailscaleBackendStateDisplayName("NeedsLogin"), "需要登录")
        XCTAssertEqual(XDialConstants.tailscaleBackendStateDisplayName("NeedsMachineAuth"), "等待管理员批准此设备")
        XCTAssertEqual(XDialConstants.tailscaleBackendStateDisplayName("Stopped"), "已停止")
        XCTAssertEqual(XDialConstants.tailscaleBackendStateDisplayName("Starting"), "正在连接")
        XCTAssertEqual(XDialConstants.tailscaleBackendStateDisplayName("NoState"), "正在初始化")
        XCTAssertEqual(XDialConstants.tailscaleBackendStateDisplayName("SomethingNew"), "SomethingNew")
        XCTAssertTrue(XDialConstants.tailscaleBackendNeedsUser("NeedsMachineAuth"))
        XCTAssertFalse(XDialConstants.tailscaleBackendNeedsUser("Starting"))
        XCTAssertEqual(XDialConstants.lineTypeDisplayName(XDialConstants.lineTypeSOCKS), "SOCKS5")
        XCTAssertEqual(XDialConstants.groupModeDisplayName(XDialConstants.groupModeURLTest), "自动测速")
        XCTAssertEqual(XDialConstants.sourceKindDisplayName(XDialConstants.sourceSubscription, hasURL: false), "订阅（未填链接）")
        XCTAssertEqual(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetRemote), "远程")
    }

    // MARK: Items 4, 8 — decoding and counts

    func testNullableGoFieldsAndMigrationCountsDecode() throws {
        let wireGuardJSON = """
        {"id": "wg", "name": "WG", "type": "wireguard",
         "wireguard": {"local_address": null, "private_key_ref": "", "peers": null}}
        """
        let line = try JSONDecoder().decode(XDialLine.self, from: Data(wireGuardJSON.utf8))
        XCTAssertEqual(line.wireguard?.localAddress, [])
        XCTAssertEqual(line.wireguard?.peers, [])
        let problems = XDialEditorValidation.lineProblems(line, credentials: [:], in: .defaultLibrary())
        XCTAssertTrue(problems.contains { $0.field == .wireGuardLocalAddress })
        XCTAssertTrue(problems.contains { $0.field == .wireGuardPeer })

        let migrationJSON = """
        {"library": {"scenarios": []}, "credentials": {},
         "report": {"sources": 4, "lines": 288, "groups": 12, "rule_sets": 132, "scenarios": 10, "secrets": 300,
                    "skipped": [{"name": "旧线路", "reason": "引擎不支持"}]}}
        """
        let summary = try JSONDecoder().decode(MigrationSummary.self, from: Data(migrationJSON.utf8))
        XCTAssertEqual(summary.importedSources, 4)
        XCTAssertEqual(summary.importedProfiles, 4)
        XCTAssertEqual(summary.importedGroups, 12)
        XCTAssertEqual(summary.importedSecrets, 300)
        XCTAssertEqual(summary.warnings, ["旧线路：引擎不支持"])
        XCTAssertEqual(summary.migrationNotice, "已从旧版配置库迁移 4 个来源、288 条线路")
        XCTAssertTrue(summary.migrationNotice.hasPrefix(MigrationSummary.migrationNoticePrefix))
        XCTAssertEqual(summary.countsDescription, "4 个来源、288 条线路、12 个线路组、132 个规则集、10 个场景")

        // A report persisted before groups and secrets were counted still reads.
        let oldRecord = try JSONDecoder().decode(
            MigrationReportRecord.self,
            from: Data(#"{"imported_profiles": 2, "imported_lines": 5, "imported_rule_sets": 1, "imported_scenarios": 1, "warnings": [], "migrated_at": 1700000000}"#.utf8)
        )
        XCTAssertEqual(oldRecord.importedGroups, 0)
        XCTAssertEqual(oldRecord.importedSecrets, 0)
        XCTAssertEqual(oldRecord.importedProfiles, 2)
    }

    func testRuleCountSummaryStatesEnabledAndDisabledApart() {
        func scenario(enabled: Int, disabled: Int) -> XDialScenario {
            let rules = (0..<enabled).map { XDialScenarioRule(ruleSetID: "rs\($0)", lineID: "direct") }
                + (0..<disabled).map { XDialScenarioRule(ruleSetID: "off\($0)", lineID: "direct", enabled: false) }
            return XDialScenario(id: "s", name: "S", rules: rules)
        }
        XCTAssertEqual(scenario(enabled: 0, disabled: 0).ruleCountSummary, "没有规则")
        XCTAssertEqual(scenario(enabled: 3, disabled: 0).ruleCountSummary, "3 条规则")
        XCTAssertEqual(scenario(enabled: 3, disabled: 2).ruleCountSummary, "3 条规则（另 2 条停用）")
        XCTAssertEqual(scenario(enabled: 0, disabled: 2).ruleCountSummary, "没有生效的规则（2 条停用）")
    }

    // MARK: Item 6 — refused VPN permission

    func testRefusedVPNPermissionIsExplainedAndNotRetried() {
        let refusal = NSError(
            domain: NEVPNErrorDomain,
            code: NEVPNError.Code.configurationReadWriteFailed.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "permission denied"]
        )
        let mapped = TunnelControllerError.mappingPreferencesSaveError(refusal)
        guard case TunnelControllerError.vpnPermissionDenied = mapped else {
            return XCTFail("拒绝授权没有被识别：\(mapped)")
        }
        XCTAssertEqual(mapped.localizedDescription, TunnelControllerError.vpnPermissionDeniedMessage)
        guard case .terminal = NetworkRecoveryCoordinator.classifyFailure(mapped.localizedDescription) else {
            return XCTFail("拒绝授权不能被自动重试")
        }
        // Other preference failures pass through untouched.
        let other = NSError(domain: NEVPNErrorDomain, code: NEVPNError.Code.configurationStale.rawValue)
        XCTAssertTrue((TunnelControllerError.mappingPreferencesSaveError(other) as NSError) === other)
    }

    // MARK: Item 16 — attempt ownership of "starting" / "stopping"

    func testAttemptLedgerHandsStoppingOverToANewStart() {
        var ledger = TunnelAttemptLedger()
        let stop = ledger.beginStop()
        ledger.markStopIssued(stop)
        XCTAssertTrue(ledger.isStopping)

        // The user connects again before the stop settled.
        let start = ledger.beginStart()
        XCTAssertFalse(ledger.isStopping, "新的连接接手后不能再算“正在停止”")
        XCTAssertTrue(ledger.isStarting)
        XCTAssertFalse(ledger.isCurrent(stop))
        // The superseded stop finishing late changes nothing.
        ledger.finishStop(stop)
        XCTAssertTrue(ledger.isStarting)
        ledger.finishStart(start)
        XCTAssertFalse(ledger.isStarting)
        XCTAssertFalse(ledger.isStopping)

        // A stop that never reached a live session never counts as stopping.
        let idleStop = ledger.beginStop()
        XCTAssertFalse(ledger.isStopping)
        ledger.finishStop(idleStop)

        // The expectation of a self-issued stop ends when its `.disconnected` lands, or expires.
        ledger.expectInternalStop(now: 100)
        XCTAssertTrue(ledger.isInternalStopPending(now: 101))
        ledger.internalStopDidLand()
        XCTAssertFalse(ledger.isInternalStopPending(now: 102))
        ledger.expectInternalStop(now: 200)
        XCTAssertFalse(ledger.isInternalStopPending(now: 200 + TunnelAttemptLedger.internalStopGraceSeconds + 1))
    }

    // MARK: Item 24 — withdrawn start snapshots

    func testWithdrawnStartSnapshotsAreRefusedUntilANewerOneIsWritten() throws {
        let shared = TunnelStartEnvelope(scenarioID: "s", singBoxJSON: "{\"shared\":1}", updatedAt: 1_000)
        let local = TunnelStartEnvelope(scenarioID: "s", singBoxJSON: "{\"local\":1}", updatedAt: 2_000)
        XCTAssertEqual(
            TunnelEnvelopeStore.resolveColdStartSnapshot(local: local, shared: shared, withdrawal: nil),
            .envelope(local)
        )
        let withdrawal = TunnelStartSnapshotWithdrawal(reason: "规则集「广告」地址无效", withdrawnAt: 3_000)
        XCTAssertEqual(
            TunnelEnvelopeStore.resolveColdStartSnapshot(local: local, shared: shared, withdrawal: withdrawal),
            .withdrawn(withdrawal)
        )
        XCTAssertTrue(withdrawal.startErrorMessage.contains("规则集「广告」地址无效"))
        let newer = TunnelStartEnvelope(scenarioID: "s", singBoxJSON: "{\"new\":1}", updatedAt: 4_000)
        XCTAssertEqual(
            TunnelEnvelopeStore.resolveColdStartSnapshot(local: local, shared: newer, withdrawal: withdrawal),
            .envelope(newer)
        )
        XCTAssertEqual(TunnelEnvelopeStore.resolveColdStartSnapshot(local: nil, shared: nil, withdrawal: nil), .unavailable)

        // On disk: the marker sits next to the shared envelope, the extension's own copies go.
        let sharedURL = tempDirectory.appendingPathComponent("group/tunnel-envelope.enc")
        let workingDirectory = tempDirectory.appendingPathComponent("extension", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        try Data("sealed".utf8).write(to: sharedURL)
        // The extension's sealed copy of the last configuration it ran.
        let localCopy = workingDirectory.appendingPathComponent("last_envelope.enc")
        try Data("sealed".utf8).write(to: localCopy)
        TunnelEnvelopeStore.withdrawStartSnapshots(
            reason: "配置编译失败",
            sharedFileURL: sharedURL,
            extensionWorkingDirectory: workingDirectory,
            now: Date(timeIntervalSince1970: 5)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: localCopy.path))
        let marker = try XCTUnwrap(TunnelEnvelopeStore.loadStartSnapshotWithdrawal(sharedFileURL: sharedURL))
        XCTAssertEqual(marker, TunnelStartSnapshotWithdrawal(reason: "配置编译失败", withdrawnAt: 5_000))
        XCTAssertEqual(
            TunnelEnvelopeStore.coldStartSnapshot(extensionWorkingDirectory: workingDirectory, sharedFileURL: sharedURL),
            .withdrawn(marker)
        )
    }

    // MARK: Item 14 — a credential blob that cannot be decoded

    @MainActor
    func testUndecodableCredentialsCanBeResetKeepingABackup() async throws {
        let secretStore = InMemorySecretStore()
        let first = makeStore("corrupt", secretStore: secretStore)
        await first.bootstrap()
        try first.createLine(trojan("hk", "香港", ref: "hk:pw"), credentials: ["hk:pw": "secret"])
        try first.createLine(trojan("jp", "日本", ref: "jp:pw"), credentials: ["jp:pw": "secret-2"])

        let garbage = Data("{not json".utf8)
        try secretStore.saveSecretData(
            garbage,
            service: BuildIdentity.credentialKeychainService,
            account: BuildIdentity.credentialKeychainAccount,
            accessGroup: KeychainStore.defaultAccessGroup
        )

        let second = makeStore("corrupt", secretStore: secretStore)
        await second.bootstrap()
        XCTAssertFalse(second.isBootstrapped)
        let failure = try XCTUnwrap(second.bootstrapFailure)
        XCTAssertEqual(failure.kind, .credentialsUnreadable)
        XCTAssertTrue(failure.canResetCredentials)
        XCTAssertFalse(failure.isPossiblyTransient, "确定性损坏不能自动重试")
        XCTAssertEqual(failure.title, "钥匙串中的凭据数据已损坏")

        let backupAccount = try await second.resetUnreadableCredentials()
        XCTAssertTrue(second.isBootstrapped)
        XCTAssertNil(second.bootstrapFailure)
        XCTAssertEqual(Set(second.library.lines.map(\.id)), ["hk", "jp"], "线路必须保留")
        XCTAssertEqual(second.credentials, [:])
        XCTAssertEqual(Set(second.linesMissingCredentials.map(\.id)), ["hk", "jp"])
        let notice = try XCTUnwrap(second.lastNotice)
        XCTAssertTrue(notice.contains("「香港」") && notice.contains("「日本」"), notice)
        // The item name stays out of user text (XDialSharedIDDisplayTests).
        XCTAssertFalse(notice.contains(backupAccount), notice)
        XCTAssertTrue(notice.hasPrefix("钥匙串里的凭据数据已损坏，已重置（\(AppStore.unreadableCredentialsBackupNote())）。"), notice)
        // The unreadable bytes are kept, in the keychain, byte for byte.
        XCTAssertEqual(
            try secretStore.loadSecretData(
                service: BuildIdentity.credentialKeychainService,
                account: backupAccount,
                accessGroup: KeychainStore.defaultAccessGroup
            ),
            garbage
        )
        XCTAssertEqual(try secretStore.loadCredentials(), [:])
        // Nothing left to reset.
        do {
            try await second.resetUnreadableCredentials()
            XCTFail("已加载后不应还能重置")
        } catch {}
    }

    func testAKeychainThatCannotBeReadNowIsRetriedNeverReset() {
        let locked = BootstrapFailure.classify(
            SecretStoreError.unexpectedStatus(errSecInteractionNotAllowed, operation: "读取"),
            whileLoadingCredentials: true
        )
        XCTAssertEqual(locked.kind, .credentialsUnreadable)
        XCTAssertFalse(locked.canResetCredentials)
        XCTAssertTrue(locked.isPossiblyTransient)
        XCTAssertEqual(LibraryRecoveryCopy.title(for: locked), "暂时读不出已保存的密码")
        #if os(macOS)
        XCTAssertEqual(LibraryRecoveryCopy.consequence(for: locked), "解锁登录钥匙串并允许 XDial 访问后重试")
        #endif
        XCTAssertEqual(LibraryRecoveryCopy.actions(for: locked), [])
        let corrupt = BootstrapFailure.classify(SecretStoreError.decodingFailed, whileLoadingCredentials: true)
        XCTAssertTrue(corrupt.canResetCredentials)
        XCTAssertEqual(LibraryRecoveryCopy.title(for: corrupt), "密码数据已损坏")
        XCTAssertEqual(LibraryRecoveryCopy.consequence(for: corrupt), "清除已保存的密码后可以继续使用，线路和场景都保留")
        XCTAssertEqual(LibraryRecoveryCopy.actions(for: corrupt), [.resetCredentials])
    }

    // MARK: Item 26 — secrets nobody references any more

    @MainActor
    func testSecretsOfDroppedReferencesLeaveTheKeychain() async throws {
        let secretStore = InMemorySecretStore()
        let store = makeStore("orphans", secretStore: secretStore)
        await store.bootstrap()
        try store.createLine(trojan("a", "A", ref: "a:pw"), credentials: ["a:pw": "pw-a"])
        try store.createLine(trojan("b", "B", ref: "shared:pw"), credentials: ["shared:pw": "pw-shared"])
        try store.createLine(trojan("c", "C", ref: "shared:pw"), credentials: [:])

        // The reference was renamed: the old secret goes although the caller did not mention it.
        try store.upsertLine(trojan("a", "A", ref: "a:pw-v2"), credentials: ["a:pw-v2": "pw-a2"])
        XCTAssertNil(store.credentials["a:pw"])
        XCTAssertNil(try secretStore.loadCredentials()["a:pw"])
        XCTAssertEqual(store.credentials["a:pw-v2"], "pw-a2")

        // A shared secret stays while another line still uses it.
        try store.upsertLine(trojan("b", "B", ref: "b:own"), credentials: ["b:own": "pw-b"])
        XCTAssertEqual(store.credentials["shared:pw"], "pw-shared")

        // A whole-library replacement (CLI `library import`, a refresh) prunes too.
        var next = store.library
        next.lines.removeAll { $0.id == "c" }
        try store.saveLibrary(next)
        XCTAssertNil(store.credentials["shared:pw"])
        XCTAssertNil(try secretStore.loadCredentials()["shared:pw"])
        XCTAssertEqual(store.credentials["b:own"], "pw-b")
    }

    // MARK: Item 27 — timestamps that would postpone auto-update forever

    @MainActor
    func testFutureAndMillisecondTimestampsDoNotPostponeAutoUpdate() async throws {
        let nowSeconds: TimeInterval = 1_765_000_000
        let store = makeStore("timestamps", now: { Date(timeIntervalSince1970: nowSeconds) })
        await store.bootstrap()
        func source(_ id: String, updatedAt: Int64) -> XDialSource {
            XDialSource(
                id: id,
                name: id,
                kind: XDialConstants.sourceSubscription,
                url: "https://sub.example.com/\(id)",
                updatedAt: updatedAt,
                autoUpdateIntervalMinutes: 60
            )
        }
        var next = store.library
        next.sources = [
            source("seconds", updatedAt: Int64(nowSeconds - 600)),
            source("millis", updatedAt: Int64(nowSeconds - 600) * 1000),
            source("future", updatedAt: Int64(nowSeconds + 30 * 86_400)),
            source("slightly-ahead", updatedAt: Int64(nowSeconds + 60))
        ]
        try store.saveLibrary(next)
        let now = Date(timeIntervalSince1970: nowSeconds)
        XCTAssertEqual(store.nextSubscriptionAutoUpdateDate(forSourceID: "seconds"), now.addingTimeInterval(3_000))
        XCTAssertEqual(store.nextSubscriptionAutoUpdateDate(forSourceID: "millis"), now.addingTimeInterval(3_000))
        XCTAssertEqual(store.nextSubscriptionAutoUpdateDate(forSourceID: "future"), now, "未来时间戳应视为立即到期")
        // Within the tolerance a little clock skew still counts as "just updated".
        XCTAssertEqual(store.nextSubscriptionAutoUpdateDate(forSourceID: "slightly-ahead"), now.addingTimeInterval(3_660))
    }

    // MARK: Item 17 — a reload that comes before bootstrap

    @MainActor
    func testReloadBeforeBootstrapLoadsCompletely() async throws {
        let secretStore = InMemorySecretStore()
        let first = makeStore("reload-first", secretStore: secretStore)
        await first.bootstrap()
        try first.createLine(trojan("hk", "香港", ref: "hk:pw"), credentials: ["hk:pw": "secret"])

        let second = makeStore("reload-first", secretStore: secretStore)
        XCTAssertFalse(second.isBootstrapped)
        try second.reloadFromDisk()
        XCTAssertTrue(second.isBootstrapped)
        XCTAssertEqual(second.library.lines.map(\.id), ["hk"])
        XCTAssertEqual(second.credentials["hk:pw"], "secret")
        // bootstrap() afterwards waits for the rest of bootstrapping instead of skipping it.
        await second.bootstrap()
        XCTAssertNil(second.bootstrapFailure)
        XCTAssertFalse(second.isBusy)
    }

    // MARK: Public notice entry points

    @MainActor
    func testHostsPostNoticesAndErrorsThroughTheStore() async {
        let store = makeStore("notices")
        await store.bootstrap()
        store.postNotice("  控制通道已就绪 ")
        XCTAssertEqual(store.lastNotice, "控制通道已就绪")
        store.postNotice("   ")
        XCTAssertEqual(store.lastNotice, "控制通道已就绪")
        store.postError("控制通道启动失败")
        XCTAssertEqual(store.lastError, "控制通道启动失败")
        XCTAssertNil(store.runtimeLastError)
        store.postError("隧道异常", affectsRuntime: true)
        XCTAssertEqual(store.runtimeLastError, "隧道异常")
    }

    // MARK: Extra — re-importing a source whose scenario the user deleted

    @MainActor
    func testReimportAfterDeletingTheSourcesScenarioActivatesNothing() async throws {
        let store = makeStore("reimport")
        await store.bootstrap()
        let subscription = """
        proxies:
          - {name: "香港 01", type: trojan, server: hk1.example.com, port: 443, password: "pw-1"}
        proxy-groups:
          - {name: "节点选择", type: select, proxies: ["香港 01", DIRECT]}
        rules:
          - DOMAIN-SUFFIX,google.com,节点选择
          - MATCH,节点选择
        """
        // The importer only leaves a deleted scenario deleted while the source's rule sets are still
        // there (`core/subscription/merge.go`); without any it simply builds the scenario again.
        let first = try store.importSubscription(
            content: Data(subscription.utf8),
            sourceName: "机场",
            sourceURL: "https://sub.example.com/a",
            activateAfterImport: true
        )
        let scenario = try XCTUnwrap(first.scenario)
        XCTAssertEqual(store.activeScenarioID, scenario.id)

        XCTAssertFalse(first.ruleSets.isEmpty)
        try store.selectScenario("default")
        try store.deleteScenario(id: scenario.id)
        XCTAssertTrue(store.hasOnlyPristineDefaultScenario)
        XCTAssertTrue(store.library.ruleSets.contains { $0.sourceID == first.source.id })

        let second = try store.importSubscription(
            content: Data(subscription.utf8),
            sourceName: "机场",
            sourceURL: "https://sub.example.com/a",
            activateAfterImport: true
        )
        XCTAssertEqual(second.source.id, first.source.id)
        XCTAssertNil(second.scenario, "用户删掉的场景不应被重建")
        // Round 4: the core reports it as a note (what the import did), not as a warning.
        XCTAssertTrue(second.notes.contains { $0.contains("自带的场景已被删除") }, second.notes.joined(separator: "\n"))
        XCTAssertFalse(second.warnings.contains { $0.contains("自带的场景已被删除") })
        XCTAssertEqual(store.lastSubscriptionNotes?.notes, second.notes)
        XCTAssertEqual(store.activeScenarioID, "default")
        XCTAssertEqual(store.library.activeScenario()?.finalLineID, XDialConstants.lineDirect, "不能替用户改默认场景的兜底出口")
    }
}

/// Every request fails at once: tests never reach the network.
private final class OfflineURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
