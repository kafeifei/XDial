import Foundation
import NetworkExtension
import XCTest

/// Fifth round of shared-layer fixes: a WireGuard peer whose pre-shared key was lost stays asking
/// for it when its server, port or public key is edited; the VPN configuration removed in System
/// Settings while connected is never written back; port hopping and `extra` keys in words.
final class XDialSharedRound5Tests: XCTestCase {
    private typealias M = XDialEditorMerge

    private let key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    private let otherKey = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA="
    private let thirdKey = "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCA="
    private let lostMessage = "请重新填写Peer 预共享密钥：之前保存的值已经不在钥匙串里"

    private func peer(_ server: String, port: UInt16 = 51820, psk: String?, publicKey: String? = nil) -> XDialWireGuardPeer {
        XDialWireGuardPeer(server: "\(server).example.com", serverPort: port, publicKey: publicKey ?? key,
                           preSharedKeyRef: psk, allowedIPs: ["0.0.0.0/0"])
    }

    private func wireGuard(_ peers: [XDialWireGuardPeer], id: String = "wg") -> XDialLine {
        var line = XDialLine(id: id, name: "WG", type: XDialConstants.lineTypeWireGuard)
        line.wireguard = XDialWireGuardOptions(localAddress: ["10.0.0.2/32"], privateKeyRef: "cred:wg", peers: peers)
        return line
    }

