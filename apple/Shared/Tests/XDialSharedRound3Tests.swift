import Foundation
import NetworkExtension
import XCTest

/// Third round of shared-layer fixes: the shared editor merge, clearing shared secrets, the VPN
/// permission judgement, engine errors in words, and the auto-update retry date.
final class XDialSharedRound3Tests: XCTestCase {
    private typealias M = XDialEditorMerge

    private var tempDirectory: URL!
    private var defaultsSuiteNames: [String] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-round3-tests-\(UUID().uuidString)", isDirectory: true)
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
        let suiteName = "xdial-round3-\(UUID().uuidString)"
        defaultsSuiteNames.append(suiteName)
        let libraryStore = LibraryStore(
            fileURL: tempDirectory.appendingPathComponent("\(name)/library.enc"),
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil,
            mirrorsLibraryToKeychain: false
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Round3OfflineURLProtocol.self]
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

    private let key32 = Data((0..<32).map { UInt8($0) }).base64EncodedString()
    private let otherKey32 = Data((0..<32).map { UInt8(255 - $0) }).base64EncodedString()

    private func trojan(_ id: String, _ name: String, ref: String?, server: String = "a.example.com", port: UInt16 = 443) -> XDialLine {
        XDialLine(
            id: id,
            name: name,
            type: XDialConstants.lineTypeTrojan,
            server: server,
            serverPort: port,
            credentialRef: ref,
            tls: XDialTLSOptions(enabled: true, serverName: "sni.example.com")
        )
    }

    // MARK: Item 4 — three-way merge of objects

    func testOnlyWhatTheEditorChangedGoesOntoTheCurrentLine() {
        let original = trojan("hk", "香港", ref: "r")
        var edited = original
        edited.name = "香港 改名"
        edited.tls?.serverName = nil            // emptied: a change like any other
        var current = original
        current.server = "b.example.com"        // a refresh moved the server and the port
        current.serverPort = 8443
        current.tls?.alpn = ["h2"]              // and added a field
        current.network = "tcp"

        let merged = M.mergingLine(original: original, edited: edited, current: current)
        XCTAssertEqual(merged.name, "香港 改名")
        XCTAssertEqual(merged.server, "b.example.com")
        XCTAssertEqual(merged.serverPort, 8443)
        XCTAssertNil(merged.tls?.serverName, "清空的字段要生效")
        XCTAssertEqual(merged.tls?.alpn, ["h2"])
        XCTAssertEqual(merged.network, "tcp")
        XCTAssertEqual(merged.tls?.enabled, true)

        // A field the user changed wins over the refresh.
        var editedServer = original
        editedServer.server = "mine.example.com"
        XCTAssertEqual(M.mergingLine(original: original, edited: editedServer, current: current).server, "mine.example.com")
        // Nothing changed: the line is exactly what the library holds now.
        XCTAssertEqual(M.mergingLine(original: original, edited: original, current: current), current)
    }

    func testSwitchingTheProtocolLeavesNothingOfTheOldOneBehind() {
        var original = trojan("x", "X", ref: "line:x:secret")
        original.extra = ["udp_fragment": .bool(true)]
        // The editor rebuilds a line of the new protocol from what the form shows.
        var edited = XDialLine(id: "x", name: "X", type: XDialConstants.lineTypeVMess, server: "a.example.com", serverPort: 443)
        edited.uuid = "2f1c0c3e-9a52-4d0e-8b1a-0d6c2a1f7e11"
        edited.security = "auto"
        edited.tls = XDialTLSOptions(enabled: true, serverName: "sni.example.com")
        var current = original
        current.transport = XDialTransportOptions(type: "ws", path: "/old")   // added by a refresh meanwhile
        current.multiplex = XDialMultiplexOptions(enabled: true, protocolName: "smux")
        current.tls?.alpn = ["h2"]
        current.server = "b.example.com"

        let merged = M.mergingLine(original: original, edited: edited, current: current)
        XCTAssertEqual(merged.type, XDialConstants.lineTypeVMess)
        XCTAssertEqual(merged.uuid, edited.uuid)
        XCTAssertNil(merged.credentialRef, "旧协议的密码引用要清掉")
        XCTAssertNil(merged.extra, "旧协议的附加参数要清掉")
        XCTAssertNil(merged.transport, "只在库里有的旧协议字段不能带过来")
        XCTAssertNil(merged.multiplex)
        XCTAssertNil(merged.tls?.alpn)
        XCTAssertEqual(merged.tls?.serverName, "sni.example.com")
        // What both versions share and the user left alone still follows the library.
        XCTAssertEqual(merged.server, "b.example.com")

        // Without a protocol switch the same additions are kept.
        var sameType = original
        sameType.name = "Y"
        let kept = M.mergingLine(original: original, edited: sameType, current: current)
        XCTAssertEqual(kept.transport?.type, "ws")
        XCTAssertEqual(kept.multiplex?.enabled, true)
    }

