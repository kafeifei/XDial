import Foundation
import XCTest

/// Ninth round: telling what a refresh / a same-name import puts back (nothing in the library keeps
/// this device's changes of a subscription line), remedies that promise no more than the action
/// does and that the device can carry out, front proxy problems with an action every device has,
/// "TCP 快速打开（TFO）", and a line's `type` called "协议" in the core's errors.
final class XDialSharedRound9Tests: XCTestCase {
    private typealias Refresh = XDialLineRefresh
    private typealias Remedy = XDialEditorInputs.LineRemedy

    /// A library with one source of each sort.
    private func library() -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.sources = [
            XDialSource(id: "sub-1234abcd", name: "机场", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a"),
            // Imported from text under "我的节点": the ID the core derives from that name.
            XDialSource(id: "sub-d955bc", name: "我的节点", kind: XDialConstants.sourceImported),
            // Imported with the name field left empty.
            XDialSource(id: "sub-import", name: "订阅导入", kind: XDialConstants.sourceImported),
            // Migrated from the old app (`core/legacy`: an ID of its own), and one renamed after the import.
            XDialSource(id: "home", name: "Home", kind: XDialConstants.sourceImported),
            XDialSource(id: "sub-d955bc-renamed", name: "改过名", kind: XDialConstants.sourceImported),
            XDialSource(id: "man", name: "手动", kind: XDialConstants.sourceManual)
        ]
        return library
    }

    private func line(_ sourceID: String?) -> XDialLine {
        XDialLine(id: "a", name: "A", sourceID: sourceID, type: XDialConstants.lineTypeTrojan,
                  server: "a.example.com", serverPort: 443, credentialRef: "cred:a")
    }

    // MARK: Item 1 — what a refresh puts back

    func testTheCoresSourceIDForAnImportedName() {
        // `core/subscription` `normalizeSourceID`, checked against the core (`subscription.Parse`).
        let expected: [String: String] = [
            "": "sub-import",
            "我的节点": "sub-d955bc",
            "Home Nodes": "home-nodes-c07d9b",
            "  机场 A  ": "a-475dcc",
            "Ünïcode-Name_123 very long name exceeding twenty four": "n-code-name-123-very-lon-747dc7",
            "订阅导入": "sub-25bcdf",
            "ABC---def": "abc-def-52eb56",
            "a": "a-ca9781"
        ]
        for (name, id) in expected {
            XCTAssertEqual(Refresh.importedSourceID(forName: name), id, name)
        }
    }

    func testWhatOverwritesALine() {
        let lib = library()
        XCTAssertEqual(Refresh.overwriter(of: line("sub-1234abcd"), in: lib), .subscription(sourceID: "sub-1234abcd", sourceName: "机场"))
        XCTAssertEqual(Refresh.overwriter(of: line("sub-d955bc"), in: lib),
                       .reimport(sourceID: "sub-d955bc", sourceName: "我的节点", nameLeftEmpty: false))
        XCTAssertEqual(Refresh.overwriter(of: line("sub-import"), in: lib),
                       .reimport(sourceID: "sub-import", sourceName: "订阅导入", nameLeftEmpty: true))
        for nothing in ["home", "sub-d955bc-renamed", "man", "gone", " "] {
            XCTAssertNil(Refresh.overwriter(of: line(nothing), in: lib), nothing)
        }
        XCTAssertNil(Refresh.overwriter(of: line(nil), in: lib))

        XCTAssertEqual(Refresh.overwriteNote(for: line("sub-1234abcd"), in: lib),
                       "这条线路来自订阅「机场」：刷新订阅（含自动更新）时，除名称和启用状态外，其余设置都会恢复成订阅里的内容")
        XCTAssertEqual(Refresh.overwriteNote(for: line("sub-d955bc"), in: lib),
                       "这条线路来自导入的来源「我的节点」：用同一个来源名称再次导入时，除名称和启用状态外，其余设置都会恢复成导入内容里的样子")
        XCTAssertEqual(Refresh.overwriteNote(for: line("sub-import"), in: lib),
                       "这条线路来自导入的来源「订阅导入」：来源名称留空再次导入时，除名称和启用状态外，其余设置都会恢复成导入内容里的样子")
        XCTAssertNil(Refresh.overwriteNote(for: line(nil), in: lib))
        XCTAssertNil(Refresh.overwriteNote(for: line("home"), in: lib))

        XCTAssertEqual(Refresh.detourNote(for: line("sub-1234abcd"), in: lib),
                       "下次刷新订阅「机场」（含自动更新）时，前置代理会恢复成订阅里的设置")
        XCTAssertEqual(Refresh.detourNote(for: line("sub-d955bc"), in: lib),
                       "这条线路来自导入的来源「我的节点」：用同一个来源名称再次导入时，前置代理会恢复成导入内容里的设置")
        XCTAssertNil(Refresh.detourNote(for: line(nil), in: lib))
        XCTAssertEqual(Refresh.deletionNote(for: line("sub-1234abcd"), in: lib),
                       "这条线路来自订阅「机场」：订阅里还有它的话，下次刷新订阅（含自动更新）时会被重新加回来")
        XCTAssertEqual(Refresh.deletionNote(for: line("sub-import"), in: lib),
                       "这条线路来自导入的来源「订阅导入」：来源名称留空再次导入同一份内容时会被重新加回来")
        XCTAssertNil(Refresh.deletionNote(for: line("man"), in: lib))
    }

