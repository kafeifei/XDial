import CryptoKit
import Foundation

/// What a line's source does to it later, so the editors can say so while it is edited.
///
/// The core REPLACES a source's lines whenever it is refreshed (by hand or by its automatic update)
/// or imported again under the same source: of the line as the library had it, only the name and
/// a "disabled" chosen by the user are kept (`core/subscription/merge.go`, `keepUserLineNames`,
/// `inheritUserDisabledLines`); the IDs stay, so group members, selections and scenario rules stay
/// too. Every other field (protocol, server, port, credentials, TLS, transport, the front proxy,
/// engine options, WireGuard peers) becomes the subscription's / the content's again. Nothing in
/// the library records what was changed on this device, and the refresh reports nothing: the
/// editors tell it in advance.
///
/// Usage in the line editors (Mac, iPhone; the TV edits only lines without a source):
/// - at the top of the form, when not `nil`: `overwriteNote(for: line, in: store.library)`;
/// - next to the fields, live: `revertNotice(original:originalSecrets:edited:editedSecrets:in:)`
///   ("你改的「服务器、密码」会在下次刷新订阅「机场」时恢复成订阅里的内容");
/// - under "去掉前置代理" (iPhone) / the front proxy picker (Mac): `detourNote(for:in:)`;
/// - deleting such a line: `deletionNote(for:in:)`.
public enum XDialLineRefresh {
    /// What overwrites a line, and how.
    public enum Overwriter: Sendable, Hashable {
        /// Its source has a subscription link: every refresh (by hand, or the automatic update)
        /// replaces it with the subscription's line.
        case subscription(sourceID: String, sourceName: String)
        /// Its source was imported from text or a file under a name that a new import with the
        /// same source name (`nameLeftEmpty`: the name field left empty, which named the source
        /// "订阅导入") lands in again: importing the same content that way replaces it.
        case reimport(sourceID: String, sourceName: String, nameLeftEmpty: Bool)
    }

