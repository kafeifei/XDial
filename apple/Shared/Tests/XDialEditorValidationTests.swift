import Foundation
import XCTest

/// The one set of editor rules shared by macOS, iOS and tvOS (`XDialEditorValidation`).
final class XDialEditorValidationTests: XCTestCase {
    private typealias V = XDialEditorValidation

    private let uuid = "2f1c0c3e-9a52-4d0e-8b1a-0d6c2a1f7e11"
    /// Base64 of 32 / 31 / 16 bytes.
    private let key32 = Data((0..<32).map { UInt8($0) }).base64EncodedString()
    private let key31 = Data((0..<31).map { UInt8($0) }).base64EncodedString()
    private let key16 = Data((0..<16).map { UInt8($0) }).base64EncodedString()
    private var realityKey: String {
        key32.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func proxy(_ type: String, _ configure: (inout XDialLine) -> Void = { _ in }) -> XDialLine {
        var line = XDialLine(id: "x", name: "X", type: type, server: "example.com", serverPort: 443)
        configure(&line)
        return line
    }

    private func messages(
        _ line: XDialLine,
        _ credentials: [String: String] = [:],
        library: XDialLibrary = XDialLibrary.defaultLibrary()
    ) -> [String] {
        V.lineProblems(line, credentials: credentials, in: library).map(\.message)
    }

    private func assertClean(
        _ line: XDialLine,
        _ credentials: [String: String] = [:],
        file: StaticString = #filePath,
        line sourceLine: UInt = #line
    ) {
        XCTAssertEqual(messages(line, credentials), [], file: file, line: sourceLine)
    }

    // MARK: Lines

    /// What the engine accepts must not be blocked: the cases the three editors used to disagree on.
    func testEngineAcceptedLinesAreNotBlocked() {
        // TUIC with only a UUID (what subscriptions deliver), plain or in the credential.
        assertClean(proxy(XDialConstants.lineTypeTUIC) { $0.uuid = uuid })
        assertClean(proxy(XDialConstants.lineTypeTUIC) { $0.credentialRef = "c" }, ["c": uuid])
        assertClean(proxy(XDialConstants.lineTypeTUIC) { $0.uuid = uuid; $0.credentialRef = "c" }, ["c": "pw"])
        // Upstream's other UUID spellings.
        assertClean(proxy(XDialConstants.lineTypeTUIC) { $0.uuid = uuid.replacingOccurrences(of: "-", with: "") })
        assertClean(proxy(XDialConstants.lineTypeTUIC) { $0.uuid = "{\(uuid)}" })
        assertClean(proxy(XDialConstants.lineTypeTUIC) { $0.uuid = "urn:uuid:\(uuid)" })
        // Hysteria2 without a password; with obfs the obfs password is enough.
        assertClean(proxy(XDialConstants.lineTypeHysteria2))
        assertClean(
            proxy(XDialConstants.lineTypeHysteria2) { $0.obfsType = "salamander"; $0.obfsPasswordRef = "o" },
            ["o": "obfs"]
        )
        // VMess / VLESS take any text as the user ID (upstream maps it to a UUIDv5).
        assertClean(proxy(XDialConstants.lineTypeVMess) { $0.uuid = "hello world" })
        assertClean(proxy(XDialConstants.lineTypeVLESS) { $0.credentialRef = "c" }, ["c": "custom-id"])
        assertClean(proxy(XDialConstants.lineTypeVLESS) { $0.uuid = uuid; $0.flow = "xtls-rprx-vision" })
        // SOCKS / HTTP / SSH without credentials; Shadowsocks "none" without a password.
        assertClean(proxy(XDialConstants.lineTypeSOCKS))
        assertClean(proxy(XDialConstants.lineTypeHTTP))
        assertClean(proxy(XDialConstants.lineTypeSSH))
        assertClean(proxy(XDialConstants.lineTypeShadowsocks) { $0.method = "none" })
        assertClean(proxy(XDialConstants.lineTypeShadowsocks) { $0.method = "aes-128-gcm"; $0.credentialRef = "c" }, ["c": "pw"])
        assertClean(
            proxy(XDialConstants.lineTypeShadowsocks) { $0.method = "2022-blake3-aes-128-gcm"; $0.credentialRef = "c" },
            ["c": "\(key16):\(key16)"]
        )
        // Tailscale: nothing is required (interactive login, official control plane).
        assertClean(XDialLine(id: "ts", name: "Tailnet", type: XDialConstants.lineTypeTailscale))
        // IPv6 servers with and without brackets.
        assertClean(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "2001:db8::1" })
        assertClean(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "[2001:db8::1]" })
        assertClean(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "my_host.example.com." })
    }

    func testLinesThatCanNeverConnectAreBlocked() {
        // Server and port.
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeSOCKS) { $0.server = nil }), ["请填写服务器地址"])
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeSOCKS) { $0.serverPort = nil }), ["请填写端口（1–65535）"])
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeSOCKS) { $0.serverPort = 0 }), ["请填写端口（1–65535）"])
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "example.com:8443" }),
            ["服务器地址格式不正确：端口要填在端口一栏（主机 example.com，端口 8443）"]
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "https://example.com" }),
            ["服务器地址格式不正确：只填主机名或 IP，不要带 https://"]
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "example.com/path" }),
            ["服务器地址格式不正确：只填主机名或 IP，不要带路径或其它内容"]
        )
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "exa mple.com" }), ["服务器地址格式不正确：不能包含空格"])
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "[2001:db8::1" }), ["服务器地址格式不正确：应为主机名或 IP 地址"])
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeSOCKS) { $0.server = "[2001:db8::1]:8443" }),
            ["服务器地址格式不正确：端口要填在端口一栏（主机 2001:db8::1，端口 8443）"]
        )

        // Name and type.
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeSOCKS) { $0.name = "  " }), ["请填写线路名称"])
        XCTAssertEqual(messages(proxy("snell")), ["不支持的协议「snell」"])

        // Trojan / AnyTLS need a password; Shadowsocks a method and (except "none") a password.
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeTrojan)), ["请填写 Trojan 密码"])
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeAnyTLS)), ["请填写 AnyTLS 密码"])
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeShadowsocks)),
            ["请填写 Shadowsocks 加密方式", "请填写 Shadowsocks 密码"]
        )
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeShadowsocks) { $0.method = "aes-128-gcm" }), ["请填写 Shadowsocks 密码"])
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeShadowsocks) { $0.method = "rc4-md5x"; $0.credentialRef = "c" }, ["c": "pw"]),
            ["加密方式「rc4-md5x」不受支持"]
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeShadowsocks) { $0.method = "2022-blake3-aes-256-gcm"; $0.credentialRef = "c" }, ["c": "pw"]),
            ["Shadowsocks 2022 密钥格式不正确：2022-blake3-aes-256-gcm 需要 Base64 编码的 32 字节密钥"]
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeShadowsocks) { $0.method = "none"; $0.plugin = "simple-obfs" }),
            ["插件「simple-obfs」不受支持（可用：obfs-local、v2ray-plugin）"]
        )

        // A reference whose secret is gone breaks compilation whatever the protocol.
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeSOCKS) { $0.credentialRef = "gone" }),
            ["请重新填写密码"]
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeTrojan) { $0.credentialRef = "gone" }, ["gone": ""]),
            ["请重新填写密码"]
        )

        // UUIDs.
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeVMess)), ["请填写 UUID"])
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeVLESS) { $0.credentialRef = "gone" }), ["请重新填写UUID"])
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeTUIC)), ["请填写 UUID"])
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeTUIC) { $0.uuid = "not-a-uuid" }),
            ["UUID 格式不正确：应形如 xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"]
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeTUIC) { $0.credentialRef = "c" }, ["c": "just-a-password"]),
            ["UUID 格式不正确：应形如 xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"]
        )

        // Values the engine refuses to start with.
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeVMess) { $0.uuid = uuid; $0.security = "aes-256-gcm" }).count, 1
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeVLESS) { $0.uuid = uuid; $0.flow = "xtls-rprx-direct" }),
            ["Flow「xtls-rprx-direct」不受支持（只支持 xtls-rprx-vision 或留空）"]
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeTUIC) { $0.uuid = uuid; $0.congestionControl = "foo" }).count, 1
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeTUIC) { $0.uuid = uuid; $0.udpOverTCP = true; $0.udpRelayMode = "native" }),
            ["UDP over Stream 和 UDP 中继模式不能同时设置，请只保留一个"]
        )
        XCTAssertEqual(messages(proxy(XDialConstants.lineTypeHysteria2) { $0.obfsType = "salamander" }), ["请填写混淆密码"])
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeHysteria2) { $0.obfsType = "foo"; $0.obfsPasswordRef = "o" }, ["o": "x"]).count, 1
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeSOCKS) { $0.network = "foo" }),
            ["网络类型「foo」不受支持（只能是 tcp、udp 或留空）"]
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeTrojan) {
                $0.credentialRef = "c"
                $0.multiplex = XDialMultiplexOptions(enabled: true, protocolName: "foo")
            }, ["c": "pw"]).count, 1
        )
        XCTAssertEqual(
            messages(proxy(XDialConstants.lineTypeAnyTLS) { $0.credentialRef = "c"; $0.extra = ["tcp_fast_open": .bool(true)] }, ["c": "pw"]),
            ["AnyTLS 线路不支持 TCP 快速打开（TFO），请关闭"]
        )
    }

    func testTLSRealityAndTransportRules() {
        func vless(_ tls: XDialTLSOptions?, transport: XDialTransportOptions? = nil) -> XDialLine {
            proxy(XDialConstants.lineTypeVLESS) { $0.uuid = self.uuid; $0.tls = tls; $0.transport = transport }
        }
        assertClean(vless(XDialTLSOptions(
            enabled: true,
            utlsFingerprint: "chrome",
            reality: XDialRealityOptions(enabled: true, publicKey: realityKey, shortID: "ab12")
        )))
        // Reality alone switches TLS on in the compiler, so it is checked even with `enabled` unset.
        XCTAssertEqual(
            messages(vless(XDialTLSOptions(reality: XDialRealityOptions(enabled: true)))),
            ["请填写 REALITY 公钥"]
        )
        // No fingerprint: the compiler uses chrome (round 3); an unknown one is still refused.
        assertClean(vless(XDialTLSOptions(reality: XDialRealityOptions(enabled: true, publicKey: realityKey, shortID: "ab12"))))
        XCTAssertEqual(
            messages(vless(XDialTLSOptions(
                utlsFingerprint: "netscape",
                reality: XDialRealityOptions(enabled: true, publicKey: realityKey, shortID: "ab12")
            ))),
            ["uTLS 指纹「netscape」不受支持（常用：chrome、firefox、safari、ios、random）"]
        )
        // Standard Base64 (with padding) is not what the engine decodes.
        XCTAssertEqual(
            messages(vless(XDialTLSOptions(utlsFingerprint: "chrome", reality: XDialRealityOptions(enabled: true, publicKey: key32)))),
            ["REALITY 公钥格式不正确：应为 43 个字符的 Base64URL（32 字节，不带 = 号）"]
        )
        // A short ID above 8 bytes crashes sing-box 1.14.8; odd length and non-hex are refused by it.
        for shortID in ["00112233445566778899", "abc", "xy"] {
            XCTAssertEqual(
                messages(vless(XDialTLSOptions(
                    utlsFingerprint: "chrome",
                    reality: XDialRealityOptions(enabled: true, publicKey: realityKey, shortID: shortID)
                ))),
                ["REALITY Short ID 格式不正确：应为偶数个十六进制字符，最多 16 个"],
                shortID
            )
        }
        XCTAssertEqual(messages(vless(XDialTLSOptions(enabled: true, utlsFingerprint: "netscape"))).count, 1)
        // TLS switched off: whatever is left in the block is not read.
        assertClean(vless(XDialTLSOptions(enabled: false, utlsFingerprint: "netscape")))

        assertClean(vless(XDialTLSOptions(enabled: true), transport: XDialTransportOptions(type: "ws")))
        assertClean(vless(nil, transport: XDialTransportOptions(type: "grpc", serviceName: "x")))
        assertClean(vless(nil, transport: XDialTransportOptions(type: "")))
        XCTAssertEqual(
            messages(vless(nil, transport: XDialTransportOptions(type: "xhttp"))),
            ["传输方式「xhttp」不受支持（可用：ws、grpc、http、httpupgrade、quic）"]
        )
        XCTAssertEqual(messages(vless(nil, transport: XDialTransportOptions(type: "quic"))), ["QUIC 传输需要开启 TLS"])
        assertClean(vless(XDialTLSOptions(enabled: true), transport: XDialTransportOptions(type: "quic")))
    }

    func testSSHSecretThatLooksLikeAKeyMustBeACompleteKey() {
        func ssh(_ secret: String) -> [String] {
            messages(proxy(XDialConstants.lineTypeSSH) { $0.credentialRef = "c" }, ["c": secret])
        }
        XCTAssertEqual(ssh("plain password"), [])
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\nAAAAB3NzaC1yc2EAAAADAQAB\n-----END OPENSSH PRIVATE KEY-----\n"
        XCTAssertEqual(ssh(pem), [])
        // A key pasted into a single-line password field has lost its line breaks.
        let flattened = pem.replacingOccurrences(of: "\n", with: " ")
        XCTAssertEqual(ssh(flattened).count, 1)
        XCTAssertTrue(ssh(flattened)[0].hasPrefix("SSH 私钥格式不正确："))
        XCTAssertTrue(ssh("my-----BEGIN-pass")[0].contains("密码里不能出现 -----BEGIN"))

        let messy = "\r\n   -----BEGIN OPENSSH PRIVATE KEY-----\r\n  b3BlbnNz\r\n-----END OPENSSH PRIVATE KEY-----\r\n\r\n"
        XCTAssertEqual(
            V.normalizedSSHPrivateKey(messy).pem,
            "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNz\n-----END OPENSSH PRIVATE KEY-----\n"
        )
        XCTAssertNotNil(V.normalizedSSHPrivateKey("-----BEGIN CERTIFICATE-----\nabc\n-----END CERTIFICATE-----").problem)
        XCTAssertNotNil(V.normalizedSSHPrivateKey("-----BEGIN OPENSSH PRIVATE KEY-----\nabc").problem)
        XCTAssertNotNil(V.normalizedSSHPrivateKey("").problem)
    }

    func testOpenConnectRules() {
        func openConnect(_ server: String?, port: UInt16? = nil, _ configure: (inout XDialLine) -> Void = { _ in }) -> XDialLine {
            var line = XDialLine(id: "oc", name: "Office", type: XDialConstants.lineTypeOpenConnect, server: server, serverPort: port)
            configure(&line)
            return line
        }
        for server in ["vpn.example.com", "vpn.example.com:8443", "https://vpn.example.com:8443/group", "vpn.example.com/group", "[2001:db8::1]:8443"] {
            XCTAssertEqual(messages(openConnect(server)), [], server)
        }
        assertClean(openConnect("vpn.example.com", port: 8443))
        XCTAssertEqual(messages(openConnect(nil)), ["请填写网关地址"])
        XCTAssertEqual(
            messages(openConnect("http://vpn.example.com")),
            ["网关地址格式不正确：应为主机名、主机名:端口，或以 https:// 开头的地址"]
        )
        XCTAssertEqual(messages(openConnect("vpn example.com")), ["网关地址格式不正确：不能包含空格"])

        XCTAssertEqual(messages(openConnect("vpn.example.com") { $0.openconnect = XDialOpenConnectOptions(flavor: "cisco") }).count, 1)
        assertClean(openConnect("vpn.example.com") { $0.openconnect = XDialOpenConnectOptions(flavor: "gp") })
        // The engine refuses a software token without a secret.
        XCTAssertEqual(
            messages(openConnect("vpn.example.com") { $0.openconnect = XDialOpenConnectOptions(tokenMode: "totp") }),
            ["选择了令牌模式就要填写令牌密钥；不用软件令牌请把令牌模式留空"]
        )
        assertClean(
            openConnect("vpn.example.com") {
                $0.credentialRef = "p"
                $0.openconnect = XDialOpenConnectOptions(dpdInterval: "30s", totpCredentialRef: "t", tokenMode: "totp", cookieRef: "c")
            },
            ["p": "pw", "t": "JBSWY3DPEHPK3PXP", "c": "webvpn=abc"]
        )
        XCTAssertEqual(
            messages(openConnect("vpn.example.com") {
                $0.credentialRef = "p"
                $0.openconnect = XDialOpenConnectOptions(dpdInterval: "30", totpCredentialRef: "t", cookieRef: "c")
            }),
            [
                "请重新填写密码",
                "请重新填写令牌密钥",
                "请重新填写Cookie",
                "DPD 间隔格式不正确：要带单位，如 30s、5m、1h"
            ]
        )
    }

    func testTailscaleAndWireGuardRules() {
        func tailscale(_ controlURL: String?) -> XDialLine {
            var line = XDialLine(id: "ts", name: "Tailnet", type: XDialConstants.lineTypeTailscale)
            line.tailscale = XDialTailscaleOptions(controlURL: controlURL)
            return line
        }
        assertClean(tailscale("https://headscale.example.com"))
        assertClean(tailscale("  "))
        XCTAssertEqual(
            messages(tailscale("headscale.example.com")),
            ["Control URL格式不正确：要以 http:// 或 https:// 开头；使用官方服务请留空"]
        )

        func wireGuard(_ configure: (inout XDialWireGuardOptions) -> Void = { _ in }) -> XDialLine {
            var options = XDialWireGuardOptions(
                localAddress: ["10.0.0.2/32", "fd00::2/128"],
                privateKeyRef: "priv",
                peers: [XDialWireGuardPeer(server: "wg.example.com", serverPort: 51820, publicKey: key32, allowedIPs: ["0.0.0.0/0", "::/0"])]
            )
            configure(&options)
            var line = XDialLine(id: "wg", name: "WG", type: XDialConstants.lineTypeWireGuard)
            line.wireguard = options
            return line
        }
        assertClean(wireGuard(), ["priv": key32])
        assertClean(wireGuard { $0.peers[0].preSharedKeyRef = "psk"; $0.peers[0].reserved = [1, 2, 3] }, ["priv": key32, "psk": key32])

        XCTAssertEqual(messages(wireGuard()), ["请重新填写WireGuard 私钥"])
        XCTAssertEqual(messages(wireGuard { $0.privateKeyRef = "" }), ["请填写 WireGuard 私钥"])
        XCTAssertEqual(
            messages(wireGuard(), ["priv": key31]),
            ["WireGuard 私钥格式不正确：应为 Base64 编码的 32 字节密钥（44 个字符）"]
        )
        // Round 3: bare IPs are completed to /32, /128 by the compiler, local addresses and allowed IPs alike.
        assertClean(wireGuard { $0.localAddress = ["10.0.0.2", "fd00::2"]; $0.peers[0].allowedIPs = ["10.1.0.1", "::/0"] }, ["priv": key32])
        XCTAssertEqual(
            messages(wireGuard { $0.localAddress = ["10.0.0.2/33", "wg.local"] }, ["priv": key32]),
            [
                "本机地址「10.0.0.2/33」格式不正确：应为 IP 或 CIDR，如 10.0.0.2/32",
                "本机地址「wg.local」格式不正确：应为 IP 或 CIDR，如 10.0.0.2/32"
            ]
        )
        XCTAssertEqual(messages(wireGuard { $0.localAddress = [] }, ["priv": key32]), ["请填写 WireGuard 本机地址（如 10.0.0.2/32）"])
        XCTAssertEqual(messages(wireGuard { $0.peers = [] }, ["priv": key32]), ["请填写 WireGuard Peer（服务器、端口和公钥）"])
        XCTAssertEqual(
            messages(wireGuard {
                $0.peers[0].server = ""
                $0.peers[0].serverPort = 0
                $0.peers[0].publicKey = "zzz"
                $0.peers[0].allowedIPs = nil
                $0.peers[0].reserved = [1, 2]
                $0.peers[0].preSharedKeyRef = "psk"
            }, ["priv": key32, "psk": "short"]),
            [
                "请填写Peer 服务器地址",
                "请填写Peer 端口（1–65535）",
                "Peer 公钥格式不正确：应为 Base64 编码的 32 字节密钥（44 个字符）",
                "Peer 预共享密钥格式不正确：应为 Base64 编码的 32 字节密钥（44 个字符）",
                "请填写Peer Allowed IPs（全部流量走隧道填 0.0.0.0/0, ::/0）",
                "Peer Reserved 格式不正确：应为 3 个 0–255 的数字"
            ]
        )
        var missing = XDialLine(id: "wg", name: "WG", type: XDialConstants.lineTypeWireGuard)
        missing.wireguard = nil
        XCTAssertEqual(messages(missing).count, 3)

        XCTAssertEqual(V.normalizedWireGuardAddress("10.0.0.2"), "10.0.0.2/32")
        XCTAssertEqual(V.normalizedWireGuardAddress("fd00::2"), "fd00::2/128")
        XCTAssertEqual(V.normalizedWireGuardAddress("10.0.0.2/24"), "10.0.0.2/24")
        XCTAssertNil(V.normalizedWireGuardAddress("wg.example.com"))
    }

    func testNewLineIDDetourAndOwnMixedPort() {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [XDialLine(id: "taken", name: "已有线路", type: XDialConstants.lineTypeSOCKS, server: "a.example", serverPort: 1080)]
        library.groups = [XDialLineGroup(id: "grp", name: "组", members: ["taken"])]
        library.settings.localMixedPort = 7890
        func problems(_ line: XDialLine, isNew: Bool = true) -> [String] {
            V.lineProblems(line, credentials: [:], in: library, isNew: isNew).map(\.message)
        }
        func socks(_ id: String, _ configure: (inout XDialLine) -> Void = { _ in }) -> XDialLine {
            var line = XDialLine(id: id, name: "N", type: XDialConstants.lineTypeSOCKS, server: "b.example", serverPort: 1080)
            configure(&line)
            return line
        }
        XCTAssertEqual(problems(socks("fresh-1")), [])
        XCTAssertEqual(problems(socks("")), ["请填写线路 ID"])
        XCTAssertEqual(problems(socks("有中文")), ["线路 ID 格式不正确：只能用字母、数字和 . _ : -，以字母或数字开头，最长 128 个字符"])
        XCTAssertEqual(problems(socks("taken")), ["线路 ID「taken」已被线路「已有线路」占用，请换一个"])
        XCTAssertEqual(problems(socks("grp")), ["线路 ID「grp」已被线路组「组」占用，请换一个"])
        XCTAssertEqual(problems(socks("direct")), ["线路 ID「direct」已被系统占用，请换一个"])
        // Editing an existing line does not check the ID.
        XCTAssertEqual(problems(socks("taken"), isNew: false), [])

        XCTAssertEqual(problems(socks("a") { $0.extra = ["detour": .string("grp")] }), [])
        XCTAssertEqual(problems(socks("a") { $0.extra = ["detour": .string("a")] }), ["前置代理不能是这条线路自己"])
        XCTAssertEqual(problems(socks("a") { $0.extra = ["detour": .string("block")] }), ["前置代理不能是「阻断」"])
        XCTAssertEqual(problems(socks("a") { $0.extra = ["detour": .string("gone")] }), ["前置代理已被删除，请去掉前置代理"])

        XCTAssertEqual(problems(socks("a") { $0.server = "127.0.0.1"; $0.serverPort = 7890 }).count, 1)
        XCTAssertEqual(problems(socks("a") { $0.server = "localhost"; $0.serverPort = 7890 }).count, 1)
        XCTAssertEqual(problems(socks("a") { $0.server = "127.0.0.1"; $0.serverPort = 7891 }), [])

        XCTAssertTrue(V.isWellFormedObjectID("a"))
        XCTAssertTrue(V.isWellFormedObjectID("Line_1.b:c-d"))
        XCTAssertTrue(V.isWellFormedObjectID(String(repeating: "a", count: 128)))
        XCTAssertFalse(V.isWellFormedObjectID(String(repeating: "a", count: 129)))
        XCTAssertFalse(V.isWellFormedObjectID("-leading"))
        XCTAssertFalse(V.isWellFormedObjectID("has space"))
        XCTAssertFalse(V.isWellFormedObjectID("１２３"))
    }

    // MARK: Field helpers

    func testDurationsFollowTheEngineGrammar() {
        for (text, seconds) in [
            ("5m", 300.0), ("1h30m", 5400.0), ("300s", 300.0), ("1.5h", 5400.0), ("2d", 172_800.0),
            ("500ms", 0.5), ("0", 0.0), ("0s", 0.0), (".5m", 30.0), ("1h2m3s", 3723.0), ("+5m", 300.0), ("-5m", -300.0)
        ] {
            XCTAssertEqual(V.parseDuration(text) ?? .nan, seconds, accuracy: 1e-9, text)
        }
        for text in ["", "300", "5", "5 m", "5M", "abc", "m", ".m", "5min", "1h 30m", "５m", "1,5h"] {
            XCTAssertNil(V.parseDuration(text), text)
        }
        XCTAssertNil(V.durationProblem("5m", label: "测速间隔"))
        XCTAssertEqual(V.durationProblem("", label: "测速间隔"), "请填写测速间隔")
        XCTAssertEqual(V.durationProblem("300", label: "测速间隔"), "测速间隔格式不正确：要带单位，如 300s、5m、1h")
        XCTAssertEqual(
            V.durationProblem("5 分钟", label: "更新周期"),
            "更新周期格式不正确：应形如 30s、5m、1h30m（单位 s / m / h / d，小写，中间不留空格）"
        )
        XCTAssertEqual(V.durationProblem("0s", label: "更新周期"), "更新周期格式不正确：必须大于 0")
        XCTAssertEqual(V.durationProblem("-1h", label: "更新周期"), "更新周期格式不正确：必须大于 0")
        XCTAssertNil(V.durationProblem("30m", label: "测速间隔", maximum: V.urlTestMaximumInterval))
        XCTAssertEqual(V.durationProblem("31m", label: "测速间隔", maximum: V.urlTestMaximumInterval), "测速间隔不能超过 30 分钟")
    }

    func testPortURLAndAddressHelpers() {
        XCTAssertEqual(V.parsePort(" 443 "), 443)
        XCTAssertEqual(V.parsePort("65535"), 65_535)
        for text in ["", "0", "65536", "+443", "-1", "44a", "４４３", "4 43", "000443"] {
            XCTAssertNil(V.parsePort(text), text)
        }
        XCTAssertNil(V.portProblem("8443"))
        XCTAssertEqual(V.portProblem(""), "请填写端口（1–65535）")
        XCTAssertNil(V.portProblem("", isRequired: false))
        XCTAssertEqual(V.portProblem("70000", label: "Peer 端口"), "Peer 端口格式不正确：应为 1–65535 之间的整数")

        for range in ["1000:2000", ":2000", "1000:", "1000-2000", "80:80"] {
            XCTAssertTrue(V.isValidPortRange(range), range)
        }
        for range in ["", ":", "2000:1000", "0:10", "a:b", "1:2:3", "80"] {
            XCTAssertFalse(V.isValidPortRange(range), range)
        }

        XCTAssertNil(V.httpURLProblem("https://example.com/sub?token=1", label: "订阅地址"))
        XCTAssertEqual(V.httpURLProblem("", label: "订阅地址"), "请填写订阅地址")
        XCTAssertEqual(V.httpURLProblem("example.com/sub", label: "订阅地址"), "订阅地址格式不正确：要以 http:// 或 https:// 开头")
        XCTAssertEqual(V.httpURLProblem("ftp://example.com", label: "订阅地址"), "订阅地址格式不正确：要以 http:// 或 https:// 开头")
        XCTAssertEqual(V.httpURLProblem("https://", label: "订阅地址"), "订阅地址格式不正确：缺少主机名")
        XCTAssertEqual(V.httpURLProblem("https://exa mple.com", label: "订阅地址"), "订阅地址格式不正确：不能包含空格或换行")

        func split(_ text: String) -> String? {
            V.splitHostAndPort(text).map { "\($0.host)|\($0.port.map(String.init) ?? "-")" }
        }
        XCTAssertEqual(split("example.com"), "example.com|-")
        XCTAssertEqual(split(" example.com:8443 "), "example.com|8443")
        XCTAssertEqual(split("1.2.3.4:53"), "1.2.3.4|53")
        XCTAssertEqual(split("2001:db8::1"), "2001:db8::1|-")
        XCTAssertEqual(split("[2001:db8::1]"), "2001:db8::1|-")
        XCTAssertEqual(split("[2001:db8::1]:8443"), "2001:db8::1|8443")
        XCTAssertEqual(split("exam\u{200B}ple.com"), "example.com|-")
        for text in ["", "example.com:", "example.com:0", "example.com:port", "[example.com]:1", "a:b:c", "https://example.com", "a b"] {
            XCTAssertNil(split(text), text)
        }

        XCTAssertTrue(V.isCIDRPrefix("10.0.0.0/8"))
        XCTAssertTrue(V.isCIDRPrefix("::/0"))
        XCTAssertFalse(V.isCIDRPrefix("10.0.0.0/33"))
        XCTAssertFalse(V.isCIDRPrefix("10.0.0.0"))
        XCTAssertFalse(V.isCIDRPrefix("10.0.0.0/"))
        XCTAssertTrue(V.isIPAddress("fe80::1%en0"))
        XCTAssertFalse(V.isIPAddress("example.com"))
        XCTAssertTrue(V.isValidUUID(uuid.uppercased()))
        XCTAssertFalse(V.isValidUUID(String(uuid.dropLast())))
        XCTAssertFalse(V.isValidUUID(uuid.replacingOccurrences(of: "-", with: "_")))
        XCTAssertTrue(V.isWireGuardKey(key32))
        XCTAssertFalse(V.isWireGuardKey(Data((0..<32).map { UInt8($0) }).map { String(format: "%02x", $0) }.joined()))
    }

    /// One meaning for "remote DNS" on all three hosts: empty = default, stored as nil.
    func testRemoteDNSHasOneMeaning() {
        func normalized(_ server: String, _ path: String = "") -> String {
            switch V.normalizedRemoteDNS(server: server, path: path) {
            case .success(let setting):
                return "\(setting.server ?? "nil")|\(setting.path ?? "nil")"
            case .failure(let problem):
                return "ERR[\(problem.field.rawValue)] \(problem.message)"
            }
        }
        XCTAssertEqual(normalized("", ""), "nil|nil")
        XCTAssertEqual(normalized("   ", "/dns-query"), "nil|nil")
        XCTAssertEqual(normalized("1.1.1.1"), "1.1.1.1|nil")
        XCTAssertEqual(normalized("dns.google", "resolve"), "dns.google|/resolve")
        XCTAssertEqual(normalized("https://dns.google/dns-query"), "dns.google|nil")
        XCTAssertEqual(normalized("https://doh.example.com:8443/custom"), "doh.example.com:8443|/custom")
        XCTAssertEqual(normalized("https://doh.example.com/custom", "/mine"), "doh.example.com|/mine")
        XCTAssertEqual(normalized("dns.google:443"), "dns.google|nil")
        XCTAssertEqual(normalized("dns.google.:8443"), "dns.google:8443|nil")
        XCTAssertEqual(normalized("2606:4700:4700::1111"), "2606:4700:4700::1111|nil")
        XCTAssertEqual(normalized("[2606:4700:4700::1111]:8443"), "[2606:4700:4700::1111]:8443|nil")
        XCTAssertEqual(normalized("https://[2606:4700:4700::1111]/dns-query"), "2606:4700:4700::1111|nil")

        XCTAssertEqual(normalized("tls://dns.google"), "ERR[remoteDNSServer] 远端 DNS 只支持 DNS over HTTPS：请填主机名、IP 或 https:// 地址")
        XCTAssertEqual(normalized("http://dns.google/dns-query"), "ERR[remoteDNSServer] 远端 DNS 只支持 DNS over HTTPS：请填主机名、IP 或 https:// 地址")
        XCTAssertEqual(normalized("dns google"), "ERR[remoteDNSServer] 远端 DNS 格式不正确：不能包含空格")
        XCTAssertEqual(normalized("dns.google/dns-query"), "ERR[remoteDNSServer] 远端 DNS 格式不正确：应为主机名、IP 或 https:// 地址")
        XCTAssertEqual(normalized("1.1.1.1", "https://x/y"), "ERR[remoteDNSPath] DNS 路径格式不正确：这里只填路径（如 /dns-query），地址请填到服务器一栏")
    }

    // MARK: Groups, rule sets, sources, scenarios

    private func sampleLibrary() -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.sources = [XDialSource(id: "sub", name: "订阅", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a")]
        library.lines = [
            XDialLine(id: "a", name: "香港 A", sourceID: "sub", type: XDialConstants.lineTypeTrojan, server: "a.example", serverPort: 443, credentialRef: "ca"),
            XDialLine(id: "b", name: "日本 B", type: XDialConstants.lineTypeSOCKS, enabled: false, server: "b.example", serverPort: 1080),
            XDialLine(id: "oc", name: "公司", type: XDialConstants.lineTypeOpenConnect, server: "vpn.example.com"),
            XDialLine(id: "oc2", name: "公司 2", type: XDialConstants.lineTypeOpenConnect, server: "vpn2.example.com"),
            XDialLine(id: "ts", name: "Tailnet", type: XDialConstants.lineTypeTailscale)
        ]
        library.groups = [
            XDialLineGroup(id: "g1", name: "手动组", members: ["a", "direct"]),
            XDialLineGroup(id: "g2", name: "嵌套组", members: ["g1"])
        ]
        library.ruleSets = [
            XDialRuleSet(id: "rs", name: "内网", domainSuffixes: ["corp.example"]),
            XDialRuleSet(id: "remote", name: "远程", kind: XDialConstants.ruleSetRemote, url: "https://rules.example/a.srs")
        ]
        return library
    }

    func testGroupRules() {
        let library = sampleLibrary()
        func problems(_ group: XDialLineGroup, isNew: Bool = false) -> [String] {
            V.groupProblems(group, in: library, isNew: isNew).map(\.message)
        }
        XCTAssertEqual(problems(XDialLineGroup(id: "new", name: "新组", members: ["a", "g1", "direct"], selected: "g1"), isNew: true), [])
        XCTAssertEqual(problems(XDialLineGroup(id: "new", name: "跟随", followSourceID: "sub")), [])
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "测速", mode: XDialConstants.groupModeURLTest, members: ["a"], testURL: "https://www.gstatic.com/generate_204", interval: "5m")),
            []
        )

        // Empty group: all three hosts now refuse it.
        XCTAssertEqual(problems(XDialLineGroup(id: "new", name: "空")), ["请至少添加一个成员，或选择一个自动收录来源"])
        XCTAssertEqual(problems(XDialLineGroup(id: "new", name: " ", members: ["a"])), ["请填写线路组名称"])
        XCTAssertEqual(problems(XDialLineGroup(id: "g1", name: "撞", members: ["a"]), isNew: true), ["线路组 ID「g1」已被线路组「手动组」占用，请换一个"])
        XCTAssertEqual(problems(XDialLineGroup(id: "a", name: "撞", members: ["direct"]), isNew: true), ["线路组 ID「a」已被线路「香港 A」占用，请换一个"])
        XCTAssertEqual(problems(XDialLineGroup(id: "new", name: "坏", mode: "fallback", members: ["a"])).count, 1)
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "坏", members: ["new", "block", "gone", "a"])),
            ["线路组不能包含自己", "线路组不能包含「阻断」", "有 1 个成员已被删除，请先把它移除"]
        )
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "跟随", followSourceID: "gone")),
            ["自动收录的来源已不存在，请重新选择或改为不自动收录"]
        )
        // g1 → g2 → g1; the group being edited is "本组" (editors check candidates under a stand-in name).
        XCTAssertEqual(
            problems(XDialLineGroup(id: "g1", name: "手动组", members: ["a", "g2"])),
            ["线路组不能绕回自己：本组 → 嵌套组 → 本组"]
        )
        XCTAssertEqual(
            problems(XDialLineGroup(id: "g1", name: "probe", members: ["g2"])),
            ["线路组不能绕回自己：本组 → 嵌套组 → 本组"]
        )
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "选", members: ["a"], selected: "b")),
            ["默认选中项「日本 B」已不在成员里，请重新选择"]
        )
        // Deleted objects have no name: counted / described, never shown by their internal IDs.
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "坏", members: ["a", "gone-1", "gone-2"])),
            ["有 2 个成员已被删除，请先把它们移除"]
        )
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "选", members: ["a"], selected: "gone-1")),
            ["默认选中项已被删除，请重新选择"]
        )
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "测速", mode: XDialConstants.groupModeURLTest, members: ["direct", "oc", "ts", "a"])),
            [
                "自动测速组不能包含「直连」",
                "自动测速组不能包含 OpenConnect / Tailscale 线路「公司」",
                "自动测速组不能包含 OpenConnect / Tailscale 线路「Tailnet」"
            ]
        )
        // Stored fine on iOS before, and the engine would not start with either.
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "测速", mode: XDialConstants.groupModeURLTest, members: ["a"], testURL: "gstatic.com/generate_204", interval: "300")),
            ["测速地址格式不正确：要以 http:// 或 https:// 开头", "测速间隔格式不正确：要带单位，如 300s、5m、1h"]
        )
        // Round 3: any positive interval; the compiler raises idle_timeout to match.
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "测速", mode: XDialConstants.groupModeURLTest, members: ["a"], interval: "1h")),
            []
        )
        XCTAssertEqual(
            problems(XDialLineGroup(id: "new", name: "测速", mode: XDialConstants.groupModeURLTest, members: ["a"], interval: "-5m")),
            ["测速间隔格式不正确：必须大于 0"]
        )
        // Test parameters of a selector are not read.
        XCTAssertEqual(problems(XDialLineGroup(id: "new", name: "选", members: ["a"], interval: "300")), [])

        // Tolerance as typed (round 3, item 5): checked with the group, only for auto test.
        let urlTest = XDialLineGroup(id: "new", name: "测速", mode: XDialConstants.groupModeURLTest, members: ["a"])
        let toleranceMessage = "容差格式不正确：应为 1–65535 之间的整数（毫秒），留空使用默认 50 毫秒"
        for text in ["", " ", "0", "1", "50", "65535", " 120 "] {
            XCTAssertEqual(V.groupProblems(urlTest, in: library, toleranceText: text).map(\.message), [], text)
        }
        for text in ["65536", "-1", "+5", "5ms", "1.5", "１０", "5 0", "abc"] {
            XCTAssertEqual(V.groupProblems(urlTest, in: library, toleranceText: text).map(\.message), [toleranceMessage], text)
            XCTAssertEqual(V.toleranceProblem(text)?.field, .tolerance, text)
        }
        XCTAssertEqual(V.groupProblems(XDialLineGroup(id: "new", name: "选", members: ["a"]), in: library, toleranceText: "abc"), [])
        XCTAssertEqual(V.problems(for: urlTest, in: library, toleranceText: "70000").map(\.message), [toleranceMessage])
        XCTAssertEqual(try V.normalizedTolerance("").get(), nil)
        XCTAssertEqual(try V.normalizedTolerance("0").get(), nil)
        XCTAssertEqual(try V.normalizedTolerance("00150").get(), 150)
        XCTAssertEqual(try V.normalizedTolerance("65535").get(), 65535)
        XCTAssertEqual(V.defaultToleranceMS, 50)
    }

    func testRuleSetAndSourceRules() {
        let library = sampleLibrary()
        func problems(_ ruleSet: XDialRuleSet, isNew: Bool = false) -> [String] {
            V.ruleSetProblems(ruleSet, in: library, isNew: isNew).map(\.message)
        }
        XCTAssertEqual(problems(XDialRuleSet(id: "n", name: "域名", domains: ["a.example"]), isNew: true), [])
        XCTAssertEqual(problems(XDialRuleSet(id: "n", name: "端口", ports: [443], portRanges: ["1000:2000"])), [])
        XCTAssertEqual(problems(XDialRuleSet(id: "n", name: "空")), ["请至少填写一项匹配条件（域名、IP 段或端口）"])
        XCTAssertEqual(problems(XDialRuleSet(id: "rs", name: "", domains: ["a"]), isNew: true), ["规则集 ID「rs」已被规则集「内网」占用，请换一个", "请填写规则集名称"])
        XCTAssertEqual(
            problems(XDialRuleSet(id: "n", name: "坏", domainRegexes: ["("], ipCIDRs: ["10.0.0.0/8", "10.0.0.1", "ten"], ports: [0], portRanges: ["9:1"])),
            [
                "IP 段「ten」格式不正确：应为 IP 或 CIDR，如 10.0.0.0/8",
                "域名正则「(」格式不正确",
                "端口格式不正确：端口号不能为 0",
                "端口范围「9:1」格式不正确：应形如 1000:2000"
            ]
        )
        func remote(_ configure: (inout XDialRuleSet) -> Void) -> XDialRuleSet {
            var ruleSet = XDialRuleSet(id: "n", name: "远程", kind: XDialConstants.ruleSetRemote, url: "https://rules.example/a.srs")
            configure(&ruleSet)
            return ruleSet
        }
        XCTAssertEqual(problems(remote { $0.format = "binary"; $0.downloadDetour = "g1"; $0.updateInterval = "12h" }), [])
        XCTAssertEqual(problems(remote { $0.downloadDetour = "direct"; $0.updateInterval = "1d" }), [])
        XCTAssertEqual(problems(remote { $0.url = nil }), ["请填写规则集地址"])
        XCTAssertEqual(
            problems(remote { $0.url = "rules.example/a.srs"; $0.format = "yaml"; $0.downloadDetour = "block"; $0.updateInterval = "60" }),
            [
                "规则集地址格式不正确：要以 http:// 或 https:// 开头",
                "规则集格式「yaml」不受支持（只能是 binary、source 或留空）",
                "下载出口不能是「阻断」",
                "更新周期格式不正确：要带单位，如 60s、5m、1h"
            ]
        )
        XCTAssertEqual(problems(remote { $0.downloadDetour = "gone" }), ["下载出口已不存在，请重新选择"])
        XCTAssertEqual(problems(XDialRuleSet(id: "n", name: "坏", kind: "geosite")).count, 1)

        func sourceProblems(_ source: XDialSource, isNew: Bool = false) -> [String] {
            V.sourceProblems(source, in: library, isNew: isNew).map(\.message)
        }
        XCTAssertEqual(sourceProblems(XDialSource(id: "s", name: "手动")), [])
        XCTAssertEqual(
            sourceProblems(XDialSource(id: "s", name: "订阅", kind: XDialConstants.sourceSubscription, url: "https://sub.example/x", autoUpdateIntervalMinutes: 15), isNew: true),
            []
        )
        XCTAssertEqual(sourceProblems(XDialSource(id: "s", name: "订阅", url: "https://sub.example/x", autoUpdateIntervalMinutes: 0)), [])
        XCTAssertEqual(sourceProblems(XDialSource(id: "sub", name: "", url: "sub.example"), isNew: true).count, 3)
        let range = "自动更新间隔格式不正确：应为 15–43200 分钟的整数，留空或 0 表示不自动更新"
        XCTAssertEqual(sourceProblems(XDialSource(id: "s", name: "订阅", url: "https://sub.example/x", autoUpdateIntervalMinutes: 14)), [range])
        XCTAssertEqual(sourceProblems(XDialSource(id: "s", name: "订阅", url: "https://sub.example/x", autoUpdateIntervalMinutes: 43_201)), [range])
        XCTAssertEqual(
            sourceProblems(XDialSource(id: "s", name: "静态", autoUpdateIntervalMinutes: 60)),
            ["自动更新需要订阅地址：请填写订阅地址，或把自动更新间隔留空"]
        )
        XCTAssertEqual(sourceProblems(XDialSource(id: "s", name: "坏", kind: "rss")).count, 1)

        func minutes(_ text: String) -> String {
            switch V.normalizedAutoUpdateMinutes(text) {
            case .success(let value):
                return value.map(String.init) ?? "nil"
            case .failure(let problem):
                return problem.message
            }
        }
        XCTAssertEqual(minutes(""), "nil")
        XCTAssertEqual(minutes(" 0 "), "nil")
        XCTAssertEqual(minutes("15"), "15")
        XCTAssertEqual(minutes("43200"), "43200")
        for text in ["14", "43201", "1.5", "-30", "abc", "30m"] {
            XCTAssertEqual(minutes(text), range, text)
        }
        // The lower bound is the scheduler's own floor.
        XCTAssertEqual(TimeInterval(V.autoUpdateMinimumMinutes * 60), AppStore.subscriptionAutoUpdateMinimumInterval)
    }

    func testScenarioRules() {
        let library = sampleLibrary()
        func problems(_ scenario: XDialScenario, isNew: Bool = false) -> [String] {
            V.scenarioProblems(scenario, in: library, isNew: isNew).map(\.message)
        }
        func rule(_ ruleSetID: String, _ lineID: String, enabled: Bool? = nil) -> XDialScenarioRule {
            XDialScenarioRule(ruleSetID: ruleSetID, lineID: lineID, enabled: enabled)
        }
        XCTAssertEqual(problems(XDialScenario(id: "s", name: "办公", rules: [rule("rs", "oc"), rule("remote", "g2")], finalLineID: "a"), isNew: true), [])
        XCTAssertEqual(problems(XDialScenario(id: "s", name: "直连", finalLineID: "")), [])
        XCTAssertEqual(problems(XDialScenario(id: "s", name: "阻断", finalLineID: "block")), [])
        XCTAssertEqual(
            problems(XDialScenario(id: "default", name: "", finalLineID: "gone"), isNew: true),
            ["场景 ID「default」已被场景「默认直连」占用，请换一个", "请填写场景名称", "兜底出口已不存在，请重新选择"]
        )
        XCTAssertEqual(
            problems(XDialScenario(id: "s", name: "停用", finalLineID: "b")),
            ["兜底出口「日本 B」已停用，请启用它或换一个出口"]
        )
        XCTAssertEqual(
            problems(XDialScenario(id: "s", name: "规则", rules: [rule("gone", "a"), rule("rs", "gone"), rule("rs", "b"), rule("rs", "b", enabled: false)], finalLineID: "direct")),
            [
                "第 1 条规则的规则集已不存在，请重新选择或删除这条规则",
                "第 2 条规则的出口已不存在，请重新选择",
                "第 3 条规则的出口「日本 B」已停用，请启用它、换一个出口或停用这条规则"
            ]
        )
        XCTAssertEqual(
            problems(XDialScenario(id: "s", name: "两个网关", rules: [rule("rs", "oc"), rule("remote", "oc2")], finalLineID: "direct")),
            ["一个场景最多使用 1 条 OpenConnect 线路（现在用到了 2 条）"]
        )
        // A second gateway behind a disabled rule does not count.
        XCTAssertEqual(
            problems(XDialScenario(id: "s", name: "一个网关", rules: [rule("rs", "oc"), rule("remote", "oc2", enabled: false)], finalLineID: "direct")),
            []
        )
        var withDeadGroup = library
        withDeadGroup.groups.append(XDialLineGroup(id: "dead", name: "空壳", members: ["b"]))
        XCTAssertEqual(
            V.scenarioProblems(XDialScenario(id: "s", name: "空壳", finalLineID: "dead"), in: withDeadGroup).map(\.message),
            ["线路组「空壳」没有可用的成员，请给它添加线路或换一个出口"]
        )

        // Round 3, item 3: what `core/model` refuses for a disabled line reached as a front proxy or
        // as a download exit, field by field instead of one library-wide error on save.
        var reach = library
        reach.lines.append(XDialLine(
            id: "hop", name: "中转", type: XDialConstants.lineTypeTrojan, server: "hop.example", serverPort: 443,
            credentialRef: "ch", extra: ["detour": .string("b")]
        ))
        reach.ruleSets.append(XDialRuleSet(
            id: "dl", name: "广告", kind: XDialConstants.ruleSetRemote, url: "https://rules.example/ad.srs", downloadDetour: "b"
        ))
        reach.groups.append(XDialLineGroup(id: "via", name: "经中转", members: ["hop", "b"]))
        XCTAssertEqual(
            V.scenarioProblems(XDialScenario(id: "s", name: "中转", rules: [rule("dl", "direct")], finalLineID: "via"), in: reach).map(\.message),
            [
                "第 1 条规则的规则集「广告」用来下载的出口「日本 B」已停用，请启用它或换一个下载出口",
            ]
        )
        // Reached in another order: through the group first, so the front proxy is what reports it.
        XCTAssertEqual(
            V.scenarioProblems(XDialScenario(id: "s", name: "中转", finalLineID: "via"), in: reach).map(\.message),
            ["线路「中转」的前置代理「日本 B」已停用，请启用它或去掉「中转」的前置代理"]
        )
        // A rule that is switched off reaches nothing.
        XCTAssertEqual(
            V.scenarioProblems(XDialScenario(id: "s", name: "关", rules: [rule("dl", "direct", enabled: false)], finalLineID: "a"), in: reach),
            []
        )
        // The same, in the editors of the line and of the rule set.
        XCTAssertEqual(
            V.lineProblems(reach.lines.first { $0.id == "hop" }!, credentials: ["ch": "pw"], in: reach).map(\.message),
            ["前置代理「日本 B」已停用，请启用它或去掉前置代理"]
        )
        var disabledHop = reach.lines.first { $0.id == "hop" }!
        disabledHop.enabled = false
        XCTAssertEqual(V.lineProblems(disabledHop, credentials: ["ch": "pw"], in: reach), [])
        XCTAssertEqual(
            V.ruleSetProblems(reach.ruleSets.first { $0.id == "dl" }!, in: reach).map(\.message),
            ["下载出口「日本 B」已停用，请启用它或换一个下载出口"]
        )
    }

    func testProblemValueAndCredentialOverlay() {
        let problems = V.lineProblems(
            XDialLine(id: "x", name: "", type: XDialConstants.lineTypeTrojan, server: "a.example", serverPort: 443),
            credentials: [:],
            in: .defaultLibrary()
        )
        XCTAssertEqual(problems.map(\.field), [.name, .secret])
        XCTAssertEqual(problems.firstMessage, "请填写线路名称")
        XCTAssertEqual(problems.summary, "请填写线路名称\n请填写 Trojan 密码")
        XCTAssertEqual(problems[0].localizedDescription, "请填写线路名称")
        XCTAssertEqual(Set(problems.map(\.id)).count, 2)
        XCTAssertEqual(
            V.problems(for: XDialLine(id: "x", name: "N", type: XDialConstants.lineTypeTrojan, server: "a.example", serverPort: 443), credentials: [:], in: .defaultLibrary()),
            [XDialEditorProblem(.secret, "请填写 Trojan 密码")]
        )

        // What an editor passes in: stored credentials overlaid with what was typed; empty deletes.
        XCTAssertEqual(
            V.effectiveCredentials(stored: ["keep": "1", "replace": "old", "drop": "x"], changes: ["replace": "new", " drop ": "", "add": "2"]),
            ["keep": "1", "replace": "new", "add": "2"]
        )

        XCTAssertEqual(XDialConstants.lineTypeDisplayName("socks"), "SOCKS5")
        XCTAssertEqual(XDialConstants.lineTypeDisplayName("snell"), "snell")
        XCTAssertEqual(XDialLineGroup(id: "g", name: "G", mode: XDialConstants.groupModeURLTest).modeDisplayName, "自动测速")
        XCTAssertEqual(XDialSource(id: "s", name: "S", kind: XDialConstants.sourceSubscription).kindDisplayName, "订阅（未填链接）")
        XCTAssertEqual(XDialSource(id: "s", name: "S", kind: XDialConstants.sourceSubscription, url: "https://a").kindDisplayName, "订阅链接")
        XCTAssertEqual(XDialRuleSet(id: "r", name: "R", kind: XDialConstants.ruleSetRemote).kindDisplayName, "远程")
    }

    // MARK: Imports pass

    /// Everything the real importer (Go, through Libbox) produces passes the editor rules: a line
    /// that was imported can always be opened and saved unchanged on any host.
    func testEverythingTheImporterProducesPassesTheEditorRules() throws {
        let bridge = LibboxCoreBridge()
        let vmessJSON = #"{"v":"2","ps":"VMess WS","add":"vm.example.com","port":"443","id":"\#(uuid)","aid":"0","net":"ws","path":"/ws","host":"vm.example.com","tls":"tls","sni":"vm.example.com"}"#
        let ssUserInfo = Data("aes-256-gcm:ss-password".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let uriList = [
            "ss://\(ssUserInfo)@ss.example.com:8388#SS",
            "vmess://\(Data(vmessJSON.utf8).base64EncodedString())",
            "vless://\(uuid)@vl.example.com:443?security=reality&sni=www.apple.com&pbk=\(realityKey)&sid=01ab&fp=chrome&flow=xtls-rprx-vision&type=grpc&serviceName=grpc#VLESS%20Reality",
            "vless://\(uuid)@vl2.example.com:443?security=tls&type=ws&path=%2Fws#VLESS%20WS",
            "trojan://tr-pass@tr.example.com:443?sni=tr.example.com#Trojan",
            "tuic://\(uuid):tuic-pass@tuic.example.com:8443?congestion_control=bbr&udp_relay_mode=native&alpn=h3#TUIC",
            "hysteria2://hy-pass@hy.example.com:443?sni=hy.example.com&obfs=salamander&obfs-password=obfs-pass#Hy2",
            "anytls://any-pass@any.example.com:443?sni=any.example.com#AnyTLS",
            "socks5://user:pass@socks.example.com:1080#SOCKS"
        ].joined(separator: "\n")

        let clash = """
        proxies:
          - {name: "SS", type: ss, server: ss.example.com, port: 8388, cipher: aes-256-gcm, password: "ss-password"}
          - {name: "Trojan", type: trojan, server: tr.example.com, port: 443, password: "tr-pass", sni: tr.example.com}
          - {name: "VMess", type: vmess, server: vm.example.com, port: 443, uuid: \(uuid), alterId: 0, cipher: auto, tls: true, network: ws, ws-opts: {path: /ws}}
          - {name: "VLESS", type: vless, server: vl.example.com, port: 443, uuid: \(uuid), tls: true, flow: xtls-rprx-vision, client-fingerprint: chrome, reality-opts: {public-key: \(realityKey), short-id: 01ab}}
          - {name: "Hy2", type: hysteria2, server: hy.example.com, port: 443, password: "hy-pass", obfs: salamander, obfs-password: "obfs-pass"}
          - {name: "Hy2 open", type: hysteria2, server: hy2.example.com, port: 443}
          - {name: "TUIC uuid only", type: tuic, server: tuic.example.com, port: 8443, uuid: \(uuid)}
          - {name: "TUIC", type: tuic, server: tuic2.example.com, port: 8443, uuid: \(uuid), password: "tuic-pass", congestion-controller: bbr, udp-relay-mode: native}
          - {name: "AnyTLS", type: anytls, server: any.example.com, port: 443, password: "any-pass"}
          - {name: "SOCKS", type: socks5, server: socks.example.com, port: 1080, username: user, password: "pass"}
          - {name: "HTTP", type: http, server: http.example.com, port: 8080}
          - {name: "WG", type: wireguard, server: wg.example.com, port: 51820, ip: 10.0.0.2, ipv6: "fd00::2", private-key: \(key32), public-key: \(key32), pre-shared-key: \(key32), reserved: [1, 2, 3]}
        proxy-groups:
          - {name: "手动", type: select, proxies: ["SS", "Trojan", "自动", DIRECT]}
          - {name: "自动", type: url-test, proxies: ["SS", "Trojan", "VMess"], url: "https://www.gstatic.com/generate_204", interval: 300, tolerance: 50}
        rules:
          - DOMAIN-SUFFIX,corp.example,DIRECT
          - IP-CIDR,10.0.0.0/8,DIRECT
          - MATCH,手动
        """

        for (label, content, minimumLines) in [("uri", uriList, 9), ("clash", clash, 12)] {
            let result = try bridge.importSubscriptionToLibrary(
                library: .defaultLibrary(),
                credentials: [:],
                content: Data(content.utf8),
                sourceName: "导入-\(label)",
                sourceURL: "",
                linesOnly: false
            )
            XCTAssertGreaterThanOrEqual(result.library.lines.count, minimumLines, "\(label): \(result.warnings)")
            for line in result.library.lines {
                XCTAssertEqual(
                    XDialEditorValidation.lineProblems(line, credentials: result.credentials, in: result.library).map(\.message),
                    [],
                    "\(label) 线路「\(line.name)」(\(line.type))"
                )
            }
            for group in result.library.groups {
                XCTAssertEqual(XDialEditorValidation.groupProblems(group, in: result.library).map(\.message), [], "\(label) 线路组「\(group.name)」")
            }
            for ruleSet in result.library.ruleSets {
                XCTAssertEqual(XDialEditorValidation.ruleSetProblems(ruleSet, in: result.library).map(\.message), [], "\(label) 规则集「\(ruleSet.name)」")
            }
            for scenario in result.library.scenarios {
                XCTAssertEqual(XDialEditorValidation.scenarioProblems(scenario, in: result.library).map(\.message), [], "\(label) 场景「\(scenario.name)」")
            }
            for source in result.library.sources {
                XCTAssertEqual(XDialEditorValidation.sourceProblems(source, in: result.library).map(\.message), [], "\(label) 来源「\(source.name)」")
            }
        }
    }

    /// Round 3, item 8: more shapes, Surge included. Every imported object either passes the editor
    /// rules or is a line the importer switched off and said why (a warning naming it). The shapes
    /// the compiler now completes itself (REALITY without a fingerprint, a test interval above 30
    /// minutes, bare WireGuard addresses, a TUIC node with only a UUID) must simply pass.
    func testMoreImportedShapesPassOrAreDisabledWithAReason() throws {
        let bridge = LibboxCoreBridge()
        let surge = """
        [General]
        loglevel = notify

        [Proxy]
        SS = ss, ss.example.com, 8388, encrypt-method=aes-256-gcm, password=ss-password
        SS obfs = ss, ss2.example.com, 8388, encrypt-method=chacha20-ietf-poly1305, password=ss-password, obfs=http, obfs-host=bing.com
        Trojan = trojan, tr.example.com, 443, password=tr-pass, sni=tr.example.com
        VMess = vmess, vm.example.com, 443, username=\(uuid), ws=true, ws-path=/ws, tls=true, sni=vm.example.com
        Hy2 = hysteria2, hy.example.com, 443, password=hy-pass, sni=hy.example.com
        TUIC = tuic, tuic.example.com, 8443, uuid=\(uuid), password=tuic-pass, alpn=h3
        TUIC uuid only = tuic, tuic2.example.com, 8443, uuid=\(uuid)
        SOCKS = socks5, socks.example.com, 1080, username=user, password=pass
        HTTP = http, http.example.com, 8080

        [Proxy Group]
        慢测 = url-test, SS, Trojan, VMess, url=http://www.gstatic.com/generate_204, interval=3600, tolerance=80
        手动 = select, SS, Trojan, 慢测, DIRECT

        [Rule]
        DOMAIN-SUFFIX,corp.example,DIRECT
        IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
        FINAL,手动
        """

        let clash = """
        proxies:
          - {name: "VLESS 无指纹", type: vless, server: vl.example.com, port: 443, uuid: \(uuid), tls: true, flow: xtls-rprx-vision, servername: www.apple.com, reality-opts: {public-key: \(realityKey), short-id: 01ab}}
          - {name: "SS obfs", type: ss, server: ss.example.com, port: 8388, cipher: aes-256-gcm, password: "ss-password", plugin: obfs, plugin-opts: {mode: http, host: bing.com}}
          - {name: "SS v2ray", type: ss, server: ss3.example.com, port: 443, cipher: aes-128-gcm, password: "ss-password", plugin: v2ray-plugin, plugin-opts: {mode: websocket, host: v2.example.com, path: /ws, tls: true}}
          - {name: "SS 大写", type: ss, server: ss4.example.com, port: 8388, cipher: AES-256-GCM, password: "ss-password"}
          - {name: "WG 多 Peer", type: wireguard, ip: 10.0.0.2, ipv6: "fd00::2", private-key: \(key32), peers: [{server: wg1.example.com, port: 51820, public-key: \(key32), allowed-ips: ["0.0.0.0/0"]}, {server: wg2.example.com, port: 51821, public-key: \(key32), pre-shared-key: \(key32), allowed-ips: ["10.1.0.1", "::/0"]}]}
          - {name: "TUIC 只有 UUID", type: tuic, server: tuic.example.com, port: 8443, uuid: \(uuid)}
          - {name: "Trojan", type: trojan, server: tr.example.com, port: 443, password: "tr-pass"}
        proxy-groups:
          - {name: "慢测", type: url-test, proxies: ["VLESS 无指纹", "SS obfs", "Trojan"], url: "https://www.gstatic.com/generate_204", interval: 3600, tolerance: 80}
          - {name: "手动", type: select, proxies: ["慢测", "SS v2ray", "WG 多 Peer", "TUIC 只有 UUID", DIRECT]}
        rules:
          - DOMAIN-SUFFIX,corp.example,DIRECT
          - MATCH,手动
        """

        let mustPass: [String: Set<String>] = [
            "surge": ["SS", "Trojan", "VMess", "Hy2", "TUIC", "TUIC uuid only", "SOCKS", "HTTP"],
            "clash": ["VLESS 无指纹", "SS 大写", "WG 多 Peer", "TUIC 只有 UUID", "Trojan"],
        ]
        for (label, content, minimumLines) in [("surge", surge, 8), ("clash", clash, 6)] {
            let result = try bridge.importSubscriptionToLibrary(
                library: .defaultLibrary(),
                credentials: [:],
                content: Data(content.utf8),
                sourceName: "导入-\(label)",
                sourceURL: "",
                linesOnly: false
            )
            let library = result.library
            XCTAssertGreaterThanOrEqual(library.lines.count, minimumLines, "\(label): \(result.warnings)")
            let warnings = result.warnings + library.sources.flatMap { $0.importWarnings ?? [] }
            for line in library.lines {
                let problems = XDialEditorValidation.lineProblems(line, credentials: result.credentials, in: library).map(\.message)
                if problems.isEmpty {
                    if mustPass[label]?.contains(line.name) == true {
                        XCTAssertTrue(line.isEnabled, "\(label) 线路「\(line.name)」应当启用：\(warnings)")
                    }
                    continue
                }
                XCTAssertFalse(line.isEnabled, "\(label) 线路「\(line.name)」(\(line.type)) 没过共享校验却仍启用：\(problems)")
                XCTAssertTrue(
                    warnings.contains { $0.contains("「\(line.name)」") },
                    "\(label) 线路「\(line.name)」被停用但没有说明原因：\(warnings)"
                )
                XCTAssertFalse(mustPass[label]?.contains(line.name) == true, "\(label) 线路「\(line.name)」应当通过：\(problems)")
            }
            for name in mustPass[label] ?? [] {
                XCTAssertTrue(library.lines.contains { $0.name == name }, "\(label) 缺少线路「\(name)」：\(warnings)")
            }
            for group in library.groups {
                XCTAssertEqual(XDialEditorValidation.groupProblems(group, in: library).map(\.message), [], "\(label) 线路组「\(group.name)」")
            }
            let slow = try XCTUnwrap(library.groups.first { $0.name == "慢测" }, "\(label): \(library.groups.map(\.name))")
            XCTAssertEqual(slow.mode, XDialConstants.groupModeURLTest)
            for ruleSet in library.ruleSets {
                XCTAssertEqual(XDialEditorValidation.ruleSetProblems(ruleSet, in: library).map(\.message), [], "\(label) 规则集「\(ruleSet.name)」")
            }
            for scenario in library.scenarios {
                XCTAssertEqual(XDialEditorValidation.scenarioProblems(scenario, in: library).map(\.message), [], "\(label) 场景「\(scenario.name)」")
            }
            for source in library.sources {
                XCTAssertEqual(XDialEditorValidation.sourceProblems(source, in: library).map(\.message), [], "\(label) 来源「\(source.name)」")
            }
        }
    }
}