    func testTheChangedFieldsARefreshPutsBack() {
        let original = line("sub-1234abcd")
        let secrets = ["cred:a": "pw"]
        func fields(_ change: (inout XDialLine) -> Void, typed: [String: String] = [:]) -> [String] {
            var edited = original
            change(&edited)
            return Refresh.fieldsRevertedOnRefresh(original: original, originalSecrets: secrets, edited: edited, editedSecrets: typed)
        }
        // Name and enabled state are kept by the refresh; empty means nothing set.
        XCTAssertEqual(fields { $0.name = "我的 A"; $0.enabled = false }, [])
        XCTAssertEqual(fields { $0.username = ""; $0.tls = XDialTLSOptions(enabled: false) }, [], "空值与未设置一样")
        XCTAssertEqual(fields({ _ in }, typed: ["cred:a": "pw"]), [], "密码没改")
        XCTAssertEqual(fields { $0.server = "b.example.com"; $0.serverPort = 8443 }, ["服务器", "端口"])
        XCTAssertEqual(fields({ _ in }, typed: ["cred:a": "new-pw"]), ["密码"])
        XCTAssertEqual(fields { $0.credentialRef = "line:a:secret" }, ["密码"], "换了引用")
        XCTAssertEqual(fields { $0.extra = ["detour": .string("relay"), "tcp_fast_open": .bool(true), "weird": .string("x")] },
                       ["前置代理", "TCP 快速打开（TFO）", "附加参数"])
        XCTAssertEqual(fields { $0.tls = XDialTLSOptions(enabled: true, serverName: "sni.example.com") }, ["TLS"])
        XCTAssertEqual(fields { $0.type = XDialConstants.lineTypeShadowsocks; $0.method = "aes-128-gcm" }, ["协议", "加密方式"])

        var vless = original
        vless.type = XDialConstants.lineTypeVLESS
        XCTAssertEqual(Refresh.fieldsRevertedOnRefresh(original: vless, originalSecrets: secrets, edited: vless,
                                                       editedSecrets: ["cred:a": "11111111-2222-3333-4444-555555555555"]), ["UUID"])

        // WireGuard: peers and their pre-shared keys.
        var wg = XDialLine(id: "wg", name: "WG", sourceID: "sub-1234abcd", type: XDialConstants.lineTypeWireGuard)
        wg.wireguard = XDialWireGuardOptions(localAddress: ["10.0.0.2/32"], privateKeyRef: "cred:wg", peers: [
            XDialWireGuardPeer(server: "p.example.com", serverPort: 51820, publicKey: "KP", preSharedKeyRef: "psk:p")
        ])
        var wgEdited = wg
        wgEdited.wireguard?.peers[0].server = "q.example.com"
        XCTAssertEqual(Refresh.fieldsRevertedOnRefresh(original: wg, originalSecrets: ["cred:wg": "k", "psk:p": "s"], edited: wgEdited,
                                                       editedSecrets: ["psk:p": "s2"]), ["Peer", "预共享密钥"])

        // In a sentence, by what overwrites the line.
        var edited = original
        edited.server = "b.example.com"
        XCTAssertEqual(Refresh.revertNotice(original: original, originalSecrets: secrets, edited: edited,
                                            editedSecrets: ["cred:a": "new"], in: library()),
                       "你改的「服务器、密码」会在下次刷新订阅「机场」时恢复成订阅里的内容")
        var imported = line("sub-d955bc")
        let importedOriginal = imported
        imported.serverPort = 1
        XCTAssertEqual(Refresh.revertNotice(original: importedOriginal, originalSecrets: [:], edited: imported, editedSecrets: [:], in: library()),
                       "你改的「端口」会在下次用同一个来源名称「我的节点」再次导入时恢复成导入内容里的样子")
        var manual = line(nil)
        let manualOriginal = manual
        manual.server = "x"
        XCTAssertNil(Refresh.revertNotice(original: manualOriginal, originalSecrets: [:], edited: manual, editedSecrets: [:], in: library()))
        XCTAssertNil(Refresh.revertNotice(original: original, originalSecrets: secrets, edited: original, editedSecrets: [:], in: library()))
    }