    func testGroupsRuleSetsSourcesAndScenariosMergeTheSameWay() {
        // Group: a node picked on the home screen and members added by a followed source survive.
        let group = XDialLineGroup(id: "g", name: "手动", members: ["a", "b"], selected: "a")
        var renamed = group
        renamed.name = "手动选择"
        var currentGroup = group
        currentGroup.selected = "b"
        currentGroup.members = ["a", "b", "c"]
        let mergedGroup = M.mergingGroup(original: group, edited: renamed, current: currentGroup)
        XCTAssertEqual(mergedGroup.name, "手动选择")
        XCTAssertEqual(mergedGroup.selected, "b")
        XCTAssertEqual(mergedGroup.members, ["a", "b", "c"])
        // A changed list replaces the current one as a whole.
        var trimmed = group
        trimmed.members = ["a"]
        XCTAssertEqual(M.mergingGroup(original: group, edited: trimmed, current: currentGroup).members, ["a"])
        // Switching to auto test: the selection only the library had is not carried over.
        var urlTest = XDialLineGroup(id: "g", name: "手动", mode: XDialConstants.groupModeURLTest, members: ["a", "b"])
        urlTest.interval = "5m"
        let switched = M.mergingGroup(original: XDialLineGroup(id: "g", name: "手动", members: ["a", "b"]), edited: urlTest, current: currentGroup)
        XCTAssertEqual(switched.mode, XDialConstants.groupModeURLTest)
        XCTAssertNil(switched.selected)
        XCTAssertEqual(switched.interval, "5m")

        // Rule set: edited domains, a refreshed download exit.
        let ruleSet = XDialRuleSet(id: "rs", name: "广告", kind: XDialConstants.ruleSetRemote, url: "https://a/x.srs", downloadDetour: "direct")
        var editedRuleSet = ruleSet
        editedRuleSet.url = "https://b/x.srs"
        var currentRuleSet = ruleSet
        currentRuleSet.downloadDetour = "hk"
        currentRuleSet.updateInterval = "1d"
        let mergedRuleSet = M.mergingRuleSet(original: ruleSet, edited: editedRuleSet, current: currentRuleSet)
        XCTAssertEqual(mergedRuleSet.url, "https://b/x.srs")
        XCTAssertEqual(mergedRuleSet.downloadDetour, "hk")
        XCTAssertEqual(mergedRuleSet.updateInterval, "1d")
        // Remote -> inline: nothing remote stays.
        let inline = XDialRuleSet(id: "rs", name: "广告", domainSuffixes: ["ads.example"])
        let toInline = M.mergingRuleSet(original: ruleSet, edited: inline, current: currentRuleSet)
        XCTAssertEqual(toInline.kind, XDialConstants.ruleSetInline)
        XCTAssertNil(toInline.url)
        XCTAssertNil(toInline.downloadDetour)
        XCTAssertNil(toInline.updateInterval)
        XCTAssertEqual(toInline.domainSuffixes, ["ads.example"])

        // Source: the refresh bookkeeping nobody edits follows the library.
        let source = XDialSource(id: "s", name: "订阅", kind: XDialConstants.sourceSubscription, url: "https://sub/a", updatedAt: 100)
        var editedSource = source
        editedSource.autoUpdateIntervalMinutes = 60
        var currentSource = source
        currentSource.updatedAt = 200
        currentSource.importWarnings = ["节点「x」已停用：…"]
        let mergedSource = M.mergingSource(original: source, edited: editedSource, current: currentSource)
        XCTAssertEqual(mergedSource.autoUpdateIntervalMinutes, 60)
        XCTAssertEqual(mergedSource.updatedAt, 200)
        XCTAssertEqual(mergedSource.importWarnings, ["节点「x」已停用：…"])
        // Clearing the URL is a change.
        var noURL = source
        noURL.url = nil
        XCTAssertNil(M.mergingSource(original: source, edited: noURL, current: currentSource).url)

        // Scenario: rules switched from a list meanwhile survive a rename.
        let scenario = XDialScenario(id: "sc", name: "办公", rules: [XDialScenarioRule(ruleSetID: "rs", lineID: "hk")], finalLineID: "direct")
        var editedScenario = scenario
        editedScenario.name = "上班"
        var currentScenario = scenario
        currentScenario.rules[0].enabled = false
        currentScenario.finalLineID = "hk"
        let mergedScenario = M.mergingScenario(original: scenario, edited: editedScenario, current: currentScenario)
        XCTAssertEqual(mergedScenario.name, "上班")
        XCTAssertEqual(mergedScenario.rules.map(\.isEnabled), [false])
        XCTAssertEqual(mergedScenario.finalLineID, "hk")
        // An editor that changed the rules replaces them.
        var reordered = scenario
        reordered.rules.append(XDialScenarioRule(ruleSetID: "rs2", lineID: "direct"))
        XCTAssertEqual(M.mergingScenario(original: scenario, edited: reordered, current: currentScenario).rules.map(\.ruleSetID), ["rs", "rs2"])
    }

    // MARK: Item 4 — lines with their secrets

    func testSecretsAreWrittenOnlyWhenRetyped() {
        let original = trojan("hk", "香港", ref: "r")
        let opened = ["r": "pw-1"]

        // Not retyped: nothing is written, whatever a refresh stored meanwhile stays.
        var renamed = original
        renamed.name = "香港 2"
        var refreshed = original
        refreshed.server = "b.example.com"
        let untouched = M.lineUpdate(original: original, openedSecrets: opened, edited: renamed, editedSecrets: ["r": "pw-1"], current: refreshed)
        XCTAssertEqual(untouched.credentials, [:])
        XCTAssertFalse(untouched.isNew)
        XCTAssertEqual(untouched.line.credentialRef, "r")
        XCTAssertEqual(untouched.line.server, "b.example.com")
        // The form not carrying a secret at all is "not retyped" too.
        XCTAssertEqual(M.lineUpdate(original: original, openedSecrets: opened, edited: renamed, editedSecrets: [:], current: refreshed).credentials, [:])

        // A refresh moved the secret to another reference: still nothing to write, the new one is kept.
        var movedRef = original
        movedRef.credentialRef = "r2"
        let followsMove = M.lineUpdate(original: original, openedSecrets: opened, edited: renamed, editedSecrets: ["r": "pw-1"], current: movedRef)
        XCTAssertEqual(followsMove.line.credentialRef, "r2")
        XCTAssertEqual(followsMove.credentials, [:])

        // Retyped: written under the reference the saved line uses.
        let retyped = M.lineUpdate(original: original, openedSecrets: opened, edited: original, editedSecrets: ["r": "pw-new"], current: movedRef)
        XCTAssertEqual(retyped.line.credentialRef, "r2")
        XCTAssertEqual(retyped.credentials, ["r2": "pw-new"])

        // Retyped while the library's line lost its reference: the edited one is used.
        var noRef = original
        noRef.credentialRef = nil
        let restored = M.lineUpdate(original: original, openedSecrets: opened, edited: original, editedSecrets: ["r": "pw-new"], current: noRef)
        XCTAssertEqual(restored.line.credentialRef, "r")
        XCTAssertEqual(restored.credentials, ["r": "pw-new"])

        // Emptied: the reference goes, its secret is cleared.
        var emptied = original
        emptied.credentialRef = nil
        let cleared = M.lineUpdate(original: original, openedSecrets: opened, edited: emptied, editedSecrets: [:], current: movedRef)
        XCTAssertNil(cleared.line.credentialRef)
        XCTAssertEqual(cleared.credentials, ["r2": ""])

        // A secret that was lost (nothing stored when opened) and typed again is written.
        let lost = M.lineUpdate(original: original, openedSecrets: [:], edited: original, editedSecrets: ["r": "again"], current: original)
        XCTAssertEqual(lost.credentials, ["r": "again"])
    }

