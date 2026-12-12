import Foundation

// MARK: - Problem

/// One thing wrong with what an editor is about to save. `message` is a complete Chinese sentence
/// that can be shown as it is; `field` says which input it belongs to (for focus / highlighting).
public struct XDialEditorProblem: Error, LocalizedError, Sendable, Hashable, Identifiable, CustomStringConvertible {
    public enum Field: String, Sendable, Hashable, CaseIterable {
        case objectID
        case name
        case type
        case server
        case port
        case secret
        case uuid
        case method
        case security
        case flow
        case network
        case plugin
        case obfs
        case udpRelay
        case congestionControl
        case tls
        case reality
        case transport
        case multiplex
        case detour
        case openConnectFlavor
        case openConnectToken
        case openConnectCookie
        case openConnectDPD
        case tailscaleControlURL
        case tailscaleAuthKey
        case wireGuardLocalAddress
        case wireGuardPrivateKey
        case wireGuardPeer
        case extra
        case mode
        case members
        case followSource
        case selected
        case testURL
        case interval
        case tolerance
        case kind
        case conditions
        case url
        case format
        case downloadDetour
        case updateInterval
        case autoUpdateInterval
        case finalTarget
        case rules
        case remoteDNSServer
        case remoteDNSPath
    }

    public let field: Field
    public let message: String
    /// A secret the line refers to is no longer stored ("请重新填写密码"): editors that show their own
    /// note for that case tell such problems apart by this, never by the wording.
    public let isLostSecret: Bool

    public init(_ field: Field, _ message: String, isLostSecret: Bool = false) {
        self.field = field
        self.message = message
        self.isLostSecret = isLostSecret
    }

    public var id: String { "\(field.rawValue)\u{1F}\(message)" }
    public var description: String { message }
    public var errorDescription: String? { message }
}

public extension Array where Element == XDialEditorProblem {
    /// The first problem's text, for editors with a single error line.
    var firstMessage: String? { first?.message }

    /// Every problem on its own line.
    var summary: String { map(\.message).joined(separator: "\n") }
}

/// What `XDialEditorValidation.normalizedRemoteDNS` hands back: the values to store in
/// `XDialSettings.remoteDNSServer` / `remoteDNSPath` (`nil` = use the default).
public struct XDialRemoteDNSSetting: Sendable, Hashable {
    public var server: String?
    public var path: String?

    public init(server: String? = nil, path: String? = nil) {
        self.server = server
        self.path = path
    }
}

// MARK: - Rules

/// The one set of editor-level checks for all three hosts. Pure functions, no UI and no store:
/// an editor builds the object it is about to save and asks what is wrong with it.
///
/// The bar is "this can never connect" or "the engine refuses to start with it" — measured against
/// `core/compiler/compile.go`, `core/model/validate.go` and upstream sing-box 1.14.8 (constructor
/// checks, confirmed with `xdial config check`). Whatever the engine accepts and a real server may
/// accept is NOT blocked, and everything `core/subscription` produces passes.
///
/// Wording: `请填写X` when something is missing, `X格式不正确：…` when it is malformed,
/// `X…` plus what to do otherwise.
///
/// ## Lines (`lineProblems`)
///
/// | Applies to | Rule | Why |
/// |---|---|---|
/// | all | name not empty; type is one of the 13 known | model validation |
/// | all (new) | ID well-formed, not reserved, not taken | model validation |
/// | all | every `*_ref` the compiler reads for this type has a non-empty secret | compiler: "缺少凭据" |
/// | all | `extra.detour` names an existing line / group (not itself, not `block`); for an enabled line, not a disabled line | model validation (a disabled detour is refused once a scenario reaches the line) |
/// | proxies¹ | server: host name or IP only (no scheme, path, blank, `host:port`); IPv6 with or without brackets | engine dials it verbatim |
/// | proxies¹ | port 1–65535 (never defaulted) | model validation |
/// | proxies¹ | not the app's own mixed inbound (`127.0.0.1:<local_mixed_port>`) | model validation |
/// | Shadowsocks | method required and supported (any letter case: the compiler lower-cases it); password required unless method is `none`; 2022 methods need Base64 keys of the right size; plugin is empty / `obfs-local` / `v2ray-plugin` | engine: unknown method / missing password / decode key / plugin not found |
/// | Trojan, AnyTLS | password required | the engine starts without one, but no server accepts an empty password |
/// | Hysteria2 | password OPTIONAL; with an obfs type (`salamander` / `gecko`) the obfs password is required | engine: "missing obfs password" / "unknown obfs type" |
/// | VMess, VLESS | UUID required (plain field or credential); ANY text is accepted | upstream maps non-UUID text to a UUIDv5, as V2Ray does |
/// | VMess | security empty or auto / none / zero / aes-128-cfb / aes-128-gcm / chacha20-poly1305 | engine: unsupported security type |
/// | VLESS | flow empty or `xtls-rprx-vision` | engine: unsupported flow |
/// | TUIC | UUID required and a real UUID (canonical, 32 hex, `{…}` or `urn:uuid:`); password OPTIONAL; congestion control empty / cubic / new_reno / bbr; UDP-over-stream and a UDP relay mode exclude each other | engine: invalid uuid / unknown congestion control / conflict |
/// | SOCKS, HTTP | user name and password optional | — |
/// | SSH | password or key optional; a secret containing `-----BEGIN` must be one complete, multi-line PEM private key (so a key pasted into a single-line password field is caught) | compiler treats it as a key; engine: parse private key |
/// | SS, Trojan, VMess, VLESS, Hy2, TUIC, SOCKS | network empty / tcp / udp | engine: unknown network |
/// | types with TLS² | uTLS fingerprint empty or a known one | engine: unknown uTLS fingerprint |
/// | types with TLS² | REALITY on: public key (Base64URL, 32 bytes, no padding) and short ID (hex, even length, at most 16 digits); the fingerprint may be empty (the compiler uses `chrome`) | engine: invalid public_key / decode short_id; a longer short ID CRASHES sing-box 1.14.8 |
/// | Trojan, VMess, VLESS | transport type empty / ws / grpc / http / httpupgrade / quic; quic needs TLS | engine: unknown transport type / TLS required |
/// | SS, Trojan, VMess, VLESS | multiplex protocol empty / smux / yamux / h2mux | engine: unknown protocol |
/// | AnyTLS | `extra.tcp_fast_open` not true | model validation |
/// | OpenConnect | server required: `host`, `host:port` or `https://host[:port][/path]` (no other scheme, no blanks); port optional; flavor empty / anyconnect / gp / fortinet / f5 / pulse / nc; a token mode needs a token secret; DPD interval is a duration | engine: server must be an HTTPS host / unsupported flavor / software token requires a secret |
/// | Tailscale | control URL empty or http(s); auth key optional | interactive login works without a key |
/// | WireGuard | local addresses present, each an IP or a CIDR prefix; private key present, Base64 of 32 bytes; at least one peer; per peer: server (host / IP), port, public key (Base64, 32 bytes), allowed IPs present, each an IP or a CIDR prefix, pre-shared key (if any) Base64 of 32 bytes, reserved empty or 3 bytes | engine: missing private key / decode … key / missing allowed ips / invalid reserved value; bare IPs are completed to /32, /128 by the compiler |
///
/// ¹ Shadowsocks, Trojan, VMess, VLESS, Hysteria2, TUIC, AnyTLS, SOCKS, HTTP, SSH.
/// ² Trojan, VMess, VLESS, HTTP (optional TLS) and Hysteria2, TUIC, AnyTLS (always TLS).
///
/// ## Everything else
///
/// - **Durations** (`parseDuration`): sing-box's grammar, `5m`, `1h30m`, `300s`, `1.5h`, `2d`;
///   units ns / us / µs / ms / s / m / h / d, lower case, no blanks. A bare number is invalid.
/// - **Ports**: ASCII digits, 1–65535. Pre-fill of a new line (`defaultPort(forLineType:)`): SSH 22,
///   SOCKS5 1080, VLESS / Trojan / Hysteria2 / TUIC / AnyTLS 443, everything else empty. A pre-fill
///   only: an empty port is reported, never silently defaulted.
/// - **Object IDs**: `[A-Za-z0-9][A-Za-z0-9._:-]{0,127}` (same as `core/model`).
/// - **Groups**: name; mode selector / urltest; at least one member or an auto-include source; members
///   exist, are not `block` and not the group itself; no cycles; urltest groups hold no `direct`,
///   OpenConnect or Tailscale line; the default of a selector is one of its members; test URL http(s);
///   test interval any positive duration (the compiler raises the group's idle timeout to at least
///   the interval); tolerance as typed (`normalizedTolerance`, passed as `toleranceText`): empty or
///   0 = default 50 ms, otherwise 1–65535 ms.
/// - **Rule sets**: name; inline: at least one condition, valid CIDRs / regexes / ports / port ranges;
///   remote: http(s) URL, format empty / binary / source, download exit exists (not `block`, not a
///   disabled line), update interval a positive duration.
/// - **Sources**: name; URL empty or http(s); auto-update interval empty / 0 (off) or 15–43200
///   minutes, and only together with a URL.
/// - **Scenarios**: name; fallback exit exists and is not a disabled line; every rule's rule set and
///   exit exist, enabled rules do not point at a disabled line; at most one OpenConnect and one
///   Tailscale line in reach; no reachable group without a usable member; no disabled line reached
///   as a front proxy (`extra.detour`) or as the download exit of a remote rule set of an enabled
///   rule (same walk as `core/model/validate.go`).
/// - **Remote DNS** (`normalizedRemoteDNS`): empty = default (stored as `nil`); otherwise a host name,
///   an IP, `host:port` or an `https://` URL; the path gets its leading `/`.
public enum XDialEditorValidation {
    // MARK: Constants

    public static let autoUpdateMinimumMinutes = 15
    public static let autoUpdateMaximumMinutes = 43_200
    /// Upstream `DefaultURLTestIdleTimeout` (30 minutes). No longer a limit for the test interval:
    /// the compiler raises the group's `idle_timeout` to at least the interval. Kept for callers
    /// that still pass it to `durationProblem(_:label:maximum:)`.
    public static let urlTestMaximumInterval: TimeInterval = 30 * 60

    public static let proxyLineTypes: Set<String> = [
        XDialConstants.lineTypeShadowsocks, XDialConstants.lineTypeTrojan, XDialConstants.lineTypeVMess,
        XDialConstants.lineTypeVLESS, XDialConstants.lineTypeHysteria2, XDialConstants.lineTypeTUIC,
        XDialConstants.lineTypeAnyTLS, XDialConstants.lineTypeSOCKS, XDialConstants.lineTypeHTTP,
        XDialConstants.lineTypeSSH
    ]
    public static let knownLineTypes: Set<String> = proxyLineTypes.union([
        XDialConstants.lineTypeOpenConnect, XDialConstants.lineTypeTailscale, XDialConstants.lineTypeWireGuard
    ])

