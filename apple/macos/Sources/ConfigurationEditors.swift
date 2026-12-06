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

                TextField("来源名称（例如 公司节点 / 机场 A）", text: $sourceName)

                if mode == .url {
                    TextField("订阅 URL（https://...）", text: $urlString)
                        .autocorrectionDisabled()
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
            .navigationTitle("导入订阅")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.isBusy ? "导入中..." : "导入") {
                        Task { await performImport() }
                    }
                    .disabled(store.isBusy || !canSubmit)
                }
            }
        }
        .frame(minWidth: 480, minHeight: 380)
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

        _id = State(initialValue: line?.id ?? "line-\(UUID().uuidString.prefix(6).lowercased())")
        _name = State(initialValue: line?.name ?? "")
        _type = State(initialValue: line?.type ?? XDialConstants.lineTypeVLESS)
        _enabled = State(initialValue: line?.enabled ?? true)
        _server = State(initialValue: line?.server ?? "")
        _serverPortText = State(initialValue: line?.serverPort.map(String.init) ?? "443")
        _username = State(initialValue: line?.username ?? "")
        _secretInput = State(initialValue: line?.credentialRef.flatMap { store.credentials[$0] } ?? "")
        _uuid = State(initialValue: line?.uuid ?? "")
        _method = State(initialValue: line?.method ?? "aes-256-gcm")

        _tlsEnabled = State(initialValue: line?.tls?.enabled ?? true)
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
            .navigationTitle(existingLine == nil ? "新建线路" : "编辑线路")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
        .frame(minWidth: 520, minHeight: 480)
    }

    @ViewBuilder
    private var proxySection: some View {
        Section("服务器与凭据") {
            TextField("服务器地址", text: $server)
            TextField("端口", text: $serverPortText)
            if type == XDialConstants.lineTypeVMess || type == XDialConstants.lineTypeVLESS || type == XDialConstants.lineTypeTUIC {
                TextField("UUID", text: $uuid)
            }
            if type == XDialConstants.lineTypeShadowsocks {
                TextField("加密方式 (method)", text: $method)
            }
            if type == XDialConstants.lineTypeSOCKS || type == XDialConstants.lineTypeHTTP || type == XDialConstants.lineTypeSSH {
                TextField("用户名（可选）", text: $username)
            }
            SecureField("密码 / 密钥（存于钥匙串）", text: $secretInput)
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

    private func save() {
        errorMessage = nil
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(serverPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        var line = existingLine ?? XDialLine(id: cleanID, name: cleanName, type: type)
        line.id = cleanID
        line.name = cleanName
        line.type = type
        line.enabled = enabled
        line.server = cleanServer.isEmpty ? nil : cleanServer
        line.serverPort = port > 0 ? port : nil
        line.username = username.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        line.uuid = uuid.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        line.method = type == XDialConstants.lineTypeShadowsocks ? method.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil

        if line.isEndpoint {
            line.tls = nil
            line.transport = nil
        } else {
            line.tls = tlsEnabled ? XDialTLSOptions(
                enabled: true,
                serverName: tlsServerName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                insecure: tlsInsecure ? true : nil,
                utlsFingerprint: utlsFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ) : nil

            line.transport = transportType.isEmpty ? nil : XDialTransportOptions(
                type: transportType,
                path: transportPath.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                serviceName: transportServiceName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            )
        }

        var extraSecretForKeychain: String? = secretInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        var extraTOTP: String?

        if type == XDialConstants.lineTypeOpenConnect {
            line.openconnect = XDialOpenConnectOptions(
                flavor: ocFlavor.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "anyconnect",
                authGroup: ocAuthGroup.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                noUDP: ocNoUDP ? true : nil,
                totpCredentialRef: line.openconnect?.totpCredentialRef,
                tokenMode: ocTokenMode.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                domains: parseCommaList(ocDomainsText)
            )
            extraTOTP = totpSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        } else {
            line.openconnect = nil
        }

        if type == XDialConstants.lineTypeTailscale {
            var authKeyRef = line.tailscale?.authKeyRef
            if let authSecret = extraSecretForKeychain {
                authKeyRef = authKeyRef ?? "line:\(cleanID):ts-auth"
                try? store.setCredential(authSecret, forRef: authKeyRef!)
                extraSecretForKeychain = nil
            }
            line.tailscale = XDialTailscaleOptions(
                controlURL: tsControlURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                hostname: tsHostname.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                acceptRoutes: tsAcceptRoutes,
                exitNode: tsExitNode.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                exitNodeAllowLAN: tsExitNodeAllowLAN,
                authKeyRef: authKeyRef,
                ephemeral: tsEphemeral,
                domains: parseCommaList(tsDomainsText)
            )
        } else {
            line.tailscale = nil
        }

        if type == XDialConstants.lineTypeWireGuard {
            let privRef = line.wireguard?.privateKeyRef ?? "line:\(cleanID):wg-priv"
            if let priv = wgPrivateKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                try? store.setCredential(priv, forRef: privRef)
            }
            let peerPort = UInt16(wgPeerPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 51820
            line.wireguard = XDialWireGuardOptions(
                localAddress: parseCommaList(wgLocalAddressText) ?? ["10.0.0.2/32"],
                privateKeyRef: privRef,
                peers: [
                    XDialWireGuardPeer(
                        server: wgPeerServer.trimmingCharacters(in: .whitespacesAndNewlines),
                        serverPort: peerPort,
                        publicKey: wgPeerPublicKey.trimmingCharacters(in: .whitespacesAndNewlines),
                        allowedIPs: ["0.0.0.0/0", "::/0"]
                    )
                ]
            )
            extraSecretForKeychain = nil
        } else {
            line.wireguard = nil
        }

        do {
            try store.upsertLine(line, secret: extraSecretForKeychain, totpSecret: extraTOTP)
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
    @State private var selectedMembers: Set<String>
    @State private var followSourceID: String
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
        _testURL = State(initialValue: existingGroup?.testURL ?? "https://www.gstatic.com/generate_204")
        _interval = State(initialValue: existingGroup?.interval ?? "5m")
        _toleranceText = State(initialValue: existingGroup?.toleranceMS.map(String.init) ?? "50")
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
                }

                if mode == XDialConstants.groupModeURLTest {
                    Section("测速参数") {
                        TextField("Test URL", text: $testURL)
                        TextField("间隔（例如 5m）", text: $interval)
                        TextField("容差 (ms)", text: $toleranceText)
                    }
                }

                Section("固定成员") {
                    if mode == XDialConstants.groupModeSelector {
                        memberToggleRow(id: XDialConstants.lineDirect, title: "直连 (direct)")
                    }
                    ForEach(store.library.lines) { line in
                        if mode == XDialConstants.groupModeURLTest &&
                           (line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale) {
                            EmptyView()
                        } else {
                            memberToggleRow(id: line.id, title: "\(line.name) (\(line.type))")
                        }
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
            .navigationTitle(existingGroup == nil ? "新建线路组" : "编辑线路组")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 460)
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
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let orderedMembers = ([XDialConstants.lineDirect] + store.library.lines.map(\.id))
            .filter { selectedMembers.contains($0) }

        let group = XDialLineGroup(
            id: cleanID,
            name: cleanName,
            mode: mode,
            members: orderedMembers.isEmpty ? nil : orderedMembers,
            followSourceID: followSourceID.nilIfEmpty,
            selected: existingGroup?.selected,
            testURL: mode == XDialConstants.groupModeURLTest ? testURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            interval: mode == XDialConstants.groupModeURLTest ? interval.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            toleranceMS: mode == XDialConstants.groupModeURLTest ? UInt16(toleranceText) : nil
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
            .navigationTitle(existingRuleSet == nil ? "新建规则集" : "编辑规则集")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
        .frame(minWidth: 500, minHeight: 500)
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
        let ports = parseMultiList(portsText)?.compactMap { UInt16($0) }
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
            ports: kind == XDialConstants.ruleSetInline ? (ports?.isEmpty == false ? ports : nil) : nil,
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