    func testSecretsOfAProtocolSwitchAndOfLaterWireGuardPeers() {
        // Hysteria2 with obfuscation -> Trojan: the obfuscation password has nothing to belong to.
        var hy2 = XDialLine(id: "h", name: "H", type: XDialConstants.lineTypeHysteria2, server: "h.example.com", serverPort: 443, credentialRef: "line:h:secret")
        hy2.obfsType = "salamander"
        hy2.obfsPasswordRef = "line:h:obfs"
        var toTrojan = trojan("h", "H", ref: "line:h:secret", server: "h.example.com")
        toTrojan.tls = XDialTLSOptions(enabled: true)
        let switched = M.lineUpdate(
            original: hy2,
            openedSecrets: ["line:h:secret": "pw", "line:h:obfs": "obfs"],
            edited: toTrojan,
            editedSecrets: ["line:h:secret": "pw"],
            current: hy2
        )
        XCTAssertNil(switched.line.obfsPasswordRef)
        XCTAssertNil(switched.line.obfsType)
        XCTAssertEqual(switched.line.credentialRef, "line:h:secret")
        XCTAssertEqual(switched.credentials, ["line:h:obfs": ""])

        // WireGuard: the pre-shared key of the second peer, retyped.
        func peer(_ server: String, psk: String?) -> XDialWireGuardPeer {
            XDialWireGuardPeer(server: server, serverPort: 51820, publicKey: key32, preSharedKeyRef: psk, allowedIPs: ["0.0.0.0/0"])
        }
        var wg = XDialLine(id: "wg", name: "WG", type: XDialConstants.lineTypeWireGuard)
        wg.wireguard = XDialWireGuardOptions(
            localAddress: ["10.0.0.2/32"],
            privateKeyRef: "line:wg:wg-priv",
            peers: [peer("a.example.com", psk: "line:wg:wg-psk"), peer("b.example.com", psk: "line:wg:wg-psk-2")]
        )
        let opened = ["line:wg:wg-priv": key32, "line:wg:wg-psk": key32, "line:wg:wg-psk-2": key32]
        var edited = opened
        edited["line:wg:wg-psk-2"] = otherKey32
        let update = M.lineUpdate(original: wg, openedSecrets: opened, edited: wg, editedSecrets: edited, current: wg)
        XCTAssertEqual(update.credentials, ["line:wg:wg-psk-2": otherKey32])
    }

    func testALineDeletedWhileOpenIsCreatedAgainWithAllItsSecrets() {
        var wg = XDialLine(id: "wg", name: "WG", type: XDialConstants.lineTypeWireGuard)
        wg.wireguard = XDialWireGuardOptions(
            localAddress: ["10.0.0.2/32"],
            privateKeyRef: "line:wg:wg-priv",
            peers: [XDialWireGuardPeer(server: "a.example.com", serverPort: 51820, publicKey: key32, preSharedKeyRef: "line:wg:wg-psk-2", allowedIPs: ["0.0.0.0/0"])]
        )
        let result = M.lineUpdate(
            original: wg,
            openedSecrets: ["line:wg:wg-priv": key32, "line:wg:wg-psk-2": otherKey32],
            edited: wg,
            editedSecrets: ["line:wg:wg-priv": key32],    // the form does not show that pre-shared key
            current: nil
        )
        XCTAssertTrue(result.isNew)
        XCTAssertEqual(result.credentials, ["line:wg:wg-priv": key32, "line:wg:wg-psk-2": otherKey32])
    }

    func testSavingAsANewLineSharesNoSecret() {
        var line = trojan("hk", "香港", ref: "shared:pw")
        line.sourceID = "sub"
        line.obfsPasswordRef = "shared:obfs"
        let copy = M.lineCopy(line, editedSecrets: ["shared:pw": "pw"], fallbackSecrets: ["shared:obfs": "ob"], newID: "hk-copy")
        XCTAssertTrue(copy.isNew)
        XCTAssertEqual(copy.line.id, "hk-copy")
        XCTAssertNil(copy.line.sourceID)
        XCTAssertEqual(copy.line.credentialRef, "line:hk-copy:secret")
        XCTAssertEqual(copy.line.obfsPasswordRef, "line:hk-copy:obfs")
        XCTAssertEqual(copy.credentials, ["line:hk-copy:secret": "pw", "line:hk-copy:obfs": "ob"])
        XCTAssertTrue(copy.line.credentialRefs.isDisjoint(with: line.credentialRefs))
    }