    /// Methods of sing-shadowsocks2 as shipped with sing-box 1.14.8.
    public static let shadowsocksMethods: [String] = [
        "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305",
        "aes-128-gcm", "aes-192-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "xchacha20-ietf-poly1305",
        "aes-128-ctr", "aes-192-ctr", "aes-256-ctr", "aes-128-cfb", "aes-192-cfb", "aes-256-cfb",
        "rc4-md5", "chacha20-ietf", "xchacha20", "none"
    ]
    public static let shadowsocksPlugins: [String] = ["obfs-local", "v2ray-plugin"]
    public static let vmessSecurities: [String] = ["auto", "none", "zero", "aes-128-cfb", "aes-128-gcm", "chacha20-poly1305"]
    public static let vlessFlows: [String] = ["xtls-rprx-vision"]
    public static let tuicCongestionControls: [String] = ["cubic", "new_reno", "bbr"]
    public static let hysteria2ObfsTypes: [String] = ["salamander", "gecko"]
    public static let transportTypes: [String] = ["ws", "grpc", "http", "httpupgrade", "quic"]
    public static let multiplexProtocols: [String] = ["smux", "yamux", "h2mux"]
    public static let utlsFingerprints: [String] = [
        "chrome", "firefox", "edge", "safari", "360", "qq", "ios", "android", "random", "randomized",
        "chrome_psk", "chrome_psk_shuffle", "chrome_padding_psk_shuffle", "chrome_pq", "chrome_pq_psk"
    ]
    public static let openConnectFlavors: [String] = ["anyconnect", "gp", "fortinet", "f5", "pulse", "nc"]
    public static let openConnectTokenModes: [String] = ["totp", "hotp", "stoken", "oidc"]

    // MARK: Same thing under the name `problems(for:)`

    public static func problems(
        for line: XDialLine,
        credentials: [String: String],
        in library: XDialLibrary,
        isNew: Bool = false
    ) -> [XDialEditorProblem] {
        lineProblems(line, credentials: credentials, in: library, isNew: isNew)
    }

    public static func problems(
        for group: XDialLineGroup,
        in library: XDialLibrary,
        isNew: Bool = false,
        toleranceText: String? = nil
    ) -> [XDialEditorProblem] {
        groupProblems(group, in: library, isNew: isNew, toleranceText: toleranceText)
    }

    public static func problems(for ruleSet: XDialRuleSet, in library: XDialLibrary, isNew: Bool = false) -> [XDialEditorProblem] {
        ruleSetProblems(ruleSet, in: library, isNew: isNew)
    }

    public static func problems(for source: XDialSource, in library: XDialLibrary, isNew: Bool = false) -> [XDialEditorProblem] {
        sourceProblems(source, in: library, isNew: isNew)
    }

    public static func problems(for scenario: XDialScenario, in library: XDialLibrary, isNew: Bool = false) -> [XDialEditorProblem] {
        scenarioProblems(scenario, in: library, isNew: isNew)
    }

    // MARK: Lines

    /// What is wrong with `line`. `credentials` is the credential map as it will be AFTER the save
    /// (what is stored, overlaid with what the user typed; see `effectiveCredentials`), keyed by
    /// the line's `*_ref` values. `library` is the library the line goes into (it may or may not
    /// contain an older version of the line). With `isNew` the ID is checked as well.
    public static func lineProblems(
        _ line: XDialLine,
        credentials: [String: String],
        in library: XDialLibrary,
        isNew: Bool = false
    ) -> [XDialEditorProblem] {
        var problems: [XDialEditorProblem] = []
        func add(_ field: XDialEditorProblem.Field, _ message: String) {
            problems.append(XDialEditorProblem(field, message))
        }

        if isNew, let problem = newObjectIDProblem(line.id, kind: .line, in: library) {
            problems.append(problem)
        }
        if trimmed(line.name).isEmpty {
            add(.name, "请填写线路名称")
        }
        guard knownLineTypes.contains(line.type) else {
            add(.type, line.type.isEmpty ? "请选择协议" : "不支持的协议「\(line.type)」")
            return problems
        }

        let typeName = XDialConstants.lineTypeDisplayName(line.type)
        let secrets = SecretLookup(credentials: credentials)

        if let detour = line.detourTargetID {
            if detour == line.id {
                add(.detour, "前置代理不能是这条线路自己")
            } else if detour == XDialConstants.lineBlock {
                add(.detour, "前置代理不能是「阻断」")
            } else if let detourLine = library.lines.first(where: { $0.id == detour }) {
                // `core/model` refuses it as soon as a scenario reaches this line. A disabled line
                // is reached by nothing, so its own detour does not matter.
                if line.isEnabled, !detourLine.isEnabled {
                    add(.detour, "前置代理「\(detourLine.name)」已停用，请启用它或去掉前置代理")
                }
            } else if detour != XDialConstants.lineDirect,
                      !library.groups.contains(where: { $0.id == detour }) {
                // Deleted: there is no name to show, and its ID means nothing to the user.
                add(.detour, "前置代理已被删除，请去掉前置代理")
            }
        }

        switch line.type {
        case XDialConstants.lineTypeOpenConnect:
            problems.append(contentsOf: openConnectProblems(line, secrets: secrets, library: library))
        case XDialConstants.lineTypeTailscale:
            if let controlURL = nonEmpty(line.tailscale?.controlURL),
               let problem = httpURLProblem(controlURL, label: "Control URL") {
                add(.tailscaleControlURL, problem + "；使用官方服务请留空")
            }
            if let ref = nonEmpty(line.tailscale?.authKeyRef), secrets.value(ref) == nil {
                problems.append(lostSecret(.tailscaleAuthKey, "Auth Key"))
            }
        case XDialConstants.lineTypeWireGuard:
            problems.append(contentsOf: wireGuardProblems(line, secrets: secrets, library: library))
        default:
            problems.append(contentsOf: proxyProblems(line, typeName: typeName, secrets: secrets, library: library))
        }
        return problems
    }

    private static func proxyProblems(
        _ line: XDialLine,
        typeName: String,
        secrets: SecretLookup,
        library: XDialLibrary
    ) -> [XDialEditorProblem] {
        var problems: [XDialEditorProblem] = []
        func add(_ field: XDialEditorProblem.Field, _ message: String) {
            problems.append(XDialEditorProblem(field, message))
        }
        let type = line.type

        let server = trimmed(line.server)
        if let problem = proxyServerProblem(server) {
            add(.server, problem)
        }
        if (line.serverPort ?? 0) == 0 {
            add(.port, "请填写端口（1–65535）")
        } else if let mixedPort = library.settings.localMixedPort, mixedPort != 0,
                  line.serverPort == mixedPort, isLoopbackHost(server) {
            add(.port, "服务器 \(server):\(mixedPort) 就是本机的混合代理端口，会连回自己，请换一个地址或端口")
        }

        // The main credential: what it is depends on the protocol.
        let mainRef = nonEmpty(line.credentialRef)
        let mainSecret = mainRef.flatMap { secrets.value($0) }
        let plainUUID = trimmed(line.uuid)
        switch type {
        case XDialConstants.lineTypeShadowsocks:
            let method = trimmed(line.method).lowercased()
            if method.isEmpty {
                add(.method, "请填写 Shadowsocks 加密方式")
            } else if !shadowsocksMethods.contains(method) {
                add(.method, "加密方式「\(trimmed(line.method))」不受支持")
            }
            if method != "none" {
                if let mainSecret {
                    if method.hasPrefix("2022-"), let problem = shadowsocks2022KeyProblem(mainSecret, method: method) {
                        add(.secret, problem)
                    }
                } else {
                    problems.append(mainRef == nil ? XDialEditorProblem(.secret, "请填写 Shadowsocks 密码") : lostSecret(.secret, "密码"))
                }
            } else if mainRef != nil, mainSecret == nil {
                problems.append(lostSecret(.secret, "密码"))
            }
            if let plugin = nonEmpty(line.plugin), !shadowsocksPlugins.contains(plugin) {
                add(.plugin, "插件「\(plugin)」不受支持（可用：\(shadowsocksPlugins.joined(separator: "、"))）")
            }

        case XDialConstants.lineTypeTrojan, XDialConstants.lineTypeAnyTLS:
            // The engine starts with an empty password (it is only hashed), but a server that
            // accepts one does not exist in practice: the line would never connect.
            if mainSecret == nil {
                problems.append(mainRef == nil ? XDialEditorProblem(.secret, "请填写 \(typeName) 密码") : lostSecret(.secret, "密码"))
            }

        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            // Upstream turns any non-UUID text into a UUIDv5 (V2Ray's "custom ID"), so only an
            // empty value is wrong.
            if plainUUID.isEmpty, mainSecret == nil {
                problems.append(mainRef == nil ? XDialEditorProblem(.uuid, "请填写 UUID") : lostSecret(.uuid, "UUID"))
            } else if !plainUUID.isEmpty, mainRef != nil, mainSecret == nil {
                problems.append(lostSecret(.secret, "凭据"))
            }
            if type == XDialConstants.lineTypeVMess, let security = nonEmpty(line.security),
               !vmessSecurities.contains(security) {
                add(.security, "加密方式「\(security)」不受支持（可用：\(vmessSecurities.joined(separator: "、"))）")
            }
            if type == XDialConstants.lineTypeVLESS, let flow = nonEmpty(line.flow), !vlessFlows.contains(flow) {
                add(.flow, "Flow「\(flow)」不受支持（只支持 xtls-rprx-vision 或留空）")
            }

        case XDialConstants.lineTypeTUIC:
            // Same reading as the compiler: a plain UUID plus an optional password in the
            // credential, or no plain UUID and the credential IS the UUID (no password then).
            let effectiveUUID = plainUUID.isEmpty ? (mainSecret ?? "") : plainUUID
            if effectiveUUID.isEmpty {
                problems.append(plainUUID.isEmpty && mainRef != nil ? lostSecret(.uuid, "UUID") : XDialEditorProblem(.uuid, "请填写 UUID"))
            } else if !isValidUUID(effectiveUUID) {
                add(.uuid, "UUID 格式不正确：应形如 xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx")
            }
            if !plainUUID.isEmpty, mainRef != nil, mainSecret == nil {
                problems.append(lostSecret(.secret, "密码"))
            }
            if let congestion = nonEmpty(line.congestionControl), !tuicCongestionControls.contains(congestion) {
                add(.congestionControl, "拥塞控制「\(congestion)」不受支持（可用：\(tuicCongestionControls.joined(separator: "、"))）")
            }
            if line.udpOverTCP == true, nonEmpty(line.udpRelayMode) != nil {
                add(.udpRelay, "UDP over Stream 和 UDP 中继模式不能同时设置，请只保留一个")
            }

        case XDialConstants.lineTypeHysteria2:
            // No password is legal: a server may run without authentication.
            if mainRef != nil, mainSecret == nil {
                problems.append(lostSecret(.secret, "密码"))
            }
            if let obfsType = nonEmpty(line.obfsType) {
                if !hysteria2ObfsTypes.contains(obfsType) {
                    add(.obfs, "混淆类型「\(obfsType)」不受支持（可用：\(hysteria2ObfsTypes.joined(separator: "、"))）")
                }
                let obfsRef = nonEmpty(line.obfsPasswordRef)
                if obfsRef.flatMap({ secrets.value($0) }) == nil {
                    problems.append(obfsRef == nil ? XDialEditorProblem(.obfs, "请填写混淆密码") : lostSecret(.obfs, "混淆密码"))
                }
            }

        case XDialConstants.lineTypeSSH:
            if mainRef != nil, mainSecret == nil {
                problems.append(lostSecret(.secret, "密码或私钥"))
            } else if let mainSecret, looksLikeSSHPrivateKey(mainSecret) {
                // The compiler hands anything containing "-----BEGIN" to the engine as a private
                // key. A key that went through a single-line password field has lost its line
                // breaks and cannot be parsed.
                let checked = normalizedSSHPrivateKey(mainSecret)
                if let problem = checked.problem {
                    add(.secret, "SSH 私钥格式不正确：\(problem)")
                }
            }

        default:
            // SOCKS / HTTP: user name and password are optional.
            if mainRef != nil, mainSecret == nil {
                problems.append(lostSecret(.secret, "密码"))
            }
        }

        if networkTypes.contains(type), let network = nonEmpty(line.network), network != "tcp", network != "udp" {
            add(.network, "网络类型「\(network)」不受支持（只能是 tcp、udp 或留空）")
        }

        let tlsOn = effectiveTLSEnabled(line)
        if tlsOn, let tls = line.tls {
            if let fingerprint = nonEmpty(tls.utlsFingerprint), !utlsFingerprints.contains(fingerprint) {
                add(.tls, "uTLS 指纹「\(fingerprint)」不受支持（常用：chrome、firefox、safari、ios、random）")
            }
            if tls.reality?.enabled == true {
                let publicKey = trimmed(tls.reality?.publicKey)
                if publicKey.isEmpty {
                    add(.reality, "请填写 REALITY 公钥")
                } else if !isRealityPublicKey(publicKey) {
                    add(.reality, "REALITY 公钥格式不正确：应为 43 个字符的 Base64URL（32 字节，不带 = 号）")
                }
                let shortID = trimmed(tls.reality?.shortID)
                if !isRealityShortID(shortID) {
                    add(.reality, "REALITY Short ID 格式不正确：应为偶数个十六进制字符，最多 16 个")
                }
                // No fingerprint is fine: the compiler uses `chrome` then (the engine needs one).
            }
        }

        if transportLineTypes.contains(type), let transport = line.transport, !transport.type.isEmpty {
            if !transportTypes.contains(transport.type) {
                add(.transport, "传输方式「\(transport.type)」不受支持（可用：\(transportTypes.joined(separator: "、"))）")
            } else if transport.type == "quic", !tlsOn {
                add(.transport, "QUIC 传输需要开启 TLS")
            }
        }
        if multiplexLineTypes.contains(type), line.multiplex?.enabled == true,
           let muxProtocol = nonEmpty(line.multiplex?.protocolName), !multiplexProtocols.contains(muxProtocol) {
            add(.multiplex, "多路复用协议「\(muxProtocol)」不受支持（可用：\(multiplexProtocols.joined(separator: "、"))）")
        }
        if type == XDialConstants.lineTypeAnyTLS, case .bool(true) = line.extra?["tcp_fast_open"] {
            add(.extra, "AnyTLS 线路不支持 TCP 快速打开（TFO），请关闭")
        }
        return problems
    }

