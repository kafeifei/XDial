import Foundation
import XCTest

/// Sixth round of shared-layer fixes: a WireGuard peer that REPLACED another inherits nothing from
/// it (R1–R10), port hopping on a single port, a default scenario the user renamed is the user's
/// own, peers merged one by one (S5c), and the pure functions behind "已在别处更新 / 载入最新值"
/// (S1, S2, S5c, S7, S17, S18, S19).
final class XDialSharedRound6Tests: XCTestCase {
    private typealias M = XDialEditorMerge
    private typealias R = XDialEditorReload

    private let kA = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    private let kB = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA="
    private let kC = "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCA="
    private let kN = "NNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNA="
    private let lostSingle = "请重新填写Peer 预共享密钥：之前保存的值已经不在钥匙串里"
    private func lost(_ number: Int) -> String {
        "请重新填写第 \(number) 个 Peer 的预共享密钥：之前保存的值已经不在钥匙串里"
    }

    private func peer(_ server: String, port: UInt16 = 51820, psk: String? = nil, key: String,
                      keepalive: UInt16? = nil) -> XDialWireGuardPeer {
        var peer = XDialWireGuardPeer(server: "\(server).example.com", serverPort: port, publicKey: key,
                                      preSharedKeyRef: psk, allowedIPs: ["0.0.0.0/0"])
        peer.persistentKeepalive = keepalive
        return peer
    }

    private func wg(_ peers: [XDialWireGuardPeer]) -> XDialLine {
        var line = XDialLine(id: "wg", name: "WG", sourceID: "src", type: XDialConstants.lineTypeWireGuard)
        line.wireguard = XDialWireGuardOptions(localAddress: ["10.0.0.2/32"], privateKeyRef: "cred:wg", peers: peers)
        return line
    }