    @MainActor
    func testEditorSaveKeepsWhatARefreshChangedMeanwhile() async throws {
        let store = makeStore("merge-store")
        await store.bootstrap()
        try store.createLine(trojan("hk", "香港", ref: "hk:pw"), credentials: ["hk:pw": "pw-1"])

        // The editor opens.
        let opened = try XCTUnwrap(store.library.lines.first { $0.id == "hk" })
        let openedSecrets = ["hk:pw": "pw-1"]

        // A refresh moves server and port and changes the password meanwhile.
        try store.upsertLine(trojan("hk", "香港", ref: "hk:pw", server: "new.example.com", port: 8443), credentials: ["hk:pw": "pw-2"])

        // The user only renamed the line.
        var edited = opened
        edited.name = "香港 01"
        let current = store.library.lines.first { $0.id == "hk" }
        let save = M.lineUpdate(original: opened, openedSecrets: openedSecrets, edited: edited, editedSecrets: openedSecrets, current: current)
        try store.upsertLine(save.line, credentials: save.credentials)

        let saved = try XCTUnwrap(store.library.lines.first { $0.id == "hk" })
        XCTAssertEqual(saved.name, "香港 01")
        XCTAssertEqual(saved.server, "new.example.com")
        XCTAssertEqual(saved.serverPort, 8443)
        XCTAssertEqual(store.credentials["hk:pw"], "pw-2", "没改过的密码不能被打开时的旧值覆盖")

        // Saved as a new line: the copy has its own secret; clearing the original's leaves it alone.
        let copy = M.lineCopy(saved, editedSecrets: ["hk:pw": "pw-2"], newID: "hk-2")
        try store.createLine(copy.line, credentials: copy.credentials)
        var cleared = saved
        cleared.credentialRef = nil
        try store.upsertLine(cleared, credentials: ["hk:pw": ""])
        XCTAssertNil(store.credentials["hk:pw"])
        XCTAssertEqual(store.credentials["line:hk-2:secret"], "pw-2")
    }

    // MARK: Item 11 — a secret the keychain lost stays referenced until the user does something

    func testAnUntouchedSecretFieldKeepsItsReferenceWithoutAStoredValue() {
        let socks = XDialLine(id: "s", name: "S", type: XDialConstants.lineTypeSOCKS, server: "s.example.com", serverPort: 1080, credentialRef: "s:pw")
        // The keychain has nothing for it: the field showed empty, the editor built the line from
        // its fields and dropped the reference.
        var rebuilt = socks
        rebuilt.credentialRef = nil
        rebuilt.name = "S 改名"
        let kept = M.lineUpdate(original: socks, openedSecrets: [:], edited: rebuilt, editedSecrets: [:], current: socks)
        XCTAssertEqual(kept.line.credentialRef, "s:pw", "没动过的凭据框不能摘掉引用")
        XCTAssertEqual(kept.line.name, "S 改名")
        XCTAssertEqual(kept.credentials, [:], "不写、不删")
        // The line is still "missing its password", and the shared rules ask for it again.
        XCTAssertEqual(
            XDialEditorValidation.lineProblems(kept.line, credentials: [:], in: XDialLibrary.defaultLibrary()).map(\.message),
            ["请重新填写密码：之前保存的值已经不在钥匙串里"]
        )
        // Same when the editor keeps the reference but carries no value.
        let keptToo = M.lineUpdate(original: socks, openedSecrets: [:], edited: socks, editedSecrets: [:], current: socks)
        XCTAssertEqual(keptToo.line.credentialRef, "s:pw")
        XCTAssertEqual(keptToo.credentials, [:])

        // Checked as it will be saved: the form's own line (no reference) would pass silently.
        XCTAssertEqual(
            XDialEditorValidation.lineProblems(kept.line, credentials: kept.effectiveCredentials(over: ["other": "x"]), in: XDialLibrary.defaultLibrary()).map(\.message),
            ["请重新填写密码：之前保存的值已经不在钥匙串里"]
        )
        XCTAssertEqual(XDialEditorValidation.lineProblems(rebuilt, credentials: [:], in: XDialLibrary.defaultLibrary()).map(\.message), [])

        // Typed again: written, and the line to save passes.
        let typed = M.lineUpdate(original: socks, openedSecrets: [:], edited: socks, editedSecrets: ["s:pw": "new"], current: socks)
        XCTAssertEqual(typed.credentials, ["s:pw": "new"])
        XCTAssertEqual(typed.effectiveCredentials(over: ["other": "x"]), ["other": "x", "s:pw": "new"])
        XCTAssertEqual(
            XDialEditorValidation.lineProblems(typed.line, credentials: typed.effectiveCredentials(over: [:]), in: XDialLibrary.defaultLibrary()).map(\.message),
            []
        )
        // Explicitly cleared: the reference goes (a password-less SOCKS line).
        let cleared = M.lineUpdate(original: socks, openedSecrets: [:], edited: rebuilt, editedSecrets: [:], current: socks, clearedReferences: ["s:pw"])
        XCTAssertNil(cleared.line.credentialRef)
        XCTAssertEqual(cleared.credentials, ["s:pw": ""])
        XCTAssertEqual(cleared.effectiveCredentials(over: ["s:pw": "stale", "other": "x"]), ["other": "x"])
        // A field that showed a value and was emptied is a clear by itself.
        let emptied = M.lineUpdate(original: socks, openedSecrets: ["s:pw": "old"], edited: rebuilt, editedSecrets: [:], current: socks)
        XCTAssertNil(emptied.line.credentialRef)
        XCTAssertEqual(emptied.credentials, ["s:pw": ""])

        // Deleted while open: created again with the reference, still without a value.
        let recreated = M.lineUpdate(original: socks, openedSecrets: [:], edited: rebuilt, editedSecrets: [:], current: nil)
        XCTAssertTrue(recreated.isNew)
        XCTAssertEqual(recreated.line.credentialRef, "s:pw")
        XCTAssertEqual(recreated.credentials, [:])

        // Hysteria2 obfuscation and a WireGuard pre-shared key behave the same.
        var hy2 = XDialLine(id: "h", name: "H", type: XDialConstants.lineTypeHysteria2, server: "h.example.com", serverPort: 443, credentialRef: "h:pw")
        hy2.obfsType = "salamander"
        hy2.obfsPasswordRef = "h:obfs"
        var hy2Rebuilt = hy2
        hy2Rebuilt.obfsPasswordRef = nil
        let hy2Kept = M.lineUpdate(original: hy2, openedSecrets: ["h:pw": "pw"], edited: hy2Rebuilt, editedSecrets: ["h:pw": "pw"], current: hy2)
        XCTAssertEqual(hy2Kept.line.obfsPasswordRef, "h:obfs")
        XCTAssertEqual(hy2Kept.credentials, [:])
        // ...but not once the saved line no longer uses that field (obfuscation off, another protocol).
        var noObfs = hy2Rebuilt
        noObfs.obfsType = nil
        let obfsOff = M.lineUpdate(original: hy2, openedSecrets: ["h:pw": "pw"], edited: noObfs, editedSecrets: ["h:pw": "pw"], current: hy2)
        XCTAssertNil(obfsOff.line.obfsPasswordRef)
        XCTAssertNil(obfsOff.line.obfsType)
        XCTAssertEqual(obfsOff.credentials, ["h:obfs": ""])
        let toTrojan = XDialLine(id: "h", name: "H", type: XDialConstants.lineTypeTrojan, server: "h.example.com", serverPort: 443, credentialRef: "h:pw")
        let switched = M.lineUpdate(original: hy2, openedSecrets: ["h:pw": "pw"], edited: toTrojan, editedSecrets: ["h:pw": "pw"], current: hy2)
        XCTAssertNil(switched.line.obfsPasswordRef)
        XCTAssertEqual(switched.line.credentialRef, "h:pw")
    }