    private static func openConnectProblems(
        _ line: XDialLine,
        secrets: SecretLookup,
        library: XDialLibrary
    ) -> [XDialEditorProblem] {
        var problems: [XDialEditorProblem] = []
        func add(_ field: XDialEditorProblem.Field, _ message: String) {
            problems.append(XDialEditorProblem(field, message))
        }
        let server = trimmed(line.server)
        if let problem = openConnectServerProblem(server) {
            add(.server, problem)
        } else if let mixedPort = library.settings.localMixedPort, mixedPort != 0,
                  let endpoint = openConnectEndpoint(server, explicitPort: line.serverPort),
                  endpoint.port == mixedPort, isLoopbackHost(endpoint.host) {
            add(.port, "网关 \(endpoint.host):\(mixedPort) 就是本机的混合代理端口，会连回自己，请换一个地址或端口")
        }
        if let ref = nonEmpty(line.credentialRef), secrets.value(ref) == nil {
            problems.append(lostSecret(.secret, "密码"))
        }
        let options = line.openconnect
        if let flavor = nonEmpty(options?.flavor), !openConnectFlavors.contains(flavor) {
            add(.openConnectFlavor, "网关类型「\(flavor)」不受支持（可用：\(openConnectFlavors.joined(separator: "、"))）")
        }
        let tokenRef = nonEmpty(options?.totpCredentialRef)
        let tokenSecret = tokenRef.flatMap { secrets.value($0) }
        if tokenRef != nil, tokenSecret == nil {
            problems.append(lostSecret(.openConnectToken, "令牌密钥"))
        }
        if let tokenMode = nonEmpty(options?.tokenMode) {
            if !openConnectTokenModes.contains(tokenMode) {
                add(.openConnectToken, "令牌模式「\(tokenMode)」不受支持（可用：\(openConnectTokenModes.joined(separator: "、"))）")
            } else if tokenRef == nil {
                // The engine refuses a software token without a secret, whatever its mode.
                add(.openConnectToken, "选择了令牌模式就要填写令牌密钥；不用软件令牌请把令牌模式留空")
            }
        }
        if let ref = nonEmpty(options?.cookieRef), secrets.value(ref) == nil {
            problems.append(lostSecret(.openConnectCookie, "Cookie"))
        }
        if let dpd = nonEmpty(options?.dpdInterval), let problem = durationProblem(dpd, label: "DPD 间隔") {
            add(.openConnectDPD, problem)
        }
        return problems
    }

    private static func wireGuardProblems(
        _ line: XDialLine,
        secrets: SecretLookup,
        library: XDialLibrary
    ) -> [XDialEditorProblem] {
        var problems: [XDialEditorProblem] = []
        func add(_ field: XDialEditorProblem.Field, _ message: String) {
            problems.append(XDialEditorProblem(field, message))
        }
        guard let options = line.wireguard else {
            add(.wireGuardLocalAddress, "请填写 WireGuard 本机地址（如 10.0.0.2/32）")
            add(.wireGuardPrivateKey, "请填写 WireGuard 私钥")
            add(.wireGuardPeer, "请填写 WireGuard Peer（服务器、端口和公钥）")
            return problems
        }

        let addresses = options.localAddress.map { trimmed($0) }.filter { !$0.isEmpty }
        if addresses.isEmpty {
            add(.wireGuardLocalAddress, "请填写 WireGuard 本机地址（如 10.0.0.2/32）")
        }
        // A bare IP is fine: the compiler turns it into a single-host prefix (/32, /128), as it does
        // for allowed IPs.
        for address in addresses where !isCIDRPrefix(address) && !isIPAddress(address) {
            add(.wireGuardLocalAddress, "本机地址「\(address)」格式不正确：应为 IP 或 CIDR，如 10.0.0.2/32")
        }

        let privateRef = trimmed(options.privateKeyRef)
        if let privateKey = privateRef.isEmpty ? nil : secrets.value(privateRef) {
            if !isWireGuardKey(privateKey) {
                add(.wireGuardPrivateKey, "WireGuard 私钥格式不正确：应为 Base64 编码的 32 字节密钥（44 个字符）")
            }
        } else {
            problems.append(privateRef.isEmpty ? XDialEditorProblem(.wireGuardPrivateKey, "请填写 WireGuard 私钥") : lostSecret(.wireGuardPrivateKey, "WireGuard 私钥"))
        }

        if options.peers.isEmpty {
            add(.wireGuardPeer, "请填写 WireGuard Peer（服务器、端口和公钥）")
        }
        for (index, peer) in options.peers.enumerated() {
            let label = options.peers.count > 1 ? "第 \(index + 1) 个 Peer 的" : "Peer "
            let peerServer = trimmed(peer.server)
            if let problem = proxyServerProblem(peerServer, label: "\(label)服务器地址") {
                add(.wireGuardPeer, problem)
            }
            if peer.serverPort == 0 {
                add(.wireGuardPeer, "请填写\(label)端口（1–65535）")
            } else if let mixedPort = library.settings.localMixedPort, mixedPort != 0,
                      peer.serverPort == mixedPort, isLoopbackHost(peerServer) {
                add(.wireGuardPeer, "\(label)地址 \(peerServer):\(mixedPort) 就是本机的混合代理端口，会连回自己，请换一个地址或端口")
            }
            let publicKey = trimmed(peer.publicKey)
            if publicKey.isEmpty {
                add(.wireGuardPeer, "请填写\(label)公钥")
            } else if !isWireGuardKey(publicKey) {
                add(.wireGuardPeer, "\(label)公钥格式不正确：应为 Base64 编码的 32 字节密钥（44 个字符）")
            }
            if let pskRef = nonEmpty(peer.preSharedKeyRef) {
                if let psk = secrets.value(pskRef) {
                    if !isWireGuardKey(psk) {
                        add(.wireGuardPeer, "\(label)预共享密钥格式不正确：应为 Base64 编码的 32 字节密钥（44 个字符）")
                    }
                } else {
                    problems.append(lostSecret(.wireGuardPeer, "\(label)预共享密钥"))
                }
            }
            let allowed = (peer.allowedIPs ?? []).map { trimmed($0) }.filter { !$0.isEmpty }
            if allowed.isEmpty {
                add(.wireGuardPeer, "请填写\(label)Allowed IPs（全部流量走隧道填 0.0.0.0/0, ::/0）")
            }
            for entry in allowed where !isCIDRPrefix(entry) && !isIPAddress(entry) {
                add(.wireGuardPeer, "\(label)Allowed IPs「\(entry)」格式不正确：应为 CIDR，如 10.0.0.0/8")
            }
            if let reserved = peer.reserved, !reserved.isEmpty, reserved.count != 3 {
                add(.wireGuardPeer, "\(label)Reserved 格式不正确：应为 3 个 0–255 的数字")
            }
        }
        return problems
    }

    // MARK: Groups

