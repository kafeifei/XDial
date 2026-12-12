import Foundation

/// Whether a problem the shared rules (`XDialEditorValidation`) report about a line can be fixed
/// in the line editor of the device at hand.
///
/// Each device keeps its own library (the Mac in `~/.xdial`, the iPhone and the TV in their own app
/// group) and nothing syncs them: an edit on another device never reaches this one. So a form never
/// sends people elsewhere; for what it cannot fix it says what can be done HERE
/// (`XDialEditorInputs.remedy(for:in:)`).
public enum XDialEditPlace: String, Sendable, Hashable {
    /// This device's editor has an input for it: fix it in the form.
    case thisDevice
    /// This device's editor has no input for it.
    case notOnThisDevice
}

/// Which problems each platform's LINE editor can fix: the problem fields it has an input for, by
/// protocol. Decides whether a form can fix a problem itself (`.thisDevice`) or has to say what can
/// be done on this device instead (`.notOnThisDevice` → `remedy(for:in:)`).
///
/// ⚠️ These lists mirror the editors' actual inputs. iOS 编辑器加输入框时同步改这里
/// (`iPhoneLineFields`, `iPhoneCanFix`; `apple/ios/Sources/IOSConfigView.swift`, `IOSLineEditorSheet`);
/// 电视端编辑器加输入框时同步改 `tvLineFields` / `tvEditableLineTypes`
/// (`apple/tvos/Sources/TVRootView.swift`). `XDialSharedRound6Tests` pins the lists.
///
/// Usage, on the TV: `XDialEditorInputs.place(for: problems, lineType: type, on: .tv, sshUsesPrivateKey: …)`:
/// `.thisDevice` → fix in the form; `.notOnThisDevice` → show
/// `XDialEditorInputs.remedy(for: line, in: store.library, on: .tv).message` ("本机改不了，可以刷新订阅
/// 「X」，按订阅当前内容更新这条线路；…" / "…重新导入同一份内容并把来源名称填为「X」…" …). On the iPhone the same with
/// `on: .iPhone`.
public enum XDialEditorInputs {
    public enum Device: String, Sendable, Hashable {
        case mac
        case iPhone
        case tv
    }

    // MARK: iPhone (IOSLineEditorSheet)

    /// The problem fields the iPhone line editor has an input for with `type`, as it shows them:
    /// - every protocol: ID, name, protocol, and the front proxy (`.detour`): the iPhone cannot pick
    ///   one, but it can take it away ("去掉前置代理"), which fixes every front proxy problem;
    /// - OpenConnect: gateway, port, password, TOTP secret / token mode, cookie, flavor (no DPD input;
    ///   the gateway certificate inputs are not a problem field);
    /// - Tailscale: control URL, auth key;
    /// - WireGuard: local address, private key, and the FIRST peer's server, port, public key and
    ///   allowed IPs (`.wireGuardPeer`, see `iPhoneCanFix`); no pre-shared keys, no further peers;
    /// - the proxy protocols: server, port, the password / UUID (VMess / VLESS: the UUID field is
    ///   their secret; SSH: password or private key), UUID (VMess / VLESS / TUIC), flow (VLESS),
    ///   method (Shadowsocks), TLS (only the uTLS fingerprint makes a `.tls` problem: Trojan, VMess,
    ///   VLESS, HTTP, AnyTLS; Hysteria2 / TUIC have no fingerprint input), transport (Trojan / VMess /
    ///   VLESS).
    /// NOT on the iPhone: REALITY, plugin, obfuscation, VMess security, network, UDP relay,
    /// congestion control, multiplex, `extra`.
    public static func iPhoneLineFields(forType type: String) -> Set<XDialEditorProblem.Field> {
        var fields: Set<XDialEditorProblem.Field> = [.objectID, .name, .type, .detour]
        switch type {
        case XDialConstants.lineTypeOpenConnect:
            fields.formUnion([.server, .port, .secret, .openConnectToken, .openConnectCookie, .openConnectFlavor])
        case XDialConstants.lineTypeTailscale:
            fields.formUnion([.tailscaleControlURL, .tailscaleAuthKey])
        case XDialConstants.lineTypeWireGuard:
            fields.formUnion([.wireGuardLocalAddress, .wireGuardPrivateKey, .wireGuardPeer])
        default:
            fields.formUnion([.server, .port, .secret])
            if [XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS, XDialConstants.lineTypeTUIC].contains(type) {
                fields.insert(.uuid)
            }
            if type == XDialConstants.lineTypeVLESS {
                fields.insert(.flow)
            }
            if type == XDialConstants.lineTypeShadowsocks {
                fields.insert(.method)
            }
            if [XDialConstants.lineTypeTrojan, XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS,
                XDialConstants.lineTypeHTTP, XDialConstants.lineTypeAnyTLS].contains(type) {
                fields.insert(.tls)
            }
            if [XDialConstants.lineTypeTrojan, XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS].contains(type) {
                fields.insert(.transport)
            }
        }
        return fields
    }