    @MainActor
    func testSavingALineWhoseSecretWasLostKeepsItMarkedAsMissing() async throws {
        let store = makeStore("lost-secret")
        await store.bootstrap()
        let socks = XDialLine(id: "s", name: "S", type: XDialConstants.lineTypeSOCKS, server: "s.example.com", serverPort: 1080, credentialRef: "s:pw")
        try store.createLine(socks, credentials: [:])
        XCTAssertEqual(store.linesMissingCredentials.map(\.id), ["s"])

        var rebuilt = socks
        rebuilt.credentialRef = nil
        rebuilt.serverPort = 1081
        let save = M.lineUpdate(original: socks, openedSecrets: [:], edited: rebuilt, editedSecrets: [:], current: store.library.lines.first { $0.id == "s" })
        try store.upsertLine(save.line, credentials: save.credentials)
        XCTAssertEqual(store.library.lines.first { $0.id == "s" }?.credentialRef, "s:pw")
        XCTAssertEqual(store.library.lines.first { $0.id == "s" }?.serverPort, 1081)
        XCTAssertEqual(store.linesMissingCredentials.map(\.id), ["s"], "需重新填写密码的标记要保留")

        // Same judgement as the compiler and the rules: a reference the protocol does not read
        // (obfuscation password on a line without obfuscation) does not mark the line.
        var stale = XDialLine(id: "h", name: "H", type: XDialConstants.lineTypeHysteria2, server: "h.example.com", serverPort: 443)
        stale.obfsPasswordRef = "h:obfs"
        try store.createLine(stale, credentials: [:])
        XCTAssertEqual(store.linesMissingCredentials.map(\.id), ["s"])
        XCTAssertEqual(XDialEditorValidation.lineProblems(stale, credentials: store.credentials, in: store.library).map(\.message), [])
        stale.obfsType = "salamander"
        try store.upsertLine(stale, credentials: [:])
        XCTAssertEqual(Set(store.linesMissingCredentials.map(\.id)), ["s", "h"])
        XCTAssertEqual(
            XDialEditorValidation.lineProblems(stale, credentials: store.credentials, in: store.library).map(\.message),
            ["请重新填写混淆密码：之前保存的值已经不在钥匙串里"]
        )
    }

    func testReferencesInUseFollowTheProtocol() {
        var line = XDialLine(id: "x", name: "X", type: XDialConstants.lineTypeTrojan, credentialRef: " main ")
        line.obfsPasswordRef = "obfs"
        line.openconnect = XDialOpenConnectOptions(totpCredentialRef: "totp", cookieRef: "cookie")
        line.tailscale = XDialTailscaleOptions(authKeyRef: "ts")
        line.wireguard = XDialWireGuardOptions(
            localAddress: ["10.0.0.2/32"],
            privateKeyRef: "wg",
            peers: [XDialWireGuardPeer(server: "a", serverPort: 1, publicKey: key32, preSharedKeyRef: "psk", allowedIPs: ["0.0.0.0/0"])]
        )
        XCTAssertEqual(line.credentialRefs, ["main", "obfs", "totp", "cookie", "ts", "wg", "psk"])
        XCTAssertEqual(line.credentialRefsInUse, ["main"])
        line.type = XDialConstants.lineTypeHysteria2
        XCTAssertEqual(line.credentialRefsInUse, ["main"])
        line.obfsType = "salamander"
        XCTAssertEqual(line.credentialRefsInUse, ["main", "obfs"])
        line.type = XDialConstants.lineTypeOpenConnect
        XCTAssertEqual(line.credentialRefsInUse, ["main", "totp", "cookie"])
        line.type = XDialConstants.lineTypeTailscale
        XCTAssertEqual(line.credentialRefsInUse, ["ts"])
        line.type = XDialConstants.lineTypeWireGuard
        XCTAssertEqual(line.credentialRefsInUse, ["wg", "psk"])
    }