    /// A few words for the end of a member or candidate row of a group editor, the full sentence going
    /// into the help or a footer; `nil` when nothing is wrong:
    /// - with `ruleProblem` (what the group rules say about the member, a `.members` problem of a group
    ///   holding just it): `不能包含直连` / `不能包含阻断` / `测速组不支持` (the only rule a line can break:
    ///   OpenConnect / Tailscale in an automatic-test group) / `会形成循环` / `已删除`;
    /// - otherwise `unavailableReason`, why it cannot carry traffic (`exitAvailability(forTargetID:).reason`,
    ///   e.g. `已停用`).
    public static func memberShortReason(
        _ memberID: String,
        ruleProblem: String?,
        unavailableReason: String?,
        in library: XDialLibrary
    ) -> String? {
        guard ruleProblem != nil else { return unavailableReason }
        if memberID == XDialConstants.lineDirect { return "不能包含直连" }
        if memberID == XDialConstants.lineBlock { return "不能包含阻断" }
        if library.lines.contains(where: { $0.id == memberID }) { return "测速组不支持" }
        if library.groups.contains(where: { $0.id == memberID }) { return "会形成循环" }
        return "已删除"
    }

    /// What is wrong with `group`. `toleranceText` is what the tolerance field holds as typed (the
    /// model's `toleranceMS` cannot hold a bad value); pass it to have it checked with the rest
    /// (`toleranceProblem`), `nil` skips that check. Only an auto-test group uses a tolerance.
    public static func groupProblems(
        _ group: XDialLineGroup,
        in library: XDialLibrary,
        isNew: Bool = false,
        toleranceText: String? = nil
    ) -> [XDialEditorProblem] {
        var problems: [XDialEditorProblem] = []
        func add(_ field: XDialEditorProblem.Field, _ message: String) {
            problems.append(XDialEditorProblem(field, message))
        }
        if isNew, let problem = newObjectIDProblem(group.id, kind: .group, in: library) {
            problems.append(problem)
        }
        if group.mode == XDialConstants.groupModeURLTest, let toleranceText,
           let problem = toleranceProblem(toleranceText) {
            problems.append(problem)
        }
        if trimmed(group.name).isEmpty {
            add(.name, "请填写线路组名称")
        }
        let isURLTest = group.mode == XDialConstants.groupModeURLTest
        if !isURLTest, group.mode != XDialConstants.groupModeSelector {
            add(.mode, "线路组模式「\(group.mode)」不受支持（只能是手动选择或自动测速）")
        }

        let members = group.members ?? []
        let followSourceID = nonEmpty(group.followSourceID)
        if let followSourceID, !library.sources.contains(where: { $0.id == followSourceID }) {
            add(.followSource, "自动收录的来源已不存在，请重新选择或改为不自动收录")
        }
        if members.isEmpty, followSourceID == nil {
            add(.members, "请至少添加一个成员，或选择一个自动收录来源")
        }

        // The library as it will be once this group is saved.
        var nextLibrary = library
        if let index = nextLibrary.groups.firstIndex(where: { $0.id == group.id }) {
            nextLibrary.groups[index] = group
        } else {
            nextLibrary.groups.append(group)
        }
        let lineByID = Dictionary(nextLibrary.lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let groupByID = Dictionary(nextLibrary.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var seen: Set<String> = []
        var deletedMembers = 0
        for member in members where seen.insert(member).inserted {
            let title = nextLibrary.displayName(forTargetID: member)
            if member == group.id {
                add(.members, "线路组不能包含自己")
            } else if member == XDialConstants.lineBlock {
                add(.members, "线路组不能包含「阻断」")
            } else if member == XDialConstants.lineDirect {
                if isURLTest {
                    add(.members, "自动测速组不能包含「直连」")
                }
            } else if let line = lineByID[member] {
                if isURLTest,
                   line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale {
                    add(.members, "自动测速组不能包含 OpenConnect / Tailscale 线路「\(title)」")
                }
            } else if groupByID[member] == nil {
                deletedMembers += 1
            }
        }
        // Deleted members have no name to show, and their IDs mean nothing to the user.
        if deletedMembers == 1 {
            add(.members, "有 1 个成员已被删除，请先把它移除")
        } else if deletedMembers > 1 {
            add(.members, "有 \(deletedMembers) 个成员已被删除，请先把它们移除")
        }
        if !members.contains(group.id),
           let cycle = groupCycle(startingAt: group.id, library: nextLibrary, lineByID: lineByID, groupByID: groupByID) {
            // The group being edited is "本组": editors check candidates under a stand-in ID and name.
            let names = cycle.map { $0 == group.id ? "本组" : nextLibrary.displayName(forTargetID: $0) }
                .joined(separator: " → ")
            add(.members, "线路组不能绕回自己：\(names)")
        }

        if isURLTest {
            if let testURL = nonEmpty(group.testURL), let problem = httpURLProblem(testURL, label: "测速地址") {
                add(.testURL, problem)
            }
            // Any positive duration: the compiler raises `idle_timeout` to at least the interval,
            // so a long interval no longer stops the engine from starting.
            if let interval = nonEmpty(group.interval),
               let problem = durationProblem(interval, label: "测速间隔") {
                add(.interval, problem)
            }
        } else if let selected = nonEmpty(group.selected) {
            let effective = nextLibrary.effectiveGroupMembers(group)
            if !effective.isEmpty, !effective.contains(selected) {
                if let name = nextLibrary.knownTargetName(selected) {
                    add(.selected, "默认选中项「\(name)」已不在成员里，请重新选择")
                } else {
                    add(.selected, "默认选中项已被删除，请重新选择")
                }
            }
        }
        return problems
    }

    /// The first path that leads from `startID` back to itself through group members and line
    /// detours, as a list of target IDs ending where it began; `nil` when there is none.
    private static func groupCycle(
        startingAt startID: String,
        library: XDialLibrary,
        lineByID: [String: XDialLine],
        groupByID: [String: XDialLineGroup]
    ) -> [String]? {
        var visited: Set<String> = []
        func visit(_ id: String, path: [String]) -> [String]? {
            let next: [String]
            if let group = groupByID[id] {
                next = library.effectiveGroupMembers(group)
            } else if let detour = lineByID[id]?.detourTargetID {
                next = [detour]
            } else {
                return nil
            }
            for target in next {
                if target == startID {
                    return path + [id, startID]
                }
                if visited.insert(target).inserted, let found = visit(target, path: path + [id]) {
                    return found
                }
            }
            return nil
        }
        return visit(startID, path: [])
    }

    // MARK: Rule sets

    public static func ruleSetProblems(_ ruleSet: XDialRuleSet, in library: XDialLibrary, isNew: Bool = false) -> [XDialEditorProblem] {
        var problems: [XDialEditorProblem] = []
        func add(_ field: XDialEditorProblem.Field, _ message: String) {
            problems.append(XDialEditorProblem(field, message))
        }
        if isNew, let problem = newObjectIDProblem(ruleSet.id, kind: .ruleSet, in: library) {
            problems.append(problem)
        }
        if trimmed(ruleSet.name).isEmpty {
            add(.name, "请填写规则集名称")
        }

        switch ruleSet.kind {
        case XDialConstants.ruleSetInline:
            let lists: [[String]?] = [
                ruleSet.domains, ruleSet.domainSuffixes, ruleSet.domainKeywords,
                ruleSet.domainRegexes, ruleSet.ipCIDRs, ruleSet.portRanges
            ]
            let hasCondition = lists.contains { !($0 ?? []).isEmpty } || !(ruleSet.ports ?? []).isEmpty
            if !hasCondition {
                add(.conditions, "请至少填写一项匹配条件（域名、IP 段或端口）")
            }
            for cidr in ruleSet.ipCIDRs ?? [] where !isCIDRPrefix(trimmed(cidr)) && !isIPAddress(trimmed(cidr)) {
                add(.conditions, "IP 段「\(cidr)」格式不正确：应为 IP 或 CIDR，如 10.0.0.0/8")
            }
            for pattern in ruleSet.domainRegexes ?? [] where (try? NSRegularExpression(pattern: pattern)) == nil {
                add(.conditions, "域名正则「\(pattern)」格式不正确")
            }
            if (ruleSet.ports ?? []).contains(0) {
                add(.conditions, "端口格式不正确：端口号不能为 0")
            }
            for range in ruleSet.portRanges ?? [] where !isValidPortRange(range) {
                add(.conditions, "端口范围「\(range)」格式不正确：应形如 1000:2000")
            }

        case XDialConstants.ruleSetRemote:
            if let problem = httpURLProblem(trimmed(ruleSet.url), label: "规则集地址") {
                add(.url, problem)
            }
            if let format = nonEmpty(ruleSet.format), format != "binary", format != "source" {
                add(.format, "规则集格式「\(format)」不受支持（只能是 binary、source 或留空）")
            }
            if let detour = nonEmpty(ruleSet.downloadDetour), detour != XDialConstants.lineDirect {
                if detour == XDialConstants.lineBlock {
                    add(.downloadDetour, "下载出口不能是「阻断」")
                } else if let line = library.lines.first(where: { $0.id == detour }) {
                    // `core/model` refuses it as soon as an enabled rule of a scenario uses this set.
                    if !line.isEnabled {
                        add(.downloadDetour, "下载出口「\(line.name)」已停用，请启用它或换一个下载出口")
                    }
                } else if !library.groups.contains(where: { $0.id == detour }) {
                    add(.downloadDetour, "下载出口已不存在，请重新选择")
                }
            }
            if let interval = nonEmpty(ruleSet.updateInterval),
               let problem = durationProblem(interval, label: "更新周期") {
                add(.updateInterval, problem)
            }

        default:
            add(.kind, "规则集类型「\(ruleSet.kind)」不受支持（只能是内联或远程）")
        }
        return problems
    }

    // MARK: Sources

    public static func sourceProblems(_ source: XDialSource, in library: XDialLibrary, isNew: Bool = false) -> [XDialEditorProblem] {
        var problems: [XDialEditorProblem] = []
        func add(_ field: XDialEditorProblem.Field, _ message: String) {
            problems.append(XDialEditorProblem(field, message))
        }
        if isNew, let problem = newObjectIDProblem(source.id, kind: .source, in: library) {
            problems.append(problem)
        }
        if trimmed(source.name).isEmpty {
            add(.name, "请填写来源名称")
        }
        let knownKinds = [
            "", XDialConstants.sourceManual, XDialConstants.sourceSubscription,
            XDialConstants.sourceImported, XDialConstants.sourceSeed
        ]
        if !knownKinds.contains(source.kind) {
            add(.kind, "来源类型「\(source.kind)」不受支持")
        }
        let url = trimmed(source.url)
        if !url.isEmpty, let problem = httpURLProblem(url, label: "订阅地址") {
            add(.url, problem)
        }
        if let minutes = source.autoUpdateIntervalMinutes, minutes != 0 {
            if minutes < autoUpdateMinimumMinutes || minutes > autoUpdateMaximumMinutes {
                add(.autoUpdateInterval, autoUpdateRangeMessage)
            } else if url.isEmpty {
                add(.autoUpdateInterval, "自动更新需要订阅地址：请填写订阅地址，或把自动更新间隔留空")
            }
        }
        return problems
    }

    private static var autoUpdateRangeMessage: String {
        "自动更新间隔格式不正确：应为 \(autoUpdateMinimumMinutes)–\(autoUpdateMaximumMinutes) 分钟的整数，留空或 0 表示不自动更新"
    }

    /// Turns the text of an "auto-update interval (minutes)" field into the value to store:
    /// empty or 0 means off (`nil`), otherwise a whole number of minutes within
    /// `autoUpdateMinimumMinutes ... autoUpdateMaximumMinutes`.
    public static func normalizedAutoUpdateMinutes(_ text: String) -> Result<Int?, XDialEditorProblem> {
        let clean = trimmed(text)
        if clean.isEmpty {
            return .success(nil)
        }
        guard clean.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }), let minutes = Int(clean) else {
            return .failure(XDialEditorProblem(.autoUpdateInterval, autoUpdateRangeMessage))
        }
        if minutes == 0 {
            return .success(nil)
        }
        guard minutes >= autoUpdateMinimumMinutes, minutes <= autoUpdateMaximumMinutes else {
            return .failure(XDialEditorProblem(.autoUpdateInterval, autoUpdateRangeMessage))
        }
        return .success(minutes)
    }