    /// The iPhone line editor can fix `problem` of a line of `lineType`: its field has an input
    /// (`iPhoneLineFields`), and for a WireGuard peer it is about the FIRST peer and not about a
    /// pre-shared key or Reserved (the iPhone shows the first peer's server, port, public key and
    /// allowed IPs only).
    public static func iPhoneCanFix(_ problem: XDialEditorProblem, lineType: String) -> Bool {
        guard iPhoneLineFields(forType: lineType).contains(problem.field) else {
            return false
        }
        if problem.field == .wireGuardPeer {
            let message = problem.message
            if message.contains("预共享密钥") || message.contains("Reserved") {
                return false
            }
            // "第 N 个 Peer 的…" with several peers; "Peer …" alone with one.
            if message.contains(" 个 Peer"), !message.contains("第 1 个 Peer") {
                return false
            }
        }
        return true
    }

    // MARK: TV (the tvOS line editor)

    /// The protocols the TV line editor edits in full (others: only the name).
    public static let tvEditableLineTypes: [String] = [
        XDialConstants.lineTypeTailscale,
        XDialConstants.lineTypeOpenConnect,
        XDialConstants.lineTypeVLESS,
        XDialConstants.lineTypeTrojan,
        XDialConstants.lineTypeShadowsocks,
        XDialConstants.lineTypeVMess,
        XDialConstants.lineTypeHysteria2,
        XDialConstants.lineTypeTUIC,
        XDialConstants.lineTypeAnyTLS,
        XDialConstants.lineTypeSOCKS,
        XDialConstants.lineTypeHTTP,
        XDialConstants.lineTypeSSH
    ]

    /// The problem fields the TV line editor has an input for with `type`. `sshUsesPrivateKey`: an
    /// SSH line that logs in with a private key, which the TV cannot edit (no key input; its
    /// protocol stays as it is). No front proxy (`.detour`): the TV can neither pick one nor take it
    /// away.
    public static func tvLineFields(forType type: String, sshUsesPrivateKey: Bool = false) -> Set<XDialEditorProblem.Field> {
        var fields: Set<XDialEditorProblem.Field> = [.name, .objectID]
        guard tvEditableLineTypes.contains(type) else {
            return fields
        }
        let privateKeySSH = sshUsesPrivateKey && type == XDialConstants.lineTypeSSH
        if !privateKeySSH {
            fields.insert(.type)
        }
        if type == XDialConstants.lineTypeTailscale {
            fields.formUnion([.tailscaleControlURL, .tailscaleAuthKey])
            return fields
        }
        fields.formUnion([.server, .port])
        if type == XDialConstants.lineTypeShadowsocks {
            fields.insert(.method)
        }
        if [XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS, XDialConstants.lineTypeTUIC].contains(type) {
            fields.insert(.uuid)
        }
        let hasPassword = type != XDialConstants.lineTypeVLESS && type != XDialConstants.lineTypeVMess
        if hasPassword && !privateKeySSH {
            fields.insert(.secret)
        }
        if type == XDialConstants.lineTypeOpenConnect {
            fields.formUnion([.openConnectToken, .openConnectCookie])
        }
        return fields
    }

