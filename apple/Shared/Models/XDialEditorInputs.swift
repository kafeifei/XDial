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
/// `XDialEditorInputs.remedy(for: line, in: store.library).message` ("本机改不了，可以刷新订阅「X」
/// 重新取回这条线路" / "…删除这条线路后重新导入" …). On the iPhone the same with `on: .iPhone`.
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
    /// (`.notOnThisDevice`): the same words on the iPhone and the TV, by where the line comes from.
    /// Never another device (nothing syncs them), never an ID.
    public enum LineRemedy: Sendable, Hashable {
        /// The line comes from a subscription with a link: refreshing it ("刷新", the button of the
        /// source lists on every device) fetches the line again.
        case updateSubscription(sourceID: String, sourceName: String)
        /// The line was imported from text or a file (or from a subscription that has no link any
        /// more): delete it and import it again.
        case deleteAndImportAgain
        /// The line was added by hand, or the source it came from is gone: delete it and add or
        /// import it again (the TV cannot add every protocol by hand, a URI import can).
        case deleteAndAddAgain

        /// What to do, as a clause: "刷新订阅「机场」重新取回这条线路", "删除这条线路后重新导入" …
        public var action: String {
            switch self {
            case .updateSubscription(_, let sourceName):
                return "刷新订阅「\(sourceName)」重新取回这条线路"
            case .deleteAndImportAgain:
                return "删除这条线路后重新导入"
            case .deleteAndAddAgain:
                return "删除这条线路后重新添加或导入"
            }
        }

        /// The sentence a form shows: "本机改不了，可以刷新订阅「机场」重新取回这条线路".
        public var message: String {
            "本机改不了，可以\(action)"
        }
    }

    /// What can be done on this device about `line` (in `library`), see `LineRemedy`:
    /// - its source is there and has a subscription link (what "刷新" needs) → refresh that
    ///   subscription;
    /// - its source is there without a link (imported from text or a file, a subscription whose
    ///   link was removed) → delete and import again;
    /// - added by hand (no source, or a manual / built-in one), or its source is gone → delete and
    ///   add or import again.
    public static func remedy(for line: XDialLine, in library: XDialLibrary) -> LineRemedy {
        let sourceID = (line.sourceID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceID.isEmpty else {
            return .deleteAndAddAgain
        }
        guard let source = library.sources.first(where: { $0.id == sourceID }) else {
            return .deleteAndAddAgain
        }
        if !(source.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .updateSubscription(sourceID: source.id, sourceName: source.name)
        }
        switch source.kind {
        case XDialConstants.sourceManual, XDialConstants.sourceSeed:
            return .deleteAndAddAgain
        default:
            return .deleteAndImportAgain
        }
    }
}
