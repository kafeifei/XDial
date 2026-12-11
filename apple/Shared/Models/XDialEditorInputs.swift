import Foundation

/// Where a problem the shared rules (`XDialEditorValidation`) report about a line can be fixed.
public enum XDialEditPlace: String, Sendable, Hashable {
    /// The editor on the device at hand has an input for it.
    case thisDevice
    /// Not here, but the Mac and the iPhone editors both have an input for it.
    case macOrIPhone
    /// Only the Mac editor has an input for it.
    case macOnly
}

/// Which problems each platform's LINE editor can fix: the problem fields it has an input for, by
/// protocol. Decides where a form sends people for what it cannot fix ("请在 Mac 或 iPhone 上编辑" /
/// "请在 Mac 上编辑").
///
/// ⚠️ These lists mirror the editors' actual inputs. iOS 编辑器加输入框时同步改这里
/// (`iPhoneLineFields`, `iPhoneCanFix`; `apple/ios/Sources/IOSConfigView.swift`, `IOSLineEditorSheet`);
/// 电视端编辑器加输入框时同步改 `tvLineFields` / `tvEditableLineTypes`
/// (`apple/tvos/Sources/TVRootView.swift`). `XDialSharedRound6Tests` pins the lists.
///
/// Usage, on the TV: `XDialEditorInputs.place(for: problems, lineType: type, on: .tv, sshUsesPrivateKey: …)`:
/// `.thisDevice` → fix in the form, `.macOrIPhone` → "请在 Mac 或 iPhone 上编辑这条线路",
/// `.macOnly` → "请在 Mac 上编辑这条线路". On the iPhone the same with `on: .iPhone` (never `.macOrIPhone`).
public enum XDialEditorInputs {
    public enum Device: String, Sendable, Hashable {
        case mac
        case iPhone
        case tv
    }

    // MARK: iPhone (IOSLineEditorSheet)

    /// The problem fields the iPhone line editor has an input for with `type`, as it shows them:
    /// - every protocol: ID, name, protocol;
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
    /// congestion control, multiplex, the front proxy (detour), `extra`.
    public static func iPhoneLineFields(forType type: String) -> Set<XDialEditorProblem.Field> {
        var fields: Set<XDialEditorProblem.Field> = [.objectID, .name, .type]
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
    /// protocol stays as it is).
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

    // MARK: Where to fix

    /// Where `problem` of a line of `lineType` can be fixed, seen from `device`. The Mac editor has
    /// an input for everything (`.thisDevice` there).
    public static func place(
        for problem: XDialEditorProblem,
        lineType: String,
        on device: Device,
        sshUsesPrivateKey: Bool = false
    ) -> XDialEditPlace {
        switch device {
        case .mac:
            return .thisDevice
        case .iPhone:
            return iPhoneCanFix(problem, lineType: lineType) ? .thisDevice : .macOnly
        case .tv:
            if tvLineFields(forType: lineType, sshUsesPrivateKey: sshUsesPrivateKey).contains(problem.field) {
                return .thisDevice
            }
            return iPhoneCanFix(problem, lineType: lineType) ? .macOrIPhone : .macOnly
        }
    }

    /// Where ALL of `problems` can be fixed: the narrowest place any of them needs (`.thisDevice` for
    /// none).
    public static func place(
        for problems: [XDialEditorProblem],
        lineType: String,
        on device: Device,
        sshUsesPrivateKey: Bool = false
    ) -> XDialEditPlace {
        let places = problems.map { place(for: $0, lineType: lineType, on: device, sshUsesPrivateKey: sshUsesPrivateKey) }
        if places.contains(.macOnly) {
            return .macOnly
        }
        return places.contains(.macOrIPhone) ? .macOrIPhone : .thisDevice
    }
}