    // MARK: Group tolerance

    /// What the engine uses when a group sets no tolerance (sing-box urltest default), in ms.
    public static let defaultToleranceMS: UInt16 = 50

    static let toleranceFormatMessage = "容差格式不正确：应为 1–65535 之间的整数（毫秒），留空使用默认 50 毫秒"

    /// The tolerance field of an auto-test group, as typed: empty or `0` = the default (stored as
    /// `nil`), `1`–`65535` = that many milliseconds; anything else (signs, blanks inside, units,
    /// non-ASCII digits, too large) is a problem.
    public static func normalizedTolerance(_ text: String) -> Result<UInt16?, XDialEditorProblem> {
        let clean = trimmed(text)
        if clean.isEmpty {
            return .success(nil)
        }
        guard clean.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
              let value = UInt16(clean) else {
            return .failure(XDialEditorProblem(.tolerance, toleranceFormatMessage))
        }
        return .success(value == 0 ? nil : value)
    }

    /// `normalizedTolerance` as a yes/no: the problem, or `nil` when the text is fine.
    public static func toleranceProblem(_ text: String) -> XDialEditorProblem? {
        if case .failure(let problem) = normalizedTolerance(text) {
            return problem
        }
        return nil
    }

    // MARK: Scenarios

    public static func scenarioProblems(_ scenario: XDialScenario, in library: XDialLibrary, isNew: Bool = false) -> [XDialEditorProblem] {
        var problems: [XDialEditorProblem] = []
        func add(_ field: XDialEditorProblem.Field, _ message: String) {
            problems.append(XDialEditorProblem(field, message))
        }
        if isNew, let problem = newObjectIDProblem(scenario.id, kind: .scenario, in: library) {
            problems.append(problem)
        }
        if trimmed(scenario.name).isEmpty {
            add(.name, "请填写场景名称")
        }

        let lineByID = Dictionary(library.lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let groupByID = Dictionary(library.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ruleSetByID = Dictionary(library.ruleSets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func targetExists(_ id: String) -> Bool {
            id == XDialConstants.lineDirect || id == XDialConstants.lineBlock || lineByID[id] != nil || groupByID[id] != nil
        }

        let finalID = scenario.finalLineID.isEmpty ? XDialConstants.lineDirect : scenario.finalLineID
        if !targetExists(finalID) {
            add(.finalTarget, "兜底出口已不存在，请重新选择")
        } else if let line = lineByID[finalID], !line.isEnabled {
            add(.finalTarget, "兜底出口「\(line.name)」已停用，请启用它或换一个出口")
        }

        for (index, rule) in scenario.rules.enumerated() {
            let position = "第 \(index + 1) 条规则"
            if ruleSetByID[rule.ruleSetID] == nil {
                add(.rules, "\(position)的规则集已不存在，请重新选择或删除这条规则")
            }
            if !targetExists(rule.lineID) {
                add(.rules, "\(position)的出口已不存在，请重新选择")
            } else if rule.isEnabled, let line = lineByID[rule.lineID], !line.isEnabled {
                add(.rules, "\(position)的出口「\(line.name)」已停用，请启用它、换一个出口或停用这条规则")
            }
        }

        // Everything the scenario can reach: enabled rules, download exits of their remote rule
        // sets, the fallback exit, group members and line detours. Same walk as the scenario check
        // of `core/model/validate.go`: a disabled line reached as somebody's detour or as a
        // download exit is an error there ("引用的前置代理或下载出口线路 … 已停用"); one reached as a
        // rule's exit or the fallback exit is reported above; disabled group members are skipped.
        enum Via {
            case exit
            case detour(of: XDialLine)
            case download(ruleIndex: Int, ruleSet: XDialRuleSet)
        }
        var visited: Set<String> = []
        var reachableLines: [XDialLine] = []
        var reachableGroups: [XDialLineGroup] = []
        func visit(_ id: String, via: Via) {
            guard !id.isEmpty, id != XDialConstants.lineDirect, id != XDialConstants.lineBlock,
                  visited.insert(id).inserted else {
                return
            }
            if let line = lineByID[id] {
                guard line.isEnabled else {
                    switch via {
                    case .exit:
                        break
                    case .detour(let owner):
                        add(.rules, "线路「\(owner.name)」的前置代理「\(line.name)」已停用，请启用它或去掉「\(owner.name)」的前置代理")
                    case .download(let ruleIndex, let ruleSet):
                        add(.rules, "第 \(ruleIndex + 1) 条规则的规则集「\(ruleSet.name)」用来下载的出口「\(line.name)」已停用，请启用它或换一个下载出口")
                    }
                    return
                }
                reachableLines.append(line)
                if let detour = line.detourTargetID {
                    visit(detour, via: .detour(of: line))
                }
            } else if let group = groupByID[id] {
                reachableGroups.append(group)
                for member in library.effectiveGroupMembers(group) {
                    if let memberLine = lineByID[member], !memberLine.isEnabled {
                        continue
                    }
                    visit(member, via: .exit)
                }
            }
        }
        for (index, rule) in scenario.rules.enumerated() where rule.isEnabled {
            visit(rule.lineID, via: .exit)
            if let ruleSet = ruleSetByID[rule.ruleSetID], ruleSet.kind == XDialConstants.ruleSetRemote,
               let detour = nonEmpty(ruleSet.downloadDetour) {
                visit(detour, via: .download(ruleIndex: index, ruleSet: ruleSet))
            }
        }
        visit(finalID, via: .exit)

        let openConnectCount = reachableLines.filter { $0.type == XDialConstants.lineTypeOpenConnect }.count
        if openConnectCount > 1 {
            add(.rules, "一个场景最多使用 1 条 OpenConnect 线路（现在用到了 \(openConnectCount) 条）")
        }
        let tailscaleCount = reachableLines.filter { $0.type == XDialConstants.lineTypeTailscale }.count
        if tailscaleCount > 1 {
            add(.rules, "一个场景最多使用 1 条 Tailscale 线路（现在用到了 \(tailscaleCount) 条）")
        }

        var usableCache: [String: Bool] = [:]
        func hasUsableMember(_ group: XDialLineGroup, stack: Set<String>) -> Bool {
            if let cached = usableCache[group.id] {
                return cached
            }
            var result = false
            for member in library.effectiveGroupMembers(group) {
                if member == XDialConstants.lineDirect {
                    result = true
                } else if let line = lineByID[member] {
                    result = line.isEnabled
                } else if let nested = groupByID[member], !stack.contains(member) {
                    result = hasUsableMember(nested, stack: stack.union([group.id]))
                }
                if result {
                    break
                }
            }
            usableCache[group.id] = result
            return result
        }
        for group in reachableGroups where !hasUsableMember(group, stack: []) {
            add(.rules, "线路组「\(group.name)」没有可用的成员，请给它添加线路或换一个出口")
        }
        return problems
    }

    // MARK: Object IDs

    /// The ID alphabet of `core/model`: `^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`.
    public static func isWellFormedObjectID(_ id: String) -> Bool {
        let scalars = Array(id.unicodeScalars)
        guard let first = scalars.first, scalars.count <= 128, isASCIIAlphanumeric(first) else {
            return false
        }
        return scalars.dropFirst().allSatisfy { scalar in
            isASCIIAlphanumeric(scalar) || scalar == "." || scalar == "_" || scalar == ":" || scalar == "-"
        }
    }

    /// Why `id` cannot be the ID of a brand-new object of `kind`, or `nil` when it can.
    public static func newObjectIDProblem(_ id: String, kind: XDialObjectKind, in library: XDialLibrary) -> XDialEditorProblem? {
        if id.isEmpty {
            return XDialEditorProblem(.objectID, "请填写\(kind.displayName) ID")
        }
        if !isWellFormedObjectID(id) {
            return XDialEditorProblem(
                .objectID,
                "\(kind.displayName) ID 格式不正确：只能用字母、数字和 . _ : -，以字母或数字开头，最长 128 个字符"
            )
        }
        if let owner = library.conflictDescription(forID: id, kind: kind) {
            return XDialEditorProblem(.objectID, "\(kind.displayName) ID「\(id)」已被\(owner)占用，请换一个")
        }
        return nil
    }

    // MARK: Durations

    /// Parses a duration the way sing-box does (`badoption.Duration`): Go's `time.ParseDuration`
    /// plus the unit `d`. Returns seconds, or `nil` when the text is not a duration.
    public static func parseDuration(_ raw: String) -> TimeInterval? {
        var rest = Substring(raw)
        var negative = false
        if let sign = rest.first, sign == "-" || sign == "+" {
            negative = sign == "-"
            rest = rest.dropFirst()
        }
        if rest == "0" {
            return 0
        }
        guard !rest.isEmpty else {
            return nil
        }
        var total: Double = 0
        while !rest.isEmpty {
            let whole = rest.prefix(while: isASCIIDigit)
            rest = rest.dropFirst(whole.count)
            var fraction = Substring()
            if rest.first == "." {
                rest = rest.dropFirst()
                fraction = rest.prefix(while: isASCIIDigit)
                rest = rest.dropFirst(fraction.count)
            }
            guard !whole.isEmpty || !fraction.isEmpty else {
                return nil
            }
            let unit = rest.prefix { $0 != "." && !isASCIIDigit($0) }
            rest = rest.dropFirst(unit.count)
            guard let scale = durationUnits[String(unit)],
                  let value = Double("\(whole.isEmpty ? "0" : whole).\(fraction.isEmpty ? "0" : fraction)") else {
                return nil
            }
            total += value * scale
        }
        // Go keeps durations in an Int64 of nanoseconds (about 292 years).
        guard total <= 9_223_372_036 else {
            return nil
        }
        return negative ? -total : total
    }

    private static let durationUnits: [String: Double] = [
        "ns": 1e-9, "us": 1e-6, "µs": 1e-6, "μs": 1e-6, "ms": 1e-3,
        "s": 1, "m": 60, "h": 3600, "d": 86_400
    ]

    /// Why `raw` cannot be used as the interval called `label`, or `nil` when it can: it has to be
    /// a duration (see `parseDuration`), above zero and, when given, at most `maximum` seconds.
    public static func durationProblem(_ raw: String, label: String, maximum: TimeInterval? = nil) -> String? {
        let clean = trimmed(raw)
        if clean.isEmpty {
            return "请填写\(label)"
        }
        guard let seconds = parseDuration(clean) else {
            let isBareNumber = Double(clean) != nil
            return isBareNumber
                ? "\(label)格式不正确：要带单位，如 \(clean)s、5m、1h"
                : "\(label)格式不正确：应形如 30s、5m、1h30m（单位 s / m / h / d，小写，中间不留空格）"
        }
        if seconds <= 0 {
            return "\(label)格式不正确：必须大于 0"
        }
        if let maximum, seconds > maximum {
            return "\(label)不能超过 \(durationText(maximum))"
        }
        return nil
    }

    private static func durationText(_ seconds: TimeInterval) -> String {
        if seconds >= 3600, seconds.truncatingRemainder(dividingBy: 3600) == 0 {
            return "\(Int(seconds / 3600)) 小时"
        }
        if seconds >= 60, seconds.truncatingRemainder(dividingBy: 60) == 0 {
            return "\(Int(seconds / 60)) 分钟"
        }
        return "\(Int(seconds)) 秒"
    }

    // MARK: Ports

    /// The port a new line of `type` is pre-filled with: the protocol's well-known port where it has
    /// one (SSH 22, SOCKS5 1080, VLESS / Trojan / Hysteria2 / TUIC / AnyTLS 443), `nil` otherwise
    /// (Shadowsocks, VMess and HTTP have no port everybody uses; OpenConnect's port is optional and
    /// defaults to 443 inside the server address; Tailscale and WireGuard have no line port).
    ///
    /// Only a pre-fill for the editor, never a fallback: an empty port is still reported by
    /// `lineProblems`, nothing is silently filled in at save time.
    public static func defaultPort(forLineType type: String) -> UInt16? {
        switch type {
        case XDialConstants.lineTypeSSH:
            return 22
        case XDialConstants.lineTypeSOCKS:
            return 1080
        case XDialConstants.lineTypeVLESS, XDialConstants.lineTypeTrojan, XDialConstants.lineTypeHysteria2,
             XDialConstants.lineTypeTUIC, XDialConstants.lineTypeAnyTLS:
            return 443
        default:
            return nil
        }
    }

    /// `defaultPort(forLineType:)` as the text of a port field ("" when there is none).
    public static func defaultPortText(forLineType type: String) -> String {
        defaultPort(forLineType: type).map(String.init) ?? ""
    }

    /// The port field's text after the type changed from `previousType` to `newType`: a value that
    /// was just the old type's pre-fill (or empty) follows the type, anything the user typed stays.
    public static func portTextAfterTypeChange(_ currentText: String, from previousType: String, to newType: String) -> String {
        let clean = trimmed(currentText)
        guard clean.isEmpty || clean == defaultPortText(forLineType: previousType) else {
            return currentText
        }
        return defaultPortText(forLineType: newType)
    }

    /// A port typed into a text field: ASCII digits only, 1–65535.
    public static func parsePort(_ text: String) -> UInt16? {
        let clean = trimmed(text)
        guard !clean.isEmpty, clean.count <= 5, clean.allSatisfy(isASCIIDigit),
              let port = UInt16(clean), port > 0 else {
            return nil
        }
        return port
    }

    /// Why the text of a port field cannot be used, or `nil` when it can. An empty field is a
    /// problem only when `isRequired`.
    public static func portProblem(_ text: String, label: String = "端口", isRequired: Bool = true) -> String? {
        let clean = trimmed(text)
        if clean.isEmpty {
            return isRequired ? "请填写\(label)（1–65535）" : nil
        }
        return parsePort(clean) == nil ? "\(label)格式不正确：应为 1–65535 之间的整数" : nil
    }

    /// The same check as `core/model.IsValidPortRange`: `start:end`, `:end`, `start:` or `start-end`.
    public static func isValidPortRange(_ raw: String) -> Bool {
        var text = trimmed(raw)
        guard !text.isEmpty else {
            return false
        }
        if !text.contains(":"), let dash = text.firstIndex(of: "-") {
            text.replaceSubrange(dash...dash, with: ":")
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { trimmed(String($0)) }
        guard parts.count == 2, !(parts[0].isEmpty && parts[1].isEmpty) else {
            return false
        }
        var start: UInt16 = 1
        var end: UInt16 = 65_535
        if !parts[0].isEmpty {
            guard let value = parsePort(parts[0]) else { return false }
            start = value
        }
        if !parts[1].isEmpty {
            guard let value = parsePort(parts[1]) else { return false }
            end = value
        }
        return start <= end
    }

    // MARK: URLs and server addresses

    /// Why `raw` is not a usable http(s) URL called `label` (empty, blanks, wrong scheme, no host),
    /// or `nil` when it is.
    public static func httpURLProblem(_ raw: String, label: String) -> String? {
        let clean = trimmed(raw)
        if clean.isEmpty {
            return "请填写\(label)"
        }
        if clean.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return "\(label)格式不正确：不能包含空格或换行"
        }
        guard let components = URLComponents(string: clean), let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "\(label)格式不正确：要以 http:// 或 https:// 开头"
        }
        guard let host = components.host, !host.isEmpty else {
            return "\(label)格式不正确：缺少主机名"
        }
        return nil
    }

    /// Why `raw` cannot be the server of a proxy line or WireGuard peer, or `nil` when it can.
    /// Only a host name or an IP is accepted: the engine dials the text verbatim, with the port
    /// taken from its own field. IPv6 literals may come with or without brackets.
    public static func proxyServerProblem(_ raw: String, label: String = "服务器地址") -> String? {
        let clean = strippedOfInvisibles(trimmed(raw))
        if clean.isEmpty {
            return "请填写\(label)"
        }
        if clean.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return "\(label)格式不正确：不能包含空格"
        }
        if clean.contains("://") {
            return "\(label)格式不正确：只填主机名或 IP，不要带 \(clean.components(separatedBy: "://")[0])://"
        }
        if clean.contains("/") || clean.contains("?") || clean.contains("#") || clean.contains("@") {
            return "\(label)格式不正确：只填主机名或 IP，不要带路径或其它内容"
        }
        guard let split = splitHostAndPort(clean) else {
            return "\(label)格式不正确：应为主机名或 IP 地址"
        }
        if let port = split.port {
            return "\(label)格式不正确：端口要填在端口一栏（主机 \(split.host)，端口 \(port)）"
        }
        return isPlausibleHost(split.host) ? nil : "\(label)格式不正确：应为主机名或 IP 地址"
    }

    /// Splits what a user may paste into a server field into host and port: `host`, `host:port`,
    /// an IPv6 literal with or without brackets, `[v6]:port`. The host comes back without brackets
    /// and invisible characters. `nil` when the text is none of these (a URL, a path, blanks...).
    public static func splitHostAndPort(_ raw: String) -> (host: String, port: UInt16?)? {
        let clean = strippedOfInvisibles(trimmed(raw))
        guard !clean.isEmpty, !clean.contains("/"),
              !clean.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return nil
        }
        if clean.hasPrefix("[") {
            guard let close = clean.firstIndex(of: "]") else {
                return nil
            }
            let host = String(clean[clean.index(after: clean.startIndex)..<close])
            let tail = clean[clean.index(after: close)...]
            guard isIPv6Address(host) else {
                return nil
            }
            if tail.isEmpty {
                return (host, nil)
            }
            guard tail.hasPrefix(":"), let port = parsePort(String(tail.dropFirst())) else {
                return nil
            }
            return (host, port)
        }
        let colons = clean.filter { $0 == ":" }.count
        if colons == 0 {
            return (clean, nil)
        }
        if colons == 1, let colon = clean.firstIndex(of: ":") {
            let host = String(clean[..<colon])
            guard !host.isEmpty, let port = parsePort(String(clean[clean.index(after: colon)...])) else {
                return nil
            }
            return (host, port)
        }
        return isIPv6Address(clean) ? (clean, nil) : nil
    }

