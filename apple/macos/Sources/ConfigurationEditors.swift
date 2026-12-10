import SwiftUI

// MARK: - Subscription Import Sheet

struct SubscriptionImportSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var mode: ImportMode = .url
    @State private var sourceName = ""
    @State private var urlString = ""
    @State private var rawContent = ""
    @State private var linesOnly = false
    @State private var errorMessage: String?

    enum ImportMode: String, CaseIterable, Identifiable {
        case url = "订阅链接"
        case text = "粘贴文本"

        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("导入方式", selection: $mode) {
                    ForEach(ImportMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                LabeledContent("来源名称") {
                    TextField("", text: $sourceName, prompt: Text("例如 公司节点 / 机场 A"))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .textFieldStyle(.roundedBorder)
                }

                if mode == .url {
                    LabeledContent("订阅 URL") {
                        TextField("", text: $urlString, prompt: Text("https://..."))
                            .labelsHidden()
                            .multilineTextAlignment(.leading)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("粘贴 Clash YAML、Surge 配置或 URI / Base64 节点列表")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $rawContent)
                            .font(.system(.callout, design: .monospaced))
                            .frame(minHeight: 160)
                    }
                }

                Toggle("仅导入线路（不自动生成分组与规则集）", isOn: $linesOnly)

                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(XDialTheme.failed)
                        .font(.callout)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .navigationTitle("导入订阅")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.isBusy ? "导入中..." : "导入") {
                        Task { await performImport() }
                    }
                    .disabled(store.isBusy || !canSubmit)
                }
            }
        }
        .frame(width: 520, height: mode == .url ? 340 : 470)
        .xdialOpaqueSheetSurface()
    }

    private var canSubmit: Bool {
        let hasName = !sourceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if mode == .url {
            return hasName && !urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return hasName && !rawContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func performImport() async {
        errorMessage = nil
        let cleanName = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if mode == .url {
                let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await store.importSubscription(fromURL: cleanURL, name: cleanName, linesOnly: linesOnly)
            } else {
                let data = Data(rawContent.utf8)
                _ = try store.importSubscription(content: data, sourceName: cleanName, sourceURL: "", linesOnly: linesOnly)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Line Editor Sheet

struct LineEditorSheet: View {
    @Bindable var store: AppStore
    let existingLine: XDialLine?
    @Environment(\.dismiss) private var dismiss

    @State private var id: String
    @State private var name: String
    @State private var type: String
    @State private var enabled: Bool
    @State private var server: String
    @State private var serverPortText: String
    @State private var username: String
    @State private var secretInput: String
    @State private var uuid: String
    @State private var method: String
    @State private var flow: String

    // TLS & Transport
    @State private var tlsEnabled: Bool
    @State private var tlsServerName: String
    @State private var tlsInsecure: Bool
    @State private var utlsFingerprint: String
    @State private var transportType: String
    @State private var transportPath: String
    @State private var transportServiceName: String

    // OpenConnect
    @State private var ocFlavor: String
    @State private var ocAuthGroup: String
    @State private var ocTokenMode: String
    @State private var ocNoUDP: Bool
    @State private var ocDomainsText: String
    @State private var totpSecretInput: String
    @State private var ocCookieInput: String

    // Tailscale
    @State private var tsControlURL: String
    @State private var tsHostname: String
    @State private var tsAcceptRoutes: Bool
    @State private var tsExitNode: String
    @State private var tsExitNodeAllowLAN: Bool
    @State private var tsEphemeral: Bool
    @State private var tsDomainsText: String

    // WireGuard
    @State private var wgLocalAddressText: String
    @State private var wgPrivateKeyInput: String
    @State private var wgPeerServer: String
    @State private var wgPeerPortText: String
    @State private var wgPeerPublicKey: String

    @State private var errorMessage: String?

    private static let supportedLineTypes: [(id: String, title: String)] = [
        (XDialConstants.lineTypeShadowsocks, "Shadowsocks"),
        (XDialConstants.lineTypeTrojan, "Trojan"),
        (XDialConstants.lineTypeVMess, "VMess"),
        (XDialConstants.lineTypeVLESS, "VLESS"),
        (XDialConstants.lineTypeHysteria2, "Hysteria2"),
        (XDialConstants.lineTypeTUIC, "TUIC"),
        (XDialConstants.lineTypeAnyTLS, "AnyTLS"),
        (XDialConstants.lineTypeSOCKS, "SOCKS5"),
        (XDialConstants.lineTypeHTTP, "HTTP"),
        (XDialConstants.lineTypeSSH, "SSH"),
        (XDialConstants.lineTypeOpenConnect, "OpenConnect / AnyConnect"),
        (XDialConstants.lineTypeTailscale, "Tailscale"),
        (XDialConstants.lineTypeWireGuard, "WireGuard")
    ]

    init(store: AppStore, existingLine: XDialLine?) {
        self.store = store
        self.existingLine = existingLine
        let line = existingLine

        let lineType = line?.type ?? XDialConstants.lineTypeVLESS
        let isUUIDAuthType = lineType == XDialConstants.lineTypeVMess
            || lineType == XDialConstants.lineTypeVLESS
            || lineType == XDialConstants.lineTypeTUIC
        let resolvedUUID: String
        if isUUIDAuthType, (line?.uuid ?? "").isEmpty {
            resolvedUUID = line?.credentialRef.flatMap { store.credentials[$0] } ?? ""
        } else {
            resolvedUUID = line?.uuid ?? ""
        }
        let isPureUUIDType = lineType == XDialConstants.lineTypeVMess || lineType == XDialConstants.lineTypeVLESS

        let initialSecret: String
        if isPureUUIDType {
            initialSecret = ""
        } else if lineType == XDialConstants.lineTypeTailscale {
            initialSecret = line?.tailscale?.authKeyRef.flatMap { store.credentials[$0] } ?? ""
        } else {
            initialSecret = line?.credentialRef.flatMap { store.credentials[$0] } ?? ""
        }

        _id = State(initialValue: line?.id ?? "line-\(UUID().uuidString.prefix(6).lowercased())")
        _name = State(initialValue: line?.name ?? "")
        _type = State(initialValue: lineType)
        _enabled = State(initialValue: line?.enabled ?? true)
        _server = State(initialValue: line?.server ?? "")
        _serverPortText = State(initialValue: line?.serverPort.map(String.init) ?? "443")
        _username = State(initialValue: line?.username ?? "")
        _secretInput = State(initialValue: initialSecret)
        _uuid = State(initialValue: resolvedUUID)
        _method = State(initialValue: line?.method ?? "aes-256-gcm")
        _flow = State(initialValue: line?.flow ?? "")

        let defaultTLS: Bool
        if let line {
            defaultTLS = line.tls?.enabled ?? (line.tls != nil)
        } else {
            defaultTLS = Self.defaultTLSEnabled(for: lineType)
        }
        _tlsEnabled = State(initialValue: defaultTLS)
        _tlsServerName = State(initialValue: line?.tls?.serverName ?? "")
        _tlsInsecure = State(initialValue: line?.tls?.insecure ?? false)
        _utlsFingerprint = State(initialValue: line?.tls?.utlsFingerprint ?? "")
        _transportType = State(initialValue: line?.transport?.type ?? "")
        _transportPath = State(initialValue: line?.transport?.path ?? "")
        _transportServiceName = State(initialValue: line?.transport?.serviceName ?? "")

        _ocFlavor = State(initialValue: line?.openconnect?.flavor ?? "anyconnect")
        _ocAuthGroup = State(initialValue: line?.openconnect?.authGroup ?? "")
        _ocTokenMode = State(initialValue: line?.openconnect?.tokenMode ?? "")
        _ocNoUDP = State(initialValue: line?.openconnect?.noUDP ?? false)
        _ocDomainsText = State(initialValue: (line?.openconnect?.domains ?? []).joined(separator: ", "))
        _totpSecretInput = State(initialValue: line?.openconnect?.totpCredentialRef.flatMap { store.credentials[$0] } ?? "")
        _ocCookieInput = State(initialValue: line?.openconnect?.cookieRef.flatMap { store.credentials[$0] } ?? "")

        _tsControlURL = State(initialValue: line?.tailscale?.controlURL ?? "")
        _tsHostname = State(initialValue: line?.tailscale?.hostname ?? "")
        _tsAcceptRoutes = State(initialValue: line?.tailscale?.acceptRoutes ?? true)
        _tsExitNode = State(initialValue: line?.tailscale?.exitNode ?? "")
        _tsExitNodeAllowLAN = State(initialValue: line?.tailscale?.exitNodeAllowLAN ?? true)
        _tsEphemeral = State(initialValue: line?.tailscale?.ephemeral ?? false)
        _tsDomainsText = State(initialValue: (line?.tailscale?.domains ?? []).joined(separator: ", "))

        _wgLocalAddressText = State(initialValue: (line?.wireguard?.localAddress ?? ["10.0.0.2/32"]).joined(separator: ", "))
        _wgPrivateKeyInput = State(initialValue: line?.wireguard.flatMap { store.credentials[$0.privateKeyRef] } ?? "")
        let firstPeer = line?.wireguard?.peers.first
        _wgPeerServer = State(initialValue: firstPeer?.server ?? "")
        _wgPeerPortText = State(initialValue: firstPeer.map { String($0.serverPort) } ?? "51820")
        _wgPeerPublicKey = State(initialValue: firstPeer?.publicKey ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("线路 ID", text: $id)
                        .disabled(existingLine != nil)
                    TextField("显示名称", text: $name)
                    Picker("协议类型", selection: $type) {
                        ForEach(Self.supportedLineTypes, id: \.id) { item in
                            Text(item.title).tag(item.id)
                        }
                    }
                    .onChange(of: type) { _, nextType in
                        if existingLine == nil {
                            tlsEnabled = Self.defaultTLSEnabled(for: nextType)
                        }
                    }
                    Toggle("启用该线路", isOn: $enabled)
                }

                if type == XDialConstants.lineTypeOpenConnect {
                    openConnectSection
                } else if type == XDialConstants.lineTypeTailscale {
                    tailscaleSection
                } else if type == XDialConstants.lineTypeWireGuard {
                    wireGuardSection
                } else {
                    proxySection
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .navigationTitle(existingLine == nil ? "新建线路" : "编辑线路")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: 560, height: 540)
        .xdialOpaqueSheetSurface()
    }

    @ViewBuilder
    private var proxySection: some View {
        Section("服务器与凭据") {
            TextField("服务器地址", text: $server)
            TextField("端口", text: $serverPortText)
            if type == XDialConstants.lineTypeVMess || type == XDialConstants.lineTypeVLESS || type == XDialConstants.lineTypeTUIC {
                TextField("UUID", text: $uuid)
            }
            if type == XDialConstants.lineTypeVLESS {
                TextField("Flow（可选，如 xtls-rprx-vision）", text: $flow)
            }
            if type == XDialConstants.lineTypeShadowsocks {
                TextField("加密方式 (method)", text: $method)
            }
            if type == XDialConstants.lineTypeSOCKS || type == XDialConstants.lineTypeHTTP || type == XDialConstants.lineTypeSSH {
                TextField("用户名（可选）", text: $username)
            }
            if type != XDialConstants.lineTypeVMess && type != XDialConstants.lineTypeVLESS {
                SecureField("密码 / 密钥（存于钥匙串）", text: $secretInput)
            }
        }

        Section("TLS 与传输层") {
            Toggle("启用 TLS", isOn: $tlsEnabled)
            if tlsEnabled {
                TextField("SNI (server_name)", text: $tlsServerName)
                TextField("uTLS 指纹（可选，如 chrome）", text: $utlsFingerprint)
                Toggle("跳过证书校验 (insecure)", isOn: $tlsInsecure)
            }
            Picker("传输协议", selection: $transportType) {
                Text("直连 TCP").tag("")
                Text("WebSocket (ws)").tag("ws")
                Text("gRPC (grpc)").tag("grpc")
                Text("HTTP/2 (http)").tag("http")
                Text("HTTPUpgrade").tag("httpupgrade")
                Text("QUIC").tag("quic")
            }
            if transportType == "ws" || transportType == "http" || transportType == "httpupgrade" {
                TextField("路径 (path)", text: $transportPath)
            } else if transportType == "grpc" {
                TextField("Service Name", text: $transportServiceName)
            }
        }
    }

    @ViewBuilder
    private var openConnectSection: some View {
        Section("OpenConnect / AnyConnect") {
            TextField("网关地址 (server)", text: $server)
            TextField("端口（默认 443）", text: $serverPortText)
            TextField("用户名（可选）", text: $username)
            SecureField("密码（可选，存于钥匙串）", text: $secretInput)
            SecureField("TOTP 密钥（可选，存于钥匙串）", text: $totpSecretInput)
            SecureField("Cookie（SSO 可选）", text: $ocCookieInput)
            TextField("Flavor（默认 anyconnect）", text: $ocFlavor)
            TextField("认证组 (auth_group)", text: $ocAuthGroup)
            TextField("Token 模式（totp / oidc 等）", text: $ocTokenMode)
            Toggle("禁用 UDP (no_udp)", isOn: $ocNoUDP)
            TextField("内网域名后缀（逗号分隔）", text: $ocDomainsText)
        }
    }

    @ViewBuilder
    private var tailscaleSection: some View {
        Section("Tailscale 端点") {
            TextField("设备主机名（可选）", text: $tsHostname)
            TextField("Control URL（留空使用官方）", text: $tsControlURL)
            SecureField("Auth Key（留空则走浏览器扫码登录）", text: $secretInput)
            TextField("Exit Node（可选）", text: $tsExitNode)
            Toggle("接受子网路由 (accept_routes)", isOn: $tsAcceptRoutes)
            Toggle("Exit Node 允许访问局域网", isOn: $tsExitNodeAllowLAN)
            Toggle("临时节点 (ephemeral)", isOn: $tsEphemeral)
            TextField("附加内网后缀（逗号分隔）", text: $tsDomainsText)
        }
    }

    @ViewBuilder
    private var wireGuardSection: some View {
        Section("WireGuard 端点") {
            TextField("本机地址 CIDR（逗号分隔）", text: $wgLocalAddressText)
            SecureField("私钥（存于钥匙串）", text: $wgPrivateKeyInput)
            TextField("Peer 服务器地址", text: $wgPeerServer)
            TextField("Peer 端口", text: $wgPeerPortText)
            TextField("Peer 公钥", text: $wgPeerPublicKey)
        }
    }

    private static func defaultTLSEnabled(for lineType: String) -> Bool {
        switch lineType {
        case XDialConstants.lineTypeVLESS,
             XDialConstants.lineTypeTrojan,
             XDialConstants.lineTypeHysteria2,
             XDialConstants.lineTypeTUIC,
             XDialConstants.lineTypeAnyTLS:
            return true
        default:
            return false
        }
    }

    private func save() {
        errorMessage = nil
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPortText = serverPortText.trimmingCharacters(in: .whitespacesAndNewlines)

        let resolvedServerPort: UInt16?
        if type == XDialConstants.lineTypeTailscale || type == XDialConstants.lineTypeWireGuard {
            resolvedServerPort = nil
        } else if type == XDialConstants.lineTypeOpenConnect {
            if cleanPortText.isEmpty {
                resolvedServerPort = nil
            } else if let parsed = UInt16(cleanPortText), parsed >= 1 {
                resolvedServerPort = parsed
            } else {
                errorMessage = "端口无效：请输入 1–65535 之间的整数"
                return
            }
        } else {
            guard let parsed = UInt16(cleanPortText), parsed >= 1 else {
                errorMessage = "端口无效：请输入 1–65535 之间的整数"
                return
            }
            resolvedServerPort = parsed
        }

        let cleanUUID = uuid.trimmingCharacters(in: .whitespacesAndNewlines)

        var line = existingLine ?? XDialLine(id: cleanID, name: cleanName, type: type)
        line.id = cleanID
        line.name = cleanName
        line.type = type
        line.enabled = enabled
        if type == XDialConstants.lineTypeTailscale || type == XDialConstants.lineTypeWireGuard {
            line.server = nil
            line.serverPort = nil
        } else {
            line.server = cleanServer.isEmpty ? nil : cleanServer
            line.serverPort = resolvedServerPort
        }
        line.username = (type == XDialConstants.lineTypeSOCKS
            || type == XDialConstants.lineTypeHTTP
            || type == XDialConstants.lineTypeSSH
            || type == XDialConstants.lineTypeOpenConnect)
            ? username.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            : nil
        line.uuid = (type == XDialConstants.lineTypeVMess
            || type == XDialConstants.lineTypeVLESS
            || type == XDialConstants.lineTypeTUIC)
            ? cleanUUID.nilIfEmpty
            : nil
        line.method = type == XDialConstants.lineTypeShadowsocks ? method.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil
        line.flow = type == XDialConstants.lineTypeVLESS ? flow.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil
        if type != XDialConstants.lineTypeHysteria2 {
            line.obfsPasswordRef = nil
        }

        if line.isEndpoint {
            line.tls = nil
            line.transport = nil
        } else {
            if tlsEnabled {
                var tls = existingLine?.tls ?? XDialTLSOptions(enabled: true)
                tls.enabled = true
                tls.serverName = tlsServerName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                tls.insecure = tlsInsecure ? true : nil
                tls.utlsFingerprint = utlsFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                line.tls = tls
            } else {
                line.tls = nil
            }

            if transportType.isEmpty {
                line.transport = nil
            } else {
                var tr = (existingLine?.transport?.type == transportType ? existingLine?.transport : nil)
                    ?? XDialTransportOptions(type: transportType)
                tr.type = transportType
                if transportType == "ws" || transportType == "http" || transportType == "httpupgrade" {
                    tr.path = transportPath.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    tr.serviceName = nil
                } else if transportType == "grpc" {
                    tr.serviceName = transportServiceName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    tr.path = nil
                } else {
                    tr.path = nil
                    tr.serviceName = nil
                }
                line.transport = tr
            }
        }

        var extraSecretForKeychain: String? = secretInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        var extraTOTP: String?
        var extraOCCookie: String?
        var postSaveCredential: (ref: String, secret: String)?

        if type == XDialConstants.lineTypeVMess
            || type == XDialConstants.lineTypeVLESS
            || type == XDialConstants.lineTypeTailscale
            || type == XDialConstants.lineTypeWireGuard {
            if type == XDialConstants.lineTypeVMess || type == XDialConstants.lineTypeVLESS {
                extraSecretForKeychain = nil
            }
            line.credentialRef = nil
        } else if extraSecretForKeychain == nil {
            line.credentialRef = nil
        }

        if type == XDialConstants.lineTypeOpenConnect {
            var oc = existingLine?.openconnect ?? XDialOpenConnectOptions()
            oc.flavor = ocFlavor.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "anyconnect"
            oc.authGroup = ocAuthGroup.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            oc.noUDP = ocNoUDP ? true : nil
            oc.tokenMode = ocTokenMode.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            oc.domains = parseCommaList(ocDomainsText)
            extraTOTP = totpSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if extraTOTP == nil {
                oc.totpCredentialRef = nil
            }
            extraOCCookie = ocCookieInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if extraOCCookie == nil {
                oc.cookieRef = nil
            }
            line.openconnect = oc
        } else {
            line.openconnect = nil
        }

        if type == XDialConstants.lineTypeTailscale {
            var ts = existingLine?.tailscale ?? XDialTailscaleOptions()
            var authKeyRef: String?
            if let authSecret = extraSecretForKeychain {
                let targetRef = ts.authKeyRef ?? "line:\(cleanID):ts-auth"
                authKeyRef = targetRef
                postSaveCredential = (targetRef, authSecret)
                extraSecretForKeychain = nil
            } else {
                authKeyRef = nil
            }
            ts.controlURL = tsControlURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ts.hostname = tsHostname.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ts.acceptRoutes = tsAcceptRoutes
            ts.exitNode = tsExitNode.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ts.exitNodeAllowLAN = tsExitNodeAllowLAN
            ts.authKeyRef = authKeyRef
            ts.ephemeral = tsEphemeral
            ts.domains = parseCommaList(tsDomainsText)
            line.tailscale = ts
        } else {
            line.tailscale = nil
        }

        if type == XDialConstants.lineTypeWireGuard {
            let cleanPeerPortText = wgPeerPortText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let peerPort = UInt16(cleanPeerPortText), peerPort >= 1 else {
                errorMessage = "WireGuard Peer 端口无效：请输入 1–65535 之间的整数"
                return
            }
            let privRef = existingLine?.wireguard?.privateKeyRef ?? "line:\(cleanID):wg-priv"
            if let priv = wgPrivateKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                postSaveCredential = (privRef, priv)
            } else if existingLine?.wireguard == nil {
                errorMessage = "WireGuard 私钥不能为空"
                return
            }
            let existingPeer = existingLine?.wireguard?.peers.first
            var peer = existingPeer ?? XDialWireGuardPeer(
                server: "",
                serverPort: peerPort,
                publicKey: "",
                allowedIPs: ["0.0.0.0/0", "::/0"]
            )
            peer.server = wgPeerServer.trimmingCharacters(in: .whitespacesAndNewlines)
            peer.serverPort = peerPort
            peer.publicKey = wgPeerPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if peer.allowedIPs == nil || peer.allowedIPs?.isEmpty == true {
                peer.allowedIPs = ["0.0.0.0/0", "::/0"]
            }
            var peers = existingLine?.wireguard?.peers ?? []
            if peers.isEmpty {
                peers = [peer]
            } else {
                peers[0] = peer
            }
            line.wireguard = XDialWireGuardOptions(
                localAddress: parseCommaList(wgLocalAddressText) ?? ["10.0.0.2/32"],
                privateKeyRef: privRef,
                mtu: existingLine?.wireguard?.mtu,
                peers: peers
            )
            extraSecretForKeychain = nil
        } else {
            line.wireguard = nil
        }

        let previousRefs = existingLine?.credentialRefs ?? []

        do {
            try store.upsertLine(
                line,
                secret: extraSecretForKeychain,
                totpSecret: extraTOTP,
                openConnectCookie: extraOCCookie
            )
            if let postSaveCredential {
                try store.setCredential(postSaveCredential.secret, forRef: postSaveCredential.ref)
            }
            for oldRef in previousRefs where !isCredentialRefInUse(oldRef) {
                try store.setCredential(nil, forRef: oldRef)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func isCredentialRefInUse(_ ref: String) -> Bool {
        store.library.lines.contains { $0.credentialRefs.contains(ref) }
    }
}

// MARK: - Group Editor Sheet

struct GroupEditorSheet: View {
    @Bindable var store: AppStore
    let existingGroup: XDialLineGroup?
    @Environment(\.dismiss) private var dismiss

    @State private var id: String
    @State private var name: String
    @State private var mode: String
    @State private var selectedMembers: Set<String>
    @State private var followSourceID: String
    @State private var defaultSelected: String
    @State private var memberSearchText = ""
    @State private var testURL: String
    @State private var interval: String
    @State private var toleranceText: String
    @State private var errorMessage: String?

    init(store: AppStore, existingGroup: XDialLineGroup?) {
        self.store = store
        self.existingGroup = existingGroup
        _id = State(initialValue: existingGroup?.id ?? "grp-\(UUID().uuidString.prefix(6).lowercased())")
        _name = State(initialValue: existingGroup?.name ?? "")
        _mode = State(initialValue: existingGroup?.mode ?? XDialConstants.groupModeSelector)
        _selectedMembers = State(initialValue: Set(existingGroup?.members ?? []))
        _followSourceID = State(initialValue: existingGroup?.followSourceID ?? "")
        _defaultSelected = State(initialValue: existingGroup?.selected ?? "")
        _testURL = State(initialValue: existingGroup?.testURL ?? "https://www.gstatic.com/generate_204")
        _interval = State(initialValue: existingGroup?.interval ?? "5m")
        _toleranceText = State(initialValue: existingGroup?.toleranceMS.map(String.init) ?? "50")
    }

    private var orderedSelectedMembers: [String] {
        ([XDialConstants.lineDirect] + store.library.lines.map(\.id))
            .filter { selectedMembers.contains($0) }
    }

    private var candidateMemberIDs: [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for memberID in orderedSelectedMembers {
            if mode == XDialConstants.groupModeURLTest && memberID == XDialConstants.lineDirect {
                continue
            }
            if seen.insert(memberID).inserted {
                out.append(memberID)
            }
        }
        if !followSourceID.isEmpty {
            for line in store.library.lines where line.sourceID == followSourceID && line.isEnabled {
                if mode == XDialConstants.groupModeURLTest &&
                    (line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale) {
                    continue
                }
                if seen.insert(line.id).inserted {
                    out.append(line.id)
                }
            }
        }
        return out
    }

    private var filteredMemberLines: [XDialLine] {
        let query = memberSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.library.lines.filter { line in
            if mode == XDialConstants.groupModeURLTest &&
                (line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale) {
                return false
            }
            if selectedMembers.contains(line.id) || query.isEmpty {
                return true
            }
            return line.name.localizedCaseInsensitiveContains(query)
                || line.type.localizedCaseInsensitiveContains(query)
                || (line.server ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("线路组信息") {
                    TextField("组 ID", text: $id)
                        .disabled(existingGroup != nil)
                    TextField("名称", text: $name)
                    Picker("模式", selection: $mode) {
                        Text("手动选择 (selector)").tag(XDialConstants.groupModeSelector)
                        Text("自动选优 (urltest)").tag(XDialConstants.groupModeURLTest)
                    }
                    Picker("自动收录来源", selection: $followSourceID) {
                        Text("不自动收录").tag("")
                        ForEach(store.library.sources) { source in
                            Text(source.name).tag(source.id)
                        }
                    }
                    if mode == XDialConstants.groupModeSelector {
                        Picker("默认选中项", selection: $defaultSelected) {
                            Text("自动 / 第一个成员").tag("")
                            ForEach(candidateMemberIDs, id: \.self) { memberID in
                                Text(store.library.displayName(forTargetID: memberID)).tag(memberID)
                            }
                        }
                    }
                }

                if mode == XDialConstants.groupModeURLTest {
                    Section("测速参数") {
                        TextField("Test URL", text: $testURL)
                        TextField("间隔（例如 5m）", text: $interval)
                        TextField("容差 (ms)", text: $toleranceText)
                    }
                }

                Section("固定成员") {
                    TextField("搜索线路（名称、协议、服务器）", text: $memberSearchText)
                    if mode == XDialConstants.groupModeSelector {
                        memberToggleRow(id: XDialConstants.lineDirect, title: "直连 (direct)")
                    }
                    ForEach(filteredMemberLines) { line in
                        memberToggleRow(id: line.id, title: "\(line.name) (\(line.type))")
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .navigationTitle(existingGroup == nil ? "新建线路组" : "编辑线路组")
            .onChange(of: mode) { _, _ in
                reconcileDefaultSelected()
            }
            .onChange(of: selectedMembers) { _, _ in
                reconcileDefaultSelected()
            }
            .onChange(of: followSourceID) { _, _ in
                reconcileDefaultSelected()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: 520, height: 540)
        .xdialOpaqueSheetSurface()
    }

    private func reconcileDefaultSelected() {
        if mode == XDialConstants.groupModeURLTest {
            selectedMembers.remove(XDialConstants.lineDirect)
            for line in store.library.lines where
                line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale {
                selectedMembers.remove(line.id)
            }
            defaultSelected = ""
            return
        }
        if !defaultSelected.isEmpty && !candidateMemberIDs.contains(defaultSelected) {
            defaultSelected = ""
        }
    }

    private func memberToggleRow(id: String, title: String) -> some View {
        Toggle(title, isOn: Binding(
            get: { selectedMembers.contains(id) },
            set: { isOn in
                if isOn { selectedMembers.insert(id) } else { selectedMembers.remove(id) }
            }
        ))
    }

    private func save() {
        errorMessage = nil
        reconcileDefaultSelected()
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lineByID = Dictionary(uniqueKeysWithValues: store.library.lines.map { ($0.id, $0) })
        let orderedMembers = orderedSelectedMembers.filter { memberID in
            if mode == XDialConstants.groupModeURLTest {
                if memberID == XDialConstants.lineDirect { return false }
                if let line = lineByID[memberID],
                   line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale {
                    return false
                }
            }
            return true
        }

        let parsedTolerance: UInt16?
        if mode == XDialConstants.groupModeURLTest {
            let trimmedTolerance = toleranceText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTolerance.isEmpty {
                parsedTolerance = nil
            } else if let tol = UInt16(trimmedTolerance), tol > 0 {
                parsedTolerance = tol
            } else {
                errorMessage = "容差 (ms) 必须为 1–65535 之间的正整数"
                return
            }
        } else {
            parsedTolerance = nil
        }

        let group = XDialLineGroup(
            id: cleanID,
            name: cleanName,
            mode: mode,
            members: orderedMembers.isEmpty ? nil : orderedMembers,
            followSourceID: followSourceID.nilIfEmpty,
            selected: mode == XDialConstants.groupModeSelector ? defaultSelected.nilIfEmpty : nil,
            testURL: mode == XDialConstants.groupModeURLTest ? testURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            interval: mode == XDialConstants.groupModeURLTest ? interval.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            toleranceMS: parsedTolerance
        )
        do {
            try store.upsertGroup(group)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - RuleSet Editor Sheet

struct RuleSetEditorSheet: View {
    @Bindable var store: AppStore
    let existingRuleSet: XDialRuleSet?
    @Environment(\.dismiss) private var dismiss

    @State private var id: String
    @State private var name: String
    @State private var kind: String
    @State private var domainsText: String
    @State private var suffixesText: String
    @State private var keywordsText: String
    @State private var regexesText: String
    @State private var ipCIDRsText: String
    @State private var portsText: String
    @State private var portRangesText: String
    @State private var remoteURL: String
    @State private var remoteFormat: String
    @State private var downloadDetour: String
    @State private var updateInterval: String
    @State private var errorMessage: String?

    init(store: AppStore, existingRuleSet: XDialRuleSet?) {
        self.store = store
        self.existingRuleSet = existingRuleSet
        _id = State(initialValue: existingRuleSet?.id ?? "rs-\(UUID().uuidString.prefix(6).lowercased())")
        _name = State(initialValue: existingRuleSet?.name ?? "")
        _kind = State(initialValue: existingRuleSet?.kind ?? XDialConstants.ruleSetInline)
        _domainsText = State(initialValue: (existingRuleSet?.domains ?? []).joined(separator: "\n"))
        _suffixesText = State(initialValue: (existingRuleSet?.domainSuffixes ?? []).joined(separator: "\n"))
        _keywordsText = State(initialValue: (existingRuleSet?.domainKeywords ?? []).joined(separator: "\n"))
        _regexesText = State(initialValue: (existingRuleSet?.domainRegexes ?? []).joined(separator: "\n"))
        _ipCIDRsText = State(initialValue: (existingRuleSet?.ipCIDRs ?? []).joined(separator: "\n"))
        _portsText = State(initialValue: (existingRuleSet?.ports ?? []).map(String.init).joined(separator: ", "))
        _portRangesText = State(initialValue: (existingRuleSet?.portRanges ?? []).joined(separator: ", "))
        _remoteURL = State(initialValue: existingRuleSet?.url ?? "")
        _remoteFormat = State(initialValue: existingRuleSet?.format ?? "binary")
        _downloadDetour = State(initialValue: existingRuleSet?.downloadDetour ?? "")
        _updateInterval = State(initialValue: existingRuleSet?.updateInterval ?? "1d")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("规则集基本信息") {
                    TextField("规则集 ID", text: $id)
                        .disabled(existingRuleSet != nil)
                    TextField("名称", text: $name)
                    Picker("类型", selection: $kind) {
                        Text("内联规则 (inline)").tag(XDialConstants.ruleSetInline)
                        Text("远程规则集 (remote)").tag(XDialConstants.ruleSetRemote)
                    }
                    .pickerStyle(.segmented)
                }

                if kind == XDialConstants.ruleSetInline {
                    Section("匹配条件（每行或逗号分隔）") {
                        multilineField("精确域名 (domains)", text: $domainsText)
                        multilineField("域名后缀 (domain_suffixes)", text: $suffixesText)
                        multilineField("域名关键词 (domain_keywords)", text: $keywordsText)
                        multilineField("域名正则 (domain_regexes)", text: $regexesText)
                        multilineField("IP / CIDR (ip_cidrs)", text: $ipCIDRsText)
                        TextField("端口（逗号分隔，例如 80, 443）", text: $portsText)
                        TextField("端口范围（逗号分隔，例如 1000:2000）", text: $portRangesText)
                    }
                } else {
                    Section("远程规则集") {
                        TextField("规则集 URL（.srs / .json）", text: $remoteURL)
                        Picker("格式", selection: $remoteFormat) {
                            Text("二进制 (.srs)").tag("binary")
                            Text("源码 (.json)").tag("source")
                        }
                        Picker("下载出口", selection: $downloadDetour) {
                            Text("默认").tag("")
                            Text("直连").tag(XDialConstants.lineDirect)
                            ForEach(store.library.lines) { line in
                                Text(line.name).tag(line.id)
                            }
                            ForEach(store.library.groups) { group in
                                Text(group.name).tag(group.id)
                            }
                        }
                        TextField("更新周期（例如 1d）", text: $updateInterval)
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .navigationTitle(existingRuleSet == nil ? "新建规则集" : "编辑规则集")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: 540, height: 540)
        .xdialOpaqueSheetSurface()
    }

    private func multilineField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: text)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 54)
        }
    }

    private func save() {
        errorMessage = nil
        var parsedPorts: [UInt16] = []
        if kind == XDialConstants.ruleSetInline, let tokens = parseMultiList(portsText) {
            for token in tokens {
                guard let port = UInt16(token), port > 0 else {
                    errorMessage = "无效端口号：\(token)"
                    return
                }
                parsedPorts.append(port)
            }
        }
        let rs = XDialRuleSet(
            id: id.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            sourceID: existingRuleSet?.sourceID,
            kind: kind,
            domains: kind == XDialConstants.ruleSetInline ? parseMultiList(domainsText) : nil,
            domainSuffixes: kind == XDialConstants.ruleSetInline ? parseMultiList(suffixesText) : nil,
            domainKeywords: kind == XDialConstants.ruleSetInline ? parseMultiList(keywordsText) : nil,
            domainRegexes: kind == XDialConstants.ruleSetInline ? parseMultiList(regexesText) : nil,
            ipCIDRs: kind == XDialConstants.ruleSetInline ? parseMultiList(ipCIDRsText) : nil,
            ports: kind == XDialConstants.ruleSetInline ? (parsedPorts.isEmpty ? nil : parsedPorts) : nil,
            portRanges: kind == XDialConstants.ruleSetInline ? parseMultiList(portRangesText) : nil,
            url: kind == XDialConstants.ruleSetRemote ? remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            format: kind == XDialConstants.ruleSetRemote ? remoteFormat : nil,
            downloadDetour: kind == XDialConstants.ruleSetRemote ? downloadDetour.nilIfEmpty : nil,
            updateInterval: kind == XDialConstants.ruleSetRemote ? updateInterval.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil
        )
        do {
            try store.upsertRuleSet(rs)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Source Editor Sheet

struct SourceEditorSheet: View {
    @Bindable var store: AppStore
    let existingSource: XDialSource
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var urlString: String
    @State private var autoUpdateMinutesText: String
    @State private var errorMessage: String?

    init(store: AppStore, existingSource: XDialSource) {
        self.store = store
        self.existingSource = existingSource
        _name = State(initialValue: existingSource.name)
        _urlString = State(initialValue: existingSource.url ?? "")
        _autoUpdateMinutesText = State(
            initialValue: existingSource.autoUpdateIntervalMinutes.map(String.init) ?? ""
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("来源配置") {
                    LabeledContent("来源 ID", value: existingSource.id)
                    TextField("显示名称", text: $name)
                    TextField("订阅 URL（可选，https://...）", text: $urlString)
                        .autocorrectionDisabled()
                    TextField("自动更新间隔（分钟，留空则不自动更新）", text: $autoUpdateMinutesText)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .navigationTitle("编辑订阅来源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: 500, height: 320)
        .xdialOpaqueSheetSurface()
    }

    private func save() {
        errorMessage = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            errorMessage = "来源名称不能为空"
            return
        }

        let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInterval = autoUpdateMinutesText.trimmingCharacters(in: .whitespacesAndNewlines)
        let intervalMinutes: Int?
        if trimmedInterval.isEmpty {
            intervalMinutes = nil
        } else if let parsed = Int(trimmedInterval), parsed > 0 {
            intervalMinutes = parsed
        } else {
            errorMessage = "自动更新间隔需为正整数（分钟）"
            return
        }

        var nextKind = existingSource.kind
        if !cleanURL.isEmpty && existingSource.kind == XDialConstants.sourceImported {
            nextKind = XDialConstants.sourceSubscription
        } else if cleanURL.isEmpty && existingSource.kind == XDialConstants.sourceSubscription {
            nextKind = XDialConstants.sourceImported
        }

        var updated = existingSource
        updated.name = cleanName
        updated.kind = nextKind
        updated.url = cleanURL.nilIfEmpty
        updated.autoUpdateIntervalMinutes = intervalMinutes

        do {
            try store.upsertSource(updated)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Helpers

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

private func parseCommaList(_ raw: String) -> [String]? {
    let items = raw
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return items.isEmpty ? nil : items
}

private func parseMultiList(_ raw: String) -> [String]? {
    let items = raw
        .components(separatedBy: CharacterSet(charactersIn: ",\n\r"))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return items.isEmpty ? nil : items
}
