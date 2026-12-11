import Foundation
import XCTest

/// Eighth round: what an editor says when this device cannot fix a line (nothing syncs the devices),
/// an SSH key that was lost is not a login changed elsewhere, one word per picker, the type / mode
/// a reload brings in, the same new WireGuard peer added on both sides, and the core's new words.
/// (The refused session start of item 1 is tested with the store, in `XDialSharedFixPackTests`.)
final class XDialSharedRound8Tests: XCTestCase {
    private typealias R = XDialEditorReload

    // MARK: Item 2 — fixable here or not, and what can be done here

    func testWhatCanBeDoneHereFollowsWhereTheLineComesFrom() {
        var library = XDialLibrary.defaultLibrary()
        library.sources = [
            XDialSource(id: "sub", name: "机场", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a"),
            XDialSource(id: "nolink", name: "旧订阅", kind: XDialConstants.sourceSubscription, url: "  "),
            XDialSource(id: "txt", name: "导入", kind: XDialConstants.sourceImported),
            XDialSource(id: "man", name: "手动", kind: XDialConstants.sourceManual),
            XDialSource(id: "seed", name: "内置", kind: XDialConstants.sourceSeed)
        ]
        func line(_ sourceID: String?) -> XDialLine {
            XDialLine(id: "a", name: "A", sourceID: sourceID, type: XDialConstants.lineTypeTrojan, server: "a.example.com", serverPort: 443)
        }
        typealias Remedy = XDialEditorInputs.LineRemedy
        XCTAssertEqual(XDialEditorInputs.remedy(for: line("sub"), in: library), .updateSubscription(sourceID: "sub", sourceName: "机场"))
        XCTAssertEqual(XDialEditorInputs.remedy(for: line("nolink"), in: library), .deleteAndImportAgain)
        XCTAssertEqual(XDialEditorInputs.remedy(for: line("txt"), in: library), .deleteAndImportAgain)
        XCTAssertEqual(XDialEditorInputs.remedy(for: line("man"), in: library), .deleteAndAddAgain)
        XCTAssertEqual(XDialEditorInputs.remedy(for: line("seed"), in: library), .deleteAndAddAgain)
        XCTAssertEqual(XDialEditorInputs.remedy(for: line(nil), in: library), .deleteAndAddAgain)
        XCTAssertEqual(XDialEditorInputs.remedy(for: line(" "), in: library), .deleteAndAddAgain)
        XCTAssertEqual(XDialEditorInputs.remedy(for: line("gone"), in: library), .deleteAndAddAgain, "来源已删")

        XCTAssertEqual(Remedy.updateSubscription(sourceID: "sub", sourceName: "机场").message, "本机改不了，可以刷新订阅「机场」重新取回这条线路")
        XCTAssertEqual(Remedy.deleteAndImportAgain.message, "本机改不了，可以删除这条线路后重新导入")
        XCTAssertEqual(Remedy.deleteAndAddAgain.message, "本机改不了，可以删除这条线路后重新添加或导入")
        // Never another device, never an ID.
        for remedy in [Remedy.updateSubscription(sourceID: "sub", sourceName: "机场"), .deleteAndImportAgain, .deleteAndAddAgain] {
            XCTAssertFalse(remedy.message.contains("Mac") || remedy.message.contains("iPhone") || remedy.message.contains("sub"),
                           remedy.message)
        }
    }

    func testOnlyFixableHereOrNot() {
        typealias P = XDialEditorProblem
        let detour = P(.detour, "前置代理已被删除，请重新选择或去掉前置代理")
        XCTAssertEqual(XDialEditorInputs.place(for: detour, lineType: XDialConstants.lineTypeTrojan, on: .mac), .thisDevice)
        XCTAssertEqual(XDialEditorInputs.place(for: detour, lineType: XDialConstants.lineTypeWireGuard, on: .iPhone), .thisDevice,
                       "iPhone 能去掉前置代理")
        XCTAssertEqual(XDialEditorInputs.place(for: detour, lineType: XDialConstants.lineTypeTrojan, on: .tv), .notOnThisDevice)
        // One problem the device cannot fix makes the set unfixable here.
        XCTAssertEqual(XDialEditorInputs.place(for: [P(.server, "x"), detour], lineType: XDialConstants.lineTypeTrojan, on: .tv),
                       .notOnThisDevice)
        XCTAssertEqual(XDialEditorInputs.place(for: [P(.server, "x"), detour], lineType: XDialConstants.lineTypeTrojan, on: .iPhone),
                       .thisDevice)
    }

    // MARK: Item 3 — a lost SSH key is not a login changed elsewhere

    private let key = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----\n"

    private func ssh(ref: String? = "cred:s") -> XDialLine {
        XDialLine(id: "s", name: "S", type: XDialConstants.lineTypeSSH, server: "s.example.com", serverPort: 22, credentialRef: ref)
    }

    func testTheSSHLoginIsOnlyKnownWhenTheSecretCanBeRead() {
        XCTAssertEqual(R.sshUsesPrivateKeyIfKnown(ssh(), secrets: ["cred:s": key]), true)
        XCTAssertEqual(R.sshUsesPrivateKeyIfKnown(ssh(), secrets: ["cred:s": "pw"]), false)
        XCTAssertNil(R.sshUsesPrivateKeyIfKnown(ssh(), secrets: [:]), "钥匙串里没有：说不清")
        XCTAssertNil(R.sshUsesPrivateKeyIfKnown(ssh(), secrets: ["cred:s": "  "]))
        XCTAssertEqual(R.sshUsesPrivateKeyIfKnown(ssh(ref: nil), secrets: [:]), false, "没有凭据引用：密码登录")
        var trojan = ssh()
        trojan.type = XDialConstants.lineTypeTrojan
        XCTAssertEqual(R.sshUsesPrivateKeyIfKnown(trojan, secrets: [:]), false)
    }

    func testALostKeyDoesNotBlockTheSave() {
        var edited = ssh()
        edited.server = "s2.example.com"
        // Opened with a key; the keychain lost it meanwhile: no conflict, the save goes on.
        XCTAssertNil(R.typeChangedElsewhere(original: ssh(), openedSecrets: ["cred:s": key], current: ssh(),
                                            currentSecrets: [:], edited: edited, editedUsesSSHPrivateKey: true))
        XCTAssertNil(R.typeChangedElsewhere(original: ssh(), openedSecrets: ["cred:s": key], current: ssh(),
                                            currentSecrets: [:], edited: edited))
        // Lost when opened, a key now: nothing to compare against either.
        XCTAssertNil(R.typeChangedElsewhere(original: ssh(), openedSecrets: [:], current: ssh(),
                                            currentSecrets: ["cred:s": key], edited: edited, editedUsesSSHPrivateKey: false))
        // Both readable and different: still a conflict.
        XCTAssertEqual(R.typeChangedElsewhere(original: ssh(), openedSecrets: ["cred:s": key], current: ssh(),
                                              currentSecrets: ["cred:s": "pw"], edited: edited, editedUsesSSHPrivateKey: true)?.message,
                       "这条线路的认证方式已在别处改为「密码登录」，请先点上方「载入最新值」再修改")
    }

    func testLoadingAfterALostKeySaysNothingAboutALoginChange() {
        let lost = R.credentialOutcomeOfReload(base: ssh(), baseSecrets: ["cred:s": key], latest: ssh(), latestSecrets: [:],
                                               credentialsWereEdited: true)
        XCTAssertFalse(lost.sshLoginChanged)
        XCTAssertFalse(lost.credentialsFollowLibrary)
        XCTAssertNil(lost.notice, "不能说「你之前填的私钥没有带过去」")
        let foundAgain = R.credentialOutcomeOfReload(base: ssh(), baseSecrets: [:], latest: ssh(), latestSecrets: ["cred:s": key],
                                                     credentialsWereEdited: true)
        XCTAssertFalse(foundAgain.sshLoginChanged)
        XCTAssertNil(foundAgain.notice)
        // A real change still says so.
        let changed = R.credentialOutcomeOfReload(base: ssh(), baseSecrets: ["cred:s": "pw"], latest: ssh(),
                                                  latestSecrets: ["cred:s": key], credentialsWereEdited: true)
        XCTAssertTrue(changed.sshLoginChanged)
        XCTAssertEqual(changed.notice, "认证方式已在别处改为「私钥登录」，你之前填的密码没有带过去")
    }

    // MARK: Item 4 — the pickers' words

    func testConflictsUseThePickersWords() {
        let trojan = XDialLine(id: "t", name: "T", type: XDialConstants.lineTypeTrojan, server: "t.example.com", serverPort: 443)
        var socks = trojan
        socks.type = XDialConstants.lineTypeSOCKS
        XCTAssertEqual(R.typeChangedElsewhere(original: trojan, openedSecrets: [:], current: socks, currentSecrets: [:], edited: trojan)?.message,
                       "这条线路的协议已在别处改为「\(XDialConstants.lineTypeDisplayName(XDialConstants.lineTypeSOCKS))」，请先点上方「载入最新值」再修改")
        let manual = XDialLineGroup(id: "g", name: "G", mode: XDialConstants.groupModeSelector, members: ["a"])
        var auto = manual
        auto.mode = XDialConstants.groupModeURLTest
        XCTAssertEqual(R.typeChangedElsewhere(original: manual, current: auto, edited: manual)?.message,
                       "这个线路组的模式已在别处改为「自动测速」，请先点上方「载入最新值」再修改")
        let inline = XDialRuleSet(id: "rs", name: "RS", kind: XDialConstants.ruleSetInline, domains: ["a.com"])
        var remote = inline
        remote.kind = XDialConstants.ruleSetRemote
        XCTAssertEqual(R.typeChangedElsewhere(original: inline, current: remote, edited: inline)?.message,
                       "这个规则集的类型已在别处改为「远程」，请先点上方「载入最新值」再修改")

        var untyped = trojan
        untyped.type = ""
        let problems = XDialEditorValidation.problems(for: untyped, credentials: [:], in: XDialLibrary.defaultLibrary(), isNew: false)
        XCTAssertEqual(problems.filter { $0.field == .type }.map(\.message), ["请选择协议"])
    }

    // MARK: Item 5 — the type / mode a reload brings in

    func testLoadingARuleSetWhoseTypeChangedElsewhere() {
        let inline = XDialRuleSet(id: "rs", name: "RS", kind: XDialConstants.ruleSetInline, domains: ["a.com"])
        var remote = inline
        remote.kind = XDialConstants.ruleSetRemote
        remote.url = "https://example.com/rs.srs"

        let edited = R.ruleSetOutcomeOfReload(base: inline, latest: remote, formKind: XDialConstants.ruleSetInline, contentsWereEdited: true)
        XCTAssertTrue(edited.kindChanged)
        XCTAssertTrue(edited.contentsFollowLibrary)
        XCTAssertEqual(edited.notice, "类型已在别处改为「远程」，你之前填的内容没有带过去")

        let untouched = R.ruleSetOutcomeOfReload(base: inline, latest: remote, formKind: XDialConstants.ruleSetInline, contentsWereEdited: false)
        XCTAssertTrue(untouched.contentsFollowLibrary)
        XCTAssertNil(untouched.notice)
        // The user switched the type here themselves: theirs stays, nothing special.
        let switched = R.ruleSetOutcomeOfReload(base: inline, latest: remote, formKind: XDialConstants.ruleSetRemote, contentsWereEdited: true)
        XCTAssertFalse(switched.kindChanged)
        XCTAssertFalse(switched.contentsFollowLibrary)
        XCTAssertNil(switched.notice)
        // The same type: the usual rule.
        XCTAssertEqual(R.ruleSetOutcomeOfReload(base: inline, latest: inline, formKind: XDialConstants.ruleSetInline, contentsWereEdited: true),
                       R.ReloadKindOutcome(kindChanged: false, notice: nil))
        XCTAssertFalse(R.ruleSetOutcomeOfReload(base: nil, latest: remote, formKind: XDialConstants.ruleSetInline, contentsWereEdited: true).kindChanged)
    }

    func testLoadingAGroupWhoseModeChangedElsewhere() {
        let manual = XDialLineGroup(id: "g", name: "G", mode: XDialConstants.groupModeSelector, members: ["a", "b"], selected: "a")
        var auto = manual
        auto.mode = XDialConstants.groupModeURLTest
        auto.selected = nil
        let edited = R.groupOutcomeOfReload(base: manual, latest: auto, formMode: XDialConstants.groupModeSelector, settingsWereEdited: true)
        XCTAssertTrue(edited.contentsFollowLibrary)
        XCTAssertEqual(edited.notice, "模式已在别处改为「自动测速」，你之前填的设置没有带过去")
        XCTAssertNil(R.groupOutcomeOfReload(base: manual, latest: auto, formMode: XDialConstants.groupModeSelector, settingsWereEdited: false).notice)
        XCTAssertFalse(R.groupOutcomeOfReload(base: manual, latest: auto, formMode: XDialConstants.groupModeURLTest, settingsWereEdited: true).kindChanged)
    }

    // MARK: Item 6 — the same new peer added on both sides

    private func peer(_ server: String, _ key: String, psk: String? = nil, reserved: [UInt8]? = nil) -> XDialWireGuardPeer {
        XDialWireGuardPeer(server: server, serverPort: 51820, publicKey: key, preSharedKeyRef: psk,
                           allowedIPs: ["0.0.0.0/0"], reserved: reserved)
    }

    private func wg(_ peers: [XDialWireGuardPeer]) -> XDialLine {
        var line = XDialLine(id: "wg", name: "WG", sourceID: "src", type: XDialConstants.lineTypeWireGuard)
        line.wireguard = XDialWireGuardOptions(localAddress: ["10.0.0.2/32"], privateKeyRef: "cred:wg", peers: peers)
        return line
    }

    func testTheSameNewPeerOnBothSidesIsOnePeer() {
        let a = peer("a.example.com", "KA", psk: "psk:a")
        let b = peer("b.example.com", "KB")
        // Here: A replaced by X, without a pre-shared key, at the user's own server.
        let xHere = peer("x-here.example.com", "KX")
        // Elsewhere (a refresh): A replaced by the same X, with a pre-shared key and Reserved.
        let xThere = peer("x.example.com", "KX", psk: "psk:x", reserved: [1, 2, 3])

        let merged = XDialEditorMerge.mergingPeers(original: [a, b], edited: [xHere, b], current: [xThere, b])
        XCTAssertEqual(merged.map(\.publicKey), ["KX", "KB"], "不得出现两个公钥相同的 Peer")
        XCTAssertEqual(merged.first?.server, "x-here.example.com", "本页填的以本页为准")
        XCTAssertEqual(merged.first?.preSharedKeyRef, "psk:x", "本页没给的预共享密钥沿用库里的")
        XCTAssertEqual(merged.first?.reserved, [1, 2, 3])

        // Saving: the library's pre-shared key stays, nothing is written or deleted for it.
        let edit = XDialEditorMerge.lineUpdate(original: wg([a, b]), openedSecrets: ["cred:wg": "priv", "psk:a": "pa"],
                                               edited: wg([xHere, b]), editedSecrets: ["cred:wg": "priv"],
                                               current: wg([xThere, b]))
        XCTAssertEqual(edit.line.wireguard?.peers.map(\.publicKey), ["KX", "KB"])
        XCTAssertEqual(edit.line.wireguard?.peers.first?.preSharedKeyRef, "psk:x")
        XCTAssertNil(edit.credentials["psk:x"])

        // A pre-shared key typed here wins.
        let typed = peer("x-here.example.com", "KX", psk: "line:wg:wg-psk")
        let withOwnKey = XDialEditorMerge.mergingPeers(original: [a, b], edited: [typed, b], current: [xThere, b])
        XCTAssertEqual(withOwnKey.map(\.publicKey), ["KX", "KB"])
        XCTAssertEqual(withOwnKey.first?.preSharedKeyRef, "line:wg:wg-psk")

        // Different new peers on the two sides: both stay.
        let y = peer("y.example.com", "KY")
        XCTAssertEqual(XDialEditorMerge.mergingPeers(original: [a, b], edited: [y, b], current: [xThere, b]).map(\.publicKey).sorted(),
                       ["KB", "KX", "KY"])
        // Added on both sides at the end, the user having reordered the rest.
        let both = XDialEditorMerge.mergingPeers(original: [a, b], edited: [b, a, xHere], current: [a, b, xThere])
        XCTAssertEqual(both.map(\.publicKey), ["KB", "KA", "KX"])
        XCTAssertEqual(both.last?.preSharedKeyRef, "psk:x")
    }

    // MARK: Item 7 — the core's new words

    func testTheCoresNewFrontProxyWordsReadWellAndStopRetrying() {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [XDialLine(id: "hk", name: "香港", type: XDialConstants.lineTypeTrojan, server: "hk.example.com",
                                   serverPort: 443, credentialRef: "hk:pw", extra: ["detour": .string("gone")])]
        let raw = "lines[0].extra.detour: 引用的线路或线路组 \"gone\" 不存在，请重新选择或去掉前置代理"
        XCTAssertEqual(CoreErrorHumanizer.humanize(raw, library: library),
                       "线路「香港」的前置代理：引用的线路或线路组不存在，请重新选择或去掉前置代理")
        guard case .terminal = NetworkRecoveryCoordinator.classifyFailure(raw) else {
            return XCTFail("悬空前置代理应停止自动重连")
        }
        let readable = CoreErrorHumanizer.humanize(raw, library: library) ?? raw
        guard case .terminal = NetworkRecoveryCoordinator.classifyFailure(readable) else {
            return XCTFail("改写后也应停止自动重连：\(readable)")
        }
    }

    func testAnExtraOptionInACorePathIsNamed() {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [XDialLine(id: "at", name: "东京", type: XDialConstants.lineTypeAnyTLS, server: "at.example.com",
                                   serverPort: 443, credentialRef: "at:pw", extra: ["tcp_fast_open": .bool(true)])]
        XCTAssertEqual(CoreErrorHumanizer.humanize("lines[0].extra.tcp_fast_open: AnyTLS 线路不支持 TCP 快速打开（TFO）", library: library),
                       "线路「东京」的TCP 快速打开（TFO）：AnyTLS 线路不支持 TCP 快速打开（TFO）")
        // Every name the editors show for an `extra` key, in a core path too.
        for (key, name) in XDialLine.extraKeyDisplayNames {
            let readable = CoreErrorHumanizer.humanize("lines[0].extra.\(key): x", library: library) ?? ""
            XCTAssertTrue(readable.contains(name), "\(key): \(readable)")
        }
    }
}