    // MARK: Item 2 — remedies that say what the action does, and that the device can do

    func testRemediesByWhereTheLineComesFromAndTheDevice() {
        let lib = library()
        for device in [XDialEditorInputs.Device.iPhone, .tv] {
            XCTAssertEqual(XDialEditorInputs.remedy(for: line("sub-1234abcd"), in: lib, on: device),
                           .updateSubscription(sourceID: "sub-1234abcd", sourceName: "机场"))
            XCTAssertEqual(XDialEditorInputs.remedy(for: line("sub-d955bc"), in: lib, on: device),
                           .reimportSource(sourceID: "sub-d955bc", sourceName: "我的节点", nameLeftEmpty: false))
            XCTAssertEqual(XDialEditorInputs.remedy(for: line(nil), in: lib, on: device), .deleteAndAddAgain)
            XCTAssertEqual(XDialEditorInputs.remedy(for: line("gone"), in: lib, on: device), .deleteAndAddAgain, "来源已删")
        }
        // A source no import lands in again (migrated, renamed, manual): the iPhone deletes the line,
        // the TV cannot delete a line with a source, only the source.
        for sourceID in ["home", "sub-d955bc-renamed", "man"] {
            XCTAssertEqual(XDialEditorInputs.remedy(for: line(sourceID), in: lib, on: .iPhone), .deleteAndAddAgain, sourceID)
            let name = lib.sources.first { $0.id == sourceID }!.name
            XCTAssertEqual(XDialEditorInputs.remedy(for: line(sourceID), in: lib, on: .tv),
                           .deleteSourceAndAddAgain(sourceID: sourceID, sourceName: name), sourceID)
        }

        XCTAssertEqual(Remedy.updateSubscription(sourceID: "s", sourceName: "机场").message,
                       "本机改不了，可以刷新订阅「机场」，按订阅当前内容更新这条线路；除名称和启用状态外，本机对这个订阅里各条线路的修改也会恢复")
        XCTAssertEqual(Remedy.updateSubscription(sourceID: "s", sourceName: "机场").action, "刷新订阅「机场」，按订阅当前内容更新这条线路")
        XCTAssertEqual(Remedy.reimportSource(sourceID: "s", sourceName: "我的节点", nameLeftEmpty: false).message,
                       "本机改不了，可以用来源名称「我的节点」重新导入同一份内容，按导入内容更新这条线路；除名称和启用状态外，本机对这个来源里各条线路的修改也会恢复")
        XCTAssertEqual(Remedy.reimportSource(sourceID: "sub-import", sourceName: "订阅导入", nameLeftEmpty: true).action,
                       "来源名称留空重新导入同一份内容，按导入内容更新这条线路")
        XCTAssertEqual(Remedy.deleteAndAddAgain.message, "本机改不了，可以删除这条线路后重新添加或导入")
        XCTAssertEqual(Remedy.deleteSourceAndAddAgain(sourceID: "home", sourceName: "Home").message,
                       "本机改不了，可以删除来源「Home」（连同其中的线路）后，重新添加或导入这条线路")
        for remedy in [Remedy.updateSubscription(sourceID: "s", sourceName: "机场"), .reimportSource(sourceID: "s", sourceName: "n", nameLeftEmpty: false),
                       .deleteAndAddAgain, .deleteSourceAndAddAgain(sourceID: "home", sourceName: "Home")] {
            XCTAssertFalse(remedy.message.contains("取回"), "不承诺取回：\(remedy.message)")
            XCTAssertFalse(remedy.message.contains("Mac") || remedy.message.contains("iPhone"), remedy.message)
        }

        XCTAssertEqual(XDialEditorInputs.messageAfterRefresh(lineRemoved: true, sourceName: "机场"),
                       "刷新后这条线路已不在配置库里：订阅「机场」里已经没有叫这个名字的节点。如果只是订阅给它改了名，它会以新名字出现在线路列表里；确实没有了的话，需要时请重新添加或导入。这里列出的问题本机改不了，另存为手动线路也改不了")
        XCTAssertEqual(XDialEditorInputs.messageAfterRefresh(lineRemoved: false, sourceName: "机场"),
                       "订阅「机场」里的这条线路本身就是这样，刷新改变不了；可以停用或删除它")
        XCTAssertFalse(XDialEditorInputs.messageAfterRefresh(lineRemoved: true, sourceName: "机场").contains("删除"),
                       "刷新已把线路移出配置库，没有可删的")
    }