    /// Why `raw` cannot be the gateway of an OpenConnect line, or `nil` when it can. Unlike proxy
    /// servers this may be a URL: `host`, `host:port`, `host/path` or `https://host[:port][/path]`
    /// (what `formatOpenConnectServer` in the compiler and upstream `parseServerURL` understand).
    public static func openConnectServerProblem(_ raw: String) -> String? {
        let clean = strippedOfInvisibles(trimmed(raw))
        if clean.isEmpty {
            return "请填写网关地址"
        }
        if clean.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return "网关地址格式不正确：不能包含空格"
        }
        return openConnectEndpoint(clean, explicitPort: nil) == nil
            ? "网关地址格式不正确：应为主机名、主机名:端口，或以 https:// 开头的地址"
            : nil
    }

    private static func openConnectEndpoint(_ server: String, explicitPort: UInt16?) -> (host: String, port: UInt16)? {
        let clean = strippedOfInvisibles(trimmed(server))
        let text = clean.contains("://") ? clean : "https://\(clean)"
        guard let components = URLComponents(string: text), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        let bareHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard isPlausibleHost(bareHost) else {
            return nil
        }
        if let port = components.port {
            guard port > 0, port <= 65_535 else {
                return nil
            }
            return (bareHost, UInt16(port))
        }
        return (bareHost, explicitPort.flatMap { $0 == 0 ? nil : $0 } ?? 443)
    }

    // MARK: Remote DNS

    /// One meaning for the "remote DNS (DoH)" setting on every host: an empty server means "use
    /// the default" and is stored as `nil`; otherwise it has to be a host name, an IP, `host:port`
    /// or an `https://` URL (whose host, port and path are taken apart). The path gets its leading
    /// `/`; empty or the standard `/dns-query` is stored as `nil` too.
    public static func normalizedRemoteDNS(server rawServer: String, path rawPath: String) -> Result<XDialRemoteDNSSetting, XDialEditorProblem> {
        var path = strippedOfInvisibles(trimmed(rawPath))
        if path.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return .failure(XDialEditorProblem(.remoteDNSPath, "DNS 路径格式不正确：不能包含空格"))
        }
        if path.contains("://") {
            return .failure(XDialEditorProblem(.remoteDNSPath, "DNS 路径格式不正确：这里只填路径（如 /dns-query），地址请填到服务器一栏"))
        }

        var server = strippedOfInvisibles(trimmed(rawServer))
        if server.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return .failure(XDialEditorProblem(.remoteDNSServer, "远端 DNS 格式不正确：不能包含空格"))
        }
        if server.contains("://") {
            guard let components = URLComponents(string: server), let host = components.host, !host.isEmpty else {
                return .failure(XDialEditorProblem(.remoteDNSServer, "远端 DNS 格式不正确：应为主机名、IP 或 https:// 地址"))
            }
            guard components.scheme?.lowercased() == "https" else {
                return .failure(XDialEditorProblem(.remoteDNSServer, "远端 DNS 只支持 DNS over HTTPS：请填主机名、IP 或 https:// 地址"))
            }
            let bareHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            if let port = components.port {
                guard port > 0, port <= 65_535 else {
                    return .failure(XDialEditorProblem(.remoteDNSServer, "远端 DNS 格式不正确：端口应为 1–65535"))
                }
                server = port == 443 ? bareHost : joinHostAndPort(bareHost, UInt16(port))
            } else {
                server = bareHost
            }
            // Same precedence as the compiler: the URL's path counts unless the path field says
            // something of its own.
            if path.isEmpty || path == "/dns-query", !components.path.isEmpty, components.path != "/" {
                path = components.path
            }
        }

        if !server.isEmpty {
            guard let split = splitHostAndPort(server), isPlausibleHost(split.host) else {
                return .failure(XDialEditorProblem(.remoteDNSServer, "远端 DNS 格式不正确：应为主机名、IP 或 https:// 地址"))
            }
            var host = split.host
            while host.hasSuffix("."), host.count > 1 {
                host.removeLast()
            }
            if let port = split.port, port != 443 {
                server = joinHostAndPort(host, port)
            } else {
                server = host
            }
        }

        if !path.isEmpty, !path.hasPrefix("/") {
            path = "/" + path
        }
        return .success(XDialRemoteDNSSetting(
            server: server.isEmpty ? nil : server,
            path: path.isEmpty || path == "/dns-query" ? nil : path
        ))
    }

    private static func joinHostAndPort(_ host: String, _ port: UInt16) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    // MARK: Keys and identifiers

    /// The forms upstream's UUID parser takes: canonical, 32 hex digits, `{…}` around either, and
    /// `urn:uuid:` in front of either.
    public static func isValidUUID(_ raw: String) -> Bool {
        var text = Substring(trimmed(raw))
        switch text.count {
        case 32, 36:
            break
        case 34, 38:
            guard text.hasPrefix("{"), text.hasSuffix("}") else { return false }
            text = text.dropFirst().dropLast()
        case 41, 45:
            guard text.hasPrefix("urn:uuid:") else { return false }
            text = text.dropFirst(9)
        default:
            return false
        }
        if text.count == 36 {
            let characters = Array(text)
            for (index, character) in characters.enumerated() {
                let isDashPosition = index == 8 || index == 13 || index == 18 || index == 23
                if isDashPosition ? character != "-" : !character.isHexDigit || !character.isASCII {
                    return false
                }
            }
            return true
        }
        return text.allSatisfy { $0.isHexDigit && $0.isASCII }
    }

    /// A WireGuard key (private, public or pre-shared): standard Base64 of exactly 32 bytes.
    public static func isWireGuardKey(_ raw: String) -> Bool {
        Data(base64Encoded: trimmed(raw))?.count == 32
    }

    /// A REALITY public key: unpadded Base64URL of exactly 32 bytes.
    public static func isRealityPublicKey(_ raw: String) -> Bool {
        let text = trimmed(raw)
        guard text.count == 43, text.unicodeScalars.allSatisfy({ isASCIIAlphanumeric($0) || $0 == "-" || $0 == "_" }) else {
            return false
        }
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        return Data(base64Encoded: standard)?.count == 32
    }

    /// A REALITY short ID: hex, even length, at most 8 bytes; empty is fine. (sing-box 1.14.8
    /// crashes on a longer one instead of reporting it.)
    public static func isRealityShortID(_ raw: String) -> Bool {
        let text = trimmed(raw)
        return text.count <= 16 && text.count % 2 == 0 && text.allSatisfy { $0.isHexDigit && $0.isASCII }
    }

    private static func shadowsocks2022KeyProblem(_ secret: String, method: String) -> String? {
        let keyLength = method == "2022-blake3-aes-128-gcm" ? 16 : 32
        // Several keys (identity keys first) are joined with ":".
        for part in secret.split(separator: ":", omittingEmptySubsequences: false) {
            guard Data(base64Encoded: String(part))?.count == keyLength else {
                return "Shadowsocks 2022 密钥格式不正确：\(method) 需要 Base64 编码的 \(keyLength) 字节密钥"
            }
        }
        return nil
    }

    /// Adds the prefix length a WireGuard local address needs (`/32` or `/128`) when only an IP
    /// was typed; returns a prefix unchanged, and `nil` for anything that is neither.
    public static func normalizedWireGuardAddress(_ raw: String) -> String? {
        let clean = trimmed(raw)
        if isCIDRPrefix(clean) {
            return clean
        }
        if isIPv4Address(clean) {
            return clean + "/32"
        }
        if isIPv6Address(clean) {
            return clean + "/128"
        }
        return nil
    }

    // MARK: SSH private keys

    /// The test `core/compiler` uses to tell an SSH private key from a password.
    public static func looksLikeSSHPrivateKey(_ secret: String) -> Bool {
        secret.contains("-----BEGIN")
    }

    /// Normalises line endings, indentation and surrounding blank lines of a pasted PEM private
    /// key and checks that it is ONE complete `-----BEGIN … PRIVATE KEY-----` block. Returns the
    /// text to store, or why it cannot be used. The engine receives the stored text verbatim, so
    /// every line break has to survive.
    public static func normalizedSSHPrivateKey(_ raw: String) -> (pem: String?, problem: String?) {
        var lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        while let first = lines.first, first.isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        guard let firstLine = lines.first else {
            return (nil, "请填写私钥：粘贴私钥文件的全文")
        }

        let beginPrefix = "-----BEGIN "
        let dashes = "-----"
        guard firstLine.hasPrefix(beginPrefix) else {
            return (nil, "私钥要以 -----BEGIN … PRIVATE KEY----- 这一行开头，请粘贴私钥文件的全文；如果这是密码，密码里不能出现 -----BEGIN")
        }
        if lines.count == 1 {
            return (nil, firstLine.contains("-----END")
                ? "私钥的换行丢了（全部挤在一行）：请把认证方式切到私钥，再从密钥文件复制全文，保留每一行"
                : "私钥没有复制完整：只有开头一行，缺少内容和 -----END … 结尾行")
        }
        guard firstLine.hasSuffix(dashes), firstLine.count > beginPrefix.count + dashes.count else {
            return (nil, "私钥的第一行不完整：应为 -----BEGIN … PRIVATE KEY-----")
        }
        let label = String(firstLine.dropFirst(beginPrefix.count).dropLast(dashes.count))
        guard label.hasSuffix("PRIVATE KEY") else {
            return (nil, "这不是私钥（开头是 BEGIN \(label)）：请粘贴私钥文件，而不是公钥或证书")
        }
        guard lines.last == "-----END \(label)-----" else {
            return (nil, "缺少与开头对应的结尾行 -----END \(label)-----，私钥可能没有复制完整")
        }
        let body = lines.dropFirst().dropLast()
        guard body.contains(where: { !$0.isEmpty }) else {
            return (nil, "私钥内容是空的：BEGIN 和 END 之间没有数据")
        }
        guard !body.contains(where: { $0.hasPrefix("-----") }) else {
            return (nil, "只能粘贴一把私钥：内容里出现了多个 BEGIN / END 标记")
        }
        return (lines.joined(separator: "\n") + "\n", nil)
    }

    // MARK: Credentials

    /// The credential map as it will be after a save: `stored` overlaid with `changes`, where an
    /// empty value deletes (the convention of `AppStore.upsertLine(_:credentials:)`).
    public static func effectiveCredentials(stored: [String: String], changes: [String: String]) -> [String: String] {
        var result = stored
        for (rawRef, value) in changes {
            let ref = trimmed(rawRef)
            if value.isEmpty {
                result.removeValue(forKey: ref)
            } else {
                result[ref] = value
            }
        }
        return result
    }

    private struct SecretLookup {
        let credentials: [String: String]

        /// The secret stored under `ref`, or `nil` when there is none (an empty value counts as none,
        /// as it does for the compiler).
        func value(_ ref: String) -> String? {
            guard let value = credentials[ref.trimmingCharacters(in: .whitespacesAndNewlines)], !value.isEmpty else {
                return nil
            }
            return value
        }
    }

    /// "请重新填写密码": a secret the line refers to is no longer stored (`isLostSecret`).
    private static func lostSecret(_ field: XDialEditorProblem.Field, _ label: String) -> XDialEditorProblem {
        XDialEditorProblem(field, "请重新填写\(label)", isLostSecret: true)
    }

    // MARK: Protocol traits

    private static let optionalTLSTypes: Set<String> = [
        XDialConstants.lineTypeTrojan, XDialConstants.lineTypeVMess,
        XDialConstants.lineTypeVLESS, XDialConstants.lineTypeHTTP
    ]
    private static let forcedTLSTypes: Set<String> = [
        XDialConstants.lineTypeHysteria2, XDialConstants.lineTypeTUIC, XDialConstants.lineTypeAnyTLS
    ]
    private static let transportLineTypes: Set<String> = [
        XDialConstants.lineTypeTrojan, XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS
    ]
    private static let multiplexLineTypes: Set<String> = [
        XDialConstants.lineTypeShadowsocks, XDialConstants.lineTypeTrojan,
        XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS
    ]
    private static let networkTypes: Set<String> = [
        XDialConstants.lineTypeShadowsocks, XDialConstants.lineTypeTrojan, XDialConstants.lineTypeVMess,
        XDialConstants.lineTypeVLESS, XDialConstants.lineTypeHysteria2, XDialConstants.lineTypeTUIC,
        XDialConstants.lineTypeSOCKS
    ]

    /// Whether the compiler emits a TLS block for this line (`buildTLS`).
    private static func effectiveTLSEnabled(_ line: XDialLine) -> Bool {
        if forcedTLSTypes.contains(line.type) {
            return true
        }
        guard optionalTLSTypes.contains(line.type), let tls = line.tls else {
            return false
        }
        return tls.enabled == true || tls.reality?.enabled == true
    }

    // MARK: Text helpers

    private static func trimmed(_ text: String?) -> String {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        let clean = trimmed(text)
        return clean.isEmpty ? nil : clean
    }

    /// Drops zero-width and BOM characters that ride along with pasted text (the compiler does the
    /// same to server names).
    private static func strippedOfInvisibles(_ text: String) -> String {
        let invisible: Set<Unicode.Scalar> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"]
        guard text.unicodeScalars.contains(where: invisible.contains) else {
            return text
        }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !invisible.contains($0) })
        return String(scalars)
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        character.isASCII && character.isNumber
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x30 && scalar.value <= 0x39)
            || (scalar.value >= 0x41 && scalar.value <= 0x5A)
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    // MARK: Addresses

    public static func isIPv4Address(_ text: String) -> Bool {
        var storage = in_addr()
        return text.withCString { inet_pton(AF_INET, $0, &storage) } == 1
    }

    /// An IPv6 literal without brackets; a zone (`%en0`) is allowed.
    public static func isIPv6Address(_ text: String) -> Bool {
        let address = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
        guard address.contains(":") else {
            return false
        }
        var storage = in6_addr()
        return address.withCString { inet_pton(AF_INET6, $0, &storage) } == 1
    }

    public static func isIPAddress(_ text: String) -> Bool {
        isIPv4Address(text) || isIPv6Address(text)
    }

    /// `address/bits` with a valid address and a prefix length that fits it.
    public static func isCIDRPrefix(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty, parts[1].count <= 3, parts[1].allSatisfy(isASCIIDigit),
              let bits = Int(parts[1]) else {
            return false
        }
        let address = String(parts[0])
        if isIPv4Address(address) {
            return bits <= 32
        }
        // A zone makes no sense in a prefix.
        return !address.contains("%") && isIPv6Address(address) && bits <= 128
    }

    /// A host name or IP literal (no brackets): no empty labels, nothing a host name cannot hold.
    private static func isPlausibleHost(_ host: String) -> Bool {
        if isIPAddress(host) {
            return true
        }
        guard !host.isEmpty, host.utf8.count <= 253, !host.contains(":") else {
            return false
        }
        let forbidden = CharacterSet(charactersIn: "/\\?#@,;'\"<>[]{}|^`%&=+*!$()~ ")
            .union(.whitespacesAndNewlines)
            .union(.controlCharacters)
        guard !host.unicodeScalars.contains(where: forbidden.contains) else {
            return false
        }
        var labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.last?.isEmpty == true, labels.count > 1 {
            labels.removeLast()
        }
        return !labels.contains { $0.isEmpty }
    }

    private static func isLoopbackHost(_ raw: String) -> Bool {
        var host = trimmed(raw).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" {
            return true
        }
        return isIPv4Address(host) && host.hasPrefix("127.")
    }
}