    /// What overwrites `line`, `nil` for nothing: a line added by hand, a line whose source is gone,
    /// and a line of a source no import lands in again (migrated from the old app, renamed after
    /// the import, added by hand: an import under its name makes a new source instead).
    public static func overwriter(of line: XDialLine, in library: XDialLibrary) -> Overwriter? {
        let sourceID = (line.sourceID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceID.isEmpty, let source = library.sources.first(where: { $0.id == sourceID }) else {
            return nil
        }
        if !goTrimmed(source.url ?? "").isEmpty {
            return .subscription(sourceID: source.id, sourceName: source.name)
        }
        guard source.kind != XDialConstants.sourceManual, source.kind != XDialConstants.sourceSeed else {
            return nil
        }
        if source.id == importedSourceID(forName: "") {
            return .reimport(sourceID: source.id, sourceName: source.name, nameLeftEmpty: true)
        }
        if source.id == importedSourceID(forName: source.name) {
            return .reimport(sourceID: source.id, sourceName: source.name, nameLeftEmpty: false)
        }
        return nil
    }

    /// The ID the core gives a source imported from text or a file under `name` (no link):
    /// `core/subscription/parser.go` `normalizeSourceID`. An import whose name gives the ID of a
    /// source in the library replaces that source's lines.
    static func importedSourceID(forName name: String) -> String {
        let trimmed = goTrimmed(name)
        guard !trimmed.isEmpty else {
            return "sub-import"
        }
        let slug = sanitizedSlug(trimmed, maxLength: 24)
        return slug.isEmpty ? "sub-" + shortHash(trimmed, length: 6) : slug + "-" + shortHash(trimmed, length: 6)
    }

    /// The ID the core gives a NEW source imported with the subscription link `url`
    /// (`normalizeSourceID`: "sub-" and 8 hex digits of the link's SHA-256), `nil` for no link. An
    /// import with a link first goes to the source that already has that link, whatever its ID
    /// (`ImportAndApplyWithNotes`); only without one does this ID decide.
    static func importedSourceID(forURL url: String) -> String? {
        let trimmed = goTrimmed(url)
        return trimmed.isEmpty ? nil : "sub-" + shortHash(trimmed, length: 8)
    }

    /// Go's `strings.TrimSpace`: without the characters `unicode.IsSpace` counts as space at either
    /// end. Unlike `CharacterSet.whitespacesAndNewlines` that does not take U+200B (zero width
    /// space), and it goes by Unicode scalar, never by grapheme (a space with a combining mark after
    /// it is still trimmed, the mark stays).
    static func goTrimmed(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !isGoSpace($0) }),
              let last = scalars.lastIndex(where: { !isGoSpace($0) }) else {
            return ""
        }
        return String(String.UnicodeScalarView(scalars[first...last]))
    }

    /// `unicode.IsSpace`: '\t', '\n', '\v', '\f', '\r', ' ', U+0085, U+00A0, and the other
    /// characters of category Z that Unicode calls White_Space (U+1680, U+2000–U+200A, U+2028,
    /// U+2029, U+202F, U+205F, U+3000).
    private static func isGoSpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    /// What `strings.ToLower` turns `scalar` into when that is a–z / 0–9, `nil` otherwise (it then
    /// separates the slug). Go lowers one scalar at a time by its simple mapping: A–Z, U+0130 (İ) →
    /// "i" and U+212A (Kelvin sign) → "k" are the only scalars that become a–z / 0–9 without being
    /// them already (`String.lowercased()` would make İ "i" plus a combining dot).
    private static func goLowerSlugCharacter(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
        switch scalar.value {
        case 0x61...0x7A, 0x30...0x39:
            return scalar
        case 0x41...0x5A:
            return Unicode.Scalar(scalar.value + 0x20)
        case 0x130:
            return "i"
        case 0x212A:
            return "k"
        default:
            return nil
        }
    }

    /// `sanitizeSlug`: lower case (`goLowerSlugCharacter`), every run of other characters one "-",
    /// no "-" at either end, at most `maxLength` characters.
    private static func sanitizedSlug(_ text: String, maxLength: Int) -> String {
        var slug = ""
        var pendingDash = false
        for scalar in text.unicodeScalars {
            if let lowered = goLowerSlugCharacter(scalar) {
                if pendingDash, !slug.isEmpty {
                    slug.append("-")
                }
                pendingDash = false
                slug.unicodeScalars.append(lowered)
            } else {
                pendingDash = true
            }
        }
        if slug.count > maxLength {
            slug = String(slug.prefix(maxLength))
            while slug.hasSuffix("-") {
                slug.removeLast()
            }
        }
        return slug
    }

    private static func shortHash(_ text: String, length: Int) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(length))
    }

    // MARK: Notes

    /// The note at the top of a line editor, `nil` for a line nothing overwrites:
    /// - "这条线路来自订阅「机场」：刷新订阅（含自动更新）时，除名称和启用状态外，其余设置都会恢复成订阅里的内容";
    /// - "这条线路来自导入的来源「节点」：以后导入时只要把来源名称填为「节点」，除名称和启用状态外，其余设置都会恢复成
    ///   导入内容里的样子" ("…把来源名称留空…" for a source named by an empty name field). Never "the same name
    ///   again": the name may be one the import did not get by itself (the Mac's "另建为「config 2」").
    public static func overwriteNote(for line: XDialLine, in library: XDialLibrary) -> String? {
        switch overwriter(of: line, in: library) {
        case .subscription(_, let sourceName):
            return "这条线路来自订阅「\(sourceName)」：刷新订阅（含自动更新）时，除名称和启用状态外，其余设置都会恢复成订阅里的内容"
        case .reimport(_, let sourceName, let nameLeftEmpty):
            return "这条线路来自导入的来源「\(sourceName)」：以后导入时只要把\(importName(sourceName, nameLeftEmpty))，除名称和启用状态外，其余设置都会恢复成导入内容里的样子"
        case nil:
            return nil
        }
    }

    /// The note under "去掉前置代理" (or the front proxy picker) of a line something overwrites:
    /// "下次刷新订阅「机场」（含自动更新）时，前置代理会恢复成订阅里的设置" /
    /// "…以后导入时只要把来源名称填为「节点」，前置代理就会恢复成导入内容里的设置". `nil` otherwise.
    public static func detourNote(for line: XDialLine, in library: XDialLibrary) -> String? {
        switch overwriter(of: line, in: library) {
        case .subscription(_, let sourceName):
            return "下次刷新订阅「\(sourceName)」（含自动更新）时，前置代理会恢复成订阅里的设置"
        case .reimport(_, let sourceName, let nameLeftEmpty):
            return "这条线路来自导入的来源「\(sourceName)」：以后导入时只要把\(importName(sourceName, nameLeftEmpty))，前置代理就会恢复成导入内容里的设置"
        case nil:
            return nil
        }
    }

    /// What deleting a line something overwrites leads to: "这条线路来自订阅「机场」：订阅里还有它的话，下次刷新
    /// 订阅（含自动更新）时会被重新加回来" / "…以后再次导入同一份内容并把来源名称填为「节点」时，它会被重新加回来".
    /// `nil` otherwise.
    public static func deletionNote(for line: XDialLine, in library: XDialLibrary) -> String? {
        switch overwriter(of: line, in: library) {
        case .subscription(_, let sourceName):
            return "这条线路来自订阅「\(sourceName)」：订阅里还有它的话，下次刷新订阅（含自动更新）时会被重新加回来"
        case .reimport(_, let sourceName, let nameLeftEmpty):
            return "这条线路来自导入的来源「\(sourceName)」：以后再次导入同一份内容并把\(importName(sourceName, nameLeftEmpty))时，它会被重新加回来"
        case nil:
            return nil
        }
    }

    /// "你改的「服务器、密码」会在下次刷新订阅「机场」时恢复成订阅里的内容" (or "…会在下次导入并把来源名称填为
    /// 「节点」时恢复成导入内容里的样子"), for the fields `fieldsRevertedOnRefresh` lists. `nil` when
    /// nothing overwrites the line or nothing that would be reverted was changed.
    public static func revertNotice(
        original: XDialLine,
        originalSecrets: [String: String],
        edited: XDialLine,
        editedSecrets: [String: String],
        in library: XDialLibrary
    ) -> String? {
        guard let overwriter = overwriter(of: original, in: library) else {
            return nil
        }
        let fields = fieldsRevertedOnRefresh(original: original, originalSecrets: originalSecrets,
                                             edited: edited, editedSecrets: editedSecrets)
        guard !fields.isEmpty else {
            return nil
        }
        let list = "「" + fields.joined(separator: "、") + "」"
        switch overwriter {
        case .subscription(_, let sourceName):
            return "你改的\(list)会在下次刷新订阅「\(sourceName)」时恢复成订阅里的内容"
        case .reimport(_, let sourceName, let nameLeftEmpty):
            return "你改的\(list)会在下次导入并把\(importName(sourceName, nameLeftEmpty))时恢复成导入内容里的样子"
        }
    }

    /// How an import lands in the source named `sourceName`, after "把": "来源名称填为「节点」" /
    /// "来源名称留空" (`nameLeftEmpty`).
    static func importName(_ sourceName: String, _ nameLeftEmpty: Bool) -> String {
        nameLeftEmpty ? "来源名称留空" : "来源名称填为「\(sourceName)」"
    }

    // MARK: Changed fields

    /// The fields of `edited` that differ from `original` and that a refresh (or a same-name import)
    /// puts back: everything except the name and the enabled state, in the editors' words and form
    /// order, each once: 协议, 服务器, 端口, 用户名, 密码 (UUID for VMess / VLESS, 密码或私钥 for SSH),
    /// UUID, 加密方式, Flow, TLS, REALITY, 传输层, 多路复用, 前置代理, the names of other engine options
    /// (`XDialLine.extraKeyDisplayName`, "附加参数" for one not known), WireGuard's 本机地址 / 私钥 /
    /// Peer / 预共享密钥…
    ///
    /// A secret counts as changed when its reference changed, or when `editedSecrets` holds a value
    /// for it other than the one `originalSecrets` had (a secret the form does not carry is not
    /// changed). `originalSecrets`: the stored secrets of `original` (`XDialEditorReload.storedSecrets`);
    /// `editedSecrets`: what the secret fields hold, keyed by `edited`'s references.
    public static func fieldsRevertedOnRefresh(
        original: XDialLine,
        originalSecrets: [String: String],
        edited: XDialLine,
        editedSecrets: [String: String]
    ) -> [String] {
        var labels: [String] = []
        func add(_ label: String) {
            if !labels.contains(label) {
                labels.append(label)
            }
        }
        let before = tree(of: original)
        let after = tree(of: edited)
        func changed(_ key: String, ignoring nested: Set<String> = []) -> Bool {
            !same(stripped(before[key], nested), stripped(after[key], nested))
        }

        if original.type != edited.type { add("协议") }
        if changed("server") { add("服务器") }
        if changed("server_port") { add("端口") }
        if changed("username") { add("用户名") }
        if secretChanged(.main, original, originalSecrets, edited, editedSecrets) {
            add(mainSecretLabel(edited.type))
        }
        if changed("uuid") { add("UUID") }
        if changed("method") || changed("security") { add("加密方式") }
        if changed("alter_id") { add("Alter ID") }
        if changed("flow") { add("Flow") }
        if changed("plugin") || changed("plugin_opts") { add("插件") }
        if changed("network") { add("网络") }
        if changed("up_mbps") || changed("down_mbps") { add("带宽") }
        if changed("congestion_control") { add("拥塞控制") }
        if changed("udp_relay_mode") { add("UDP 中继模式") }
        if changed("zero_rtt_handshake") { add("0-RTT") }
        if changed("udp_over_tcp") { add("UDP over TCP") }
        if changed("obfs_type") { add("混淆") }
        if secretChanged(.obfs, original, originalSecrets, edited, editedSecrets) { add("混淆密码") }
        if changed("tls", ignoring: ["reality"]) { add("TLS") }
        if !same((before["tls"] as? [String: Any])?["reality"], (after["tls"] as? [String: Any])?["reality"]) {
            add("REALITY")
        }
        if changed("transport") { add("传输层") }
        if changed("multiplex") { add("多路复用") }
        if changed("openconnect", ignoring: ["totp_credential_ref", "cookie_ref"]) { add("OpenConnect 设置") }
        if secretChanged(.openConnectTOTP, original, originalSecrets, edited, editedSecrets) { add("令牌密钥") }
        if secretChanged(.openConnectCookie, original, originalSecrets, edited, editedSecrets) { add("Cookie") }
        if changed("tailscale", ignoring: ["auth_key_ref"]) { add("Tailscale 设置") }
        if secretChanged(.tailscaleAuthKey, original, originalSecrets, edited, editedSecrets) { add("Auth Key") }

        let beforeWG = before["wireguard"] as? [String: Any]
        let afterWG = after["wireguard"] as? [String: Any]
        if !same(beforeWG?["local_address"], afterWG?["local_address"]) { add("本机地址") }
        if secretChanged(.wireGuardPrivateKey, original, originalSecrets, edited, editedSecrets) { add("私钥") }
        if !same(beforeWG?["mtu"], afterWG?["mtu"]) { add("MTU") }
        let peersBefore = (beforeWG?["peers"] as? [Any])?.map { stripped($0, ["pre_shared_key_ref"]) }
        let peersAfter = (afterWG?["peers"] as? [Any])?.map { stripped($0, ["pre_shared_key_ref"]) }
        if !same(peersBefore, peersAfter) { add("Peer") }
        let peerCount = max(original.wireguard?.peers.count ?? 0, edited.wireguard?.peers.count ?? 0)
        let alignedOriginal = XDialEditorMerge.alignedPeers(of: original, to: edited)
        for peer in 0..<peerCount
        where secretChanged(.wireGuardPreSharedKey(peer: peer), alignedOriginal, originalSecrets, edited, editedSecrets) {
            add("预共享密钥")
        }

        let extraBefore = original.extra ?? [:]
        let extraAfter = edited.extra ?? [:]
        if extraBefore["detour"] != extraAfter["detour"] { add("前置代理") }
        for key in Set(extraBefore.keys).union(extraAfter.keys).sorted() where key != "detour" && extraBefore[key] != extraAfter[key] {
            let name = XDialLine.extraKeyDisplayName(key)
            add(name == key ? "附加参数" : name)
        }
        return labels
    }

    private static func mainSecretLabel(_ type: String) -> String {
        switch type {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            return "UUID"
        case XDialConstants.lineTypeSSH:
            return "密码或私钥"
        default:
            return "密码"
        }
    }

    private static func secretChanged(
        _ kind: XDialEditorMerge.SecretSlot.Kind,
        _ original: XDialLine,
        _ originalSecrets: [String: String],
        _ edited: XDialLine,
        _ editedSecrets: [String: String]
    ) -> Bool {
        let slot = XDialEditorMerge.SecretSlot(kind: kind)
        let originalRef = slot.reference(in: original)
        let editedRef = slot.reference(in: edited)
        if originalRef != editedRef {
            return true
        }
        guard let editedRef, let typed = editedSecrets[editedRef] else {
            return false
        }
        return typed != (originalSecrets[editedRef] ?? "")
    }

    private static func tree(of line: XDialLine) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(line),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    /// `value` without the keys `nested` of its top-level object.
    private static func stripped(_ value: Any?, _ nested: Set<String>) -> Any? {
        guard !nested.isEmpty, var object = value as? [String: Any] else {
            return value
        }
        for key in nested {
            object[key] = nil
        }
        return object
    }

    /// Equal once "empty" is taken as "not set" (`normalized`): a form writes "" or `false` where the
    /// library had nothing, which is no change.
    private static func same(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (normalized(lhs), normalized(rhs)) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return (lhs as AnyObject).isEqual(rhs)
        default:
            return false
        }
    }

    /// `nil` for nothing set: `null`, "", 0 / `false`, and an array or object holding nothing set;
    /// objects without their unset keys otherwise. Array elements keep their places.
    private static func normalized(_ value: Any?) -> Any? {
        switch value {
        case nil, is NSNull:
            return nil
        case let string as String:
            return string.isEmpty ? nil : string
        case let number as NSNumber:
            return number == 0 ? nil : number
        case let array as [Any]:
            let items = array.map { normalized($0) ?? NSNull() }
            return items.allSatisfy { $0 is NSNull } ? nil : items
        case let object as [String: Any]:
            var kept: [String: Any] = [:]
            for (key, item) in object {
                if let item = normalized(item) {
                    kept[key] = item
                }
            }
            return kept.isEmpty ? nil : kept
        default:
            return value
        }
    }
}