    // MARK: Fixable here or not

    /// Whether `problem` of a line of `lineType` can be fixed in `device`'s line editor. The Mac
    /// editor has an input for everything (`.thisDevice` there).
    public static func place(
        for problem: XDialEditorProblem,
        lineType: String,
        on device: Device,
        sshUsesPrivateKey: Bool = false
    ) -> XDialEditPlace {
        let fixable: Bool
        switch device {
        case .mac:
            fixable = true
        case .iPhone:
            fixable = iPhoneCanFix(problem, lineType: lineType)
        case .tv:
            fixable = tvLineFields(forType: lineType, sshUsesPrivateKey: sshUsesPrivateKey).contains(problem.field)
        }
        return fixable ? .thisDevice : .notOnThisDevice
    }

    /// Whether ALL of `problems` can be fixed in `device`'s line editor (`.thisDevice` for none).
    public static func place(
        for problems: [XDialEditorProblem],
        lineType: String,
        on device: Device,
        sshUsesPrivateKey: Bool = false
    ) -> XDialEditPlace {
        let fixable = problems.allSatisfy {
            place(for: $0, lineType: lineType, on: device, sshUsesPrivateKey: sshUsesPrivateKey) == .thisDevice
        }
        return fixable ? .thisDevice : .notOnThisDevice
    }

    // MARK: What can be done here instead

    /// What can be done ON THIS DEVICE about a line whose problem its editor cannot fix
    /// (`.notOnThisDevice`), by where the line comes from and what the device can do with it (the
    /// TV deletes and edits only lines without a source). Never another device (nothing syncs
    /// them), never an ID, and never more than the action does: a refresh or a re-import replaces
    /// the line (and the other lines of its source) with the subscription's / the content's, it
    /// does not fetch back just the part that is wrong (see `XDialLineRefresh`).
    public enum LineRemedy: Sendable, Hashable {
        /// The line's source has a subscription link: refresh it ("刷新", the button of the source
        /// lists on every device).
        case updateSubscription(sourceID: String, sourceName: String)
        /// The line's source was imported from text or a file under a name a new import lands in
        /// again: import the same content once more under that name (`nameLeftEmpty`: with the name
        /// field left empty). No deletion needed, the import replaces the source's lines.
        case reimportSource(sourceID: String, sourceName: String, nameLeftEmpty: Bool)
        /// This device can delete the line: delete it and add or import it again (a line added by
        /// hand, of a source that cannot be imported again: migrated from the old app, renamed, …,
        /// or of a source that is gone). The TV cannot add every protocol by hand; a URI import can.
        case deleteAndAddAgain
        /// The TV, a line of a source that cannot be refreshed or imported again: the TV cannot
        /// delete the line, but its source: delete the source (with its lines) and add or import
        /// the line again.
        case deleteSourceAndAddAgain(sourceID: String, sourceName: String)

        /// What to do, as a clause after "可以": "刷新「机场」", "重新导入「VPS」的原内容", …
        public var action: String {
            switch self {
            case .updateSubscription(_, let sourceName):
                return "刷新「\(sourceName)」"
            case .reimportSource(_, let sourceName, let nameLeftEmpty):
                return nameLeftEmpty ? "名称留空重新导入原内容" : "重新导入「\(sourceName)」的原内容"
            case .deleteAndAddAgain:
                return "删除后重新添加"
            case .deleteSourceAndAddAgain(_, let sourceName):
                return "删除来源「\(sourceName)」后重新导入"
            }
        }

        /// What else the action does, `nil` for nothing: a refresh / re-import puts back every line
        /// of the source as the subscription / the content has it.
        public var caveat: String? {
            switch self {
            case .updateSubscription, .reimportSource:
                return "你对其中线路的修改会还原"
            case .deleteAndAddAgain, .deleteSourceAndAddAgain:
                return nil
            }
        }

        /// The sentence a form shows for any problem: "可以刷新「机场」，你对其中线路的修改会还原". Promises
        /// nothing back: the problem may be one the subscription has as well.
        public var message: String {
            "可以\(action)" + (caveat.map { "，\($0)" } ?? "")
        }