    // MARK: Item 3 — front proxy problems: actions every device has

    func testFrontProxyProblemsAskOnlyToEnableOrRemove() {
        var lib = XDialLibrary.defaultLibrary()
        let relay = XDialLine(id: "relay", name: "中转", type: XDialConstants.lineTypeSOCKS, enabled: false,
                              server: "r.example.com", serverPort: 1080)
        var a = XDialLine(id: "a", name: "A", type: XDialConstants.lineTypeSOCKS, server: "a.example.com", serverPort: 1080)
        a.extra = ["detour": .string("relay")]
        lib.lines = [relay, a]
        XCTAssertEqual(XDialEditorValidation.problems(for: a, credentials: [:], in: lib, isNew: false).filter { $0.field == .detour }.map(\.message),
                       ["前置代理「中转」已停用，请启用它或去掉前置代理"])
        a.extra = ["detour": .string("gone")]
        XCTAssertEqual(XDialEditorValidation.problems(for: a, credentials: [:], in: lib, isNew: false).filter { $0.field == .detour }.map(\.message),
                       ["前置代理已被删除，请去掉前置代理"])
    }

    // MARK: Item 5 — a line's type is its protocol in the core's errors too

    func testCoreErrorsCallALinesTypeItsProtocol() {
        var lib = XDialLibrary.defaultLibrary()
        lib.lines = [XDialLine(id: "hk", name: "香港", type: "snell")]
        lib.groups = [XDialLineGroup(id: "g", name: "组")]
        lib.ruleSets = [XDialRuleSet(id: "rs", name: "规则")]
        XCTAssertEqual(CoreErrorHumanizer.humanize("lines[0].type: 不支持的线路类型 \"snell\"", library: lib),
                       "线路「香港」的协议：不支持的线路类型 \"snell\"")
        XCTAssertEqual(CoreErrorHumanizer.humanize("rule_sets[0].kind: 不支持的规则集类型 \"x\"（仅支持 inline / remote）", library: lib)?
                        .hasPrefix("规则集「规则」的类型："), true)
        XCTAssertEqual(CoreErrorHumanizer.humanize("groups[0].mode: 不支持的线路组模式 \"x\"", library: lib)?.hasPrefix("线路组「组」的模式："), true)
        // A `type` deeper in a line (its transport) is not the protocol.
        XCTAssertEqual(CoreErrorHumanizer.humanize("lines[0].transport.type: x", library: lib)?.contains("协议"), false)
    }
}