    private func library(_ lines: [XDialLine]) -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.lines = lines
        return library
    }

    /// "server:keyLetter:pskRef" per peer.
    private func peers(_ line: XDialLine) -> [String] {
        (line.wireguard?.peers ?? []).map { peer in
            let host = peer.server.replacingOccurrences(of: ".example.com", with: "")
            return "\(host):\(peer.publicKey.prefix(1)):\(peer.preSharedKeyRef ?? "-")"
        }
    }

    private func messages(_ edit: XDialLineEdit, stored: [String: String], in library: XDialLibrary) -> [String] {
        XDialEditorValidation.problems(for: edit.line, credentials: edit.effectiveCredentials(over: stored),
                                       in: library, isNew: edit.isNew).map(\.message)
    }

    private func save(_ original: XDialLine, stored: [String: String], edited: XDialLine) -> XDialLineEdit {
        M.lineUpdate(original: original, openedSecrets: stored, edited: edited,
                     editedSecrets: ["cred:wg": kA], current: original)
    }

    // MARK: Item 1 — a peer that replaced another inherits nothing from it (R1–R10)

    func testR1R2AReplacedOnlyPeerInheritsNothing() {
        // R1: its pre-shared key lost; deleted, a new peer (other key, other server) added.
        let original = wg([peer("x", psk: "psk-x", key: kA)])
        let lostStored = ["cred:wg": kA]
        let replaced = save(original, stored: lostStored, edited: wg([peer("y", key: kB)]))
        XCTAssertEqual(peers(replaced.line), ["y:B:-"])
        XCTAssertEqual(replaced.credentials, ["psk-x": ""])
        XCTAssertEqual(messages(replaced, stored: lostStored, in: library([original])), [], "新 Peer 没有预共享密钥，不能要求重填")

        // R2: the same with the key stored: not handed to the new peer.
        let stored = ["cred:wg": kA, "psk-x": kC]
        let replacedStored = save(original, stored: stored, edited: wg([peer("y", key: kB)]))
        XCTAssertEqual(peers(replacedStored.line), ["y:B:-"])
        XCTAssertEqual(replacedStored.credentials, ["psk-x": ""])
    }

    func testR3ASecondPeerReplacedInPlace() {
        let original = wg([peer("a", psk: "psk-a", key: kA), peer("b", psk: "psk-b", key: kB)])
        let stored = ["cred:wg": kA]
        let edit = save(original, stored: stored, edited: wg([peer("a", key: kA), peer("c", key: kC)]))
        XCTAssertEqual(peers(edit.line), ["a:A:psk-a", "c:C:-"])
        XCTAssertEqual(edit.credentials, ["psk-b": ""])
        XCTAssertEqual(messages(edit, stored: stored, in: library([original])), [lost(1)])
    }

    func testR4SwappedAndOneRekeyedKeepsBothLostMarks() {
        let original = wg([peer("a", psk: "psk-a", key: kA), peer("b", psk: "psk-b", key: kB)])
        let stored = ["cred:wg": kA]
        let edit = save(original, stored: stored, edited: wg([peer("b", key: kC), peer("a", key: kA)]))
        XCTAssertEqual(peers(edit.line), ["b:C:psk-b", "a:A:psk-a"], "换了公钥的 B 靠服务器认出来")
        XCTAssertEqual(edit.credentials, [:], "B 的预共享密钥引用不能被静默删除")
        XCTAssertEqual(messages(edit, stored: stored, in: library([original])), [lost(1), lost(2)])
    }

    func testR5R6R7SharedPublicKeyWithServerEditedAndPeersAddedOrDeleted() {
        let original = wg([peer("a", psk: "psk-a", key: kA), peer("b", psk: "psk-b", key: kA)])
        let stored = ["cred:wg": kA]

        // R5: server of the first edited AND the second deleted.
        let deleted = save(original, stored: stored, edited: wg([peer("a2", key: kA)]))
        XCTAssertEqual(peers(deleted.line), ["a2:A:psk-a"])
        XCTAssertEqual(deleted.credentials, ["psk-b": ""])
        XCTAssertEqual(messages(deleted, stored: stored, in: library([original])), [lostSingle])

        // R6: server of the first edited AND a peer added.
        let added = save(original, stored: stored, edited: wg([peer("a2", key: kA), peer("b", key: kA), peer("c", key: kA)]))
        XCTAssertEqual(peers(added.line), ["a2:A:psk-a", "b:A:psk-b", "c:A:-"])
        XCTAssertEqual(added.credentials, [:])
        XCTAssertEqual(messages(added, stored: stored, in: library([original])), [lost(1), lost(2)])

        // R7: server edited only.
        let edited = save(original, stored: stored, edited: wg([peer("a2", key: kA), peer("b", key: kA)]))
        XCTAssertEqual(peers(edited.line), ["a2:A:psk-a", "b:A:psk-b"])
        XCTAssertEqual(edited.credentials, [:])
        XCTAssertEqual(messages(edited, stored: stored, in: library([original])), [lost(1), lost(2)])
    }

    func testR8R9R10PeerCounterparts() {
        // R8: one on each side, nothing in common: a new peer, also as the only one left.
        XCTAssertEqual(M.peerCounterparts(of: [peer("y", key: kB)], in: [peer("x", key: kA)]), [nil])
        // R9: swapped, and B rekeyed: B found by its server, A by its key.
        XCTAssertEqual(
            M.peerCounterparts(of: [peer("b", key: kC), peer("a", key: kA)], in: [peer("a", key: kA), peer("b", key: kB)]),
            [1, 0]
        )
        // R10: the first replaced (C for A) with as many peers on both sides.
        XCTAssertEqual(
            M.peerCounterparts(of: [peer("c", key: kC), peer("b", key: kB)], in: [peer("a", key: kA), peer("b", key: kB)]),
            [nil, 1]
        )
        // Only one identity part edited: still the same peer, in place or moved.
        XCTAssertEqual(M.peerCounterparts(of: [peer("x", port: 4500, key: kA)], in: [peer("a", key: kA)]), [0], "换服务器和端口")
        XCTAssertEqual(M.peerCounterparts(of: [peer("a", key: kB)], in: [peer("a", key: kA)]), [0], "只换公钥")
        XCTAssertEqual(M.peerCounterparts(of: [peer("a", port: 1, key: kB)], in: [peer("a", key: kA)]), [nil], "公钥和端口都换了")
        // Moved and rekeyed, with a new peer in its old place.
        XCTAssertEqual(
            M.peerCounterparts(of: [peer("n", key: kN), peer("b", key: kC)], in: [peer("b", key: kB), peer("z", key: kA)]),
            [nil, 0]
        )
    }

    // MARK: Item 2 — a single port is shown as one port

    func testPortHoppingShowsASinglePortOnce() throws {
        func hopping(_ ports: AnyCodableValue) -> XDialPortHopping? {
            var line = XDialLine(id: "h", name: "H", type: XDialConstants.lineTypeHysteria2, server: "h.example.com", serverPort: 443)
            line.extra = ["server_ports": ports, "hop_interval": .string("30s")]
            return line.hysteria2PortHopping
        }
        XCTAssertEqual(hopping(.string("443:443"))?.portsText, "443")
        XCTAssertEqual(hopping(.array([.string("443:443"), .string("8443:8443")]))?.portsText, "443、8443")
        XCTAssertEqual(hopping(.string("443-443"))?.portsText, "443")
        XCTAssertEqual(hopping(.string("20000:30000"))?.portsText, "20000–30000")
        XCTAssertEqual(hopping(.string("443,8443,20000:30000"))?.portsText, "443、8443、20000–30000")
        XCTAssertEqual(hopping(.array([.string("20000:30000,40000:41000")]))?.portsText, "20000–30000、40000–41000")
        XCTAssertEqual(
            hopping(.array([.string("443:443")]))?.summary,
            "已启用端口跳跃（443，每 30 秒换一次）：连接时只使用跳跃端口，「端口」一栏的端口不参与连接"
        )
        XCTAssertNil(hopping(.string(",")), "只有分隔符等于没填")
    }

    // MARK: Item 3 — a default scenario the user touched is the user's own

    func testARenamedDefaultScenarioIsNotPristine() {
        var renamed = XDialLibrary.defaultLibrary()
        XCTAssertTrue(renamed.hasOnlyPristineDefaultScenario)
        renamed.scenarios[0].name = "我的场景"
        XCTAssertFalse(renamed.hasOnlyPristineDefaultScenario)
        XCTAssertNil(renamed.activateImportedSubscription(sourceID: "sub-x", hadOnlyPristineDefaultScenario: renamed.hasOnlyPristineDefaultScenario))
        XCTAssertEqual(renamed.scenarios[0].name, "我的场景")
        XCTAssertEqual(renamed.scenarios[0].finalLineID, XDialConstants.lineDirect)
    }

    // MARK: Item 4 — peers merged one by one

    func testS5cAPeerChangedElsewhereKeepsThatChangeWhenTheUserEditedAnother() {
        let original = wg([peer("p0", key: kA), peer("p1", key: kB)])
        var current = original
        current.wireguard!.peers[1].server = "p1-moved.example.com"
        let edited = wg([peer("p0", key: kA, keepalive: 25), peer("p1", key: kB)])
        let edit = M.lineUpdate(original: original, openedSecrets: ["cred:wg": kA], edited: edited,
                                editedSecrets: ["cred:wg": kA], current: current)
        XCTAssertEqual(peers(edit.line), ["p0:A:-", "p1-moved:B:-"])
        XCTAssertEqual(edit.line.wireguard?.peers[0].persistentKeepalive, 25)
        XCTAssertEqual(edit.credentials, [:])
    }

    func testS21ARefreshThatDroppedAPeerAndRenumberedTheKeysIsFollowed() {
        // Clash names pre-shared key references by position: the refresh dropped B, C's key moved to psk:1.
        let original = wg([peer("A", psk: "psk:0", key: kA), peer("B", psk: "psk:1", key: kB), peer("C", psk: "psk:2", key: kC)])
        let current = wg([peer("A", psk: "psk:0", key: kA), peer("C", psk: "psk:1", key: kC)])
        var edited = original
        edited.wireguard!.peers[0].persistentKeepalive = 25
        let opened = ["cred:wg": kA, "psk:0": kA, "psk:1": kB, "psk:2": kC]
        let edit = M.lineUpdate(original: original, openedSecrets: opened, edited: edited, editedSecrets: opened, current: current)
        XCTAssertEqual(peers(edit.line), ["A:A:psk:0", "C:C:psk:1"], "B 跟随刷新删掉，C 用它现在的密钥")
        XCTAssertEqual(edit.line.wireguard?.peers[0].persistentKeepalive, 25)
        XCTAssertEqual(edit.credentials, [:])
        let after = ["cred:wg": kA, "psk:0": kA, "psk:1": kC]
        XCTAssertEqual(messages(edit, stored: after, in: library([current])), [])
    }

    func testPeersAddedAndDeletedOnEitherSide() {
        let original = wg([peer("a", psk: "r-a", key: kA), peer("b", psk: "r-b", key: kB), peer("c", key: kC)])
        // Elsewhere: b's server moved, c deleted, x added after a.
        let current = wg([peer("a", psk: "r-a", key: kA), peer("x", psk: "r-x", key: kN),
                          peer("b2", psk: "r-b", key: kB)])
        // The user: b deleted, a peer n added at the end.
        let edited = wg([peer("a", psk: "r-a", key: kA), peer("c", key: kC),
                         peer("n", key: "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMA=")])
        let secrets = ["cred:wg": kA, "r-a": kA, "r-b": kB]
        let edit = M.lineUpdate(original: original, openedSecrets: secrets, edited: edited, editedSecrets: secrets, current: current)
        // b: deleted by the user although changed elsewhere; c: deleted elsewhere, left alone here;
        // x: added elsewhere, kept with its key; n: the user's.
        XCTAssertEqual(peers(edit.line), ["a:A:r-a", "x:N:r-x", "n:M:-"])
        XCTAssertEqual(edit.credentials, ["r-b": ""])

        // A peer deleted elsewhere that the user edited stays, as edited.
        let editedC = wg([peer("a", psk: "r-a", key: kA), peer("b", psk: "r-b", key: kB), peer("c", port: 9, key: kC)])
        let kept = M.lineUpdate(original: original, openedSecrets: secrets, edited: editedC, editedSecrets: secrets, current: current)
        XCTAssertEqual(peers(kept.line), ["a:A:r-a", "x:N:r-x", "b2:B:r-b", "c:C:-"])
        XCTAssertEqual(kept.line.wireguard?.peers.last?.serverPort, 9)
    }

    func testPeerMergeOrderAndTheTwoTrivialCases() {
        let original = [peer("a", key: kA), peer("b", key: kB)]
        let current = [peer("a", key: kA), peer("x", key: kN), peer("b", port: 1, key: kB)]
        // Nothing edited: current; nothing changed elsewhere: edited.
        XCTAssertEqual(M.mergingPeers(original: original, edited: original, current: current), current)
        let edited = [peer("b", key: kB), peer("a", key: kA, keepalive: 5)]
        XCTAssertEqual(M.mergingPeers(original: original, edited: edited, current: original), edited)
        // The user reordered: their order, x after a (where it is in current), b with current's port.
        let reordered = M.mergingPeers(original: original, edited: edited, current: current)
        XCTAssertEqual(reordered.map(\.server), ["b.example.com", "a.example.com", "x.example.com"])
        XCTAssertEqual(reordered[0].serverPort, 1)
        XCTAssertEqual(reordered[1].persistentKeepalive, 5)
        // Not reordered: current's order, the user's new peer after the peer before it in the editor
        // (behind x, which follows that peer in current).
        let added = [peer("a", key: kA), peer("n", key: "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMA="), peer("b", key: kB)]
        XCTAssertEqual(M.mergingPeers(original: original, edited: added, current: current).map(\.server),
                       ["a.example.com", "x.example.com", "n.example.com", "b.example.com"])
        let front = [peer("n", key: "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMA="), peer("a", key: kA), peer("b", key: kB)]
        XCTAssertEqual(M.mergingPeers(original: original, edited: front, current: current).map(\.server),
                       ["n.example.com", "a.example.com", "x.example.com", "b.example.com"])
    }

    // MARK: Item 5 — reload helpers

    func testStoredSecretsAndS18ASecretGoneWhileEditingIsWrittenBackFromTheField() {
        var line = XDialLine(id: "t1", name: "Trojan", type: XDialConstants.lineTypeTrojan,
                             server: "t.example.com", serverPort: 443, credentialRef: "cred:t1")
        line.tls = XDialTLSOptions(enabled: true)
        XCTAssertEqual(R.storedSecrets(of: line, in: ["cred:t1": "pw", "other": "x"]), ["cred:t1": "pw"])
        XCTAssertEqual(R.storedSecrets(of: line, in: ["cred:t1": ""]), [:], "空值等于没有")
        XCTAssertEqual(R.storedSecrets(of: nil, in: ["cred:t1": "pw"]), [:])

        let opened = ["cred:t1": "pw"]
        let now: [String: String] = [:] // gone from the keychain while the editor was open
        // As before: the field still shows "pw", counted as untouched, the rules ask for it.
        let before = M.lineUpdate(original: line, openedSecrets: opened, edited: line, editedSecrets: ["cred:t1": "pw"], current: line)
        XCTAssertEqual(before.credentials, [:])
        XCTAssertTrue(messages(before, stored: now, in: library([line])).contains { $0.hasPrefix("请重新填写密码") })

        let forMerge = R.storedSecretsForMerge(opened: opened, currentLine: line, credentials: now)
        XCTAssertEqual(forMerge, [:])
        let after = M.lineUpdate(original: line, openedSecrets: forMerge, edited: line, editedSecrets: ["cred:t1": "pw"], current: line)
        XCTAssertEqual(after.credentials, ["cred:t1": "pw"], "框里显示的值写回去")
        XCTAssertFalse(messages(after, stored: now, in: library([line])).contains { $0.hasPrefix("请重新填写") })

        // Still in the keychain (possibly refreshed): kept, so an untouched field writes nothing.
        XCTAssertEqual(R.storedSecretsForMerge(opened: opened, currentLine: line, credentials: ["cred:t1": "pw2"]), opened)
        // No longer used by the line, or the line deleted: kept as well.
        var noRef = line
        noRef.credentialRef = nil
        XCTAssertEqual(R.storedSecretsForMerge(opened: opened, currentLine: noRef, credentials: now), opened)
        XCTAssertEqual(R.storedSecretsForMerge(opened: opened, currentLine: nil, credentials: now), opened)
        XCTAssertEqual(R.storedSecretsForMerge(opened: opened, currentLine: line, keychainHas: { _ in false }), [:])
    }

    func testS1ClearedReferencesAfterReload() {
        var line = XDialLine(id: "h1", name: "HY2", type: XDialConstants.lineTypeHysteria2,
                             server: "hy.example.com", serverPort: 443, credentialRef: "cred:h1")
        line.tls = nil
        // "不再使用" for the lost password; a refresh writes it back and moves the port; loaded.
        var latest = line
        latest.serverPort = 8443
        let latestSecrets = R.storedSecrets(of: latest, in: ["cred:h1": "pw-from-refresh"])
        let cleared = R.clearedReferencesAfterReload(cleared: ["cred:h1"], line: latest, secrets: latestSecrets)
        XCTAssertEqual(cleared, [])
        let saved = M.lineUpdate(original: latest, openedSecrets: latestSecrets, edited: latest,
                                 editedSecrets: ["cred:h1": "pw-from-refresh"], current: latest, clearedReferences: cleared)
        XCTAssertEqual(saved.line.credentialRef, "cred:h1")
        XCTAssertEqual(saved.credentials, [:], "表单显示的密码保存后还在")

        // Still lost after the load: stays. No longer used: goes.
        XCTAssertEqual(R.clearedReferencesAfterReload(cleared: ["cred:h1"], line: latest, secrets: [:]), ["cred:h1"])
        var noRef = latest
        noRef.credentialRef = nil
        XCTAssertEqual(R.clearedReferencesAfterReload(cleared: ["cred:h1"], line: noRef, secrets: [:]), [])
    }

    func testS5cS17OtherPeerSignatures() {
        let base = wg([peer("p0", key: kA), peer("p1", psk: "r1", key: kB)])
        let credentials = ["cred:wg": kA, "r1": kC]
        let loaded = R.otherPeerSignatures(of: base, credentials: credentials)
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.hasPreSharedKey, true)
        XCTAssertEqual(R.otherPeerSignatures(of: base, credentials: credentials), loaded, "没变就相同")

        // S5c: only the second peer's server changed elsewhere.
        var moved = base
        moved.wireguard!.peers[1].server = "p1-moved.example.com"
        XCTAssertNotEqual(R.otherPeerSignatures(of: moved, credentials: credentials), loaded)
        // S17: the second peer's pre-shared key went from the keychain.
        XCTAssertNotEqual(R.otherPeerSignatures(of: base, credentials: ["cred:wg": kA]), loaded)
        // The first peer is the form's own fields: not part of it.
        var first = base
        first.wireguard!.peers[0].server = "p0-new.example.com"
        XCTAssertEqual(R.otherPeerSignatures(of: first, credentials: credentials), loaded)
        XCTAssertEqual(R.otherPeerSignatures(of: wg([peer("p0", key: kA)]), credentials: credentials), [])
        XCTAssertEqual(R.otherPeerSignatures(of: nil, credentials: credentials), [])
    }

    func testS19S5bPeerMarksFollowTheirPeersAsSavingPairsThem() {
        let base = wg([peer("p0", key: kA), peer("p1", key: kB), peer("p2", key: kC)])
        // S19: peer 2 removed by the user; elsewhere its port changed, and the first peer's server.
        var refreshed = base
        refreshed.wireguard!.peers[0].server = "p0-new.example.com"
        refreshed.wireguard!.peers[1].serverPort = 51999
        XCTAssertEqual(R.remappedPeerIndices([1], from: base, to: refreshed), [1], "删除不能被撤销")

        // S5b: peers 2 and 3 swapped elsewhere.
        let swapped = wg([peer("p0-new", key: kA), peer("p2", psk: "r2", key: kC), peer("p1", psk: "r1", key: kB)])
        XCTAssertEqual(R.remappedPeerIndices([1], from: base, to: swapped), [2])
        XCTAssertEqual(R.remappedPeerInputs([2: "typed"], from: base, to: swapped), [1: "typed"])
        XCTAssertEqual(R.movedPeerIndex(2, from: base, to: swapped), 1)

        // A peer gone elsewhere takes its marks along; a replaced one (nothing in common) too.
        let gone = wg([peer("p0", key: kA), peer("p2", key: kC)])
        XCTAssertEqual(R.remappedPeerIndices([1, 2], from: base, to: gone), [1])
        let replaced = wg([peer("p0", key: kA), peer("q", key: kN), peer("p2", key: kC)])
        XCTAssertNil(R.movedPeerIndex(1, from: base, to: replaced))
    }

    func testS2S7AProtocolOrSSHLoginChangedByAReloadCarriesNoCredentialOver() {
        var trojan = XDialLine(id: "t1", name: "T", type: XDialConstants.lineTypeTrojan,
                               server: "t.example.com", serverPort: 443, credentialRef: "cred:t1")
        trojan.tls = XDialTLSOptions(enabled: true)
        var socks = trojan
        socks.type = XDialConstants.lineTypeSOCKS
        socks.tls = nil
        socks.username = "u"
        var shadowsocks = trojan
        shadowsocks.type = XDialConstants.lineTypeShadowsocks
        shadowsocks.tls = nil

        // S2: Trojan → SOCKS elsewhere, the user had retyped the password: the fields take the
        // library's values, and the form says the typed password was not carried over.
        let s2 = R.credentialOutcomeOfReload(base: trojan, baseSecrets: ["cred:t1": "old"], latest: socks,
                                             latestSecrets: ["cred:t1": "socks-pw"], credentialsWereEdited: true)
        XCTAssertTrue(s2.protocolChanged)
        XCTAssertFalse(s2.sshLoginChanged)
        XCTAssertTrue(s2.credentialsFollowLibrary)
        XCTAssertEqual(s2.notice, "协议已在别处改为「SOCKS5」，你之前填的密码没有带过去")
        // The same for a protocol whose password means the same (iOS / tvOS saved the Trojan
        // password into Shadowsocks): nothing moves across protocols.
        let same = R.credentialOutcomeOfReload(base: trojan, baseSecrets: [:], latest: shadowsocks, latestSecrets: [:],
                                               credentialsWereEdited: true)
        XCTAssertTrue(same.credentialsFollowLibrary)
        XCTAssertEqual(same.notice, "协议已在别处改为「Shadowsocks」，你之前填的密码没有带过去")
        // Nothing typed: the fields follow, nothing to say.
        let untouched = R.credentialOutcomeOfReload(base: trojan, baseSecrets: [:], latest: socks, latestSecrets: [:],
                                                    credentialsWereEdited: false)
        XCTAssertTrue(untouched.credentialsFollowLibrary)
        XCTAssertNil(untouched.notice)
        // Protocol unchanged: the usual rule (changed fields stay), nothing to say.
        var moved = trojan
        moved.server = "t2.example.com"
        let usual = R.credentialOutcomeOfReload(base: trojan, baseSecrets: ["cred:t1": "a"], latest: moved,
                                                latestSecrets: ["cred:t1": "b"], credentialsWereEdited: true)
        XCTAssertFalse(usual.protocolChanged)
        XCTAssertFalse(usual.credentialsFollowLibrary)
        XCTAssertNil(usual.notice)

        // S7: SSH password → private key elsewhere while the user typed a password.
        let key = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\nQyNTUxOQAAACDZ\n-----END OPENSSH PRIVATE KEY-----"
        var ssh = XDialLine(id: "s1", name: "SSH", type: XDialConstants.lineTypeSSH,
                            server: "h.example.com", serverPort: 22, credentialRef: "cred:s1")
        ssh.username = "root"
        XCTAssertTrue(R.usesSSHPrivateKey(ssh, secrets: ["cred:s1": key]))
        XCTAssertFalse(R.usesSSHPrivateKey(ssh, secrets: ["cred:s1": "pw"]))
        let s7 = R.credentialOutcomeOfReload(base: ssh, baseSecrets: ["cred:s1": "old-pw"], latest: ssh,
                                             latestSecrets: ["cred:s1": key], credentialsWereEdited: true)
        XCTAssertFalse(s7.protocolChanged)
        XCTAssertTrue(s7.sshLoginChanged)
        XCTAssertTrue(s7.credentialsFollowLibrary)
        XCTAssertEqual(s7.notice, "认证方式已在别处改为「私钥登录」，你之前填的密码没有带过去")
        let back = R.credentialOutcomeOfReload(base: ssh, baseSecrets: ["cred:s1": key], latest: ssh,
                                               latestSecrets: ["cred:s1": "pw"], credentialsWereEdited: true)
        XCTAssertEqual(back.notice, "认证方式已在别处改为「密码登录」，你之前填的私钥没有带过去")
        // Same login, another password: the usual rule.
        let unchanged = R.credentialOutcomeOfReload(base: ssh, baseSecrets: ["cred:s1": "a"], latest: ssh,
                                                    latestSecrets: ["cred:s1": "b"], credentialsWereEdited: true)
        XCTAssertFalse(unchanged.credentialsFollowLibrary)
        XCTAssertNil(unchanged.notice)
        XCTAssertFalse(R.credentialOutcomeOfReload(base: nil, baseSecrets: [:], latest: ssh, latestSecrets: [:],
                                                   credentialsWereEdited: true).credentialsFollowLibrary)

        XCTAssertTrue(R.secretsMeanTheSame(XDialConstants.lineTypeTrojan, XDialConstants.lineTypeShadowsocks))
        XCTAssertFalse(R.secretsMeanTheSame(XDialConstants.lineTypeTrojan, XDialConstants.lineTypeSOCKS))
        XCTAssertFalse(R.secretsMeanTheSame(XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS), "没有密码栏")
        XCTAssertEqual(R.secretMeaning(of: ssh, secrets: ["cred:s1": key]), .sshPrivateKey)
    }

    func testS1bAGivenUpKeyThatCameBackIsKeptOnSave() {
        let line = wg([peer("p0", key: kA), peer("p1", psk: "r1", key: kB)])
        // "不再使用" for the lost r1; a refresh wrote r1 back; saved without loading.
        let now = ["cred:wg": kA, "r1": kC]
        let cleared = R.clearedReferencesForMerge(cleared: ["r1"], currentLine: line, credentials: now)
        XCTAssertEqual(cleared, [])
        let edit = M.lineUpdate(original: line, openedSecrets: ["cred:wg": kA], edited: line,
                                editedSecrets: ["cred:wg": kA], current: line, clearedReferences: cleared)
        XCTAssertEqual(edit.line.wireguard?.peers[1].preSharedKeyRef, "r1")
        XCTAssertEqual(edit.credentials, [:])
        // Still lost: stays given up. Deleted meanwhile: kept as it is for the copy.
        XCTAssertEqual(R.clearedReferencesForMerge(cleared: ["r1"], currentLine: line, credentials: ["cred:wg": kA]), ["r1"])
        XCTAssertEqual(R.clearedReferencesForMerge(cleared: ["r1"], currentLine: nil, credentials: now), ["r1"])
    }

    // MARK: Item 6 — which editor can fix what

    func testIPhoneLineEditorInputsArePinned() {
        // The front proxy: only "去掉前置代理" (round 8), which fixes every front proxy problem.
        let base: Set<XDialEditorProblem.Field> = [.objectID, .name, .type, .detour]
        let proxy = base.union([.server, .port, .secret])
        let expected: [String: Set<XDialEditorProblem.Field>] = [
            XDialConstants.lineTypeShadowsocks: proxy.union([.method]),
            XDialConstants.lineTypeTrojan: proxy.union([.tls, .transport]),
            XDialConstants.lineTypeVMess: proxy.union([.uuid, .tls, .transport]),
            XDialConstants.lineTypeVLESS: proxy.union([.uuid, .flow, .tls, .transport]),
            XDialConstants.lineTypeHysteria2: proxy,
            XDialConstants.lineTypeTUIC: proxy.union([.uuid]),
            XDialConstants.lineTypeAnyTLS: proxy.union([.tls]),
            XDialConstants.lineTypeSOCKS: proxy,
            XDialConstants.lineTypeHTTP: proxy.union([.tls]),
            XDialConstants.lineTypeSSH: proxy,
            XDialConstants.lineTypeOpenConnect: base.union([.server, .port, .secret, .openConnectToken,
                                                            .openConnectCookie, .openConnectFlavor]),
            XDialConstants.lineTypeTailscale: base.union([.tailscaleControlURL, .tailscaleAuthKey]),
            XDialConstants.lineTypeWireGuard: base.union([.wireGuardLocalAddress, .wireGuardPrivateKey, .wireGuardPeer])
        ]
        for (type, fields) in expected {
            XCTAssertEqual(XDialEditorInputs.iPhoneLineFields(forType: type), fields, type)
            for missing: XDialEditorProblem.Field in [.reality, .plugin, .obfs, .multiplex, .security,
                                                       .network, .udpRelay, .congestionControl, .openConnectDPD, .extra] {
                XCTAssertFalse(XDialEditorInputs.iPhoneLineFields(forType: type).contains(missing), "\(type) \(missing)")
            }
        }
    }

    func testTVLineEditorInputsArePinned() {
        XCTAssertEqual(XDialEditorInputs.tvLineFields(forType: XDialConstants.lineTypeVLESS),
                       [.name, .objectID, .type, .server, .port, .uuid])
        XCTAssertEqual(XDialEditorInputs.tvLineFields(forType: XDialConstants.lineTypeShadowsocks),
                       [.name, .objectID, .type, .server, .port, .method, .secret])
        XCTAssertEqual(XDialEditorInputs.tvLineFields(forType: XDialConstants.lineTypeTUIC),
                       [.name, .objectID, .type, .server, .port, .uuid, .secret])
        XCTAssertEqual(XDialEditorInputs.tvLineFields(forType: XDialConstants.lineTypeOpenConnect),
                       [.name, .objectID, .type, .server, .port, .secret, .openConnectToken, .openConnectCookie])
        XCTAssertEqual(XDialEditorInputs.tvLineFields(forType: XDialConstants.lineTypeTailscale),
                       [.name, .objectID, .type, .tailscaleControlURL, .tailscaleAuthKey])
        XCTAssertEqual(XDialEditorInputs.tvLineFields(forType: XDialConstants.lineTypeSSH),
                       [.name, .objectID, .type, .server, .port, .secret])
        XCTAssertEqual(XDialEditorInputs.tvLineFields(forType: XDialConstants.lineTypeSSH, sshUsesPrivateKey: true),
                       [.name, .objectID, .server, .port])
        XCTAssertEqual(XDialEditorInputs.tvLineFields(forType: XDialConstants.lineTypeWireGuard), [.name, .objectID])
        XCTAssertFalse(XDialEditorInputs.tvEditableLineTypes.contains(XDialConstants.lineTypeWireGuard))
    }

    func testWhereAProblemCanBeFixed() {
        typealias P = XDialEditorProblem
        let canFix = XDialEditorInputs.iPhoneCanFix
        // WireGuard: the first peer only, never a pre-shared key or Reserved.
        XCTAssertTrue(canFix(P(.wireGuardPeer, "请填写Peer 公钥"), XDialConstants.lineTypeWireGuard))
        XCTAssertTrue(canFix(P(.wireGuardPeer, "请填写第 1 个 Peer 的公钥"), XDialConstants.lineTypeWireGuard))
        XCTAssertFalse(canFix(P(.wireGuardPeer, "请填写第 2 个 Peer 的公钥"), XDialConstants.lineTypeWireGuard))
        XCTAssertFalse(canFix(P(.wireGuardPeer, "请填写第 10 个 Peer 的公钥"), XDialConstants.lineTypeWireGuard))
        XCTAssertFalse(canFix(P(.wireGuardPeer, "第 1 个 Peer 的预共享密钥格式不正确"), XDialConstants.lineTypeWireGuard))
        XCTAssertFalse(canFix(P(.wireGuardPeer, "Peer Reserved 格式不正确：应为 3 个 0–255 的数字"), XDialConstants.lineTypeWireGuard))
        XCTAssertTrue(canFix(P(.wireGuardPrivateKey, "请填写 WireGuard 私钥"), XDialConstants.lineTypeWireGuard))
        // REALITY nowhere on the iPhone; uTLS only where the fingerprint input is.
        XCTAssertFalse(canFix(P(.reality, "请填写 REALITY 公钥"), XDialConstants.lineTypeVLESS))
        XCTAssertFalse(canFix(P(.tls, "uTLS 指纹「x」不受支持"), XDialConstants.lineTypeHysteria2))
        XCTAssertFalse(canFix(P(.tls, "uTLS 指纹「x」不受支持"), XDialConstants.lineTypeTUIC))
        XCTAssertTrue(canFix(P(.tls, "uTLS 指纹「x」不受支持"), XDialConstants.lineTypeTrojan))

        func place(_ problem: P, _ type: String, _ device: XDialEditorInputs.Device, key: Bool = false) -> XDialEditPlace {
            XDialEditorInputs.place(for: problem, lineType: type, on: device, sshUsesPrivateKey: key)
        }
        // Only "this device can fix it" or not (round 8: nothing syncs the devices' libraries).
        XCTAssertEqual(place(P(.server, "x"), XDialConstants.lineTypeHysteria2, .tv), .thisDevice)
        XCTAssertEqual(place(P(.tls, "uTLS"), XDialConstants.lineTypeHysteria2, .tv), .notOnThisDevice)
        XCTAssertEqual(place(P(.flow, "x"), XDialConstants.lineTypeVLESS, .tv), .notOnThisDevice)
        XCTAssertEqual(place(P(.reality, "x"), XDialConstants.lineTypeVLESS, .tv), .notOnThisDevice)
        XCTAssertEqual(place(P(.secret, "x"), XDialConstants.lineTypeSSH, .tv, key: true), .notOnThisDevice, "电视没有私钥输入框")
        XCTAssertEqual(place(P(.secret, "x"), XDialConstants.lineTypeSSH, .tv), .thisDevice)
        XCTAssertEqual(place(P(.wireGuardPrivateKey, "x"), XDialConstants.lineTypeWireGuard, .tv), .notOnThisDevice)
        XCTAssertEqual(place(P(.wireGuardPeer, "请重新填写第 2 个 Peer 的预共享密钥"), XDialConstants.lineTypeWireGuard, .tv), .notOnThisDevice)
        XCTAssertEqual(place(P(.obfs, "x"), XDialConstants.lineTypeHysteria2, .iPhone), .notOnThisDevice)
        XCTAssertEqual(place(P(.server, "x"), XDialConstants.lineTypeHysteria2, .iPhone), .thisDevice)
        XCTAssertEqual(place(P(.detour, "x"), XDialConstants.lineTypeTrojan, .iPhone), .thisDevice, "iPhone 能去掉前置代理")
        XCTAssertEqual(place(P(.detour, "x"), XDialConstants.lineTypeTrojan, .tv), .notOnThisDevice, "电视不能去掉前置代理")
        XCTAssertEqual(place(P(.extra, "x"), XDialConstants.lineTypeAnyTLS, .mac), .thisDevice)

        let tvMixed = [P(.server, "x"), P(.flow, "x")]
        XCTAssertEqual(XDialEditorInputs.place(for: [P(.server, "x")], lineType: XDialConstants.lineTypeVLESS, on: .tv), .thisDevice)
        XCTAssertEqual(XDialEditorInputs.place(for: tvMixed, lineType: XDialConstants.lineTypeVLESS, on: .tv), .notOnThisDevice)
        XCTAssertEqual(XDialEditorInputs.place(for: tvMixed, lineType: XDialConstants.lineTypeVLESS, on: .iPhone), .thisDevice)
        XCTAssertEqual(XDialEditorInputs.place(for: [], lineType: XDialConstants.lineTypeVLESS, on: .tv), .thisDevice)
    }

    // MARK: Item 8 — one wording for "仅导入线路"

    func testLinesOnlyImportNote() {
        XCTAssertEqual(
            XDialImportCopy.linesOnlyNote(sourceName: " 机场 "),
            "只导入线路，并生成线路组「机场」（手动选择）；有代理线路时另加「机场 自动选优」（自动测速）。不导入订阅自带的线路组、规则集和场景。如果配置库里只有没改过的默认场景，它会改名为「机场」并以这个线路组为出口。"
        )
        XCTAssertTrue(XDialImportCopy.linesOnlyNote(sourceName: "  ").contains("线路组「来源名」"))
        XCTAssertEqual(XDialImportCopy.linesOnlyNoteWithoutName, XDialImportCopy.linesOnlyNote(sourceName: ""))
    }
}

