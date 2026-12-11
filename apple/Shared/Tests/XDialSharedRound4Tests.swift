import Foundation
import NetworkExtension
import XCTest

/// Fourth round of shared-layer fixes: TUIC with a lost password, WireGuard pre-shared keys matched
/// by peer, bookkeeping fields across a kind switch, a new value winning over "不再使用", no internal
/// IDs in messages, copies never taking another line's secret, the VPN configuration removed while
/// the app runs, and import notes kept apart from warnings.
final class XDialSharedRound4Tests: XCTestCase {
    private typealias M = XDialEditorMerge

    private var tempDirectory: URL!
    private var defaultsSuiteNames: [String] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-round4-tests-\(UUID().uuidString)", isDirectory: true)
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

    @MainActor
    private func makeStore(_ name: String, coreBridge: any CoreDriving = LibboxCoreBridge()) -> AppStore {
        let suiteName = "xdial-round4-\(UUID().uuidString)"
        defaultsSuiteNames.append(suiteName)
        let secretStore = InMemorySecretStore()
        let libraryStore = LibraryStore(
            fileURL: tempDirectory.appendingPathComponent("\(name)/library.enc"),
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil,
            mirrorsLibraryToKeychain: false
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Round4OfflineURLProtocol.self]
        return AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: coreBridge,
            tunnelController: TunnelController(backend: SimulatedTunnelBackend()),
            recoveryCoordinator: NetworkRecoveryCoordinator(
                userDefaults: UserDefaults(suiteName: suiteName)!,
                retryDelays: [0.01],
                pathDebounceInterval: 0,
                wakeSettleDelay: 0
            ),
            urlSession: URLSession(configuration: configuration)
        )
    }

    private func library(_ lines: [XDialLine]) -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.lines = lines
        return library
    }

    private func messages(_ edit: XDialLineEdit, stored: [String: String], in library: XDialLibrary) -> [String] {
        XDialEditorValidation.problems(
            for: edit.line,
            credentials: edit.effectiveCredentials(over: stored),
            in: library,
            isNew: edit.isNew
        ).map(\.message)
    }

    private let uuid = "11111111-2222-3333-4444-555555555555"
    private let key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    private let otherKey = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="

    // MARK: Item 1 — TUIC: UUID on the line, password lost

    private func tuicWithLostPassword() -> XDialLine {
        XDialLine(id: "t1", name: "TUIC", sourceID: "src", type: XDialConstants.lineTypeTUIC,
                  server: "a.example.com", serverPort: 443, credentialRef: "cred:t1", uuid: uuid)
    }

    func testTUICFormThatTookTheUUIDForTheLostPasswordKeepsUUIDAndReference() {
        let original = tuicWithLostPassword()
        // Audit S1: the iOS / tvOS forms saw an empty password field and built a "UUID only" line.
        var edited = original
        edited.uuid = nil
        let edit = M.lineUpdate(original: original, openedSecrets: [:], edited: edited,
                                editedSecrets: ["cred:t1": uuid], current: original)
        XCTAssertEqual(edit.line.uuid, uuid)
        XCTAssertEqual(edit.line.credentialRef, "cred:t1")
        XCTAssertEqual(edit.credentials, [:], "不能把 UUID 写进密码的引用")
        XCTAssertEqual(messages(edit, stored: [:], in: library([original])),
                       ["请重新填写密码：之前保存的值已经不在钥匙串里"])

        // Deleted while open: created again the same way.
        let created = M.lineUpdate(original: original, openedSecrets: [:], edited: edited,
                                   editedSecrets: ["cred:t1": uuid], current: nil)
        XCTAssertTrue(created.isNew)
        XCTAssertEqual(created.line.uuid, uuid)
        XCTAssertEqual(created.line.credentialRef, "cred:t1")
        XCTAssertEqual(created.credentials, [:])

        // "UUID only" chosen explicitly ("不再使用" on the password): that is what is saved.
        let uuidOnly = M.lineUpdate(original: original, openedSecrets: [:], edited: edited,
                                    editedSecrets: ["cred:t1": uuid], current: original,
                                    clearedReferences: ["cred:t1"])
        XCTAssertNil(uuidOnly.line.uuid)
        XCTAssertEqual(uuidOnly.line.credentialRef, "cred:t1")
        XCTAssertEqual(uuidOnly.credentials, ["cred:t1": uuid])
        XCTAssertEqual(messages(uuidOnly, stored: [:], in: library([original])), [])

        // A UUID changed in the form is a change: written as the new UUID-only secret as before.
        let changed = M.lineUpdate(original: original, openedSecrets: [:], edited: edited,
                                   editedSecrets: ["cred:t1": "99999999-2222-3333-4444-555555555555"], current: original)
        XCTAssertEqual(changed.line.uuid, "99999999-2222-3333-4444-555555555555",
                       "仍按 UUID + 丢失的密码处理：改过的 UUID 回到线路上")
        XCTAssertEqual(changed.credentials, [:])
    }

    func testTUICCredentialLayoutForEditors() {
        let lost = tuicWithLostPassword()
        XCTAssertEqual(M.tuicLostPasswordReference(original: lost, openedSecrets: [:]), "cred:t1")
        XCTAssertNil(M.tuicLostPasswordReference(original: lost, openedSecrets: ["cred:t1": "pw"]))
        XCTAssertNil(M.tuicLostPasswordReference(original: nil, openedSecrets: [:]))

        typealias Layout = M.TUICCredentialLayout
        XCTAssertEqual(M.tuicCredentialLayout(uuid: " ", password: "", original: lost, openedSecrets: [:]),
                       Layout(uuid: nil, mainSecret: nil, keepsLostPassword: false))
        XCTAssertEqual(M.tuicCredentialLayout(uuid: uuid, password: "pw", original: lost, openedSecrets: [:]),
                       Layout(uuid: uuid, mainSecret: "pw", keepsLostPassword: false))
        XCTAssertEqual(M.tuicCredentialLayout(uuid: uuid, password: "", original: lost, openedSecrets: [:]),
                       Layout(uuid: uuid, mainSecret: nil, keepsLostPassword: true))
        XCTAssertEqual(M.tuicCredentialLayout(uuid: uuid, password: "", original: lost, openedSecrets: [:],
                                              clearedReferences: ["cred:t1"]),
                       Layout(uuid: nil, mainSecret: uuid, keepsLostPassword: false))
        // Password present and emptied on purpose, or a new line: UUID only.
        XCTAssertEqual(M.tuicCredentialLayout(uuid: uuid, password: "", original: lost, openedSecrets: ["cred:t1": "pw"]),
                       Layout(uuid: nil, mainSecret: uuid, keepsLostPassword: false))
        XCTAssertEqual(M.tuicCredentialLayout(uuid: uuid, password: "", original: nil, openedSecrets: [:]),
                       Layout(uuid: nil, mainSecret: uuid, keepsLostPassword: false))

        // Built as documented, the line is saved unchanged and still asks for the password.
        let layout = M.tuicCredentialLayout(uuid: uuid, password: "", original: lost, openedSecrets: [:])
        var built = lost
        built.uuid = layout.uuid
        let edit = M.lineUpdate(original: lost, openedSecrets: [:], edited: built, editedSecrets: [:], current: lost)
        XCTAssertEqual(edit.line, lost)
        XCTAssertEqual(edit.credentials, [:])
    }

    func testVMessPlainUUIDLeftAloneStaysOnTheLineAndFollowsTheLibrary() {
        let original = XDialLine(id: "v1", name: "VMess", type: XDialConstants.lineTypeVMess,
                                 server: "c.example.com", serverPort: 443, uuid: uuid, security: "auto")
        var current = original
        current.uuid = "99999999-2222-3333-4444-555555555555"
        var edited = original
        edited.uuid = nil
        edited.credentialRef = "line:v1:secret"
        let edit = M.lineUpdate(original: original, openedSecrets: [:], edited: edited,
                                editedSecrets: ["line:v1:secret": uuid], current: current)
        XCTAssertEqual(edit.line.uuid, current.uuid, "刷新改过的 UUID 不能被旧值覆盖")
        XCTAssertNil(edit.line.credentialRef)
        XCTAssertEqual(edit.credentials, [:])
    }

    // MARK: Item 2 — WireGuard pre-shared keys by peer

    private func wireGuard(_ peers: [XDialWireGuardPeer]) -> XDialLine {
        var line = XDialLine(id: "wg", name: "WG", type: XDialConstants.lineTypeWireGuard)
        line.wireguard = XDialWireGuardOptions(localAddress: ["10.0.0.2/32"], privateKeyRef: "cred:wg", peers: peers)
        return line
    }

    private func peer(_ server: String, psk: String?, publicKey: String? = nil) -> XDialWireGuardPeer {
        XDialWireGuardPeer(server: server, serverPort: 51820, publicKey: publicKey ?? key,
                           preSharedKeyRef: psk, allowedIPs: ["0.0.0.0/0"])
    }

    private func psks(_ line: XDialLine) -> [String] {
        (line.wireguard?.peers ?? []).map { "\($0.server):\($0.preSharedKeyRef ?? "-")" }
    }

    func testDeletingAPeerDoesNotHandItsLostKeyToTheNextPeer() {
        // Audit merge WG(a): peer 0's key is lost; the user deletes peer 0.
        let original = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("b", psk: nil)])
        let edited = wireGuard([peer("b", psk: nil)])
        let edit = M.lineUpdate(original: original, openedSecrets: ["cred:wg": key], edited: edited,
                                editedSecrets: ["cred:wg": key], current: original)
        XCTAssertEqual(psks(edit.line), ["b:-"])
        XCTAssertEqual(edit.credentials, ["cred:wg:psk:0": ""])

        // merge2: three peers, the middle one (lost key) deleted: the last one gets nothing.
        let three = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("b", psk: "cred:wg:psk:1"), peer("c", psk: nil)])
        let two = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("c", psk: nil)])
        let stored = ["cred:wg": key, "cred:wg:psk:0": key]
        let saved = M.lineUpdate(original: three, openedSecrets: stored, edited: two,
                                 editedSecrets: ["cred:wg": key, "cred:wg:psk:0": key], current: three)
        XCTAssertEqual(psks(saved.line), ["a:cred:wg:psk:0", "c:-"])
        XCTAssertEqual(saved.credentials, ["cred:wg:psk:1": ""])
    }

    func testClearingAPeersLostKeyClearsThatPeerByReferenceName() {
        // Audit S3: delete peer #2, give up the lost key of peer #3 (which moves up to index 1).
        let original = wireGuard([peer("p0", psk: nil), peer("p1", psk: "r1"), peer("p2", psk: "r2"), peer("p3", psk: "r3")])
        let stored = ["cred:wg": key, "r1": key, "r3": key] // r2 lost
        var edited = original
        edited.wireguard!.peers.remove(at: 1)
        let edit = M.lineUpdate(original: original, openedSecrets: stored, edited: edited,
                                editedSecrets: ["cred:wg": key], current: original, clearedReferences: ["r2"])
        XCTAssertEqual(psks(edit.line), ["p0:-", "p2:-", "p3:r3"])
        XCTAssertEqual(edit.credentials, ["r1": "", "r2": ""])
        XCTAssertEqual(messages(edit, stored: stored, in: library([original])), [])
    }

    func testAPeersMissingKeyMarkerSurvivesTheDeletionOfAnotherPeer() {
        // Audit merge WG(d): peer 0 has its key, peer 1's is lost; the user deletes peer 0 and
        // leaves peer 1 alone. Peer 1 keeps its reference, so the rules still ask for its key.
        let original = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("b", psk: "cred:wg:psk:1", publicKey: otherKey)])
        let stored = ["cred:wg": key, "cred:wg:psk:0": key]
        let edited = wireGuard([peer("b", psk: nil, publicKey: otherKey)])
        let edit = M.lineUpdate(original: original, openedSecrets: stored, edited: edited,
                                editedSecrets: ["cred:wg": key], current: original)
        XCTAssertEqual(psks(edit.line), ["b:cred:wg:psk:1"])
        XCTAssertEqual(edit.credentials, ["cred:wg:psk:0": ""])
        let problems = messages(edit, stored: stored, in: library([original]))
        XCTAssertEqual(problems.count, 1, problems.joined(separator: "\n"))
        XCTAssertTrue(problems.first?.contains("钥匙串") == true, problems.joined(separator: "\n"))
    }

    func testPeersWithoutIdentityArePairedByPositionOnlyWithEachOther() {
        // Peer "x" has no public key: paired by position, but never with a peer that has one.
        let original = wireGuard([peer("x", psk: "rx", publicKey: ""), peer("b", psk: "rb")])
        let stored = ["cred:wg": key, "rb": key] // rx lost
        // The identified peer moved to the front, the one without identity is now second.
        let edited = wireGuard([peer("b", psk: "rb"), peer("x", psk: nil, publicKey: "")])
        let edit = M.lineUpdate(original: original, openedSecrets: stored, edited: edited,
                                editedSecrets: ["cred:wg": key, "rb": key], current: original)
        XCTAssertEqual(psks(edit.line), ["b:rb", "x:-"], "无身份的 Peer 不跨位置继承别人的引用")
        XCTAssertEqual(edit.credentials, ["rx": ""])

        let ids = M.peerCounterparts(
            of: [peer("a", psk: nil, publicKey: ""), peer("b", psk: nil), peer("c", psk: nil, publicKey: otherKey)],
            in: [peer("b", psk: nil), peer("z", psk: nil, publicKey: ""), peer("c", psk: nil, publicKey: otherKey)]
        )
        XCTAssertEqual(ids, [nil, 0, 2])
    }

    // MARK: Item 3 — bookkeeping fields across a kind switch

    func testSwitchingTheProtocolKeepsBookkeepingChangedMeanwhile() {
        let original = XDialLine(id: "l1", name: "原名", sourceID: "src", type: XDialConstants.lineTypeShadowsocks,
                                 server: "a.example.com", serverPort: 443, credentialRef: "cred:l1", method: "aes-256-gcm")
        var current = original
        current.enabled = false // switched off from the list while the editor was open
        current.sourceID = "src-2"
        current.server = "b.example.com"
        var edited = XDialLine(id: "l1", name: "原名", sourceID: "src", type: XDialConstants.lineTypeTrojan,
                               server: "a.example.com", serverPort: 443, credentialRef: "cred:l1")
        edited.tls = XDialTLSOptions(enabled: true, serverName: "sni.example.com")
        let merged = M.mergingLine(original: original, edited: edited, current: current)
        XCTAssertEqual(merged.enabled, false)
        XCTAssertFalse(merged.isEnabled)
        XCTAssertEqual(merged.sourceID, "src-2")
        XCTAssertEqual(merged.server, "b.example.com")
        XCTAssertNil(merged.method, "旧协议的字段仍然丢弃")
        XCTAssertEqual(merged.type, XDialConstants.lineTypeTrojan)

        // Groups: members added meanwhile survive a mode switch.
        let group = XDialLineGroup(id: "g", name: "组", members: ["a"])
        var currentGroup = group
        currentGroup.members = ["a", "b"]
        var editedGroup = group
        editedGroup.mode = XDialConstants.groupModeURLTest
        editedGroup.testURL = "https://www.gstatic.com/generate_204"
        let mergedGroup = M.mergingGroup(original: group, edited: editedGroup, current: currentGroup)
        XCTAssertEqual(mergedGroup.members, ["a", "b"])
        XCTAssertEqual(mergedGroup.mode, XDialConstants.groupModeURLTest)
    }

    // MARK: Item 4 — a new value wins over "不再使用"

    func testTypedValueWinsOverAClearedReference() {
        // Audit S2: Trojan with a lost password, "不再使用", switched to Shadowsocks, password typed.
        let trojan = XDialLine(id: "j1", name: "Trojan", sourceID: "src", type: XDialConstants.lineTypeTrojan,
                               server: "b.example.com", serverPort: 443, credentialRef: "cred:j1")
        var ss = XDialLine(id: "j1", name: "Trojan", sourceID: "src", type: XDialConstants.lineTypeShadowsocks,
                           server: "b.example.com", serverPort: 443, method: "aes-256-gcm")
        ss.credentialRef = "line:j1:secret"
        let edit = M.lineUpdate(original: trojan, openedSecrets: [:], edited: ss,
                                editedSecrets: ["line:j1:secret": "newpass"], current: trojan,
                                clearedReferences: ["cred:j1"])
        XCTAssertEqual(edit.line.credentialRef, "line:j1:secret")
        XCTAssertEqual(edit.credentials, ["cred:j1": "", "line:j1:secret": "newpass"])
        XCTAssertEqual(messages(edit, stored: [:], in: library([trojan])), [])

        // S2b: same, switched to SOCKS with a user name.
        var socks = XDialLine(id: "j1", name: "Trojan", sourceID: "src", type: XDialConstants.lineTypeSOCKS,
                              server: "b.example.com", serverPort: 1080, username: "alice")
        socks.credentialRef = "line:j1:secret"
        let socksEdit = M.lineUpdate(original: trojan, openedSecrets: [:], edited: socks,
                                     editedSecrets: ["line:j1:secret": "s3cret"], current: trojan,
                                     clearedReferences: ["cred:j1"])
        XCTAssertEqual(socksEdit.line.credentialRef, "line:j1:secret")
        XCTAssertEqual(socksEdit.credentials["line:j1:secret"], "s3cret")

        // Same reference name kept by the editor: the typed value is written under it.
        var retyped = trojan
        retyped.server = "c.example.com"
        let sameRef = M.lineUpdate(original: trojan, openedSecrets: [:], edited: retyped,
                                   editedSecrets: ["cred:j1": "pw-2"], current: trojan, clearedReferences: ["cred:j1"])
        XCTAssertEqual(sameRef.line.credentialRef, "cred:j1")
        XCTAssertEqual(sameRef.credentials, ["cred:j1": "pw-2"])

        // Nothing typed: still cleared.
        var empty = trojan
        empty.credentialRef = nil
        let cleared = M.lineUpdate(original: trojan, openedSecrets: [:], edited: empty,
                                   editedSecrets: [:], current: trojan, clearedReferences: ["cred:j1"])
        XCTAssertNil(cleared.line.credentialRef)
        XCTAssertEqual(cleared.credentials, ["cred:j1": ""])
    }

    // MARK: Item 5 — no internal IDs for deleted objects

    func testMessagesAboutDeletedObjectsLeaveTheirIDsOut() {
        var line = XDialLine(id: "a", name: "A", type: XDialConstants.lineTypeSOCKS, server: "a.example.com", serverPort: 1080)
        line.extra = ["detour": .string("gone-1")]
        XCTAssertEqual(XDialEditorValidation.problems(for: line, credentials: [:], in: library([])).map(\.message),
                       ["前置代理已被删除，请重新选择或去掉前置代理"])

        let lib = XDialLibrary.defaultLibrary()
        let scenarioID = lib.scenarios[0].id
        let missingExit = CoreErrorHumanizer.humanize("scenarios[0].final_line_id: 兜底出口 \"gone-1\" 不存在", library: lib)
        XCTAssertNotNil(missingExit)
        XCTAssertFalse(missingExit?.contains("gone-1") ?? true, missingExit ?? "")
        XCTAssertTrue(missingExit?.contains("兜底出口不存在") ?? false, missingExit ?? "")
        let missingScenario = CoreErrorHumanizer.humanize("找不到场景 \"work-1\"", library: lib)
        XCTAssertEqual(missingScenario, "找不到场景")
        // Still a configuration error for automatic reconnection.
        guard case .terminal = NetworkRecoveryCoordinator.classifyFailure(missingScenario ?? "") else {
            return XCTFail("应停止自动重连")
        }
        // An ID the library knows is still named.
        let known = CoreErrorHumanizer.humanize("场景 \"\(scenarioID)\" 不存在", library: lib)
        XCTAssertEqual(known, "场景「\(lib.scenarios[0].name)」不存在")
    }

    @MainActor
    func testStoreMessagesAboutDeletedObjectsLeaveTheirIDsOut() async throws {
        let store = makeStore("deleted-ids")
        await store.bootstrap()
        XCTAssertThrowsError(try store.selectScenario("work-1")) { error in
            XCTAssertFalse(error.localizedDescription.contains("work-1"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("找不到场景"))
        }
        do {
            _ = try await store.refreshSubscription(sourceID: "src-gone", content: Data())
            XCTFail("应当失败")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("src-gone"), error.localizedDescription)
        }
    }

    // MARK: Item 6 — copies never take another line's secret

    func testCopyAvoidsReferencesTheLibraryAlreadyHolds() {
        let hk = XDialLine(id: "hk", name: "香港", type: XDialConstants.lineTypeTrojan,
                           server: "a.example.com", serverPort: 443, credentialRef: "hk:pw")
        // An old or hand-edited library: another line already holds `line:hk-2:secret`.
        let squatter = XDialLine(id: "jp", name: "日本", type: XDialConstants.lineTypeTrojan,
                                 server: "b.example.com", serverPort: 443, credentialRef: "line:hk-2:secret")
        let copy = M.lineCopy(hk, editedSecrets: ["hk:pw": "pw"], newID: "hk-2", in: library([hk, squatter]))
        XCTAssertEqual(copy.line.credentialRef, "line:hk-2:secret:2")
        XCTAssertEqual(copy.credentials, ["line:hk-2:secret:2": "pw"])

        let crowded = M.lineCopy(hk, editedSecrets: ["hk:pw": "pw"], newID: "hk-2",
                                 avoiding: ["line:hk-2:secret", "line:hk-2:secret:2"])
        XCTAssertEqual(crowded.line.credentialRef, "line:hk-2:secret:3")

        // Without anything taken: the usual names.
        XCTAssertEqual(M.lineCopy(hk, editedSecrets: ["hk:pw": "pw"], newID: "hk-2").line.credentialRef, "line:hk-2:secret")
    }

    func testCopyKeepsASecretThatWasLostWhenOpenedAsMissing() {
        // Hysteria2 whose (optional) obfuscation password the keychain lost; the form drops the
        // reference of a lost secret. Saved as a copy (deleted while open), left alone.
        let original = XDialLine(id: "hy", name: "HY", sourceID: "src", type: XDialConstants.lineTypeHysteria2,
                                 server: "a.example.com", serverPort: 443, credentialRef: "hy:pw",
                                 obfsType: "salamander", obfsPasswordRef: "hy:obfs")
        let opened = ["hy:pw": "pw"]
        var edited = original
        edited.obfsPasswordRef = nil
        let squatter = XDialLine(id: "jp", name: "日本", type: XDialConstants.lineTypeTrojan,
                                 server: "b.example.com", serverPort: 443, credentialRef: "line:hy-2:obfs")
        let copy = M.lineCopy(edited, editedSecrets: ["hy:pw": "pw"], fallbackSecrets: opened, newID: "hy-2",
                              in: library([squatter]), original: original)
        XCTAssertEqual(copy.line.credentialRef, "line:hy-2:secret")
        XCTAssertEqual(copy.line.obfsPasswordRef, "line:hy-2:obfs:2", "照常查重")
        XCTAssertEqual(copy.credentials, ["line:hy-2:secret": "pw"], "丢失的值不写")
        XCTAssertEqual(messages(copy, stored: [:], in: library([squatter])),
                       ["请重新填写混淆密码：之前保存的值已经不在钥匙串里"])

        // Given up with "不再使用": the copy does without it.
        let givenUp = M.lineCopy(edited, editedSecrets: ["hy:pw": "pw"], fallbackSecrets: opened, newID: "hy-2",
                                 in: library([]), original: original, clearedReferences: ["hy:obfs"])
        XCTAssertNil(givenUp.line.obfsPasswordRef)
        // Typed again: copied with the new value.
        var retyped = original
        retyped.obfsPasswordRef = "hy:obfs"
        let typed = M.lineCopy(retyped, editedSecrets: ["hy:pw": "pw", "hy:obfs": "ob"], fallbackSecrets: opened,
                               newID: "hy-2", in: library([]), original: original, clearedReferences: ["hy:obfs"])
        XCTAssertEqual(typed.credentials, ["line:hy-2:secret": "pw", "line:hy-2:obfs": "ob"])
        // Without the opened line: as before (the form's references only).
        XCTAssertNil(M.lineCopy(edited, editedSecrets: ["hy:pw": "pw"], fallbackSecrets: opened, newID: "hy-2",
                                in: library([])).line.obfsPasswordRef)

        // WireGuard: the lost key of the peer that is still there, after another peer was deleted.
        let wg = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("b", psk: "cred:wg:psk:1", publicKey: otherKey)])
        let wgEdited = wireGuard([peer("b", psk: nil, publicKey: otherKey)])
        let wgCopy = M.lineCopy(wgEdited, editedSecrets: ["cred:wg": key], fallbackSecrets: ["cred:wg": key, "cred:wg:psk:0": key],
                                newID: "wg-2", in: library([]), original: wg)
        XCTAssertEqual(psks(wgCopy.line), ["b:line:wg-2:wg-psk"])
        XCTAssertEqual(wgCopy.credentials, ["line:wg-2:wg-priv": key])

        // TUIC with a lost password, form put the UUID in its place: UUID stays, password missing.
        let tuic = tuicWithLostPassword()
        var tuicEdited = tuic
        tuicEdited.uuid = nil
        let tuicCopy = M.lineCopy(tuicEdited, editedSecrets: ["cred:t1": uuid], newID: "t2", in: library([]), original: tuic)
        XCTAssertEqual(tuicCopy.line.uuid, uuid)
        XCTAssertEqual(tuicCopy.line.credentialRef, "line:t2:secret")
        XCTAssertEqual(tuicCopy.credentials, [:])
    }

    @MainActor
    func testCreatingALineNeverOverwritesAnotherLinesSecret() async throws {
        let store = makeStore("create-separates")
        await store.bootstrap()
        let squatter = XDialLine(id: "jp", name: "日本", type: XDialConstants.lineTypeTrojan,
                                 server: "b.example.com", serverPort: 443, credentialRef: "line:hk-2:secret",
                                 tls: XDialTLSOptions(enabled: true, serverName: "b.example.com"))
        try store.createLine(squatter, credentials: ["line:hk-2:secret": "pw-jp"])

        var copy = squatter
        copy.id = "hk-2"
        copy.name = "香港 2"
        try store.createLine(copy, credentials: ["line:hk-2:secret": "pw-hk"])
        XCTAssertEqual(store.credentials["line:hk-2:secret"], "pw-jp", "别的线路的密钥不能被覆盖")
        let created = try XCTUnwrap(store.library.lines.first { $0.id == "hk-2" })
        XCTAssertEqual(created.credentialRef, "line:hk-2:secret:2")
        XCTAssertEqual(store.credentials["line:hk-2:secret:2"], "pw-hk")

        // Pointing at it without a value shares it, as before.
        var sharing = squatter
        sharing.id = "hk-3"
        sharing.name = "香港 3"
        try store.createLine(sharing, credentials: [:])
        XCTAssertEqual(store.library.lines.first { $0.id == "hk-3" }?.credentialRef, "line:hk-2:secret")
        XCTAssertEqual(store.credentials["line:hk-2:secret"], "pw-jp")
    }

    // MARK: Item 7 — the VPN configuration removed while the app runs

    func testFailedUpdateOfARemovedConfigurationIsJudgedAsACreation() {
        let readWrite = NSError(domain: NEVPNErrorDomain, code: NEVPNError.Code.configurationReadWriteFailed.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "IPC failed"])
        // Gone from the system preferences: the "update" re-created it and the dialog was refused.
        guard case TunnelControllerError.vpnPermissionDenied = TunnelControllerError.mappingPreferencesSaveError(
            readWrite, creatingConfiguration: false, configurationStillExists: false
        ) else {
            return XCTFail("配置已被删除时，保存失败应按“新建被拒”处理")
        }
        // Still there, or not known: an ordinary, retryable failure.
        for stillExists in [true, nil] as [Bool?] {
            guard case TunnelControllerError.vpnConfigurationSaveFailed = TunnelControllerError.mappingPreferencesSaveError(
                readWrite, creatingConfiguration: false, configurationStillExists: stillExists
            ) else {
                return XCTFail("配置仍在时应可重试：\(String(describing: stillExists))")
            }
        }
        // Other errors pass through.
        let other = NSError(domain: NSCocoaErrorDomain, code: 1)
        XCTAssertTrue((TunnelControllerError.mappingPreferencesSaveError(other, creatingConfiguration: false,
                                                                         configurationStillExists: false) as NSError) === other)
        XCTAssertTrue(TunnelControllerError.isPreferencesError(readWrite))
        XCTAssertFalse(TunnelControllerError.isPreferencesError(other))
        guard case .terminal = NetworkRecoveryCoordinator.classifyFailure(
            TunnelControllerError.vpnPermissionDenied("IPC failed").localizedDescription
        ) else {
            return XCTFail("被拒应停止自动重连")
        }
    }

    // MARK: Item 8 — import notes apart from warnings

    func testResultsDecodeNotesWhenPresent() throws {
        let libraryJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(XDialLibrary.defaultLibrary()))
        let source: [String: Any] = ["id": "s", "name": "机场", "kind": XDialConstants.sourceSubscription]
        func data(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object)
        }
        let refresh = try JSONDecoder().decode(SubscriptionRefreshResult.self, from: data([
            "library": libraryJSON, "warnings": ["w"], "notes": ["n1", "n2"]
        ]))
        XCTAssertEqual(refresh.warnings, ["w"])
        XCTAssertEqual(refresh.notes, ["n1", "n2"])
        let olderCore = try JSONDecoder().decode(SubscriptionRefreshResult.self, from: data(["library": libraryJSON]))
        XCTAssertEqual(olderCore.notes, [])

        let imported = try JSONDecoder().decode(SubscriptionImportApplyResult.self, from: data([
            "library": libraryJSON, "source": source, "imported_lines": 1, "notes": ["n"]
        ]))
        XCTAssertEqual(imported.notes, ["n"])
        XCTAssertEqual(imported.warnings, [])
    }

    @MainActor
    func testImportAndRefreshReportNotesApartFromWarnings() async throws {
        let bridge = Round4NotesBridge()
        let store = makeStore("notes", coreBridge: bridge)
        await store.bootstrap()
        let subscription = "trojan://pw-1@hk1.example.com:443?sni=hk1.example.com#HK"

        bridge.set(warnings: ["节点「x」已停用：不支持"], notes: ["线路组「组」已加入 1 个新节点", "来源已存在"])
        let first = try store.importSubscription(content: Data(subscription.utf8), sourceName: "机场",
                                                 sourceURL: "https://sub.example.com/a", linesOnly: true)
        XCTAssertEqual(first.notes, ["线路组「组」已加入 1 个新节点", "来源已存在"])
        XCTAssertEqual(store.lastSubscriptionWarningReport?.warnings, ["节点「x」已停用：不支持"])
        XCTAssertEqual(store.lastSubscriptionNotes?.notes, ["线路组「组」已加入 1 个新节点", "来源已存在"])
        XCTAssertEqual(store.lastSubscriptionNotes?.operation, .imported)
        // Round 5: the notice tells the result only; warnings and notes have their own banners.
        XCTAssertEqual(store.lastNotice, "已导入 1 条线路")

        // Notes only: no warnings anywhere, nothing counted as one.
        bridge.set(warnings: [], notes: ["来源已存在"])
        _ = try store.importSubscription(content: Data(subscription.utf8), sourceName: "机场",
                                         sourceURL: "https://sub.example.com/a", linesOnly: true)
        XCTAssertNil(store.lastSubscriptionWarningReport)
        XCTAssertEqual(store.lastSubscriptionNotes?.notes, ["来源已存在"])
        XCTAssertEqual(store.lastNotice, "已导入 1 条线路")
        XCTAssertFalse(store.lastNotice?.contains("警告") ?? true)

        // A manual refresh without any clears both; with notes it reports them.
        let sourceID = try XCTUnwrap(store.library.sources.first?.id)
        bridge.set(warnings: [], notes: [])
        _ = try await store.refreshSubscription(sourceID: sourceID, content: Data(subscription.utf8))
        XCTAssertNil(store.lastSubscriptionNotes)
        XCTAssertEqual(store.lastNotice, "已刷新订阅「机场」")
        bridge.set(warnings: [], notes: ["从旧版迁移来的 1 个节点已对应到订阅里的节点"])
        let refreshed = try await store.refreshSubscription(sourceID: sourceID, content: Data(subscription.utf8))
        XCTAssertEqual(refreshed.notes, ["从旧版迁移来的 1 个节点已对应到订阅里的节点"])
        XCTAssertEqual(store.lastSubscriptionNotes?.operation, .refreshed)
        XCTAssertEqual(store.lastNotice, "已刷新订阅「机场」")
        store.clearSubscriptionNotes()
        XCTAssertNil(store.lastSubscriptionNotes)
    }
}