// MARK: - Display names

public extension XDialConstants {
    /// The name shown for a line type (`shadowsocks` → "Shadowsocks"); unknown values come back as they are.
    static func lineTypeDisplayName(_ type: String) -> String {
        switch type {
        case lineTypeShadowsocks: return "Shadowsocks"
        case lineTypeTrojan: return "Trojan"
        case lineTypeVMess: return "VMess"
        case lineTypeVLESS: return "VLESS"
        case lineTypeHysteria2: return "Hysteria2"
        case lineTypeTUIC: return "TUIC"
        case lineTypeAnyTLS: return "AnyTLS"
        case lineTypeSOCKS: return "SOCKS5"
        case lineTypeHTTP: return "HTTP"
        case lineTypeSSH: return "SSH"
        case lineTypeOpenConnect: return "OpenConnect"
        case lineTypeTailscale: return "Tailscale"
        case lineTypeWireGuard: return "WireGuard"
        case lineDirect: return "直连"
        case lineBlock: return "阻断"
        default: return type.isEmpty ? "未指定" : type
        }
    }

    /// "手动选择" / "自动测速" for a line group mode.
    static func groupModeDisplayName(_ mode: String) -> String {
        switch mode {
        case groupModeSelector: return "手动选择"
        case groupModeURLTest: return "自动测速"
        default: return mode.isEmpty ? "未指定" : mode
        }
    }