    private func library(_ lines: [XDialLine]) -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.lines = lines
        return library
    }

    private func psks(_ line: XDialLine) -> [String] {
        (line.wireguard?.peers ?? []).map { "\($0.server):\($0.serverPort):\($0.preSharedKeyRef ?? "-")" }
    }

    private func messages(_ edit: XDialLineEdit, stored: [String: String], in library: XDialLibrary) -> [String] {
        XDialEditorValidation.problems(for: edit.line, credentials: edit.effectiveCredentials(over: stored),
                                       in: library, isNew: edit.isNew).map(\.message)
    }

    // MARK: Item 1 — a lost pre-shared key stays asked for when the peer is edited

    func testEditingTheServerOrPortOfAPeerWithALostKeyKeepsAskingForIt() {
        let original = wireGuard([peer("a", psk: "line:wg:wg-psk")])
        let stored = ["cred:wg": key] // the pre-shared key is lost
        // The macOS form drops the reference of a lost key whose field is empty.

        // T1: server edited.
        let server = M.lineUpdate(original: original, openedSecrets: stored, edited: wireGuard([peer("a2", psk: nil)]),
                                  editedSecrets: ["cred:wg": key], current: original)
        XCTAssertEqual(psks(server.line), ["a2.example.com:51820:line:wg:wg-psk"])
        XCTAssertEqual(server.credentials, [:], "引用不能被删")
        XCTAssertEqual(messages(server, stored: stored, in: library([original])), [lostMessage])

        // T1b: only the port edited.
        let port = M.lineUpdate(original: original, openedSecrets: stored, edited: wireGuard([peer("a", port: 51821, psk: nil)]),
                                editedSecrets: ["cred:wg": key], current: original)
        XCTAssertEqual(psks(port.line), ["a.example.com:51821:line:wg:wg-psk"])
        XCTAssertEqual(messages(port, stored: stored, in: library([original])), [lostMessage])

        // T1c: deleted while open and created again.
        let recreated = M.lineUpdate(original: original, openedSecrets: stored, edited: wireGuard([peer("a2", psk: nil)]),
                                     editedSecrets: ["cred:wg": key], current: nil)
        XCTAssertTrue(recreated.isNew)
        XCTAssertEqual(psks(recreated.line), ["a2.example.com:51820:line:wg:wg-psk"])
        XCTAssertEqual(messages(recreated, stored: stored, in: library([])), [lostMessage])

        // T1d: saved as a copy.
        let copy = M.lineCopy(wireGuard([peer("a2", psk: nil)]), editedSecrets: ["cred:wg": key], fallbackSecrets: stored,
                              newID: "wg2", in: library([original]), original: original)
        XCTAssertEqual(psks(copy.line), ["a2.example.com:51820:line:wg2:wg-psk"])
        XCTAssertEqual(copy.credentials, ["line:wg2:wg-priv": key])
        XCTAssertEqual(messages(copy, stored: stored, in: library([original])), [lostMessage])
    }

    func testAPeerWhosePublicKeyChangedIsPairedByPositionWhenNoPeerWasAddedOrDeleted() {
        let original = wireGuard([peer("a", psk: "r-a"), peer("b", psk: "r-b", publicKey: otherKey)])
        let stored = ["cred:wg": key, "r-b": key] // r-a lost
        // Peer a: new public key, same server; peer b untouched.
        let edited = wireGuard([peer("a", psk: nil, publicKey: thirdKey), peer("b", psk: "r-b", publicKey: otherKey)])
        let edit = M.lineUpdate(original: original, openedSecrets: stored, edited: edited,
                                editedSecrets: ["cred:wg": key, "r-b": key], current: original)
        XCTAssertEqual(psks(edit.line), ["a.example.com:51820:r-a", "b.example.com:51820:r-b"])
        XCTAssertEqual(edit.credentials, [:])
        XCTAssertEqual(messages(edit, stored: stored, in: library([original])),
                       ["请重新填写第 1 个 Peer 的预共享密钥：之前保存的值已经不在钥匙串里"])

        // Round 6 (R3): public key AND server both new is a peer that REPLACED the old one, even in
        // place with as many peers: it inherits nothing, the old reference goes.
        let replaced = wireGuard([peer("a2", psk: nil, publicKey: thirdKey), peer("b", psk: "r-b", publicKey: otherKey)])
        let replacing = M.lineUpdate(original: original, openedSecrets: stored, edited: replaced,
                                     editedSecrets: ["cred:wg": key, "r-b": key], current: original)
        XCTAssertEqual(psks(replacing.line), ["a2.example.com:51820:-", "b.example.com:51820:r-b"])
        XCTAssertEqual(replacing.credentials, ["r-a": ""])
        XCTAssertEqual(messages(replacing, stored: stored, in: library([original])), [])
    }

    func testPeerDeletionProtectionStillHoldsTogetherWithEditedPeers() {
        // Round 4, WG(a): peer 0's key lost, peer 0 deleted: the remaining peer gets nothing.
        let twoSameKey = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("b", psk: nil)])
        let deletedFirst = M.lineUpdate(original: twoSameKey, openedSecrets: ["cred:wg": key], edited: wireGuard([peer("b", psk: nil)]),
                                        editedSecrets: ["cred:wg": key], current: twoSameKey)
        XCTAssertEqual(psks(deletedFirst.line), ["b.example.com:51820:-"])
        XCTAssertEqual(deletedFirst.credentials, ["cred:wg:psk:0": ""])

        // Round 4, S3: peer #2 deleted, the lost key of peer #3 given up by name.
        let four = wireGuard([peer("p0", psk: nil), peer("p1", psk: "r1"), peer("p2", psk: "r2"), peer("p3", psk: "r3")])
        let fourStored = ["cred:wg": key, "r1": key, "r3": key]
        var threeLeft = four
        threeLeft.wireguard!.peers.remove(at: 1)
        let cleared = M.lineUpdate(original: four, openedSecrets: fourStored, edited: threeLeft, editedSecrets: ["cred:wg": key],
                                   current: four, clearedReferences: ["r2"])
        XCTAssertEqual(psks(cleared.line), ["p0.example.com:51820:-", "p2.example.com:51820:-", "p3.example.com:51820:r3"])
        XCTAssertEqual(cleared.credentials, ["r1": "", "r2": ""])

        // Round 4, WG(d): peer 0 deleted, peer 1's lost key still asked for, now with peer 1's
        // server edited in the same save (paired by its public key).
        let distinct = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("b", psk: "cred:wg:psk:1", publicKey: otherKey)])
        let distinctStored = ["cred:wg": key, "cred:wg:psk:0": key]
        let moved = M.lineUpdate(original: distinct, openedSecrets: distinctStored,
                                 edited: wireGuard([peer("b2", port: 4500, psk: nil, publicKey: otherKey)]),
                                 editedSecrets: ["cred:wg": key], current: distinct)
        XCTAssertEqual(psks(moved.line), ["b2.example.com:4500:cred:wg:psk:1"])
        XCTAssertEqual(moved.credentials, ["cred:wg:psk:0": ""])
        XCTAssertEqual(messages(moved, stored: distinctStored, in: library([distinct])), [lostMessage])

        // merge2: three peers sharing one public key, the middle one (lost key) deleted.
        let three = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("b", psk: "cred:wg:psk:1"), peer("c", psk: nil)])
        let two = wireGuard([peer("a", psk: "cred:wg:psk:0"), peer("c", psk: nil)])
        let middle = M.lineUpdate(original: three, openedSecrets: ["cred:wg": key, "cred:wg:psk:0": key], edited: two,
                                  editedSecrets: ["cred:wg": key, "cred:wg:psk:0": key], current: three)
        XCTAssertEqual(psks(middle.line), ["a.example.com:51820:cred:wg:psk:0", "c.example.com:51820:-"])
        XCTAssertEqual(middle.credentials, ["cred:wg:psk:1": ""])
    }

    func testPeerCounterparts() {
        // Public key first (server and port edited), then key + endpoint, then position.
        XCTAssertEqual(M.peerCounterparts(of: [peer("x", port: 1, psk: nil)], in: [peer("a", psk: nil)]), [0])
        XCTAssertEqual(
            M.peerCounterparts(of: [peer("b", psk: nil, publicKey: otherKey), peer("a2", psk: nil)],
                               in: [peer("a", psk: nil), peer("b", psk: nil, publicKey: otherKey)]),
            [1, 0]
        )
        // Shared public key: by endpoint; then (round 6, R5/R6) in place, since the shared key is
        // unchanged: an edited endpoint with a peer deleted still pairs with the peer in its place.
        XCTAssertEqual(
            M.peerCounterparts(of: [peer("c", psk: nil), peer("a9", psk: nil)],
                               in: [peer("a", psk: nil), peer("b", psk: nil), peer("c", psk: nil)]),
            [2, 1]
        )
        // Same count: position for what is left.
        XCTAssertEqual(
            M.peerCounterparts(of: [peer("a9", psk: nil), peer("b", psk: nil)],
                               in: [peer("a", psk: nil), peer("b", psk: nil)]),
            [0, 1]
        )
    }

    // MARK: Item 2 — the VPN configuration removed in System Settings is never written back

    @MainActor
    private func backendWithCachedConfiguration(presence: Bool?, presenceAsks: UnsafeCounter? = nil, saves: UnsafeCounter) -> NetworkExtensionTunnelBackend {
        let backend = NetworkExtensionTunnelBackend()
        backend.cacheManagerForTesting(NETunnelProviderManager())
        backend.configurationPresenceOverride = {
            presenceAsks?.value += 1
            return presence
        }
        backend.snapshotSaveOverride = { _, _ in saves.value += 1 }
        return backend
    }

    @MainActor
    func testBackgroundSnapshotNeverSavesARemovedConfiguration() async {
        let saves = UnsafeCounter()
        let removed = backendWithCachedConfiguration(presence: false, saves: saves)
        await removed.persistConfigurationSnapshot(singBoxJSON: "{}", scenarioID: "default", runtimeFingerprint: nil)
        XCTAssertEqual(saves.value, 0, "配置已被删除：不能写回")
        XCTAssertFalse(removed.hasConfiguredProfile, "缓存应丢弃，下次连接按新建处理")

        let unknown = backendWithCachedConfiguration(presence: nil, saves: saves)
        await unknown.persistConfigurationSnapshot(singBoxJSON: "{}", scenarioID: "default", runtimeFingerprint: nil)
        XCTAssertEqual(saves.value, 0, "无法确认时不写")
        XCTAssertTrue(unknown.hasConfiguredProfile)

        let present = backendWithCachedConfiguration(presence: true, saves: saves)
        await present.configurationsDidChange()
        await present.persistConfigurationSnapshot(singBoxJSON: "{}", scenarioID: "default", runtimeFingerprint: nil)
        XCTAssertEqual(saves.value, 1)
        XCTAssertTrue(present.hasConfiguredProfile)
        XCTAssertFalse(present.cachedManagerNeedsCheck)
    }

    @MainActor
    func testConfigurationRemovedWhileConnectedIsForgottenWhenTheSessionGoesDown() async {
        let saves = UnsafeCounter()
        let asks = UnsafeCounter()
        let backend = backendWithCachedConfiguration(presence: false, presenceAsks: asks, saves: saves)
        backend.syncPhase(from: .connected)
        await backend.configurationsDidChange()
        XCTAssertTrue(backend.cachedManagerNeedsCheck)
        XCTAssertTrue(backend.hasConfiguredProfile, "连接中只打标记")
        XCTAssertEqual(asks.value, 0)

        // The system tears the session down (its configuration is gone).
        backend.syncPhase(from: .invalid)
        for _ in 0..<100 where backend.hasConfiguredProfile {
            await Task.yield()
        }
        XCTAssertFalse(backend.hasConfiguredProfile, "断开后应补做检查并丢弃缓存")
        XCTAssertFalse(backend.cachedManagerNeedsCheck)

        // A later background snapshot has nothing to save.
        await backend.persistConfigurationSnapshot(singBoxJSON: "{}", scenarioID: "default", runtimeFingerprint: nil)
        XCTAssertEqual(saves.value, 0)
    }

    @MainActor
    func testConfigurationChangeWhileIdleIsCheckedRightAway() async {
        let saves = UnsafeCounter()
        let present = backendWithCachedConfiguration(presence: true, saves: saves)
        await present.configurationsDidChange()
        XCTAssertTrue(present.hasConfiguredProfile)
        XCTAssertFalse(present.cachedManagerNeedsCheck, "配置仍在：标记清除")

        let removed = backendWithCachedConfiguration(presence: false, saves: saves)
        await removed.configurationsDidChange()
        XCTAssertFalse(removed.hasConfiguredProfile)
    }

    // MARK: Item 3 — port hopping and `extra` keys in words

    private func hysteria2(extraJSON: String) throws -> XDialLine {
        let json = """
        {"id":"hy","name":"HY","type":"hysteria2","server":"a.example.com","server_port":20000,"extra":\(extraJSON)}
        """
        return try JSONDecoder().decode(XDialLine.self, from: Data(json.utf8))
    }

    func testPortHoppingOfAHysteria2Line() throws {
        let line = try hysteria2(extraJSON: #"{"server_ports":["20000:30000"],"hop_interval":"30s"}"#)
        let hopping = try XCTUnwrap(line.hysteria2PortHopping)
        XCTAssertEqual(hopping.ports, ["20000:30000"])
        XCTAssertEqual(hopping.interval, "30s")
        XCTAssertNil(hopping.intervalMax)
        XCTAssertEqual(hopping.summary, "已启用端口跳跃（20000–30000，每 30 秒换一次）：连接时只使用跳跃端口，「端口」一栏的端口不参与连接")

        let range = try hysteria2(extraJSON: #"{"server_ports":["20000:30000","443"],"hop_interval":"30s","hop_interval_max":"60s"}"#)
        XCTAssertEqual(range.hysteria2PortHopping?.portsText, "20000–30000、443")
        XCTAssertEqual(range.hysteria2PortHopping?.intervalText, "每 30–60 秒换一次")

        let defaults = try hysteria2(extraJSON: #"{"server_ports":"40000-41000"}"#)
        XCTAssertEqual(defaults.hysteria2PortHopping?.portsText, "40000–41000")
        XCTAssertEqual(defaults.hysteria2PortHopping?.intervalText, "默认每 30 秒换一次")

        let minutes = try hysteria2(extraJSON: #"{"server_ports":["5000:6000"],"hop_interval":"1m30s","hop_interval_max":"2m"}"#)
        XCTAssertEqual(minutes.hysteria2PortHopping?.intervalText, "每 1 分 30 秒至 2 分钟换一次")

        XCTAssertNil(try hysteria2(extraJSON: #"{"detour":"hk"}"#).hysteria2PortHopping)
        XCTAssertNil(try hysteria2(extraJSON: #"{"server_ports":[]}"#).hysteria2PortHopping)
        var tuic = line
        tuic.type = XDialConstants.lineTypeTUIC
        XCTAssertNil(tuic.hysteria2PortHopping, "只看 Hysteria2")

        XCTAssertEqual(XDialPortHopping.durationText("45s"), "45 秒")
        XCTAssertEqual(XDialPortHopping.durationText("1h"), "1 小时")
        XCTAssertEqual(XDialPortHopping.durationText("500ms"), "500ms")
    }

    func testExtraKeysInWords() throws {
        XCTAssertEqual(XDialLine.extraKeyDisplayName("server_ports"), "跳跃端口")
        XCTAssertEqual(XDialLine.extraKeyDisplayName("hop_interval"), "跳跃间隔")
        XCTAssertEqual(XDialLine.extraKeyDisplayName("hop_interval_max"), "最长跳跃间隔")
        XCTAssertEqual(XDialLine.extraKeyDisplayName("detour"), "前置代理")
        XCTAssertEqual(XDialLine.extraKeyDisplayName("tcp_fast_open"), "TCP 快速打开（TFO）")
        XCTAssertEqual(XDialLine.extraKeyDisplayName("something_new"), "something_new")

        let line = try hysteria2(extraJSON: #"{"server_ports":["20000:30000"],"hop_interval":"30s","detour":"hk","tcp_fast_open":true}"#)
        XCTAssertEqual(line.extraDisplayNames(), ["跳跃间隔", "跳跃端口", "TCP 快速打开（TFO）"])
        XCTAssertEqual(line.extraDisplayNames(excluding: XDialLine.portHoppingExtraKeys.union(["detour"])), ["TCP 快速打开（TFO）"])
    }
}

/// A counter the test closures (main actor) can bump.
private final class UnsafeCounter: @unchecked Sendable {
    var value = 0
}
