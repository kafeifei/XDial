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

                Toggle(isOn: $linesOnly) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("仅导入线路")
                        Text("只导入节点，并生成两个默认线路组（手动选择 / 自动选优）；不导入订阅自带的线路组、规则集和场景。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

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
        .frame(width: 520, height: mode == .url ? 370 : 500)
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
            // `activateAfterImport` only takes effect while the library still holds nothing but the untouched
            // default scenario (the very first import); the store decides, not this sheet.
            if mode == .url {
                let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await store.importSubscription(
                    fromURL: cleanURL,
                    name: cleanName,
                    linesOnly: linesOnly,
                    activateAfterImport: true
                )
            } else {
                let data = Data(rawContent.utf8)
                _ = try store.importSubscription(
                    content: data,
                    sourceName: cleanName,
                    sourceURL: "",
                    linesOnly: linesOnly,
                    activateAfterImport: true
                )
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

    // SSH: the single credential is either a password or a PEM private key (the compiler tells them apart
    // by the `-----BEGIN` marker). A stored key is never echoed back; it can only be replaced.
    @State private var sshUsesPrivateKey: Bool
    @State private var sshPrivateKeyDraft = ""
    @State private var sshReplacingStoredKey = false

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

    /// How `core/compiler` treats TLS for each proxy protocol; drives the TLS section's visibility.
    private enum TLSMode {
        /// hysteria2 / tuic / anytls: always on, so there is no "enable" switch.
        case forced
        /// trojan / vmess / vless / http: honours `tls.enabled` (or an enabled Reality block).
        case optional
        /// shadowsocks / ssh never read it; socks only yields a compile warning.
        case unused
    }

    private static func tlsMode(for lineType: String) -> TLSMode {
        switch lineType {
        case XDialConstants.lineTypeHysteria2,
             XDialConstants.lineTypeTUIC,
             XDialConstants.lineTypeAnyTLS:
            return .forced
        case XDialConstants.lineTypeTrojan,
             XDialConstants.lineTypeVMess,
             XDialConstants.lineTypeVLESS,
             XDialConstants.lineTypeHTTP:
            return .optional
        default:
            return .unused
        }
    }

    /// Only trojan / vmess / vless outbounds read `transport` in `core/compiler`.
    private static func supportsTransport(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeTrojan
            || lineType == XDialConstants.lineTypeVMess
            || lineType == XDialConstants.lineTypeVLESS
    }

    private static func readsMultiplex(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeShadowsocks || supportsTransport(lineType)
    }

    private static func isEndpointType(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeOpenConnect
            || lineType == XDialConstants.lineTypeTailscale
            || lineType == XDialConstants.lineTypeWireGuard
    }

    /// Mirrors `buildTLS`: a missing `enabled` means off unless Reality is enabled.
    private static func effectiveTLSEnabled(_ tls: XDialTLSOptions?) -> Bool {
        guard let tls else { return false }
        return (tls.enabled ?? false) || (tls.reality?.enabled ?? false)
    }

    init(store: AppStore, existingLine: XDialLine?) {
        self.store = store
        self.existingLine = existingLine
        let line = existingLine

        let lineType = line?.type ?? XDialConstants.lineTypeVLESS
        let storedSecret = line?.credentialRef.flatMap { store.credentials[$0] } ?? ""
        let storedUUID = line?.uuid ?? ""

        let initialUUID: String
        let initialSecret: String
        switch lineType {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            // The compiler falls back to the credential when `uuid` is empty, which is what imports produce.
            initialUUID = storedUUID.isEmpty ? storedSecret : storedUUID
            initialSecret = ""
        case XDialConstants.lineTypeTUIC:
            if storedUUID.isEmpty {
                // Credential-only TUIC: the compiler uses it as the UUID and sends no password.
                initialUUID = storedSecret
                initialSecret = ""
            } else {
                initialUUID = storedUUID
                initialSecret = storedSecret
            }
        case XDialConstants.lineTypeTailscale:
            initialUUID = ""
            initialSecret = line?.tailscale?.authKeyRef.flatMap { store.credentials[$0] } ?? ""
        case XDialConstants.lineTypeWireGuard:
            initialUUID = ""
            initialSecret = ""
        case XDialConstants.lineTypeSSH:
            initialUUID = ""
            // A stored private key stays out of every text field.
            initialSecret = SSHPrivateKeyPEM.looksLikePrivateKey(storedSecret) ? "" : storedSecret
        default:
            initialUUID = ""
            initialSecret = storedSecret
        }

        _sshUsesPrivateKey = State(
            initialValue: lineType == XDialConstants.lineTypeSSH && SSHPrivateKeyPEM.looksLikePrivateKey(storedSecret)
        )

        // A random, collision-free `line-xxxxxx`; the store rejects a taken ID again when the line is created.
        let initialID = line?.id ?? store.suggestedObjectID(basedOn: "", kind: .line)
        _id = State(initialValue: initialID)
        _name = State(initialValue: line?.name ?? "")
        _type = State(initialValue: lineType)
        _enabled = State(initialValue: line?.enabled ?? true)
        _server = State(initialValue: line?.server ?? "")
        // Existing lines show what is stored (OpenConnect may legitimately have no port); only new lines get 443.
        _serverPortText = State(initialValue: line.map { $0.serverPort.map(String.init) ?? "" } ?? "443")
        _username = State(initialValue: line?.username ?? "")
        _secretInput = State(initialValue: initialSecret)
        _uuid = State(initialValue: initialUUID)
        _method = State(initialValue: line?.method ?? "aes-256-gcm")
        _flow = State(initialValue: line?.flow ?? "")

        let initialTLSEnabled: Bool
        if let line {
            initialTLSEnabled = Self.effectiveTLSEnabled(line.tls)
        } else {
            initialTLSEnabled = Self.defaultTLSEnabled(for: lineType)
        }
        _tlsEnabled = State(initialValue: initialTLSEnabled)
        _tlsServerName = State(initialValue: line?.tls?.serverName ?? "")
        _tlsInsecure = State(initialValue: line?.tls?.insecure ?? false)
        _utlsFingerprint = State(initialValue: line?.tls?.utlsFingerprint ?? "")
        _transportType = State(initialValue: line?.transport?.type ?? "")
        _transportPath = State(initialValue: line?.transport?.path ?? "")
        _transportServiceName = State(initialValue: line?.transport?.serviceName ?? "")

        _ocFlavor = State(initialValue: line?.openconnect?.flavor ?? "")
        _ocAuthGroup = State(initialValue: line?.openconnect?.authGroup ?? "")
        _ocTokenMode = State(initialValue: line?.openconnect?.tokenMode ?? "")
        _ocNoUDP = State(initialValue: line?.openconnect?.noUDP ?? false)
        _ocDomainsText = State(initialValue: (line?.openconnect?.domains ?? []).joined(separator: ", "))
        _totpSecretInput = State(initialValue: line?.openconnect?.totpCredentialRef.flatMap { store.credentials[$0] } ?? "")
        _ocCookieInput = State(initialValue: line?.openconnect?.cookieRef.flatMap { store.credentials[$0] } ?? "")

        // The compiler treats a missing flag as false, so an existing line must open with what it really runs with;
        // only brand-new lines get the friendlier "on" defaults.
        let newLineDefault = line == nil
        _tsControlURL = State(initialValue: line?.tailscale?.controlURL ?? "")
        _tsHostname = State(initialValue: line?.tailscale?.hostname ?? "")
        _tsAcceptRoutes = State(initialValue: line?.tailscale?.acceptRoutes ?? newLineDefault)
        _tsExitNode = State(initialValue: line?.tailscale?.exitNode ?? "")
        _tsExitNodeAllowLAN = State(initialValue: line?.tailscale?.exitNodeAllowLAN ?? newLineDefault)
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

                if let note = droppedSettingsNote {
                    Section {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(XDialTheme.connecting)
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
        .frame(width: 560, height: 580)
        .xdialOpaqueSheetSurface()
    }

    private var usesUUIDField: Bool {
        type == XDialConstants.lineTypeVMess
            || type == XDialConstants.lineTypeVLESS
            || type == XDialConstants.lineTypeTUIC
    }

    private var secretFieldTitle: String {
        switch type {
        case XDialConstants.lineTypeTUIC,
             XDialConstants.lineTypeSOCKS,
             XDialConstants.lineTypeHTTP,
             XDialConstants.lineTypeHysteria2,
             XDialConstants.lineTypeSSH:
            return "密码（可选，存于钥匙串）"
        default:
            return "密码（存于钥匙串）"
        }
    }

    /// The private key already in the keychain for this SSH line, if any. Never shown in the UI.
    private var storedSSHPrivateKey: String? {
        guard let existingLine,
              existingLine.type == XDialConstants.lineTypeSSH,
              let stored = existingLine.credentialRef.flatMap({ store.credentials[$0] }),
              SSHPrivateKeyPEM.looksLikePrivateKey(stored) else {
            return nil
        }
        return stored
    }

    @ViewBuilder
    private var proxySection: some View {
        Section("服务器与凭据") {
            TextField("服务器地址", text: $server)
            TextField("端口", text: $serverPortText)
            if usesUUIDField {
                TextField("UUID", text: $uuid)
                    .autocorrectionDisabled()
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
            if type == XDialConstants.lineTypeSSH {
                sshCredentialFields
            } else if type != XDialConstants.lineTypeVMess && type != XDialConstants.lineTypeVLESS {
                SecureField(secretFieldTitle, text: $secretInput)
            }
            if type == XDialConstants.lineTypeVMess || type == XDialConstants.lineTypeVLESS {
                Text("UUID 保存在钥匙串，不写入配置库明文。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if type == XDialConstants.lineTypeTUIC {
                Text("未填密码时 UUID 保存在钥匙串；同时填了密码时，钥匙串存密码，UUID 记在配置库里。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        tlsSection
        transportSection
    }

    @ViewBuilder
    private var sshCredentialFields: some View {
        Picker("认证方式", selection: $sshUsesPrivateKey) {
            Text("密码").tag(false)
            Text("私钥").tag(true)
        }
        .pickerStyle(.segmented)

        if !sshUsesPrivateKey {
            SecureField(secretFieldTitle, text: $secretInput)
            if storedSSHPrivateKey != nil {
                Text("保存后，钥匙串里现有的私钥会被这里的密码取代。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let stored = storedSSHPrivateKey, !sshReplacingStoredKey {
            HStack(spacing: 8) {
                Label("私钥已保存在钥匙串", systemImage: "key.fill")
                Spacer(minLength: 8)
                Button("替换…") {
                    sshPrivateKeyDraft = ""
                    sshReplacingStoredKey = true
                }
            }
            if SSHPrivateKeyPEM.normalized(stored).pem == nil {
                Text("已保存的私钥不完整（旧版的单行输入框会丢掉换行），用它无法连接。请点“替换…”重新粘贴。")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
            } else {
                Text("已保存的私钥不会显示出来；要更换请点“替换…”重新粘贴。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("粘贴私钥文件全文（PEM）：从 -----BEGIN … PRIVATE KEY----- 到 -----END … PRIVATE KEY-----，保留每一行。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $sshPrivateKeyDraft)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled()
                    .frame(minHeight: 130)
                HStack {
                    Text("存于钥匙串。需要不带口令保护的私钥（这里没有填写私钥口令的地方）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if storedSSHPrivateKey != nil {
                        Button("保留已保存的私钥") {
                            sshPrivateKeyDraft = ""
                            sshReplacingStoredKey = false
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var tlsSection: some View {
        let mode = Self.tlsMode(for: type)
        if mode != .unused {
            Section(mode == .forced ? "TLS（该协议始终启用）" : "TLS") {
                if mode == .optional {
                    Toggle("启用 TLS", isOn: $tlsEnabled)
                }
                if mode == .forced || tlsEnabled {
                    TextField("SNI (server_name)", text: $tlsServerName)
                    TextField("uTLS 指纹（可选，如 chrome）", text: $utlsFingerprint)
                    Toggle("跳过证书校验 (insecure)", isOn: $tlsInsecure)
                    if existingLine?.tls?.reality?.enabled == true {
                        Text("此线路启用了 Reality，公钥等参数保留不变。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var transportSection: some View {
        if Self.supportsTransport(type) {
            Section("传输层") {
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
    }

    @ViewBuilder
    private var openConnectSection: some View {
        Section("OpenConnect / AnyConnect") {
            TextField("网关地址 (server)", text: $server)
            TextField("端口（留空默认 443）", text: $serverPortText)
            TextField("用户名（可选）", text: $username)
            SecureField("密码（可选，存于钥匙串）", text: $secretInput)
            SecureField("TOTP 密钥（可选，存于钥匙串）", text: $totpSecretInput)
            SecureField("Cookie（SSO 可选）", text: $ocCookieInput)
            TextField("Flavor（留空默认 anyconnect）", text: $ocFlavor)
            TextField("认证组 (auth_group)", text: $ocAuthGroup)
            TextField("Token 模式（totp / oidc 等）", text: $ocTokenMode)
            Toggle("禁用 UDP (no_udp)", isOn: $ocNoUDP)
            TextField("内网域名后缀（逗号分隔）", text: $ocDomainsText)
        }

        Section("网关证书") {
            Toggle("跳过证书校验（自签证书网关）", isOn: $tlsInsecure)
            TextField("SNI（可选，证书域名与网关地址不同时填写）", text: $tlsServerName)
            if existingLine?.type == XDialConstants.lineTypeOpenConnect,
               (existingLine?.tls?.certificatePEM ?? "").isEmpty == false {
                Text("此线路配置了自定义 CA 证书，保存时保留不变。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var tailscaleSection: some View {
        Section("Tailscale 端点") {
            TextField("设备主机名（可选）", text: $tsHostname)
            TextField("Control URL（留空使用官方）", text: $tsControlURL)
            SecureField("Auth Key（留空则走浏览器扫码登录）", text: $secretInput)
            TextField("Exit Node（可选，填节点的 Tailscale IP 或主机名）", text: $tsExitNode)
            if let hint = tailscaleExitNodeHint {
                Text(hint.text)
                    .font(.caption)
                    .foregroundStyle(hint.isProblem ? XDialTheme.connecting : .secondary)
            }
            Toggle("接受子网路由 (accept_routes)", isOn: $tsAcceptRoutes)
            Toggle("Exit Node 允许访问局域网", isOn: $tsExitNodeAllowLAN)
            Toggle("临时节点 (ephemeral)", isOn: $tsEphemeral)
            TextField("附加内网后缀（逗号分隔）", text: $tsDomainsText)
        }
    }

    /// Resolves the typed exit node against the live Tailnet, when this line is connected right now.
    /// The library stores an IP or host name, so the peer is looked up with the shared matcher.
    private var tailscaleExitNodeHint: (text: String, isProblem: Bool)? {
        let value = tsExitNode.trimmed
        guard !value.isEmpty,
              let lineID = existingLine?.id,
              store.hasLiveTailscaleSnapshot(endpointTag: lineID),
              let snapshot = store.tailscaleEndpoints.first(where: { $0.endpointTag == lineID }) else {
            return nil
        }
        guard let peer = snapshot.peer(matchingStoredExitNode: value) else {
            return ("当前 Tailnet 里没有与它匹配的节点，请核对 IP 或主机名。", true)
        }
        let name = peer.hostName.isEmpty ? peer.dnsName : peer.hostName
        if !peer.isExitNodeOption {
            return ("对应节点「\(name)」，但它没有开放出口节点功能。", true)
        }
        return ("对应节点「\(name)」\(peer.online ? "" : "（当前离线）")。", false)
    }

    @ViewBuilder
    private var wireGuardSection: some View {
        Section("WireGuard 端点") {
            TextField("本机地址 CIDR（逗号分隔）", text: $wgLocalAddressText)
            SecureField("私钥（存于钥匙串）", text: $wgPrivateKeyInput)
            TextField("Peer 服务器地址", text: $wgPeerServer)
            TextField("Peer 端口", text: $wgPeerPortText)
            TextField("Peer 公钥", text: $wgPeerPublicKey)
            if let peerCount = existingLine?.wireguard?.peers.count, peerCount > 1 {
                Text("此线路共有 \(peerCount) 个 Peer，这里只编辑第一个，其余保留不变。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Settings the selected protocol never reads and that `save()` therefore drops; surfaced so the cleanup is not silent.
    private var droppedSettingsNote: String? {
        guard let existingLine else { return nil }
        var dropped: [String] = []
        let readsTLS = Self.tlsMode(for: type) != .unused || type == XDialConstants.lineTypeOpenConnect
        if existingLine.tls != nil && !readsTLS {
            dropped.append("TLS")
        }
        if existingLine.transport != nil && !Self.supportsTransport(type) {
            dropped.append("传输层")
        }
        guard !dropped.isEmpty else { return nil }
        return "当前协议不使用\(dropped.joined(separator: "和"))设置，此线路原有的相关设置会在保存后清除。"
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
        let cleanID = id.trimmed
        let cleanName = name.trimmed
        let cleanServer = server.trimmed

        // Checked first: the keychain entries of a line are named after its ID, so the user should hear about
        // a malformed or taken ID before anything else. `createLine` refuses a taken ID again when saving.
        if existingLine == nil,
           let problem = EditorIDRules.newIDProblem(cleanID, kind: .line, store: store) {
            errorMessage = problem
            return
        }
        guard !cleanName.isEmpty else {
            errorMessage = "显示名称不能为空"
            return
        }

        let isOpenConnect = type == XDialConstants.lineTypeOpenConnect
        let isTailscale = type == XDialConstants.lineTypeTailscale
        let isWireGuard = type == XDialConstants.lineTypeWireGuard
        let isProxy = !Self.isEndpointType(type)

        var resolvedServerPort: UInt16?
        if isProxy || isOpenConnect {
            guard !cleanServer.isEmpty else {
                errorMessage = isOpenConnect ? "网关地址不能为空" : "服务器地址不能为空"
                return
            }
            let portText = serverPortText.trimmed
            if portText.isEmpty {
                if isProxy {
                    errorMessage = "端口不能为空：请输入 1–65535 之间的整数"
                    return
                }
            } else if let parsed = UInt16(portText), parsed >= 1 {
                resolvedServerPort = parsed
            } else {
                errorMessage = "端口无效：请输入 1–65535 之间的整数"
                return
            }
        }

        // Start from the stored line so fields this editor does not expose (multiplex, extra, obfs, ...) survive.
        // When the protocol itself changes those leftovers belong to the old protocol — `extra` is merged verbatim
        // into the sing-box outbound and would be rejected there — so only the protocol-agnostic parts carry over.
        var line: XDialLine
        if let existingLine, existingLine.type == type {
            line = existingLine
        } else if let existingLine {
            line = XDialLine(id: existingLine.id, name: cleanName, sourceID: existingLine.sourceID, type: type)
            line.enabled = existingLine.enabled
            if let detour = existingLine.extra?["detour"] {
                line.extra = ["detour": detour]
            }
            if Self.readsMultiplex(type) && Self.readsMultiplex(existingLine.type) {
                line.multiplex = existingLine.multiplex
            }
        } else {
            line = XDialLine(id: cleanID, name: cleanName, type: type)
        }
        line.name = cleanName
        line.type = type
        line.enabled = mergedFlag(enabled, original: line.enabled, defaultValue: true)
        if isProxy || isOpenConnect {
            line.server = cleanServer
            line.serverPort = resolvedServerPort
        } else {
            line.server = nil
            line.serverPort = nil
        }
        let usesUsername = type == XDialConstants.lineTypeSOCKS
            || type == XDialConstants.lineTypeHTTP
            || type == XDialConstants.lineTypeSSH
            || isOpenConnect
        line.username = usesUsername ? username.trimmed.nilIfEmpty : nil
        line.method = type == XDialConstants.lineTypeShadowsocks ? method.trimmed.nilIfEmpty : nil
        line.flow = type == XDialConstants.lineTypeVLESS ? flow.trimmed.nilIfEmpty : nil
        if type != XDialConstants.lineTypeHysteria2 {
            line.obfsPasswordRef = nil
        }

        // Main credential (`credential_ref`) and the plaintext `uuid` field.
        let cleanUUID = uuid.trimmed
        let cleanSecret = secretInput.trimmed
        var mainSecret: String?
        switch type {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            guard !cleanUUID.isEmpty else {
                errorMessage = "UUID 不能为空"
                return
            }
            // Same shape as subscription imports: the UUID lives in the keychain only, and the compiler
            // reads the credential whenever the plaintext `uuid` field is empty.
            line.uuid = nil
            mainSecret = cleanUUID
        case XDialConstants.lineTypeTUIC:
            guard !cleanUUID.isEmpty else {
                errorMessage = "UUID 不能为空"
                return
            }
            if cleanSecret.isEmpty {
                line.uuid = nil
                mainSecret = cleanUUID
            } else {
                // The model has a single `credential_ref`; with a password it holds the password,
                // so the UUID has to stay on the line (imports produce the same layout).
                line.uuid = cleanUUID
                mainSecret = cleanSecret
            }
        case XDialConstants.lineTypeShadowsocks:
            guard let cleanMethod = line.method else {
                errorMessage = "加密方式不能为空"
                return
            }
            if cleanSecret.isEmpty && cleanMethod.lowercased() != "none" {
                errorMessage = "Shadowsocks 密码不能为空"
                return
            }
            line.uuid = nil
            mainSecret = cleanSecret.nilIfEmpty
        case XDialConstants.lineTypeSSH:
            line.uuid = nil
            if sshUsesPrivateKey {
                if let stored = storedSSHPrivateKey, !sshReplacingStoredKey {
                    // Untouched: the stored key goes back exactly as it is, never through a text field.
                    mainSecret = stored
                } else {
                    let checked = SSHPrivateKeyPEM.normalized(sshPrivateKeyDraft)
                    guard let pem = checked.pem else {
                        errorMessage = checked.problem ?? "私钥格式无效"
                        return
                    }
                    mainSecret = pem
                }
            } else {
                if SSHPrivateKeyPEM.looksLikePrivateKey(cleanSecret) {
                    // The compiler would treat it as a key, but a single-line field has already lost its line breaks.
                    errorMessage = "密码里出现了 -----BEGIN，看起来是私钥：请把认证方式切到“私钥”再粘贴"
                    return
                }
                mainSecret = cleanSecret.nilIfEmpty
            }
        case XDialConstants.lineTypeTailscale, XDialConstants.lineTypeWireGuard:
            line.uuid = nil
            mainSecret = nil
        default:
            line.uuid = nil
            mainSecret = cleanSecret.nilIfEmpty
        }

        // Secrets to store, keyed by the `*_ref` field of the line that points at them. They go to the
        // store together with the line and are written in one atomic save.
        var lineCredentials: [String: String] = [:]
        if let mainSecret, !mainSecret.isEmpty {
            let ref = line.credentialRef?.trimmed.nilIfEmpty ?? "line:\(line.id):secret"
            line.credentialRef = ref
            lineCredentials[ref] = mainSecret
        } else {
            line.credentialRef = nil
        }

        // TLS: written only where the compiler reads it; hidden sub-fields (ALPN, certificate, Reality) are kept.
        let tlsMode = Self.tlsMode(for: type)
        if isOpenConnect {
            let baseTLS = existingLine?.type == type ? existingLine?.tls : nil
            var tls = baseTLS ?? XDialTLSOptions()
            tls.insecure = mergedFlag(tlsInsecure, original: tls.insecure, defaultValue: false)
            tls.serverName = tlsServerName.trimmed.nilIfEmpty
            line.tls = (baseTLS == nil && tls == XDialTLSOptions()) ? nil : tls
        } else if tlsMode == .unused {
            line.tls = nil
        } else {
            let existingReadsTLS = existingLine.map { Self.tlsMode(for: $0.type) != .unused } ?? false
            let baseTLS = existingReadsTLS ? existingLine?.tls : nil
            if tlsMode == .forced || tlsEnabled {
                var tls = baseTLS ?? XDialTLSOptions()
                tls.serverName = tlsServerName.trimmed.nilIfEmpty
                tls.insecure = mergedFlag(tlsInsecure, original: tls.insecure, defaultValue: false)
                tls.utlsFingerprint = utlsFingerprint.trimmed.nilIfEmpty
                if tlsMode == .optional {
                    tls.enabled = true
                    line.tls = tls
                } else if baseTLS == nil && tls == XDialTLSOptions() {
                    // Forced-TLS protocol with nothing to configure: the compiler enables TLS on its own.
                    line.tls = nil
                } else {
                    // The compiler ignores `enabled` here; only a freshly created block gets it spelled out.
                    if baseTLS == nil {
                        tls.enabled = true
                    }
                    line.tls = tls
                }
            } else if var tls = baseTLS {
                // Switched off: keep SNI / certificate for later, but Reality must go off too,
                // otherwise the compiler would still enable TLS.
                if tls.enabled == true {
                    tls.enabled = false
                }
                if tls.reality?.enabled == true {
                    tls.reality?.enabled = false
                }
                line.tls = tls
            } else {
                line.tls = nil
            }
        }

        if Self.supportsTransport(type), !transportType.isEmpty {
            let baseTransport = existingLine?.transport
            var tr = (baseTransport?.type == transportType ? baseTransport : nil)
                ?? XDialTransportOptions(type: transportType)
            tr.type = transportType
            if transportType == "ws" || transportType == "http" || transportType == "httpupgrade" {
                tr.path = transportPath.trimmed.nilIfEmpty
                tr.serviceName = nil
            } else if transportType == "grpc" {
                tr.serviceName = transportServiceName.trimmed.nilIfEmpty
                tr.path = nil
            } else {
                tr.path = nil
                tr.serviceName = nil
            }
            line.transport = tr
        } else {
            line.transport = nil
        }

        if isOpenConnect {
            var oc = line.openconnect ?? XDialOpenConnectOptions()
            oc.flavor = ocFlavor.trimmed.nilIfEmpty
            oc.authGroup = ocAuthGroup.trimmed.nilIfEmpty
            oc.noUDP = mergedFlag(ocNoUDP, original: oc.noUDP, defaultValue: false)
            oc.tokenMode = ocTokenMode.trimmed.nilIfEmpty
            oc.domains = parseCommaList(ocDomainsText)
            if let totp = totpSecretInput.trimmed.nilIfEmpty {
                let ref = oc.totpCredentialRef?.trimmed.nilIfEmpty ?? "line:\(line.id):totp"
                oc.totpCredentialRef = ref
                lineCredentials[ref] = totp
            } else {
                oc.totpCredentialRef = nil
            }
            if let cookie = ocCookieInput.trimmed.nilIfEmpty {
                let ref = oc.cookieRef?.trimmed.nilIfEmpty ?? "line:\(line.id):cookie"
                oc.cookieRef = ref
                lineCredentials[ref] = cookie
            } else {
                oc.cookieRef = nil
            }
            line.openconnect = oc
        } else {
            line.openconnect = nil
        }

        if isTailscale {
            var ts = line.tailscale ?? XDialTailscaleOptions()
            ts.controlURL = tsControlURL.trimmed.nilIfEmpty
            ts.hostname = tsHostname.trimmed.nilIfEmpty
            ts.acceptRoutes = mergedFlag(tsAcceptRoutes, original: ts.acceptRoutes, defaultValue: false)
            ts.exitNode = tsExitNode.trimmed.nilIfEmpty
            ts.exitNodeAllowLAN = mergedFlag(tsExitNodeAllowLAN, original: ts.exitNodeAllowLAN, defaultValue: false)
            ts.ephemeral = mergedFlag(tsEphemeral, original: ts.ephemeral, defaultValue: false)
            ts.domains = parseCommaList(tsDomainsText)
            if let authKey = cleanSecret.nilIfEmpty {
                let ref = ts.authKeyRef?.trimmed.nilIfEmpty ?? "line:\(line.id):ts-auth"
                ts.authKeyRef = ref
                lineCredentials[ref] = authKey
            } else {
                ts.authKeyRef = nil
            }
            line.tailscale = ts
        } else {
            line.tailscale = nil
        }

        if isWireGuard {
            guard let localAddress = parseCommaList(wgLocalAddressText) else {
                errorMessage = "WireGuard 本机地址不能为空（CIDR，例如 10.0.0.2/32）"
                return
            }
            let privateKey = wgPrivateKeyInput.trimmed
            guard !privateKey.isEmpty else {
                errorMessage = "WireGuard 私钥不能为空"
                return
            }
            let peerServer = wgPeerServer.trimmed
            guard !peerServer.isEmpty else {
                errorMessage = "WireGuard Peer 服务器地址不能为空"
                return
            }
            guard let peerPort = UInt16(wgPeerPortText.trimmed), peerPort >= 1 else {
                errorMessage = "WireGuard Peer 端口无效：请输入 1–65535 之间的整数"
                return
            }
            let peerPublicKey = wgPeerPublicKey.trimmed
            guard !peerPublicKey.isEmpty else {
                errorMessage = "WireGuard Peer 公钥不能为空"
                return
            }

            var wg = line.wireguard ?? XDialWireGuardOptions(
                localAddress: localAddress,
                privateKeyRef: "line:\(line.id):wg-priv",
                peers: []
            )
            wg.localAddress = localAddress
            // The store matches secrets to the line by the trimmed reference name.
            wg.privateKeyRef = wg.privateKeyRef.trimmed.nilIfEmpty ?? "line:\(line.id):wg-priv"
            lineCredentials[wg.privateKeyRef] = privateKey
            if wg.peers.isEmpty {
                wg.peers = [
                    XDialWireGuardPeer(
                        server: peerServer,
                        serverPort: peerPort,
                        publicKey: peerPublicKey,
                        allowedIPs: ["0.0.0.0/0", "::/0"]
                    )
                ]
            } else {
                wg.peers[0].server = peerServer
                wg.peers[0].serverPort = peerPort
                wg.peers[0].publicKey = peerPublicKey
            }
            line.wireguard = wg
        } else {
            line.wireguard = nil
        }

        // A secret whose field was emptied, or that belonged to the previous protocol: an empty value asks
        // the store to delete it (it keeps one that another line still shares). Compared against the line
        // as the library holds it right now, which is what the store accepts deletions for.
        if existingLine != nil {
            let storedRefs = store.library.lines.first { $0.id == line.id }?.credentialRefs ?? []
            for oldRef in storedRefs.subtracting(line.credentialRefs) {
                lineCredentials[oldRef] = ""
            }
        }

        do {
            if existingLine == nil {
                // Refuses an ID that a line, a group or the engine already uses instead of replacing it.
                try store.createLine(line, credentials: lineCredentials)
            } else {
                try store.upsertLine(line, credentials: lineCredentials)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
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
    /// Explicit members in the order they are saved; a selector falls back to the first one.
    @State private var memberOrder: [String]
    @State private var followSourceID: String
    @State private var defaultSelected: String
    @State private var memberSearchText = ""
    @State private var testURL: String
    @State private var interval: String
    @State private var toleranceText: String
    @State private var errorMessage: String?

    private enum MemberStatus {
        case usable
        /// No line or group with this ID exists in the library any more.
        case missing
        /// Exists, but cannot be a member of this group right now.
        case unsupported(String)
    }

    private struct MemberInfo {
        let title: String
        let badge: String
        let status: MemberStatus

        var isUsable: Bool {
            if case .usable = status {
                return true
            }
            return false
        }

        var problemText: String? {
            switch status {
            case .usable:
                return nil
            case .missing:
                return "已失效：库里已没有这条线路或线路组，请移除"
            case .unsupported(let reason):
                return "\(reason)，请移除"
            }
        }
    }

    private struct MemberContext {
        let lineByID: [String: XDialLine]
        let groupByID: [String: XDialLineGroup]
        /// Targets that lead back to the group being edited (through nested members or line detours).
        let cyclicIDs: Set<String>
    }

    private struct MemberCandidate: Identifiable {
        let id: String
        let title: String
        let badge: String
    }

    init(store: AppStore, existingGroup: XDialLineGroup?) {
        self.store = store
        self.existingGroup = existingGroup
        let initialID = existingGroup?.id ?? store.suggestedObjectID(basedOn: "", kind: .group)
        var seenMembers: Set<String> = []
        let orderedMembers = (existingGroup?.members ?? []).filter { seenMembers.insert($0).inserted }

        _id = State(initialValue: initialID)
        _name = State(initialValue: existingGroup?.name ?? "")
        _mode = State(initialValue: existingGroup?.mode ?? XDialConstants.groupModeSelector)
        _memberOrder = State(initialValue: orderedMembers)
        _followSourceID = State(initialValue: existingGroup?.followSourceID ?? "")
        _defaultSelected = State(initialValue: existingGroup?.selected ?? "")
        // An existing group shows what is stored (empty = engine default); only new groups are pre-filled.
        let isNew = existingGroup == nil
        _testURL = State(initialValue: existingGroup?.testURL ?? (isNew ? "https://www.gstatic.com/generate_204" : ""))
        _interval = State(initialValue: existingGroup?.interval ?? (isNew ? "5m" : ""))
        _toleranceText = State(initialValue: existingGroup?.toleranceMS.map(String.init) ?? (isNew ? "50" : ""))
    }

    // MARK: Member model

    private func makeMemberContext() -> MemberContext {
        let library = store.library
        let lineByID = Dictionary(library.lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let groupByID = Dictionary(library.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // A group nobody has saved yet cannot be referenced, so only existing groups can end up in a cycle.
        var cyclic: Set<String> = []
        if let selfID = existingGroup?.id {
            func leadsBack(from startID: String) -> Bool {
                var visited: Set<String> = []
                var stack = [startID]
                while let current = stack.popLast() {
                    if current == selfID {
                        return true
                    }
                    guard visited.insert(current).inserted else { continue }
                    if let group = groupByID[current] {
                        stack.append(contentsOf: library.effectiveGroupMembers(group))
                    } else if let detour = lineByID[current]?.detourTargetID {
                        stack.append(detour)
                    }
                }
                return false
            }
            for group in library.groups where leadsBack(from: group.id) {
                cyclic.insert(group.id)
            }
            for line in library.lines where line.detourTargetID != nil && leadsBack(from: line.id) {
                cyclic.insert(line.id)
            }
        }
        return MemberContext(lineByID: lineByID, groupByID: groupByID, cyclicIDs: cyclic)
    }

    private func memberInfo(_ memberID: String, _ context: MemberContext) -> MemberInfo {
        let isURLTest = mode == XDialConstants.groupModeURLTest
        if memberID == XDialConstants.lineDirect {
            return MemberInfo(
                title: "直连",
                badge: "direct",
                status: isURLTest ? .unsupported("自动选优组不能包含直连") : .usable
            )
        }
        if memberID == XDialConstants.lineBlock {
            return MemberInfo(title: "阻断", badge: "block", status: .unsupported("线路组不能包含阻断"))
        }
        if let line = context.lineByID[memberID] {
            let badge = line.isEnabled ? line.type : "\(line.type) · 已停用"
            if isURLTest,
               line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale {
                return MemberInfo(title: line.name, badge: badge, status: .unsupported("自动选优组不能包含 OpenConnect / Tailscale 线路"))
            }
            if context.cyclicIDs.contains(memberID) {
                return MemberInfo(title: line.name, badge: badge, status: .unsupported("它的前置代理指回本组，会形成循环"))
            }
            return MemberInfo(title: line.name, badge: badge, status: .usable)
        }
        if let group = context.groupByID[memberID] {
            let badge = "线路组 · \(group.mode)"
            if memberID == existingGroup?.id {
                return MemberInfo(title: group.name, badge: badge, status: .unsupported("线路组不能包含自己"))
            }
            if context.cyclicIDs.contains(memberID) {
                return MemberInfo(title: group.name, badge: badge, status: .unsupported("该组（间接）包含本组，会形成循环"))
            }
            return MemberInfo(title: group.name, badge: badge, status: .usable)
        }
        return MemberInfo(title: memberID, badge: "已失效", status: .missing)
    }

    /// Mirrors `effectiveGroupMembers`: usable explicit members first, then the followed source's enabled lines.
    private func defaultCandidateIDs(_ context: MemberContext) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for memberID in memberOrder where memberInfo(memberID, context).isUsable {
            if seen.insert(memberID).inserted {
                out.append(memberID)
            }
        }
        if !followSourceID.isEmpty {
            for line in store.library.lines where line.sourceID == followSourceID && line.isEnabled {
                if mode == XDialConstants.groupModeURLTest,
                   line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale {
                    continue
                }
                if seen.insert(line.id).inserted {
                    out.append(line.id)
                }
            }
        }
        return out
    }

    private func addableCandidates(_ context: MemberContext) -> [MemberCandidate] {
        let query = memberSearchText.trimmed
        let selected = Set(memberOrder)
        var out: [MemberCandidate] = []

        func consider(_ memberID: String, searchable: [String]) {
            guard !selected.contains(memberID) else { return }
            let info = memberInfo(memberID, context)
            guard info.isUsable else { return }
            if !query.isEmpty {
                let haystack = searchable + [info.title, info.badge, memberID]
                guard haystack.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { return }
            }
            out.append(MemberCandidate(id: memberID, title: info.title, badge: info.badge))
        }

        consider(XDialConstants.lineDirect, searchable: ["直连"])
        for group in store.library.groups {
            consider(group.id, searchable: ["线路组"])
        }
        for line in store.library.lines {
            consider(line.id, searchable: [line.server ?? ""])
        }
        return out
    }

    // MARK: Body

    var body: some View {
        let context = makeMemberContext()
        return NavigationStack {
            Form {
                infoSection(context)
                if mode == XDialConstants.groupModeURLTest {
                    testSection
                }
                selectedMembersSection(context)
                addMembersSection(context)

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
            .onChange(of: memberOrder) { _, _ in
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
        .frame(width: 540, height: 600)
        .xdialOpaqueSheetSurface()
    }

    @ViewBuilder
    private func infoSection(_ context: MemberContext) -> some View {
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
                if !followSourceID.isEmpty, !store.library.sources.contains(where: { $0.id == followSourceID }) {
                    Text("已失效的来源（\(followSourceID)）").tag(followSourceID)
                }
            }
            if mode == XDialConstants.groupModeSelector {
                let candidates = defaultCandidateIDs(context)
                Picker("默认选中项", selection: $defaultSelected) {
                    Text("自动 / 第一个成员").tag("")
                    ForEach(candidates, id: \.self) { memberID in
                        Text(store.library.displayName(forTargetID: memberID)).tag(memberID)
                    }
                    if !defaultSelected.isEmpty, !candidates.contains(defaultSelected) {
                        Text("\(store.library.displayName(forTargetID: defaultSelected))（当前不可用，保存后改为自动）")
                            .tag(defaultSelected)
                    }
                }
            }
        }
    }

    private var testSection: some View {
        Section("测速参数（留空使用引擎默认值）") {
            TextField("Test URL", text: $testURL, prompt: Text("https://www.gstatic.com/generate_204"))
            TextField("间隔", text: $interval, prompt: Text("例如 5m"))
            TextField("容差 (ms)", text: $toleranceText, prompt: Text("例如 50"))
        }
    }

    @ViewBuilder
    private func selectedMembersSection(_ context: MemberContext) -> some View {
        let unusableCount = memberOrder.filter { !memberInfo($0, context).isUsable }.count
        Section {
            if memberOrder.isEmpty {
                Text(followSourceID.isEmpty ? "还没有成员，从下方添加。" : "没有固定成员，仅使用自动收录来源的线路。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(memberOrder.enumerated()), id: \.element) { index, memberID in
                    selectedMemberRow(index: index, memberID: memberID, info: memberInfo(memberID, context))
                }
            }
            if unusableCount > 0 {
                Button("移除全部无法使用的成员（\(unusableCount)）", role: .destructive) {
                    memberOrder.removeAll { !memberInfo($0, context).isUsable }
                }
            }
        } header: {
            Text("已选成员（\(memberOrder.count)）")
        } footer: {
            Text(mode == XDialConstants.groupModeSelector
                ? "按此顺序保存；未指定默认选中项时使用第一个。自动收录来源的线路排在固定成员之后。"
                : "按此顺序保存；自动收录来源的线路排在固定成员之后。")
        }
    }

    private func selectedMemberRow(index: Int, memberID: String, info: MemberInfo) -> some View {
        HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                memberTitle(title: info.title, badge: info.badge)
                if let problem = info.problemText {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(XDialTheme.failed)
                }
            }
            Spacer(minLength: 8)
            Button {
                moveMember(from: index, by: -1)
            } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)
            .help("上移")
            Button {
                moveMember(from: index, by: 1)
            } label: {
                Image(systemName: "arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(index >= memberOrder.count - 1)
            .help("下移")
            Button(role: .destructive) {
                memberOrder.removeAll { $0 == memberID }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("移出该组")
        }
    }

    @ViewBuilder
    private func addMembersSection(_ context: MemberContext) -> some View {
        let candidates = addableCandidates(context)
        Section("添加成员") {
            TextField("搜索线路或线路组（名称、协议、服务器）", text: $memberSearchText)
            if candidates.isEmpty {
                Text(memberSearchText.trimmed.isEmpty ? "没有可添加的线路或线路组。" : "没有匹配的线路或线路组。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(candidates) { candidate in
                    Button {
                        if !memberOrder.contains(candidate.id) {
                            memberOrder.append(candidate.id)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle")
                                .foregroundStyle(XDialTheme.accent)
                            memberTitle(title: candidate.title, badge: candidate.badge)
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func memberTitle(title: String, badge: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .lineLimit(1)
            Text(badge)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.12), in: Capsule())
                .lineLimit(1)
        }
    }

    // MARK: Actions

    private func moveMember(from index: Int, by offset: Int) {
        let destination = index + offset
        guard memberOrder.indices.contains(index), memberOrder.indices.contains(destination) else { return }
        memberOrder.swapAt(index, destination)
    }

    /// Clears the default only when it really left the member list; a mode switch alone never touches the draft.
    private func reconcileDefaultSelected() {
        guard mode == XDialConstants.groupModeSelector, !defaultSelected.isEmpty else { return }
        if !defaultCandidateIDs(makeMemberContext()).contains(defaultSelected) {
            defaultSelected = ""
        }
    }

    private func save() {
        errorMessage = nil
        let cleanID = id.trimmed
        let cleanName = name.trimmed

        if existingGroup == nil,
           let problem = EditorIDRules.newIDProblem(cleanID, kind: .group, store: store) {
            errorMessage = problem
            return
        }
        guard !cleanName.isEmpty else {
            errorMessage = "名称不能为空"
            return
        }

        let context = makeMemberContext()
        let unusable = memberOrder.filter { !memberInfo($0, context).isUsable }
        if let first = unusable.first {
            errorMessage = "有 \(unusable.count) 个成员无法使用（如「\(memberInfo(first, context).title)」），请先在“已选成员”里移除"
            return
        }
        if !followSourceID.isEmpty, !store.library.sources.contains(where: { $0.id == followSourceID }) {
            errorMessage = "自动收录来源已失效，请重新选择或改为“不自动收录”"
            return
        }
        if memberOrder.isEmpty && followSourceID.isEmpty {
            errorMessage = "请至少添加一个成员，或选择一个自动收录来源"
            return
        }

        var group = existingGroup ?? XDialLineGroup(id: cleanID, name: cleanName, mode: mode)
        group.name = cleanName
        group.mode = mode
        group.members = memberOrder.isEmpty ? nil : memberOrder
        group.followSourceID = followSourceID.nilIfEmpty

        if mode == XDialConstants.groupModeURLTest {
            let cleanInterval = interval.trimmed
            if !cleanInterval.isEmpty && !isPlausibleDuration(cleanInterval) {
                errorMessage = "测速间隔格式无效（例如 30s、5m、1h）"
                return
            }
            let trimmedTolerance = toleranceText.trimmed
            let parsedTolerance: UInt16?
            if trimmedTolerance.isEmpty {
                parsedTolerance = nil
            } else if let tol = UInt16(trimmedTolerance), tol > 0 {
                parsedTolerance = tol
            } else {
                errorMessage = "容差 (ms) 必须为 1–65535 之间的正整数"
                return
            }
            group.selected = nil
            group.testURL = testURL.trimmed.nilIfEmpty
            group.interval = cleanInterval.nilIfEmpty
            group.toleranceMS = parsedTolerance
        } else {
            // Test parameters mean nothing to a selector; whatever is stored stays untouched.
            group.selected = defaultCandidateIDs(context).contains(defaultSelected) ? defaultSelected.nilIfEmpty : nil
        }

        do {
            if existingGroup == nil {
                // Refuses an ID that a line, a group or the engine already uses instead of replacing it.
                try store.createGroup(group)
            } else {
                try store.upsertGroup(group)
            }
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
        let initialID = existingRuleSet?.id ?? store.suggestedObjectID(basedOn: "", kind: .ruleSet)
        _id = State(initialValue: initialID)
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
        // Empty format = let the engine decide from the URL extension (the model and compiler both allow it).
        _remoteFormat = State(initialValue: existingRuleSet?.format ?? "")
        _downloadDetour = State(initialValue: existingRuleSet?.downloadDetour ?? "")
        _updateInterval = State(initialValue: existingRuleSet?.updateInterval ?? (existingRuleSet == nil ? "1d" : ""))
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
                    inlineSection
                } else {
                    remoteSection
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
        .frame(width: 540, height: 560)
        .xdialOpaqueSheetSurface()
    }

    private var inlineSection: some View {
        Section("匹配条件（每行一条，也可用逗号分隔；正则只能每行一条）") {
            multilineField("精确域名 (domains)", text: $domainsText)
            multilineField("域名后缀 (domain_suffixes)", text: $suffixesText)
            multilineField("域名关键词 (domain_keywords)", text: $keywordsText)
            multilineField("域名正则 (domain_regexes) · 每行一条，逗号属于正则本身", text: $regexesText)
            multilineField("IP / CIDR (ip_cidrs)", text: $ipCIDRsText)
            TextField("端口（逗号分隔，例如 80, 443）", text: $portsText)
            TextField("端口范围（逗号分隔，例如 1000:2000）", text: $portRangesText)
        }
    }

    private var remoteSection: some View {
        Section("远程规则集") {
            TextField("规则集 URL（.srs / .json）", text: $remoteURL)
                .autocorrectionDisabled()
            Picker("格式", selection: $remoteFormat) {
                Text("自动（按扩展名）").tag("")
                Text("二进制 (.srs)").tag("binary")
                Text("源码 (.json)").tag("source")
            }
            if remoteFormat.isEmpty {
                Text("按 URL 的 .srs / .json 扩展名识别；扩展名无法识别时按二进制处理。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                if isDownloadDetourStale {
                    Text("已失效的出口（\(downloadDetour)）").tag(downloadDetour)
                }
            }
            TextField("更新周期", text: $updateInterval, prompt: Text("留空默认 1d"))
        }
    }

    private var isDownloadDetourStale: Bool {
        guard !downloadDetour.isEmpty, downloadDetour != XDialConstants.lineDirect else { return false }
        return !store.library.lines.contains(where: { $0.id == downloadDetour })
            && !store.library.groups.contains(where: { $0.id == downloadDetour })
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
        let cleanID = id.trimmed
        let cleanName = name.trimmed

        if existingRuleSet == nil,
           let problem = EditorIDRules.newIDProblem(cleanID, kind: .ruleSet, store: store) {
            errorMessage = problem
            return
        }
        guard !cleanName.isEmpty else {
            errorMessage = "名称不能为空"
            return
        }

        var rs = existingRuleSet ?? XDialRuleSet(id: cleanID, name: cleanName, kind: kind)
        rs.name = cleanName
        rs.kind = kind

        if kind == XDialConstants.ruleSetInline {
            var parsedPorts: [UInt16] = []
            for token in parseMultiList(portsText) ?? [] {
                guard let port = UInt16(token), port > 0 else {
                    errorMessage = "无效端口号：\(token)"
                    return
                }
                parsedPorts.append(port)
            }
            rs.domains = parseMultiList(domainsText)
            rs.domainSuffixes = parseMultiList(suffixesText)
            rs.domainKeywords = parseMultiList(keywordsText)
            // A regex may contain commas itself (`{1,3}`), so this field is split by line only.
            rs.domainRegexes = parseLineList(regexesText)
            rs.ipCIDRs = parseMultiList(ipCIDRsText)
            rs.ports = parsedPorts.isEmpty ? nil : parsedPorts
            rs.portRanges = parseMultiList(portRangesText)

            let hasCondition = rs.domains != nil || rs.domainSuffixes != nil || rs.domainKeywords != nil
                || rs.domainRegexes != nil || rs.ipCIDRs != nil || rs.ports != nil || rs.portRanges != nil
            guard hasCondition else {
                errorMessage = "内联规则集至少需要一项匹配条件"
                return
            }

            rs.url = nil
            rs.format = nil
            rs.downloadDetour = nil
            rs.updateInterval = nil
        } else {
            let cleanURL = remoteURL.trimmed
            guard let components = URLComponents(string: cleanURL),
                  components.scheme == "http" || components.scheme == "https",
                  !(components.host ?? "").isEmpty else {
                errorMessage = "规则集 URL 无效：需要以 http:// 或 https:// 开头的完整地址"
                return
            }
            guard !isDownloadDetourStale else {
                errorMessage = "下载出口已失效，请重新选择"
                return
            }
            let cleanInterval = updateInterval.trimmed
            if !cleanInterval.isEmpty && !isPlausibleDuration(cleanInterval) {
                errorMessage = "更新周期格式无效（例如 12h、1d）"
                return
            }
            rs.url = cleanURL
            rs.format = remoteFormat.nilIfEmpty
            rs.downloadDetour = downloadDetour.nilIfEmpty
            rs.updateInterval = cleanInterval.nilIfEmpty

            rs.domains = nil
            rs.domainSuffixes = nil
            rs.domainKeywords = nil
            rs.domainRegexes = nil
            rs.ipCIDRs = nil
            rs.ports = nil
            rs.portRanges = nil
        }

        do {
            if existingRuleSet == nil {
                // Refuses an ID that is already taken instead of replacing the rule set that owns it.
                try store.createRuleSet(rs)
            } else {
                try store.upsertRuleSet(rs)
            }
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
                }

                Section {
                    TextField("自动更新间隔（分钟）", text: $autoUpdateMinutesText, prompt: Text("不自动更新"))
                } header: {
                    Text("自动更新")
                } footer: {
                    Text("分钟，App 运行期间检查，最小 \(SourceAutoUpdateStatus.minimumIntervalMinutes)；留空或 0 表示不自动更新。")
                }

                updateStatusSection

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
        .frame(width: 500, height: 440)
        .xdialOpaqueSheetSurface()
    }

    /// What the store currently knows about this source: last update, the automatic-update schedule and
    /// its last failure. Reads the live source so a refresh that lands while the sheet is open shows up.
    @ViewBuilder
    private var updateStatusSection: some View {
        let liveSource = store.library.sources.first { $0.id == existingSource.id } ?? existingSource
        let status = SourceAutoUpdateStatus(source: liveSource, store: store)
        Section("更新状态") {
            LabeledContent("上次更新") {
                if let updatedAt = liveSource.updatedAt, updatedAt > 0 {
                    Text(Date(timeIntervalSince1970: TimeInterval(updatedAt)).formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text("尚未更新过")
                        .foregroundStyle(.secondary)
                }
            }
            if let schedule = status.scheduleText {
                Text(schedule)
                    .font(.callout)
                    .foregroundStyle(status.isScheduleProblem ? XDialTheme.connecting : .secondary)
            } else {
                Text("未开启自动更新。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let failure = status.failureText {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(XDialTheme.failed)
                    .textSelection(.enabled)
            }
        }
    }

    private func save() {
        errorMessage = nil
        let cleanName = name.trimmed
        guard !cleanName.isEmpty else {
            errorMessage = "来源名称不能为空"
            return
        }

        let cleanURL = urlString.trimmed
        if !cleanURL.isEmpty {
            guard let components = URLComponents(string: cleanURL),
                  components.scheme == "http" || components.scheme == "https",
                  !(components.host ?? "").isEmpty else {
                errorMessage = "订阅 URL 无效：需要以 http:// 或 https:// 开头的完整地址"
                return
            }
        }

        let trimmedInterval = autoUpdateMinutesText.trimmed
        let intervalMinutes: Int?
        if trimmedInterval.isEmpty {
            intervalMinutes = nil
        } else if let parsed = Int(trimmedInterval), parsed >= 0 {
            if parsed == 0 {
                intervalMinutes = nil
            } else if parsed < SourceAutoUpdateStatus.minimumIntervalMinutes {
                errorMessage = "自动更新间隔最小 \(SourceAutoUpdateStatus.minimumIntervalMinutes) 分钟；留空或填 0 表示不自动更新"
                return
            } else if parsed > SourceAutoUpdateStatus.maximumIntervalMinutes {
                errorMessage = "自动更新间隔最大 \(SourceAutoUpdateStatus.maximumIntervalMinutes) 分钟（30 天）"
                return
            } else {
                intervalMinutes = parsed
            }
        } else {
            errorMessage = "自动更新间隔需为整数分钟（\(SourceAutoUpdateStatus.minimumIntervalMinutes)–\(SourceAutoUpdateStatus.maximumIntervalMinutes)），留空或填 0 表示不自动更新"
            return
        }
        if intervalMinutes != nil && cleanURL.isEmpty {
            errorMessage = "自动更新需要订阅 URL：请填写订阅地址，或把自动更新间隔留空"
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

// MARK: - New Object ID Rules

/// Shape check for the ID typed for a brand-new object. Whether the ID is free is the store's call
/// (`AppStore.create*` and `XDialLibrary.conflictDescription`), so nothing here knows what already exists.
enum EditorIDRules {
    /// The ID alphabet of `core/model` validation.
    static func isWellFormed(_ id: String) -> Bool {
        id.range(of: "^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$", options: .regularExpression) != nil
    }

    /// Explains why `id` cannot be used for a new object of `kind`, or returns nil when it can.
    /// A taken ID is reported with the same wording `AppStore.create*` fails with.
    @MainActor
    static func newIDProblem(_ id: String, kind: XDialObjectKind, store: AppStore) -> String? {
        if id.isEmpty {
            return "\(kind.displayName) ID 不能为空"
        }
        if !isWellFormed(id) {
            return "\(kind.displayName) ID 只能用字母、数字和 . _ : -，以字母或数字开头，最长 128 个字符"
        }
        if !store.isObjectIDAvailable(id, kind: kind),
           let existing = store.library.conflictDescription(forID: id, kind: kind) {
            return AppStoreError.objectIDConflict(kind: kind, id: id, existing: existing).localizedDescription
        }
        return nil
    }
}

// MARK: - SSH Private Key

/// Framing checks for a PEM private key pasted into the SSH line editor. The engine receives the stored
/// text verbatim, so every line break has to survive and an incomplete block is rejected up front.
enum SSHPrivateKeyPEM {
    /// The same test `core/compiler` uses to tell a private key from a password.
    static func looksLikePrivateKey(_ secret: String) -> Bool {
        secret.contains("-----BEGIN")
    }

    /// Normalises line endings, indentation and surrounding blank lines, then checks that the text is one
    /// complete `-----BEGIN … PRIVATE KEY-----` / `-----END … PRIVATE KEY-----` block.
    /// Returns the text to store, or the reason it cannot be used.
    static func normalized(_ raw: String) -> (pem: String?, problem: String?) {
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
            return (nil, "私钥不能为空：请粘贴私钥文件的全文")
        }

        let beginPrefix = "-----BEGIN "
        let dashes = "-----"
        guard firstLine.hasPrefix(beginPrefix) else {
            return (nil, "私钥要以 -----BEGIN … PRIVATE KEY----- 这一行开头，请粘贴私钥文件的全文")
        }
        if lines.count == 1 {
            return (nil, firstLine.contains("-----END")
                ? "私钥的换行丢了（全部挤在一行）：请直接从密钥文件复制全文，保留每一行"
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
}

// MARK: - Source Auto-Update Status

/// Display-only description of a source's automatic update, shared by the source list and the source editor.
/// Scheduling lives in `AppStore`; this only words what the store says (interval floor, next due date
/// including the back-off after a failure, last failure).
struct SourceAutoUpdateStatus {
    /// Bounds enforced by the source editor. The lower one is the store's own floor.
    static let minimumIntervalMinutes = Int(AppStore.subscriptionAutoUpdateMinimumInterval / 60)
    static let maximumIntervalMinutes = 43_200

    /// Schedule line, `nil` when automatic update is off.
    let scheduleText: String?
    /// The schedule is configured but cannot run as it stands.
    let isScheduleProblem: Bool
    /// "上次自动更新失败：…", `nil` when the last automatic update did not fail.
    let failureText: String?

    @MainActor
    init(source: XDialSource, store: AppStore, now: Date = Date()) {
        let failure = store.subscriptionAutoUpdateErrors[source.id]
        failureText = failure.map { "上次自动更新失败：\($0)（会自动重试）" }

        guard let minutes = source.autoUpdateIntervalMinutes, minutes > 0 else {
            scheduleText = nil
            isScheduleProblem = false
            return
        }
        // A library written by an older build or by hand may hold less than the floor; the store then
        // runs at the floor, so that is what gets described.
        let every = Self.intervalDescription(minutes: max(minutes, Self.minimumIntervalMinutes))
        guard let next = store.nextSubscriptionAutoUpdateDate(forSourceID: source.id) else {
            // With an interval set, the store has no due date only when there is no http(s) URL to download.
            scheduleText = "设置了\(every)自动更新，但没有可下载的订阅地址，不会执行。"
            isScheduleProblem = true
            return
        }
        isScheduleProblem = false
        let prefix = "\(every)自动更新（App 运行期间）"
        if next <= now {
            scheduleText = "\(prefix)· 即将更新"
        } else {
            // After a failure this is the retry time the store backed off to.
            let label = failure == nil ? "下次" : "下次重试"
            scheduleText = "\(prefix)· \(label) \(next.formatted(date: .abbreviated, time: .shortened))"
        }
    }

    private static func intervalDescription(minutes: Int) -> String {
        if minutes % 1_440 == 0 {
            return "每 \(minutes / 1_440) 天"
        }
        if minutes % 60 == 0 {
            return "每 \(minutes / 60) 小时"
        }
        return "每 \(minutes) 分钟"
    }
}

// MARK: - Helpers

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }

    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Keeps the stored optional when the switch still means the same thing (`nil` counts as `defaultValue`),
/// so merely opening and saving an object never turns an unset flag into an explicit one.
private func mergedFlag(_ newValue: Bool, original: Bool?, defaultValue: Bool) -> Bool? {
    newValue == (original ?? defaultValue) ? original : newValue
}

/// Loose check for sing-box duration strings such as `30s`, `5m`, `1h30m` or `1d`.
private func isPlausibleDuration(_ raw: String) -> Bool {
    raw.range(of: "^([0-9]+(\\.[0-9]+)?(ns|us|µs|ms|s|m|h|d))+$", options: .regularExpression) != nil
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

/// One entry per line; commas are part of the entry.
private func parseLineList(_ raw: String) -> [String]? {
    let items = raw
        .components(separatedBy: CharacterSet.newlines)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return items.isEmpty ? nil : items
}