    /// What a source is, in words. `hasURL` tells a live subscription from one whose link was removed.
    static func sourceKindDisplayName(_ kind: String, hasURL: Bool = true) -> String {
        switch kind {
        case sourceSubscription: return hasURL ? "订阅链接" : "订阅（未填链接）"
        case sourceImported: return "文本 / 文件导入"
        case sourceManual: return "手动添加"
        case sourceSeed: return "内置"
        default: return kind.isEmpty ? "未指定" : kind
        }
    }

    /// "内联" / "远程" for a rule-set kind.
    static func ruleSetKindDisplayName(_ kind: String) -> String {
        switch kind {
        case ruleSetInline: return "内联"
        case ruleSetRemote: return "远程"
        default: return kind.isEmpty ? "未指定" : kind
        }
    }

    /// What a Tailscale backend state (`ipn.State` as the engine reports it: `Running`,
    /// `NeedsLogin`, ...) means, in words. Unknown values come back as they are.
    static func tailscaleBackendStateDisplayName(_ state: String) -> String {
        switch state {
        case "Running": return "已连接"
        case "Starting": return "正在连接"
        case "NeedsLogin": return "需要登录"
        case "NeedsMachineAuth": return "等待管理员批准此设备"
        case "Stopped": return "已停止"
        case "NoState": return "正在初始化"
        case "InUseOtherUser": return "正被其他用户使用"
        case "": return "未知"
        default: return state
        }
    }

    /// Whether the Tailscale backend state means the endpoint carries traffic.
    static func isTailscaleBackendRunning(_ state: String) -> Bool {
        state == "Running"
    }

    /// Whether the Tailscale backend state waits for the user (log in, or an admin approving the
    /// device) rather than for the network.
    static func tailscaleBackendNeedsUser(_ state: String) -> Bool {
        state == "NeedsLogin" || state == "NeedsMachineAuth"
    }
}

public extension XDialConstants {
    /// What an OpenConnect endpoint state (`connecting`, `auth-pending`, `connected`, `error`, as
    /// the engine reports it) means, in words. Unknown values come back as they are.
    static func openConnectStateDisplayName(_ state: String) -> String {
        switch state {
        case "connecting": return "正在连接"
        case "auth-pending": return "等待认证"
        case "connected": return "已连接"
        case "error": return "出错"
        case "": return "未知"
        default: return state
        }
    }
}

public extension TailscaleRuntimeSnapshot {
    /// `backendState` in words ("已连接", "需要登录", ...).
    var backendStateDisplayName: String { XDialConstants.tailscaleBackendStateDisplayName(backendState) }

    /// The state to show. Upstream's `stateText` is localized in the extension's language (often
    /// English), so the shared Chinese name is used; `stateText` only when no state came at all.
    var statusDescription: String {
        if !backendState.isEmpty {
            return backendStateDisplayName
        }
        let text = stateText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? backendStateDisplayName : text
    }
}

public extension OpenConnectRuntimeSnapshot {
    /// `state` in words ("已连接", "等待认证", ...); same reasoning as
    /// `TailscaleRuntimeSnapshot.statusDescription`.
    var statusDescription: String {
        if !state.isEmpty {
            return XDialConstants.openConnectStateDisplayName(state)
        }
        let text = stateText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? XDialConstants.openConnectStateDisplayName(state) : text
    }
}

// MARK: - Exits

/// Whether a line, a group or a built-in target can be picked as an exit (fallback exit, a rule's
/// exit, a selector member to switch to), and if not, why. One judgement for every exit picker.
public enum XDialExitAvailability: Sendable, Hashable {
    case available
    /// Shown, but cannot be chosen; `reason` says why in a short Chinese phrase ("已停用", ...).
    case unavailable(reason: String)

    public var isAvailable: Bool {
        if case .available = self {
            return true
        }
        return false
    }

    /// `nil` when available.
    public var reason: String? {
        if case .unavailable(let reason) = self {
            return reason
        }
        return nil
    }
}

public extension XDialLibrary {
    /// Whether the group has at least one member that can carry traffic: `direct`, an enabled line,
    /// or a nested group that has one itself (followed-source lines included, cycles cut). `block`
    /// and IDs that no longer exist do not count. Unknown group IDs have none.
    func groupHasUsableMember(_ groupID: String) -> Bool {
        let lineByID = Dictionary(lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let groupByID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var visiting: Set<String> = []
        func usable(_ id: String) -> Bool {
            guard let group = groupByID[id], visiting.insert(id).inserted else {
                return false
            }
            defer { visiting.remove(id) }
            for member in effectiveGroupMembers(group) {
                if member == XDialConstants.lineDirect {
                    return true
                }
                if let line = lineByID[member] {
                    if line.isEnabled {
                        return true
                    }
                } else if groupByID[member] != nil, usable(member) {
                    return true
                }
            }
            return false
        }
        return usable(groupID)
    }

    /// Whether `targetID` can be picked as an exit right now, and why not otherwise:
    /// `direct` / `block` always can; a line must exist and be enabled; a group must exist and have
    /// a usable member (`groupHasUsableMember`). Saving a scenario that uses an unavailable exit is
    /// refused by validation, so pickers should show these entries disabled with the reason.
    func exitAvailability(forTargetID targetID: String) -> XDialExitAvailability {
        if targetID == XDialConstants.lineDirect || targetID == XDialConstants.lineBlock {
            return .available
        }
        if let line = lines.first(where: { $0.id == targetID }) {
            return line.isEnabled ? .available : .unavailable(reason: "已停用")
        }
        if groups.contains(where: { $0.id == targetID }) {
            return groupHasUsableMember(targetID) ? .available : .unavailable(reason: "没有可用成员")
        }
        return .unavailable(reason: "已不存在")
    }
}

public extension XDialLine {
    /// The protocol's display name, e.g. "Trojan".
    var typeDisplayName: String { XDialConstants.lineTypeDisplayName(type) }
}

public extension XDialLineGroup {
    /// "手动选择" or "自动测速".
    var modeDisplayName: String { XDialConstants.groupModeDisplayName(mode) }
}

public extension XDialSource {
    /// What this source is, in words.
    var kindDisplayName: String {
        XDialConstants.sourceKindDisplayName(kind, hasURL: !(url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

public extension XDialRuleSet {
    /// "内联" or "远程".
    var kindDisplayName: String { XDialConstants.ruleSetKindDisplayName(kind) }
}