    // MARK: Item 6 — clearing a secret another line shares

    @MainActor
    func testClearingASharedSecretOnlyUnlinksThisLine() async throws {
        let secretStore = InMemorySecretStore()
        let store = makeStore("shared-secret", secretStore: secretStore)
        await store.bootstrap()
        try store.createLine(trojan("a", "A", ref: "shared:pw"), credentials: ["shared:pw": "pw"])
        try store.createLine(trojan("b", "B", ref: "shared:pw"), credentials: [:])
        try store.createLine(trojan("c", "C", ref: "c:pw"), credentials: ["c:pw": "pw-c"])

        // A still points at it, but clears it: B keeps working.
        try store.upsertLine(trojan("a", "A", ref: "shared:pw"), credentials: ["shared:pw": ""])
        XCTAssertEqual(store.credentials["shared:pw"], "pw")
        XCTAssertEqual(try secretStore.loadCredentials()["shared:pw"], "pw")
        XCTAssertNil(store.library.lines.first { $0.id == "a" }?.credentialRef, "只解除这条线路的引用")
        XCTAssertEqual(store.library.lines.first { $0.id == "b" }?.credentialRef, "shared:pw")

        // Only B uses it now: clearing deletes it.
        try store.upsertLine(trojan("b", "B", ref: "shared:pw"), credentials: ["shared:pw": ""])
        XCTAssertNil(store.credentials["shared:pw"])

        // A secret of its own is deleted as before.
        try store.upsertLine(trojan("c", "C", ref: "c:pw"), credentials: ["c:pw": ""])
        XCTAssertNil(store.credentials["c:pw"])
    }

    func testRemovingACredentialReferenceClearsEveryFieldThatHoldsIt() {
        var line = XDialLine(id: "x", name: "X", type: XDialConstants.lineTypeWireGuard, credentialRef: "k")
        line.obfsPasswordRef = "k"
        line.openconnect = XDialOpenConnectOptions(totpCredentialRef: "k", cookieRef: "other")
        line.wireguard = XDialWireGuardOptions(
            localAddress: ["10.0.0.2/32"],
            privateKeyRef: "k",
            peers: [XDialWireGuardPeer(server: "a", serverPort: 1, publicKey: key32, preSharedKeyRef: "k", allowedIPs: ["0.0.0.0/0"])]
        )
        line.removeCredentialReference(" k ")
        XCTAssertEqual(line.credentialRefs, ["other"])
    }

    // MARK: Item 7 — "allow adding a VPN configuration" only for a real refusal