/// The real core, with the warnings and notes of imports and refreshes set by the test.
private final class Round4NotesBridge: CoreDriving, @unchecked Sendable {
    private let base = LibboxCoreBridge()
    private let lock = NSLock()
    private var warnings: [String] = []
    private var notes: [String] = []

    func set(warnings: [String], notes: [String]) {
        lock.lock()
        defer { lock.unlock() }
        self.warnings = warnings
        self.notes = notes
    }

    private func reported() -> (warnings: [String], notes: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (warnings, notes)
    }

    func validateLibrary(_ library: XDialLibrary) throws {
        try base.validateLibrary(library)
    }

    func compileScenario(_ library: XDialLibrary, credentials: [String: String], scenarioID: String,
                         workingDir: String, includeLocalPort: Bool) throws -> CompiledScenarioPayload {
        try base.compileScenario(library, credentials: credentials, scenarioID: scenarioID,
                                 workingDir: workingDir, includeLocalPort: includeLocalPort)
    }

    func compileScenarioWithOptions(_ library: XDialLibrary, credentials: [String: String], scenarioID: String,
                                    workingDir: String, ruleSetCacheDir: String, enableTUN: Bool,
                                    includeLocalPort: Bool, materializeLocalRuleSets: Bool) throws -> CompiledScenarioPayload {
        try base.compileScenarioWithOptions(library, credentials: credentials, scenarioID: scenarioID,
                                            workingDir: workingDir, ruleSetCacheDir: ruleSetCacheDir, enableTUN: enableTUN,
                                            includeLocalPort: includeLocalPort, materializeLocalRuleSets: materializeLocalRuleSets)
    }