/// Item 3 through the store: a lines-only first import into a library whose default scenario the
/// user renamed leaves that scenario alone and says where the new group is.
final class XDialSharedRound6StoreTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteNames: [String] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-round6-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        for name in suiteNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        suiteNames.removeAll()
        super.tearDown()
    }

    @MainActor
    private func makeStore(_ name: String, configuration: URLSessionConfiguration = .ephemeral) -> AppStore {
        let suiteName = "xdial-round6-store-\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let secretStore = InMemorySecretStore()
        return AppStore(
            libraryStore: LibraryStore(
                fileURL: tempDirectory.appendingPathComponent("\(name)/library.enc"),
                legacyProfilesURL: nil,
                secretStore: secretStore,
                keychainAccessGroup: nil,
                mirrorsLibraryToKeychain: false
            ),
            secretStore: secretStore,
            coreBridge: LibboxCoreBridge(),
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

    private let subscription = Data("trojan://pw-secret@hk1.example.com:443?sni=hk1.example.com#HK".utf8)

    @MainActor
    func testLinesOnlyImportLeavesARenamedDefaultScenarioAlone() async throws {
        let store = makeStore("renamed")
        await store.bootstrap()
        var scenario = try XCTUnwrap(store.activeScenario)
        scenario.name = "我的场景"
        try store.upsertScenario(scenario)
        XCTAssertFalse(store.hasOnlyPristineDefaultScenario)

        let result = try store.importSubscription(content: subscription, sourceName: "机场",
                                                  linesOnly: true, activateAfterImport: true)
        let after = try XCTUnwrap(store.activeScenario)
        XCTAssertEqual(after.id, "default")
        XCTAssertEqual(after.name, "我的场景", "用户改过的名字不动")
        XCTAssertEqual(after.finalLineID, XDialConstants.lineDirect, "兜底也不动")
        let group = try XCTUnwrap(AppStore.preferredGroup(ofSourceID: result.source.id, in: store.library))
        XCTAssertEqual(store.lastNotice, "已导入 1 条线路，线路组「\(group.name)」已建好，可在场景里选用")
    }

    @MainActor
    func testLinesOnlyImportIntoAPristineLibraryStillTakesTheSourceName() async throws {
        let store = makeStore("pristine")
        await store.bootstrap()
        XCTAssertTrue(store.hasOnlyPristineDefaultScenario)
        _ = try store.importSubscription(content: subscription, sourceName: "机场", linesOnly: true, activateAfterImport: true)
        XCTAssertEqual(store.activeScenario?.name, "机场")
        XCTAssertEqual(store.lastNotice, "已导入 1 条线路，已选用场景「机场」")
    }

    // MARK: Item 7 — a subscription download takes two minutes at most

    func testDownloadTimeLimit() {
        XCTAssertEqual(AppStore.subscriptionDownloadTimeLimit, 120)
        XCTAssertEqual(AppStore.privateDownloadConfiguration(basedOn: .default).timeoutIntervalForResource, 120,
                       "系统默认 7 天，订阅下载最多 2 分钟")
        let shorter = URLSessionConfiguration.ephemeral
        shorter.timeoutIntervalForResource = 30
        XCTAssertEqual(AppStore.privateDownloadConfiguration(basedOn: shorter).timeoutIntervalForResource, 30)
        XCTAssertEqual(AppStore.downloadTimeLimitMessage(120), "订阅下载超过 2 分钟仍未完成，已停止")
    }

    @MainActor
    func testAStalledDownloadStopsAtTheLimitWithItsOwnMessage() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Round6StalledServer.self]
        configuration.timeoutIntervalForResource = 0.5
        let store = makeStore("stalled", configuration: configuration)
        await store.bootstrap()
        let started = Date()
        do {
            _ = try await store.importSubscription(fromURL: "https://slow.example.com/sub", name: "慢")
            XCTFail("下载不该成功")
        } catch let CoreBridgeError.coreFailure(message) {
            XCTAssertEqual(message, AppStore.downloadTimeLimitMessage(0.5))
            XCTAssertEqual(message, "订阅下载超过 0.5 秒仍未完成，已停止")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertTrue(store.library.sources.isEmpty)
    }
}

/// Accepts every request and never answers.
private final class Round6StalledServer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