    func testOnlyARefusedCreationCountsAsAPermissionProblem() {
        let readWrite = NSError(
            domain: NEVPNErrorDomain,
            code: NEVPNError.Code.configurationReadWriteFailed.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "IPC failed"]
        )
        // Creating the configuration: that save is the system dialog.
        guard case TunnelControllerError.vpnPermissionDenied = TunnelControllerError.mappingPreferencesSaveError(readWrite, creatingConfiguration: true) else {
            return XCTFail("新建配置时的读写失败应视为拒绝授权")
        }
        // Updating the existing one on a connect: an ordinary failure that may be retried.
        let updating = TunnelControllerError.mappingPreferencesSaveError(readWrite, creatingConfiguration: false)
        guard case TunnelControllerError.vpnConfigurationSaveFailed = updating else {
            return XCTFail("更新已有配置时的读写失败不是拒绝授权：\(updating)")
        }
        XCTAssertEqual(updating.localizedDescription, "暂时无法保存 VPN 配置（系统信息：IPC failed），请稍后再试")
        guard case .transient = NetworkRecoveryCoordinator.classifyFailure(updating.localizedDescription) else {
            return XCTFail("偶发的读写失败要能自动重试")
        }
        // The system saying so in words is a refusal either way.
        let denied = NSError(
            domain: NEVPNErrorDomain,
            code: NEVPNError.Code.configurationReadWriteFailed.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "permission denied"]
        )
        guard case TunnelControllerError.vpnPermissionDenied = TunnelControllerError.mappingPreferencesSaveError(denied, creatingConfiguration: false) else {
            return XCTFail("系统明确说 permission denied 时仍是拒绝授权")
        }
        // The old signature keeps its old meaning (creation).
        guard case TunnelControllerError.vpnPermissionDenied = TunnelControllerError.mappingPreferencesSaveError(readWrite) else {
            return XCTFail("旧签名应按新建处理")
        }
        // Other errors pass through.
        let stale = NSError(domain: NEVPNErrorDomain, code: NEVPNError.Code.configurationStale.rawValue)
        XCTAssertTrue((TunnelControllerError.mappingPreferencesSaveError(stale, creatingConfiguration: false) as NSError) === stale)
    }

    // MARK: Item 9 — engine errors in words

    func testEngineErrorsGetAChineseSentenceAndKeepTheEngineWords() {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [
            trojan("hk-1", "香港", ref: "r"),
            XDialLine(id: "wg-1", name: "家里", type: XDialConstants.lineTypeWireGuard)
        ]
        library.groups = [XDialLineGroup(id: "grp-1", name: "自动", mode: XDialConstants.groupModeURLTest, members: ["hk-1"])]
        library.scenarios.append(XDialScenario(id: "work", name: "工作", finalLineID: "grp-1"))

        // Checked by the core before connecting, by position only.
        XCTAssertEqual(
            CoreErrorHumanizer.humanize(
                "生成的 sing-box 配置校验未通过: validate sing-box instance: initialize outbound[3]: unknown network: xyz",
                library: library
            ),
            "引擎拒绝了这份配置，请检查最近改动的线路、线路组或规则集设置\n引擎原文：unknown network: xyz"
        )
        // Refused when the tunnel starts: the tag names the group.
        XCTAssertEqual(
            CoreErrorHumanizer.humanizeEngineError(
                "启动隧道失败：start or reload service: start outbound/urltest[grp-1]: interval must be less or equal than idle_timeout",
                library: library
            ),
            "启动隧道失败：引擎拒绝了这份配置：线路组「自动」无法使用，请检查它的设置\n引擎原文：interval must be less or equal than idle_timeout"
        )
        XCTAssertEqual(
            CoreErrorHumanizer.humanizeEngineError("start service: start endpoint/wireguard[wg-1]: parse address: bad", library: library),
            "引擎拒绝了这份配置：线路「家里」（WireGuard）无法使用，请检查它的设置\n引擎原文：parse address: bad"
        )
        XCTAssertEqual(
            CoreErrorHumanizer.humanizeEngineError(
                "生成的 sing-box 配置校验未通过: decode sing-box config: endpoints[0].peers[1].allowed_ips: no '/'",
                library: library
            ),
            "引擎拒绝了这份配置，请检查最近改动的线路、线路组或规则集设置\n引擎原文：peers[1].allowed_ips: no '/'"
        )
        // Not an engine error: left to the other rules / as it is.
        XCTAssertNil(CoreErrorHumanizer.humanizeEngineError("隧道连接意外断开", library: library))
        XCTAssertNil(CoreErrorHumanizer.humanizeEngineError("lines[0].name: 线路名称不能为空", library: library))

        // Through the bridge error: readable text shown, the raw text kept.
        let raw = "生成的 sing-box 配置校验未通过: validate sing-box instance: initialize outbound[0]: missing password"
        let error = CoreBridgeError.describing(raw, library: library)
        XCTAssertEqual(error.rawCoreMessage, raw)
        XCTAssertTrue(error.localizedDescription.hasPrefix("引擎拒绝了这份配置"))

        // A quoted ID is named by the word right in front of it, not the first one of the sentence.
        XCTAssertEqual(
            CoreErrorHumanizer.humanize("scenarios[1]: 场景 \"work\" 引用的线路组 \"grp-1\" 没有可用启用成员", library: library),
            "场景「工作」引用的线路组「自动」没有可用启用成员"
        )
    }

    // MARK: Item 12 — what stops automatic reconnection, against the core's current words

    func testConfigurationErrorsInTheCoresCurrentWordsStopRetrying() {
        // Verbatim (formats filled in) from core/compiler/compile.go, core/model/validate.go and
        // core/xdialbox/bridge.go as they are now.
        let terminal = [
            // compile.go collectClosure / visitTarget
            "规则集 \"rs-ads\" 不存在",
            "引用的线路 \"hk\" 已停用",
            "线路组 \"grp-1\" 成员为空",
            "引用的目标 \"gone\" 不存在",
            // compile.go resolveCredential and friends
            "线路 hk (trojan) 缺少凭据 \"hk:pw\"",
            "WireGuard 线路 wg 缺少 wireguard 配置",
            "不支持的代理线路类型 \"foo\"",
            "不支持的端点类型 \"foo\"",
            // validate.go (joined "path: message; …" by ValidationError)
            "scenarios[0].final_line_id: 兜底出口线路 \"hk\" 已停用",
            "scenarios[0].rules[1].line_id: 启用规则引用的出口线路 \"hk\" 已停用",
            "scenarios[0].rules[0].download_detour: 引用的前置代理或下载出口线路 \"us-1\" 已停用",
            "scenarios[0]: 引用的前置代理或下载出口线路 \"jump-1\" 已停用",
            "scenarios[0]: 场景 \"work\" 引用的线路组 \"grp-1\" 没有可用启用成员",
            "scenarios[0].final_line_id: 兜底出口 \"gone\" 不存在",
            "groups: 线路或线路组存在循环引用：「Hop A」→「Hop B」→「Hop A」",
            "找不到场景 \"work\"",
            "配置中没有可用场景",
            // bridge.go
            "生成的 sing-box 配置校验未通过: validate sing-box instance: initialize outbound[3]: unknown network: xyz",
            "解析配置失败: unexpected end of JSON input",
            // Older cores and extensions still say 已禁用.
            "引用的线路 \"hk\" 已禁用",
            // Swift
            TunnelControllerError.vpnPermissionDenied("denied").localizedDescription,
            "缺少已编译的 sing-box 配置，无法启动隧道"
        ]
        for message in terminal {
            guard case .terminal = NetworkRecoveryCoordinator.classifyFailure(message) else {
                XCTFail("应停止自动重连：\(message)")
                continue
            }
        }
        // The humanized forms of the core's library problems keep their key words.
        var library = XDialLibrary.defaultLibrary()
        library.lines = [trojan("hk", "香港", ref: "hk:pw")]
        library.scenarios.append(XDialScenario(id: "work", name: "工作", finalLineID: "hk"))
        for message in terminal.prefix(17) {
            let readable = CoreErrorHumanizer.humanize(message, library: library) ?? message
            guard case .terminal = NetworkRecoveryCoordinator.classifyFailure(readable) else {
                XCTFail("改写成可读文字后不应变成可重试：\(readable)")
                continue
            }
        }

        let transient = [
            "start or reload service: start outbound/trojan[hk]: dial tcp: lookup hk.example: no such host",
            "隧道连接意外断开",
            TunnelControllerError.vpnConfigurationSaveFailed("IPC failed").localizedDescription,
            "dial tcp 1.2.3.4:443: i/o timeout"
        ]
        for message in transient {
            guard case .transient = NetworkRecoveryCoordinator.classifyFailure(message) else {
                XCTFail("偶发故障应自动重试：\(message)")
                continue
            }
        }
        XCTAssertTrue(NetworkRecoveryCoordinator.terminalFailureKeywords.contains("已停用"))
        XCTAssertTrue(NetworkRecoveryCoordinator.terminalFailureKeywords.contains("已禁用"))
    }

    func testRecoveryJudgesACoreErrorByItsOriginalWords() {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [trojan("hk", "香港", ref: "hk:pw")]
        // The engine refusing the compiled configuration: the readable form says "引擎拒绝了…" and
        // no longer contains "校验"; the decision is made on the core's text.
        let raw = "生成的 sing-box 配置校验未通过: validate sing-box instance: initialize outbound[0]: missing password"
        let error = CoreBridgeError.describing(raw, library: library)
        XCTAssertFalse(error.localizedDescription.contains("校验"))
        XCTAssertEqual(AppStore.recoveryText(for: error), raw)
        guard case .terminal = NetworkRecoveryCoordinator.classifyFailure(AppStore.recoveryText(for: error)) else {
            return XCTFail("引擎拒绝配置应停止自动重连")
        }
        // Anything else: its description.
        let other = TunnelControllerError.startFailed("dial tcp: i/o timeout")
        XCTAssertEqual(AppStore.recoveryText(for: other), other.localizedDescription)
    }

    func testWrappedAndMissingSecretCoreErrorsReadWell() {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [trojan("hk", "香港", ref: "hk:pw"), trojan("hk2", "香港 2", ref: "hk:pw")]
        library.groups = [XDialLineGroup(id: "grp-1", name: "自动", members: ["hk"])]
        library.scenarios.append(XDialScenario(id: "work", name: "工作", finalLineID: "hk"))
        // Refresh / merge wrap a validation error (core/subscription/merge.go).
        XCTAssertEqual(
            CoreErrorHumanizer.humanize("刷新订阅后配置校验失败：scenarios[1].final_line_id: 兜底出口线路 \"hk\" 已停用", library: library),
            "刷新订阅后配置校验失败：场景「工作」的兜底出口：兜底出口线路「香港」已停用"
        )
        XCTAssertEqual(
            CoreErrorHumanizer.humanize(
                "合并订阅后配置校验失败：scenarios[1]: 场景 \"work\" 引用的线路组 \"grp-1\" 没有可用启用成员; lines[0].name: 线路名称不能为空",
                library: library
            ),
            "合并订阅后配置校验失败，配置有 2 个问题：\n• 场景「工作」引用的线路组「自动」没有可用启用成员\n• 线路「香港」的名称：线路名称不能为空"
        )
        XCTAssertNil(CoreErrorHumanizer.humanize("解析配置失败: unexpected end of JSON input", library: library))
        // A secret the keychain lost: the line by name (the one the label names when it is shared).
        XCTAssertEqual(
            CoreErrorHumanizer.humanize("线路 hk2 (trojan) 缺少凭据 \"hk:pw\"", library: library),
            "线路「香港 2」缺少密码或密钥：之前保存的值已经不在钥匙串里，请在线路设置里重新填写后再连接"
        )
        XCTAssertNil(CoreErrorHumanizer.humanize("线路 x (trojan) 缺少凭据 \"unknown\"", library: library))
    }

    // MARK: Item 10 — when a failing source is retried

    @MainActor
    func testAFailingSourceSaysWhenItIsRetried() async throws {
        let clock = Round3Clock(Date(timeIntervalSince1970: 1_765_000_000))
        let store = makeStore("retry-date", now: { clock.now })
        await store.bootstrap()
        var next = store.library
        next.sources = [XDialSource(
            id: "sub",
            name: "订阅",
            kind: XDialConstants.sourceSubscription,
            url: "https://sub.example.com/a",
            autoUpdateIntervalMinutes: 60
        )]
        try store.saveLibrary(next)
        XCTAssertNil(store.subscriptionAutoUpdateRetryDate(forSourceID: "sub"), "还没失败过")
        let due = try XCTUnwrap(store.nextSubscriptionAutoUpdateDate(forSourceID: "sub"))
        XCTAssertLessThanOrEqual(due, clock.now, "从未更新过：立即到期")

        // The download fails (offline): 5 minutes, then 10.
        let start = clock.now
        let updated = await store.runDueSubscriptionAutoUpdates()
        XCTAssertEqual(updated, [])
        XCTAssertNotNil(store.subscriptionAutoUpdateErrors["sub"])
        XCTAssertEqual(store.subscriptionAutoUpdateRetryDate(forSourceID: "sub"), start.addingTimeInterval(300))
        XCTAssertEqual(store.nextSubscriptionAutoUpdateDate(forSourceID: "sub"), start.addingTimeInterval(300))

        clock.now = start.addingTimeInterval(301)
        _ = await store.runDueSubscriptionAutoUpdates()
        XCTAssertEqual(store.subscriptionAutoUpdateRetryDate(forSourceID: "sub"), clock.now.addingTimeInterval(600))

        // Unknown source, or auto-update switched off: no retry date.
        XCTAssertNil(store.subscriptionAutoUpdateRetryDate(forSourceID: "nope"))
        var off = store.library
        off.sources[0].autoUpdateIntervalMinutes = nil
        try store.saveLibrary(off)
        XCTAssertNil(store.subscriptionAutoUpdateRetryDate(forSourceID: "sub"))
    }
}

private final class Round3Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class Round3OfflineURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