    func computeRuntimeFingerprintWithOptions(_ library: XDialLibrary, credentials: [String: String], scenarioID: String,
                                              workingDir: String, ruleSetCacheDir: String, enableTUN: Bool,
                                              includeLocalPort: Bool, materializeLocalRuleSets: Bool) throws -> String {
        try base.computeRuntimeFingerprintWithOptions(library, credentials: credentials, scenarioID: scenarioID,
                                                      workingDir: workingDir, ruleSetCacheDir: ruleSetCacheDir,
                                                      enableTUN: enableTUN, includeLocalPort: includeLocalPort,
                                                      materializeLocalRuleSets: materializeLocalRuleSets)
    }

    func explainTarget(_ library: XDialLibrary, scenarioID: String, target: String) throws -> ExplainReport {
        try base.explainTarget(library, scenarioID: scenarioID, target: target)
    }

    func parseSubscription(content: Data, sourceID: String, sourceName: String, sourceURL: String,
                           linesOnly: Bool) throws -> SubscriptionImportResult {
        try base.parseSubscription(content: content, sourceID: sourceID, sourceName: sourceName,
                                   sourceURL: sourceURL, linesOnly: linesOnly)
    }

    func refreshSubscription(library: XDialLibrary, credentials: [String: String], sourceID: String,
                             content: Data) throws -> SubscriptionRefreshResult {
        var result = try base.refreshSubscription(library: library, credentials: credentials, sourceID: sourceID, content: content)
        (result.warnings, result.notes) = reported()
        return result
    }

    func importSubscriptionToLibrary(library: XDialLibrary, credentials: [String: String], content: Data,
                                     sourceName: String, sourceURL: String, linesOnly: Bool) throws -> SubscriptionImportApplyResult {
        var result = try base.importSubscriptionToLibrary(library: library, credentials: credentials, content: content,
                                                          sourceName: sourceName, sourceURL: sourceURL, linesOnly: linesOnly)
        (result.warnings, result.notes) = reported()
        return result
    }

    func migrateLegacyVault(encryptedData: Data, keyData: Data) throws -> MigrationSummary {
        try base.migrateLegacyVault(encryptedData: encryptedData, keyData: keyData)
    }
}

/// Every request fails at once: tests never reach the network.
private final class Round4OfflineURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