        /// The sentence for lines that lost a password (or another secret): "刷新「机场」可取回密码，你对其中
        /// 线路的修改会还原". The subscription / the content holds the secret, so the refresh / re-import
        /// does bring it back. Deleting says no more than `message`.
        public var credentialMessage: String {
            guard let caveat else { return message }
            return "\(action)可取回密码，\(caveat)"
        }
    }

    /// What can be done on `device` about `line` (in `library`), see `LineRemedy`:
    /// - its source has a subscription link → refresh it (`XDialLineRefresh.Overwriter.subscription`);
    /// - its source was imported under a name an import lands in again → import the same content
    ///   with that name (`.reimport`);
    /// - otherwise, a device that can delete the line (Mac, iPhone; the TV for a line without a
    ///   source, or whose source is gone) → delete it and add or import it again; the TV, a line of
    ///   a source that is still there → delete that source and add or import the line again.
    public static func remedy(for line: XDialLine, in library: XDialLibrary, on device: Device) -> LineRemedy {
        switch XDialLineRefresh.overwriter(of: line, in: library) {
        case .subscription(let sourceID, let sourceName):
            return .updateSubscription(sourceID: sourceID, sourceName: sourceName)
        case .reimport(let sourceID, let sourceName, let nameLeftEmpty):
            return .reimportSource(sourceID: sourceID, sourceName: sourceName, nameLeftEmpty: nameLeftEmpty)
        case nil:
            break
        }
        let sourceID = (line.sourceID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if device == .tv, !sourceID.isEmpty, let source = library.sources.first(where: { $0.id == sourceID }) {
            return .deleteSourceAndAddAgain(sourceID: source.id, sourceName: source.name)
        }
        return .deleteAndAddAgain
    }

    /// After the line's subscription was refreshed from its form ("刷新订阅「X」"), when the problem
    /// is still there:
    /// - `lineRemoved` (the refresh removed the line from the library, so there is nothing to delete; a
    ///   save would make a manual copy that the same problems block). The subscription has no node of
    ///   that name any more, which is also what a subscription RENAMING the node looks like (providers
    ///   often change rate tags, "JP-01 | 1x" → "JP-01 | 1.5x": the line's ID follows the name, so the
    ///   renamed node is a new line already in the list): "刷新后这条线路已不在配置库里：订阅「机场」里已经
    ///   没有叫这个名字的节点。如果只是订阅给它改了名，它会以新名字出现在线路列表里；确实没有了的话，需要时请重新添加或
    ///   导入。这里列出的问题本机改不了，另存为手动线路也改不了";
    /// - otherwise (the subscription's line is like that): "订阅「机场」里的这条线路本身就是这样，刷新改变不了；
    ///   可以停用或删除它".
    public static func messageAfterRefresh(lineRemoved: Bool, sourceName: String) -> String {
        lineRemoved
            ? "刷新后这条线路已不在配置库里：订阅「\(sourceName)」里已经没有叫这个名字的节点。"
                + "如果只是订阅给它改了名，它会以新名字出现在线路列表里；确实没有了的话，需要时请重新添加或导入。"
                + "这里列出的问题本机改不了，另存为手动线路也改不了"
            : "订阅「\(sourceName)」里的这条线路本身就是这样，刷新改变不了；可以停用或删除它"
    }

    // MARK: Protocol switch

    /// Shown the moment a protocol switch empties a secret the user typed: "已清空代理密码，请按新协议填写"
    /// (the new protocol has a main secret of another kind), "已清空代理密码" (it has none). `nil` when
    /// both protocols mean the same secret, so nothing is cleared.
    public static func secretClearedNotice(
        old: XDialEditorReload.SecretMeaning,
        new: XDialEditorReload.SecretMeaning
    ) -> String? {
        guard old != new else {
            return nil
        }
        let cleared = "已清空\(old.label ?? "密码")"
        return new.label == nil ? cleared : cleared + "，请按新协议填写"
    }
}
