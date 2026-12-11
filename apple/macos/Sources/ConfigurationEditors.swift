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
    /// Set by the first press of "导入": from then on the problems follow what is typed.
    @State private var hasAttemptedImport = false
    /// This sheet's import is running. It cannot be cancelled (the store finishes it whether or not
    /// the sheet is still there), so the sheet cannot be closed meanwhile either.
    @State private var isImporting = false
    /// Imported and on the way out: "导入" must not run a second import during the closing animation.
    @State private var isClosing = false

    enum ImportMode: String, CaseIterable, Identifiable {
        case url = "订阅链接"
        case text = "粘贴文本"

        var id: String { rawValue }
    }

    var body: some View {
        let problems = hasAttemptedImport ? currentProblems : []
        return NavigationStack {
            Form {
                Picker("导入方式", selection: $mode) {
                    ForEach(ImportMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                LabeledContent("来源名称") {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("", text: $sourceName, prompt: Text("例如 公司线路 / 机场 A"))
                            .labelsHidden()
                            .multilineTextAlignment(.leading)
                            .textFieldStyle(.roundedBorder)
                        EditorProblemCaption(problems, .name)
                        if let existing = existingSourceImport {
                            Label(existing.note, systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption)
                                .foregroundStyle(XDialTheme.connecting)
                                // The form right-aligns what sits beside a label; wrapped lines start on the left.
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if mode == .url {
                    LabeledContent("订阅 URL") {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("", text: $urlString, prompt: Text("https://..."))
                                .labelsHidden()
                                .multilineTextAlignment(.leading)
                                .textFieldStyle(.roundedBorder)
                                .autocorrectionDisabled()
                            EditorProblemCaption(problems, .url)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("粘贴 Clash YAML、Surge 配置，或 URI / Base64 格式的分享链接")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $rawContent)
                            .font(.system(.callout, design: .monospaced))
                            .frame(minHeight: 160)
                        EditorProblemCaption(problems, .extra)
                    }
                }

                Toggle(isOn: $linesOnly) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("仅导入线路")
                        // What a lines-only import really creates, named after the source (shared wording).
                        Text(XDialImportCopy.linesOnlyNote(sourceName: sourceName))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if isImporting {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在导入…完成前不能取消。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(XDialTheme.failed)
                        .font(.callout)
                        .textSelection(.enabled)
                }
            }
            .disabled(isImporting || isClosing)
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .navigationTitle("导入订阅")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Closing would not stop the import: it is not offered while one runs.
                    Button("取消") { close() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isImporting || isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isImporting ? "正在导入…" : "导入") {
                        Task { await performImport() }
                    }
                    // Another import or refresh of the store's may be running as well.
                    .disabled(isImporting || isClosing || store.isBusy)
                    .help(store.isBusy && !isImporting && !isClosing ? "正在进行别的导入或刷新，完成后再导入" : "")
                }
            }
        }
        .xdialSheetFrame(width: 520, height: mode == .url ? 430 : 560)
        .xdialOpaqueSheetSurface()
        .interactiveDismissDisabled(isImporting)
    }

    /// The source this import creates, checked with the same rules as the source editor; an import by
    /// link needs the link, an import of text needs the text.
    private var currentProblems: [XDialEditorProblem] {
        let cleanName = sourceName.trimmed
        let cleanURL = urlString.trimmed
        var problems: [XDialEditorProblem] = []
        if mode == .url, let problem = XDialEditorValidation.httpURLProblem(cleanURL, label: "订阅地址") {
            problems.append(XDialEditorProblem(.url, problem))
        }
        if mode == .text, rawContent.trimmed.isEmpty {
            problems.append(XDialEditorProblem(.extra, "请粘贴要导入的内容"))
        }
        let source = XDialSource(
            id: "import",
            name: cleanName,
            kind: mode == .url ? XDialConstants.sourceSubscription : XDialConstants.sourceImported,
            url: mode == .url ? cleanURL.nilIfEmpty : nil
        )
        let shared = XDialEditorValidation.problems(for: source, in: store.library)
        return mergingInputProblems(problems, with: shared, supersededFields: [.url])
    }

    /// The source in the library this import would UPDATE instead of making a new one, with what that does
    /// (`XDialImportCopy.existingSource`), from the name and link exactly as `performImport` hands them on.
    /// By link: only once one is typed (the import needs it, and it alone decides the source). Pasted
    /// text: by the name, only once one is typed (the import needs a name here).
    private var existingSourceImport: XDialImportCopy.ExistingSourceImport? {
        let cleanName = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .url:
            let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanURL.isEmpty else { return nil }
            return XDialImportCopy.existingSource(forImportNamed: cleanName, url: cleanURL, in: store.library)
        case .text:
            guard !cleanName.isEmpty else { return nil }
            return XDialImportCopy.existingSource(forImportNamed: cleanName, url: nil, in: store.library)
        }
    }

    private func performImport() async {
        guard !isImporting, !isClosing else { return }
        errorMessage = nil
        hasAttemptedImport = true
        guard currentProblems.isEmpty else { return }
        isImporting = true
        defer { isImporting = false }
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
                // Same path as a download: parsed off the main thread against the latest library, and
                // `store.isBusy` (the "导入中..." button) covers the whole import.
                _ = try await store.importSubscriptionAsync(
                    content: Data(rawContent.utf8),
                    name: cleanName,
                    sourceURL: nil,
                    linesOnly: linesOnly,
                    activateAfterImport: true
                )
            }
            close()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Closes the sheet, once (`isClosing`).
    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }
}

// MARK: - Line Editor Sheet

struct LineEditorSheet: View {
    @Bindable var store: AppStore
    /// The line as the sheet opened it, or as last brought up to date with "载入最新值": what the form
    /// was filled from and what saving merges against (`original` of `XDialEditorMerge.lineUpdate`).
    /// `nil` for a new line. Kept as state, like the two below: the workspace re-creates this view
    /// whenever the library changes, and the baseline must not move with it.
    @State private var baseLine: XDialLine?
    private var existingLine: XDialLine? { baseLine }
    /// The line's secrets as they were when the sheet opened (or was brought up to date), keyed by
    /// credential reference (only those the keychain had). A value still equal to this was not edited,
    /// and saving leaves the stored one alone (`XDialEditorMerge.lineUpdate`).
    @State private var openedSecrets: [String: String]
    /// What `secretInput` was pre-filled with; put back when the protocol returns to the stored one.
    @State private var openedSecretInput: String
    /// Every field as it was filled in from `baseLine`: a field still equal to it is untouched, and
    /// the library differing from it in some field is what "已在别处更新" reports.
    @State private var loadedFields: FormFields
    /// The second and later WireGuard peers of `baseLine`, with whether the keychain had each one's
    /// pre-shared key, taken when the form was filled (`XDialEditorReload.otherPeerSignatures`). The
    /// library's peers differing from these is reported as "已在别处更新" as well; taken again later,
    /// it could not tell that a key went from the keychain meanwhile.
    @State private var loadedPeerSignatures: [XDialEditorReload.PeerSignature]
    /// The protocol "载入最新值" just put into `type`: the `.onChange(of: type)` that follows is not
    /// a switch by the user (`protocolDidChange` leaves the credential fields alone).
    @State private var typeSetByReload: String?
    /// Said by "载入最新值" when the line's protocol (or SSH login) changed elsewhere and a credential
    /// the user had changed was not carried over (`XDialEditorReload.credentialOutcomeOfReload`).
    @State private var reloadCredentialNotice: String?
    /// Saved, or given up, and on the way out: "保存" and "取消" do nothing more, and the store change
    /// the save itself made is not reported as "已在别处更新" during the closing animation.
    @State private var isClosing = false
    @Environment(\.dismiss) private var dismiss

    @State private var id: String
    /// A new line's ID is derived from its name until the user types one of their own.
    @State private var idFollowsName: Bool
    @State private var name: String
    @State private var type: String
    @State private var enabled: Bool
    @State private var server: String
    @State private var serverPortText: String
    @State private var username: String
    @State private var secretInput: String
    /// References of the opened line whose secret the keychain no longer has and that the user gave up
    /// with "不再使用" (offered for optional secrets only): saving drops them (`clearedReferences` of
    /// `XDialEditorMerge.lineUpdate`, matched by name; a value typed into the field afterwards wins).
    /// Without this an untouched empty field keeps its reference and the shared rules ask for it again.
    /// Emptied by a protocol change: the choices were made for the protocol the line had.
    @State private var clearedSecretRefs: Set<String> = []
    /// Set when a protocol change emptied `secretInput` because the field now stands for something else.
    @State private var secretClearedNotice: String?
    @State private var uuid: String
    @State private var method: String
    @State private var flow: String

    // Protocol options
    @State private var ssPlugin: String
    @State private var ssPluginOpts: String
    @State private var vmessSecurity: String
    @State private var vmessAlterIDText: String
    @State private var obfsType: String
    @State private var obfsPasswordInput: String
    @State private var upMbpsText: String
    @State private var downMbpsText: String
    @State private var tuicCongestionControl: String
    @State private var tuicUDPRelayMode: String
    @State private var tuicZeroRTT: Bool

    // Advanced
    @State private var network: String
    @State private var udpOverTCP: Bool
    @State private var muxEnabled: Bool
    @State private var muxProtocol: String
    @State private var muxMaxConnectionsText: String
    @State private var muxPadding: Bool
    @State private var detourID: String

    // TLS & Transport
    @State private var tlsEnabled: Bool
    @State private var tlsServerName: String
    @State private var tlsInsecure: Bool
    @State private var utlsFingerprint: String
    @State private var alpnText: String
    @State private var certificatePEMText: String
    /// The OpenConnect gateway's certificate settings. Kept apart from the proxy TLS fields above (same
    /// `tls` block in the library, different meaning): a CA certificate for the gateway must not turn
    /// into a proxy's "自定义证书" when the protocol is switched, nor the other way round.
    @State private var ocTLSServerName: String
    @State private var ocTLSInsecure: Bool
    @State private var ocCACertificatePEMText: String
    @State private var realityEnabled: Bool
    @State private var realityPublicKey: String
    @State private var realityShortID: String
    @State private var transportType: String
    @State private var transportPath: String
    @State private var transportHostText: String
    @State private var transportHeadersText: String
    @State private var transportServiceName: String
    @State private var wsMaxEarlyDataText: String
    @State private var wsEarlyDataHeaderName: String

    // OpenConnect
    @State private var ocFlavor: String
    @State private var ocAuthGroup: String
    @State private var ocTokenMode: String
    @State private var ocNoUDP: Bool
    @State private var ocDomainsText: String
    @State private var ocReportedOS: String
    @State private var ocUserAgent: String
    @State private var ocDPDInterval: String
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
    @State private var wgMTUText: String
    @State private var wgPeerServer: String
    @State private var wgPeerPortText: String
    @State private var wgPeerPublicKey: String
    @State private var wgPeerAllowedIPsText: String
    @State private var wgPeerKeepaliveText: String
    @State private var wgPeerReservedText: String
    @State private var wgPeerPSKInput: String
    /// Pre-shared keys typed for the second and later peers, by their position in the line as opened.
    /// Those peers have no full form here; only a key that went missing can be entered again.
    @State private var wgExtraPeerPSKInputs: [Int: String] = [:]
    /// Second and later peers (positions in the line as opened) the user removed from the line.
    @State private var wgRemovedExtraPeers: Set<Int> = []

    // SSH: the single credential is either a password or a PEM private key (the compiler tells them apart
    // by the `-----BEGIN` marker). A stored key is never echoed back; it can only be replaced.
    @State private var sshUsesPrivateKey: Bool
    @State private var sshPrivateKeyDraft = ""
    @State private var sshReplacingStoredKey = false

    /// Store errors of the last save (the shared validation's problems are computed, not stored).
    @State private var errorMessage: String?
    /// Set by the first press of "保存": from then on the problems follow what is typed.
    @State private var hasAttemptedSave = false
    /// The line was deleted from the library while this sheet was open; asks what to do with the edit.
    @State private var showDeletedPrompt = false
    /// The form as a line when the sheet opened: "取消" with anything changed since asks first.
    @State private var openedDraft: Draft?
    @State private var showDiscardPrompt = false
    /// What the front-proxy picker may offer; rebuilt when the library changes.
    @State private var exits: ExitAvailabilityTable

    /// The order of the protocol picker; the names are the shared ones.
    private static let supportedLineTypes: [String] = [
        XDialConstants.lineTypeShadowsocks,
        XDialConstants.lineTypeTrojan,
        XDialConstants.lineTypeVMess,
        XDialConstants.lineTypeVLESS,
        XDialConstants.lineTypeHysteria2,
        XDialConstants.lineTypeTUIC,
        XDialConstants.lineTypeAnyTLS,
        XDialConstants.lineTypeSOCKS,
        XDialConstants.lineTypeHTTP,
        XDialConstants.lineTypeSSH,
        XDialConstants.lineTypeOpenConnect,
        XDialConstants.lineTypeTailscale,
        XDialConstants.lineTypeWireGuard
    ]

    /// No shared table: the engine takes these two and the compiler passes any value through.
    private static let tuicUDPRelayChoices = ["native", "quic"]
    private static let networkChoices: [(id: String, title: String)] = [("tcp", "仅 TCP"), ("udp", "仅 UDP")]

    private static func title(for lineType: String) -> String {
        XDialConstants.lineTypeDisplayName(lineType)
    }

    private static let openConnectFlavorTitles: [String: String] = [
        "anyconnect": "Cisco AnyConnect (anyconnect)",
        "gp": "GlobalProtect (gp)",
        "fortinet": "Fortinet (fortinet)",
        "f5": "F5 (f5)",
        "pulse": "Pulse Secure (pulse)",
        "nc": "Juniper Network Connect (nc)"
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

    /// uTLS fingerprints (and Reality, which depends on uTLS) only apply to TCP-based TLS, not to the
    /// QUIC protocols. Same rule as the iOS editor.
    private static func supportsUTLS(_ lineType: String) -> Bool {
        lineType != XDialConstants.lineTypeHysteria2 && lineType != XDialConstants.lineTypeTUIC
    }

    /// Protocols Reality is offered for. A line of another TCP-TLS protocol that already has it
    /// enabled still shows the fields, so it can be reviewed and switched off.
    private static func offersReality(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeVLESS
            || lineType == XDialConstants.lineTypeTrojan
            || lineType == XDialConstants.lineTypeVMess
    }

    /// Only trojan / vmess / vless outbounds read `transport` in `core/compiler`.
    private static func supportsTransport(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeTrojan
            || lineType == XDialConstants.lineTypeVMess
            || lineType == XDialConstants.lineTypeVLESS
    }

    /// ws / http / httpupgrade share path, Host and request headers.
    private static func transportUsesHTTPFields(_ transportType: String) -> Bool {
        transportType == "ws" || transportType == "http" || transportType == "httpupgrade"
    }

    private static func readsMultiplex(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeShadowsocks || supportsTransport(lineType)
    }

    /// Outbounds whose `network` (tcp / udp restriction) the compiler passes on.
    private static func readsNetwork(_ lineType: String) -> Bool {
        switch lineType {
        case XDialConstants.lineTypeShadowsocks,
             XDialConstants.lineTypeTrojan,
             XDialConstants.lineTypeVMess,
             XDialConstants.lineTypeVLESS,
             XDialConstants.lineTypeHysteria2,
             XDialConstants.lineTypeTUIC,
             XDialConstants.lineTypeSOCKS:
            return true
        default:
            return false
        }
    }

    /// `udp_over_tcp` for shadowsocks / socks; the compiler writes it as `udp_over_stream` for tuic.
    private static func readsUDPOverTCP(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeShadowsocks
            || lineType == XDialConstants.lineTypeSOCKS
            || lineType == XDialConstants.lineTypeTUIC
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
        _baseLine = State(initialValue: existingLine)
        // What `XDialEditorMerge.lineUpdate` compares the fields against: a reference whose secret
        // the keychain no longer has is left out (its field shows empty).
        let opened = XDialEditorReload.storedSecrets(of: existingLine, in: store.credentials)
        _openedSecrets = State(initialValue: opened)
        let fields = Self.formFields(for: existingLine, secrets: opened)
        _loadedFields = State(initialValue: fields)
        _loadedPeerSignatures = State(initialValue: XDialEditorReload.otherPeerSignatures(of: existingLine, credentials: store.credentials))
        _openedSecretInput = State(initialValue: fields.secretInput)
        _exits = State(initialValue: ExitAvailabilityTable(library: store.library))
        // A new line starts without an ID: it follows the name as that is typed, and one left empty is
        // generated when saving. The store rejects a taken ID again when the line is created.
        _id = State(initialValue: existingLine?.id ?? "")
        _idFollowsName = State(initialValue: existingLine == nil)
        _name = State(initialValue: fields.name)
        _type = State(initialValue: fields.type)
        _enabled = State(initialValue: fields.enabled)
        _server = State(initialValue: fields.server)
        _serverPortText = State(initialValue: fields.serverPortText)
        _username = State(initialValue: fields.username)
        _secretInput = State(initialValue: fields.secretInput)
        _uuid = State(initialValue: fields.uuid)
        _method = State(initialValue: fields.method)
        _flow = State(initialValue: fields.flow)
        _ssPlugin = State(initialValue: fields.ssPlugin)
        _ssPluginOpts = State(initialValue: fields.ssPluginOpts)
        _vmessSecurity = State(initialValue: fields.vmessSecurity)
        _vmessAlterIDText = State(initialValue: fields.vmessAlterIDText)
        _obfsType = State(initialValue: fields.obfsType)
        _obfsPasswordInput = State(initialValue: fields.obfsPasswordInput)
        _upMbpsText = State(initialValue: fields.upMbpsText)
        _downMbpsText = State(initialValue: fields.downMbpsText)
        _tuicCongestionControl = State(initialValue: fields.tuicCongestionControl)
        _tuicUDPRelayMode = State(initialValue: fields.tuicUDPRelayMode)
        _tuicZeroRTT = State(initialValue: fields.tuicZeroRTT)
        _network = State(initialValue: fields.network)
        _udpOverTCP = State(initialValue: fields.udpOverTCP)
        _muxEnabled = State(initialValue: fields.muxEnabled)
        _muxProtocol = State(initialValue: fields.muxProtocol)
        _muxMaxConnectionsText = State(initialValue: fields.muxMaxConnectionsText)
        _muxPadding = State(initialValue: fields.muxPadding)
        _detourID = State(initialValue: fields.detourID)
        _tlsEnabled = State(initialValue: fields.tlsEnabled)
        _tlsServerName = State(initialValue: fields.tlsServerName)
        _tlsInsecure = State(initialValue: fields.tlsInsecure)
        _utlsFingerprint = State(initialValue: fields.utlsFingerprint)
        _alpnText = State(initialValue: fields.alpnText)
        _certificatePEMText = State(initialValue: fields.certificatePEMText)
        _ocTLSServerName = State(initialValue: fields.ocTLSServerName)
        _ocTLSInsecure = State(initialValue: fields.ocTLSInsecure)
        _ocCACertificatePEMText = State(initialValue: fields.ocCACertificatePEMText)
        _realityEnabled = State(initialValue: fields.realityEnabled)
        _realityPublicKey = State(initialValue: fields.realityPublicKey)
        _realityShortID = State(initialValue: fields.realityShortID)
        _transportType = State(initialValue: fields.transportType)
        _transportPath = State(initialValue: fields.transportPath)
        _transportHostText = State(initialValue: fields.transportHostText)
        _transportHeadersText = State(initialValue: fields.transportHeadersText)
        _transportServiceName = State(initialValue: fields.transportServiceName)
        _wsMaxEarlyDataText = State(initialValue: fields.wsMaxEarlyDataText)
        _wsEarlyDataHeaderName = State(initialValue: fields.wsEarlyDataHeaderName)
        _ocFlavor = State(initialValue: fields.ocFlavor)
        _ocAuthGroup = State(initialValue: fields.ocAuthGroup)
        _ocTokenMode = State(initialValue: fields.ocTokenMode)
        _ocNoUDP = State(initialValue: fields.ocNoUDP)
        _ocDomainsText = State(initialValue: fields.ocDomainsText)
        _ocReportedOS = State(initialValue: fields.ocReportedOS)
        _ocUserAgent = State(initialValue: fields.ocUserAgent)
        _ocDPDInterval = State(initialValue: fields.ocDPDInterval)
        _totpSecretInput = State(initialValue: fields.totpSecretInput)
        _ocCookieInput = State(initialValue: fields.ocCookieInput)
        _tsControlURL = State(initialValue: fields.tsControlURL)
        _tsHostname = State(initialValue: fields.tsHostname)
        _tsAcceptRoutes = State(initialValue: fields.tsAcceptRoutes)
        _tsExitNode = State(initialValue: fields.tsExitNode)
        _tsExitNodeAllowLAN = State(initialValue: fields.tsExitNodeAllowLAN)
        _tsEphemeral = State(initialValue: fields.tsEphemeral)
        _tsDomainsText = State(initialValue: fields.tsDomainsText)
        _wgLocalAddressText = State(initialValue: fields.wgLocalAddressText)
        _wgPrivateKeyInput = State(initialValue: fields.wgPrivateKeyInput)
        _wgMTUText = State(initialValue: fields.wgMTUText)
        _wgPeerServer = State(initialValue: fields.wgPeerServer)
        _wgPeerPortText = State(initialValue: fields.wgPeerPortText)
        _wgPeerPublicKey = State(initialValue: fields.wgPeerPublicKey)
        _wgPeerAllowedIPsText = State(initialValue: fields.wgPeerAllowedIPsText)
        _wgPeerKeepaliveText = State(initialValue: fields.wgPeerKeepaliveText)
        _wgPeerReservedText = State(initialValue: fields.wgPeerReservedText)
        _wgPeerPSKInput = State(initialValue: fields.wgPeerPSKInput)
        _sshUsesPrivateKey = State(initialValue: fields.sshUsesPrivateKey)
    }

    /// What the form shows for a line: every field the sheet has, as filled in when it opens.
    private struct FormFields: Equatable {
        var name: String
        var type: String
        var enabled: Bool
        var server: String
        var serverPortText: String
        var username: String
        var secretInput: String
        var uuid: String
        var method: String
        var flow: String
        var ssPlugin: String
        var ssPluginOpts: String
        var vmessSecurity: String
        var vmessAlterIDText: String
        var obfsType: String
        var obfsPasswordInput: String
        var upMbpsText: String
        var downMbpsText: String
        var tuicCongestionControl: String
        var tuicUDPRelayMode: String
        var tuicZeroRTT: Bool
        var network: String
        var udpOverTCP: Bool
        var muxEnabled: Bool
        var muxProtocol: String
        var muxMaxConnectionsText: String
        var muxPadding: Bool
        var detourID: String
        var tlsEnabled: Bool
        var tlsServerName: String
        var tlsInsecure: Bool
        var utlsFingerprint: String
        var alpnText: String
        var certificatePEMText: String
        var ocTLSServerName: String
        var ocTLSInsecure: Bool
        var ocCACertificatePEMText: String
        var realityEnabled: Bool
        var realityPublicKey: String
        var realityShortID: String
        var transportType: String
        var transportPath: String
        var transportHostText: String
        var transportHeadersText: String
        var transportServiceName: String
        var wsMaxEarlyDataText: String
        var wsEarlyDataHeaderName: String
        var ocFlavor: String
        var ocAuthGroup: String
        var ocTokenMode: String
        var ocNoUDP: Bool
        var ocDomainsText: String
        var ocReportedOS: String
        var ocUserAgent: String
        var ocDPDInterval: String
        var totpSecretInput: String
        var ocCookieInput: String
        var tsControlURL: String
        var tsHostname: String
        var tsAcceptRoutes: Bool
        var tsExitNode: String
        var tsExitNodeAllowLAN: Bool
        var tsEphemeral: Bool
        var tsDomainsText: String
        var wgLocalAddressText: String
        var wgPrivateKeyInput: String
        var wgMTUText: String
        var wgPeerServer: String
        var wgPeerPortText: String
        var wgPeerPublicKey: String
        var wgPeerAllowedIPsText: String
        var wgPeerKeepaliveText: String
        var wgPeerReservedText: String
        var wgPeerPSKInput: String
        var sshUsesPrivateKey: Bool
    }

    /// The form filled in from `line` (`nil`: a new line, with the new-line defaults) and its stored
    /// `secrets` (`XDialEditorReload.storedSecrets`).
    private static func formFields(for line: XDialLine?, secrets: [String: String]) -> FormFields {
        let lineType = line?.type ?? XDialConstants.lineTypeVLESS
        let storedSecret = line?.credentialRef.flatMap { secrets[$0] } ?? ""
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
            initialSecret = line?.tailscale?.authKeyRef.flatMap { secrets[$0] } ?? ""
        case XDialConstants.lineTypeWireGuard:
            initialUUID = ""
            initialSecret = ""
        case XDialConstants.lineTypeSSH:
            initialUUID = ""
            // A stored private key stays out of every text field.
            initialSecret = XDialEditorValidation.looksLikeSSHPrivateKey(storedSecret) ? "" : storedSecret
        default:
            initialUUID = ""
            initialSecret = storedSecret
        }

        let initialTLSEnabled: Bool
        if let line {
            initialTLSEnabled = Self.effectiveTLSEnabled(line.tls)
        } else {
            initialTLSEnabled = Self.defaultTLSEnabled(for: lineType)
        }
        // `tls` of an OpenConnect line is about the gateway; of any other line, about the proxy.
        let openedOpenConnectTLS = lineType == XDialConstants.lineTypeOpenConnect ? line?.tls : nil
        let openedProxyTLS = lineType == XDialConstants.lineTypeOpenConnect ? nil : line?.tls
        // The compiler treats a missing flag as false, so an existing line must open with what it really
        // runs with; only brand-new lines get the friendlier "on" defaults.
        let newLineDefault = line == nil
        let firstPeer = line?.wireguard?.peers.first
        // A new peer routes everything through the tunnel unless told otherwise.
        let initialAllowedIPs = firstPeer.map { $0.allowedIPs ?? [] } ?? ["0.0.0.0/0", "::/0"]

        return FormFields(
            name: line?.name ?? "",
            type: lineType,
            enabled: line?.enabled ?? true,
            server: line?.server ?? "",
            // Existing lines show what is stored (OpenConnect may legitimately have no port); a new line
            // is pre-filled with its protocol's well-known port, where it has one. Only a pre-fill: an
            // empty port is reported when saving, never filled in silently.
            serverPortText: line.map { $0.serverPort.map(String.init) ?? "" }
                ?? XDialEditorValidation.defaultPortText(forLineType: lineType),
            username: line?.username ?? "",
            secretInput: initialSecret,
            uuid: initialUUID,
            method: line?.method ?? "aes-256-gcm",
            flow: line?.flow ?? "",
            ssPlugin: line?.plugin ?? "",
            ssPluginOpts: line?.pluginOpts ?? "",
            vmessSecurity: line?.security ?? "",
            vmessAlterIDText: line?.alterID.map(String.init) ?? "",
            obfsType: line?.obfsType ?? "",
            obfsPasswordInput: line?.obfsPasswordRef.flatMap { secrets[$0] } ?? "",
            upMbpsText: line?.upMbps.map(String.init) ?? "",
            downMbpsText: line?.downMbps.map(String.init) ?? "",
            tuicCongestionControl: line?.congestionControl ?? "",
            tuicUDPRelayMode: line?.udpRelayMode ?? "",
            tuicZeroRTT: line?.zeroRTTHandshake ?? false,
            network: line?.network ?? "",
            udpOverTCP: line?.udpOverTCP ?? false,
            muxEnabled: line?.multiplex?.enabled ?? false,
            muxProtocol: line?.multiplex?.protocolName ?? "",
            muxMaxConnectionsText: line?.multiplex?.maxConnections.map(String.init) ?? "",
            muxPadding: line?.multiplex?.padding ?? false,
            detourID: line?.detourTargetID ?? "",
            tlsEnabled: initialTLSEnabled,
            tlsServerName: openedProxyTLS?.serverName ?? "",
            tlsInsecure: openedProxyTLS?.insecure ?? false,
            utlsFingerprint: line?.tls?.utlsFingerprint ?? "",
            alpnText: (line?.tls?.alpn ?? []).joined(separator: ", "),
            certificatePEMText: openedProxyTLS?.certificatePEM ?? "",
            ocTLSServerName: openedOpenConnectTLS?.serverName ?? "",
            ocTLSInsecure: openedOpenConnectTLS?.insecure ?? false,
            ocCACertificatePEMText: openedOpenConnectTLS?.certificatePEM ?? "",
            realityEnabled: line?.tls?.reality?.enabled ?? false,
            realityPublicKey: line?.tls?.reality?.publicKey ?? "",
            realityShortID: line?.tls?.reality?.shortID ?? "",
            transportType: line?.transport?.type ?? "",
            transportPath: line?.transport?.path ?? "",
            transportHostText: (line?.transport?.host ?? []).joined(separator: ", "),
            transportHeadersText: Self.headersText(line?.transport?.headers),
            transportServiceName: line?.transport?.serviceName ?? "",
            wsMaxEarlyDataText: line?.transport?.maxEarlyData.map(String.init) ?? "",
            wsEarlyDataHeaderName: line?.transport?.earlyDataHeaderName ?? "",
            ocFlavor: line?.openconnect?.flavor ?? "",
            ocAuthGroup: line?.openconnect?.authGroup ?? "",
            ocTokenMode: line?.openconnect?.tokenMode ?? "",
            ocNoUDP: line?.openconnect?.noUDP ?? false,
            ocDomainsText: (line?.openconnect?.domains ?? []).joined(separator: ", "),
            ocReportedOS: line?.openconnect?.reportedOS ?? "",
            ocUserAgent: line?.openconnect?.userAgent ?? "",
            ocDPDInterval: line?.openconnect?.dpdInterval ?? "",
            totpSecretInput: line?.openconnect?.totpCredentialRef.flatMap { secrets[$0] } ?? "",
            ocCookieInput: line?.openconnect?.cookieRef.flatMap { secrets[$0] } ?? "",
            tsControlURL: line?.tailscale?.controlURL ?? "",
            tsHostname: line?.tailscale?.hostname ?? "",
            tsAcceptRoutes: line?.tailscale?.acceptRoutes ?? newLineDefault,
            tsExitNode: line?.tailscale?.exitNode ?? "",
            tsExitNodeAllowLAN: line?.tailscale?.exitNodeAllowLAN ?? newLineDefault,
            tsEphemeral: line?.tailscale?.ephemeral ?? false,
            tsDomainsText: (line?.tailscale?.domains ?? []).joined(separator: ", "),
            // The tunnel address comes from the server's configuration; a made-up default would save a
            // line that cannot work, so a new one starts empty (the field's prompt shows the format).
            wgLocalAddressText: (line?.wireguard?.localAddress ?? []).joined(separator: ", "),
            wgPrivateKeyInput: line?.wireguard.flatMap { secrets[$0.privateKeyRef] } ?? "",
            wgMTUText: line?.wireguard?.mtu.map(String.init) ?? "",
            wgPeerServer: firstPeer?.server ?? "",
            wgPeerPortText: firstPeer.map { String($0.serverPort) } ?? "51820",
            wgPeerPublicKey: firstPeer?.publicKey ?? "",
            wgPeerAllowedIPsText: initialAllowedIPs.joined(separator: ", "),
            wgPeerKeepaliveText: firstPeer?.persistentKeepalive.map(String.init) ?? "",
            wgPeerReservedText: (firstPeer?.reserved ?? []).map(String.init).joined(separator: ", "),
            wgPeerPSKInput: firstPeer?.preSharedKeyRef.flatMap { secrets[$0] } ?? "",
            sshUsesPrivateKey: lineType == XDialConstants.lineTypeSSH && XDialEditorValidation.looksLikeSSHPrivateKey(storedSecret)
        )
    }

    /// Every field still showing what it was loaded with (`loaded`) takes its value from `next`; a
    /// field the user changed keeps what they typed.
    private func takeUntouchedFields(from next: FormFields, loaded: FormFields) {
        if name == loaded.name {
            name = next.name
        }
        if type == loaded.type {
            type = next.type
        }
        if enabled == loaded.enabled {
            enabled = next.enabled
        }
        if server == loaded.server {
            server = next.server
        }
        if serverPortText == loaded.serverPortText {
            serverPortText = next.serverPortText
        }
        if username == loaded.username {
            username = next.username
        }
        if secretInput == loaded.secretInput {
            secretInput = next.secretInput
        }
        if uuid == loaded.uuid {
            uuid = next.uuid
        }
        if method == loaded.method {
            method = next.method
        }
        if flow == loaded.flow {
            flow = next.flow
        }
        if ssPlugin == loaded.ssPlugin {
            ssPlugin = next.ssPlugin
        }
        if ssPluginOpts == loaded.ssPluginOpts {
            ssPluginOpts = next.ssPluginOpts
        }
        if vmessSecurity == loaded.vmessSecurity {
            vmessSecurity = next.vmessSecurity
        }
        if vmessAlterIDText == loaded.vmessAlterIDText {
            vmessAlterIDText = next.vmessAlterIDText
        }
        if obfsType == loaded.obfsType {
            obfsType = next.obfsType
        }
        if obfsPasswordInput == loaded.obfsPasswordInput {
            obfsPasswordInput = next.obfsPasswordInput
        }
        if upMbpsText == loaded.upMbpsText {
            upMbpsText = next.upMbpsText
        }
        if downMbpsText == loaded.downMbpsText {
            downMbpsText = next.downMbpsText
        }
        if tuicCongestionControl == loaded.tuicCongestionControl {
            tuicCongestionControl = next.tuicCongestionControl
        }
        if tuicUDPRelayMode == loaded.tuicUDPRelayMode {
            tuicUDPRelayMode = next.tuicUDPRelayMode
        }
        if tuicZeroRTT == loaded.tuicZeroRTT {
            tuicZeroRTT = next.tuicZeroRTT
        }
        if network == loaded.network {
            network = next.network
        }
        if udpOverTCP == loaded.udpOverTCP {
            udpOverTCP = next.udpOverTCP
        }
        if muxEnabled == loaded.muxEnabled {
            muxEnabled = next.muxEnabled
        }
        if muxProtocol == loaded.muxProtocol {
            muxProtocol = next.muxProtocol
        }
        if muxMaxConnectionsText == loaded.muxMaxConnectionsText {
            muxMaxConnectionsText = next.muxMaxConnectionsText
        }
        if muxPadding == loaded.muxPadding {
            muxPadding = next.muxPadding
        }
        if detourID == loaded.detourID {
            detourID = next.detourID
        }
        if tlsEnabled == loaded.tlsEnabled {
            tlsEnabled = next.tlsEnabled
        }
        if tlsServerName == loaded.tlsServerName {
            tlsServerName = next.tlsServerName
        }
        if tlsInsecure == loaded.tlsInsecure {
            tlsInsecure = next.tlsInsecure
        }
        if utlsFingerprint == loaded.utlsFingerprint {
            utlsFingerprint = next.utlsFingerprint
        }
        if alpnText == loaded.alpnText {
            alpnText = next.alpnText
        }
        if certificatePEMText == loaded.certificatePEMText {
            certificatePEMText = next.certificatePEMText
        }
        if ocTLSServerName == loaded.ocTLSServerName {
            ocTLSServerName = next.ocTLSServerName
        }
        if ocTLSInsecure == loaded.ocTLSInsecure {
            ocTLSInsecure = next.ocTLSInsecure
        }
        if ocCACertificatePEMText == loaded.ocCACertificatePEMText {
            ocCACertificatePEMText = next.ocCACertificatePEMText
        }
        if realityEnabled == loaded.realityEnabled {
            realityEnabled = next.realityEnabled
        }
        if realityPublicKey == loaded.realityPublicKey {
            realityPublicKey = next.realityPublicKey
        }
        if realityShortID == loaded.realityShortID {
            realityShortID = next.realityShortID
        }
        if transportType == loaded.transportType {
            transportType = next.transportType
        }
        if transportPath == loaded.transportPath {
            transportPath = next.transportPath
        }
        if transportHostText == loaded.transportHostText {
            transportHostText = next.transportHostText
        }
        if transportHeadersText == loaded.transportHeadersText {
            transportHeadersText = next.transportHeadersText
        }
        if transportServiceName == loaded.transportServiceName {
            transportServiceName = next.transportServiceName
        }
        if wsMaxEarlyDataText == loaded.wsMaxEarlyDataText {
            wsMaxEarlyDataText = next.wsMaxEarlyDataText
        }
        if wsEarlyDataHeaderName == loaded.wsEarlyDataHeaderName {
            wsEarlyDataHeaderName = next.wsEarlyDataHeaderName
        }
        if ocFlavor == loaded.ocFlavor {
            ocFlavor = next.ocFlavor
        }
        if ocAuthGroup == loaded.ocAuthGroup {
            ocAuthGroup = next.ocAuthGroup
        }
        if ocTokenMode == loaded.ocTokenMode {
            ocTokenMode = next.ocTokenMode
        }
        if ocNoUDP == loaded.ocNoUDP {
            ocNoUDP = next.ocNoUDP
        }
        if ocDomainsText == loaded.ocDomainsText {
            ocDomainsText = next.ocDomainsText
        }
        if ocReportedOS == loaded.ocReportedOS {
            ocReportedOS = next.ocReportedOS
        }
        if ocUserAgent == loaded.ocUserAgent {
            ocUserAgent = next.ocUserAgent
        }
        if ocDPDInterval == loaded.ocDPDInterval {
            ocDPDInterval = next.ocDPDInterval
        }
        if totpSecretInput == loaded.totpSecretInput {
            totpSecretInput = next.totpSecretInput
        }
        if ocCookieInput == loaded.ocCookieInput {
            ocCookieInput = next.ocCookieInput
        }
        if tsControlURL == loaded.tsControlURL {
            tsControlURL = next.tsControlURL
        }
        if tsHostname == loaded.tsHostname {
            tsHostname = next.tsHostname
        }
        if tsAcceptRoutes == loaded.tsAcceptRoutes {
            tsAcceptRoutes = next.tsAcceptRoutes
        }
        if tsExitNode == loaded.tsExitNode {
            tsExitNode = next.tsExitNode
        }
        if tsExitNodeAllowLAN == loaded.tsExitNodeAllowLAN {
            tsExitNodeAllowLAN = next.tsExitNodeAllowLAN
        }
        if tsEphemeral == loaded.tsEphemeral {
            tsEphemeral = next.tsEphemeral
        }
        if tsDomainsText == loaded.tsDomainsText {
            tsDomainsText = next.tsDomainsText
        }
        if wgLocalAddressText == loaded.wgLocalAddressText {
            wgLocalAddressText = next.wgLocalAddressText
        }
        if wgPrivateKeyInput == loaded.wgPrivateKeyInput {
            wgPrivateKeyInput = next.wgPrivateKeyInput
        }
        if wgMTUText == loaded.wgMTUText {
            wgMTUText = next.wgMTUText
        }
        if wgPeerServer == loaded.wgPeerServer {
            wgPeerServer = next.wgPeerServer
        }
        if wgPeerPortText == loaded.wgPeerPortText {
            wgPeerPortText = next.wgPeerPortText
        }
        if wgPeerPublicKey == loaded.wgPeerPublicKey {
            wgPeerPublicKey = next.wgPeerPublicKey
        }
        if wgPeerAllowedIPsText == loaded.wgPeerAllowedIPsText {
            wgPeerAllowedIPsText = next.wgPeerAllowedIPsText
        }
        if wgPeerKeepaliveText == loaded.wgPeerKeepaliveText {
            wgPeerKeepaliveText = next.wgPeerKeepaliveText
        }
        if wgPeerReservedText == loaded.wgPeerReservedText {
            wgPeerReservedText = next.wgPeerReservedText
        }
        if wgPeerPSKInput == loaded.wgPeerPSKInput {
            wgPeerPSKInput = next.wgPeerPSKInput
        }
        if sshUsesPrivateKey == loaded.sshUsesPrivateKey {
            sshUsesPrivateKey = next.sshUsesPrivateKey
        }
    }

    // MARK: Updated elsewhere

    /// The line as the library holds it now, when it differs from what the form was loaded with in a
    /// field the form shows (a subscription refresh, an edit elsewhere), or in a peer after the first
    /// (including a pre-shared key that went from or came back to the keychain). `nil` otherwise, and
    /// for a new or deleted line.
    private var libraryUpdate: (line: XDialLine, secrets: [String: String], fields: FormFields)? {
        guard let existingLine,
              let current = store.library.lines.first(where: { $0.id == existingLine.id }) else {
            return nil
        }
        let secrets = XDialEditorReload.storedSecrets(of: current, in: store.credentials)
        var fields = Self.formFields(for: current, secrets: secrets)
        // The SSH login as far as it can be told: a private key that only went from the keychain is a
        // lost secret, not a login changed to a password (shared `sshUsesPrivateKeyIfKnown`). Unknown,
        // it stays what the form was filled with: no "已在别处更新" for it, and "载入最新值" keeps the
        // form's choice (a choice the user made stays anyway).
        fields.sshUsesPrivateKey = XDialEditorReload.sshUsesPrivateKeyIfKnown(current, secrets: secrets)
            ?? loadedFields.sshUsesPrivateKey
        let peers = XDialEditorReload.otherPeerSignatures(of: current, credentials: store.credentials)
        return fields == loadedFields && peers == loadedPeerSignatures ? nil : (current, secrets, fields)
    }

    /// Some credential input differs from what the form was filled with (a pasted private key, a
    /// pre-shared key typed for a later peer and a "不再使用" count as well).
    private var credentialFieldsWereEdited: Bool {
        secretInput != loadedFields.secretInput
            || uuid != loadedFields.uuid
            || obfsPasswordInput != loadedFields.obfsPasswordInput
            || totpSecretInput != loadedFields.totpSecretInput
            || ocCookieInput != loadedFields.ocCookieInput
            || wgPrivateKeyInput != loadedFields.wgPrivateKeyInput
            || wgPeerPSKInput != loadedFields.wgPeerPSKInput
            || sshUsesPrivateKey != loadedFields.sshUsesPrivateKey
            || !sshPrivateKeyDraft.trimmed.isEmpty
            || wgExtraPeerPSKInputs.values.contains { !$0.trimmed.isEmpty }
            || !clearedSecretRefs.isEmpty
    }

    /// "载入最新值": the untouched fields show the library's values, the changed ones stay, and the
    /// line as the library holds it now becomes what saving merges against (the shared steps of
    /// `XDialEditorReload`).
    private func loadLatestValues() {
        guard let update = libraryUpdate else {
            return
        }
        let wasEdited = hasUnsavedChanges
        defer {
            // An untouched form stays untouched: "取消" then closes without asking.
            if !wasEdited {
                openedDraft = makeDraft().draft
            }
        }
        let base = existingLine
        let latest = update.line
        let next = update.fields
        let outcome = XDialEditorReload.credentialOutcomeOfReload(
            base: base,
            baseSecrets: openedSecrets,
            latest: latest,
            latestSecrets: update.secrets,
            credentialsWereEdited: credentialFieldsWereEdited
        )
        // The protocol (or SSH login) changed elsewhere and this load brings it into the form: every
        // credential field takes the library's value, typed ones included; nothing typed for the old
        // protocol or login is carried over. Not when the user had switched it here themselves: their
        // choice stays, and so do the credentials they typed for it.
        let credentialsFollowLibrary = outcome.credentialsFollowLibrary
            && type == loadedFields.type
            && (outcome.protocolChanged || sshUsesPrivateKey == loadedFields.sshUsesPrivateKey)
        if credentialsFollowLibrary {
            secretInput = next.secretInput
            uuid = next.uuid
            obfsPasswordInput = next.obfsPasswordInput
            totpSecretInput = next.totpSecretInput
            ocCookieInput = next.ocCookieInput
            wgPrivateKeyInput = next.wgPrivateKeyInput
            wgPeerPSKInput = next.wgPeerPSKInput
            sshUsesPrivateKey = next.sshUsesPrivateKey
            sshPrivateKeyDraft = ""
            sshReplacingStoredKey = false
            wgExtraPeerPSKInputs = [:]
            clearedSecretRefs = []
            secretClearedNotice = nil
        }
        reloadCredentialNotice = credentialsFollowLibrary ? outcome.notice : nil

        // Removals and keys typed for later peers follow their peer to where it is now (paired as
        // saving pairs them); this form lists peers from the second on, so one that became the first
        // is dropped like one that is gone.
        wgRemovedExtraPeers = XDialEditorReload.remappedPeerIndices(wgRemovedExtraPeers, from: base, to: latest)
            .filter { $0 > 0 }
        wgExtraPeerPSKInputs = XDialEditorReload.remappedPeerInputs(wgExtraPeerPSKInputs, from: base, to: latest)
            .filter { $0.key > 0 }
        // "不再使用" stays only for secrets still lost: one that came back shows in its field again.
        clearedSecretRefs = XDialEditorReload.clearedReferencesAfterReload(
            cleared: clearedSecretRefs,
            line: latest,
            secrets: update.secrets
        )

        let previousType = type
        baseLine = latest
        openedSecrets = update.secrets
        openedSecretInput = next.secretInput
        loadedPeerSignatures = XDialEditorReload.otherPeerSignatures(of: latest, credentials: store.credentials)
        takeUntouchedFields(from: next, loaded: loadedFields)
        loadedFields = next
        if type != previousType {
            typeSetByReload = type
        }
    }

    // MARK: Source refresh

    /// The line being edited, when its next source refresh (or same-name import) will overwrite what is
    /// saved here (`XDialLineRefresh.overwriter`). `nil` for a new line, one nothing overwrites, and one
    /// deleted from the library meanwhile: saving that makes a new manual line.
    private var lineOverwrittenByRefresh: XDialLine? {
        guard let base = existingLine,
              store.library.lines.contains(where: { $0.id == base.id }),
              XDialLineRefresh.overwriter(of: base, in: store.library) != nil else {
            return nil
        }
        return base
    }

    /// At the top of the form: the line comes from a subscription (or an import a same-name import lands
    /// in again) and a refresh puts back everything but its name and enabled state.
    private var refreshOverwriteNote: String? {
        lineOverwrittenByRefresh.flatMap { XDialLineRefresh.overwriteNote(for: $0, in: store.library) }
    }

    /// Pinned to the bottom of the sheet, live: "你改的「服务器、密码」会在下次刷新订阅「机场」时恢复成订阅里的内容". The form is compared
    /// with the line it was filled from (`baseLine`, which "载入最新值" moves) as saving would write it
    /// over that line (`XDialEditorMerge.lineUpdate` with `current` the same line): an untouched empty
    /// field of a secret the keychain lost, or a plain VMess / VLESS UUID, is no change, and every
    /// secret field (later WireGuard peers' keys included) counts by what it holds.
    private var refreshRevertNotice: String? {
        guard let base = lineOverwrittenByRefresh else {
            return nil
        }
        let draft = makeDraft().draft
        let edit = XDialEditorMerge.lineUpdate(
            original: base,
            openedSecrets: openedSecrets,
            edited: draft.line,
            editedSecrets: draft.credentials,
            current: base,
            clearedReferences: clearedSecretRefs
        )
        return XDialLineRefresh.revertNotice(
            original: base,
            originalSecrets: openedSecrets,
            edited: edit.line,
            editedSecrets: edit.credentials,
            in: store.library
        )
    }

    /// Under the front proxy picker, once the front proxy differs from the line's: the next refresh
    /// takes it back to the subscription's (the top of the form says so for every field already).
    private var refreshDetourNote: String? {
        guard let base = lineOverwrittenByRefresh, detourID != (base.detourTargetID ?? "") else {
            return nil
        }
        return XDialLineRefresh.detourNote(for: base, in: store.library)
    }

    var body: some View {
        // Until the first press of "保存" nothing is flagged; from then on the marks follow the form.
        let prepared = hasAttemptedSave ? prepareSave(recreatingDeletedLine: false) : nil
        let problems = prepared?.problems ?? []
        return NavigationStack {
            Form {
                if !isClosing, libraryUpdate != nil {
                    EditorExternalUpdateNotice(objectNoun: "这条线路", onLoadLatest: loadLatestValues)
                }
                if let reloadCredentialNotice {
                    Section {
                        Label(reloadCredentialNotice, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(XDialTheme.connecting)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let overwriteNote = refreshOverwriteNote {
                    Section {
                        Label(overwriteNote, systemImage: "arrow.triangle.2.circlepath")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                basicSection(problems)

                if type == XDialConstants.lineTypeOpenConnect {
                    openConnectSection(problems)
                } else if type == XDialConstants.lineTypeTailscale {
                    tailscaleSection(problems)
                } else if type == XDialConstants.lineTypeWireGuard {
                    wireGuardSection(problems)
                } else {
                    proxySection(problems)
                }

                advancedSection(problems)

                if let note = preservedSettingsNote {
                    Section {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                if let note = droppedSettingsNote {
                    Section {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(XDialTheme.connecting)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    // Live, at the bottom: shown at the top it pushed every field down while typing.
                    if let revertNotice = refreshRevertNotice {
                        Label(revertNotice, systemImage: "arrow.uturn.backward")
                            .font(.callout)
                            .foregroundStyle(XDialTheme.connecting)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(XDialTheme.elevatedSurface)
                            .overlay(alignment: .top) {
                                Divider()
                            }
                    }
                    EditorSaveProblemsBar(
                        problems: prepared.map { problemsForBar($0.problems, savedLine: $0.edit.line) } ?? [],
                        errorMessage: errorMessage
                    )
                }
            }
            .onChange(of: store.library) { _, library in
                exits = ExitAvailabilityTable(library: library)
            }
            .onAppear {
                if openedDraft == nil {
                    openedDraft = makeDraft().draft
                }
            }
            .navigationTitle(existingLine == nil ? "新建线路" : "编辑线路")
            // Esc typed in a field would close the sheet without going through "取消".
            .onExitCommand { cancel() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Also Esc. Changes are not dropped without asking.
                    Button("取消") { cancel() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isClosing)
                }
            }
        }
        .xdialSheetFrame(width: 580, height: 640)
        .xdialOpaqueSheetSurface()
        .deletedWhileEditingPrompt(
            isPresented: $showDeletedPrompt,
            kind: .line,
            objectName: existingLine?.name ?? "",
            note: "将另存为一条新的手动线路：使用新的 ID，不再属于原来的订阅来源；密码等凭据另存一份，与其它线路互不影响。",
            onSaveAsNew: { save(recreatingDeletedLine: true) },
            onDiscard: { close() }
        )
        .confirmationDialog("放弃未保存的修改？", isPresented: $showDiscardPrompt) {
            Button("放弃修改", role: .destructive) { close() }
            Button("继续编辑", role: .cancel) {}
        }
    }

    private func cancel() {
        guard !isClosing else { return }
        if hasUnsavedChanges {
            showDiscardPrompt = true
        } else {
            close()
        }
    }

    /// The form differs from how it opened (or from what "载入最新值" brought into an untouched form).
    private var hasUnsavedChanges: Bool {
        credentialFieldsWereEdited || openedDraft.map { makeDraft().draft != $0 } ?? false
    }

    @ViewBuilder
    private func basicSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("基本信息") {
            if existingLine == nil {
                TextField(
                    "线路 ID",
                    text: EditorNewObjectID.typedBinding(id: $id, followsName: $idFollowsName),
                    prompt: Text(EditorNewObjectID.prompt)
                )
                .autocorrectionDisabled()
            } else {
                TextField("线路 ID", text: $id)
                    .disabled(true)
            }
            EditorProblemCaption(problems, .objectID)
            TextField("显示名称", text: $name)
                .onChange(of: name) { _, nextName in
                    if existingLine == nil, idFollowsName {
                        id = EditorNewObjectID.followingName(nextName, kind: .line, store: store)
                    }
                }
            EditorProblemCaption(problems, .name)
            Picker("协议", selection: $type) {
                ForEach(Self.supportedLineTypes, id: \.self) { lineType in
                    Text(Self.title(for: lineType)).tag(lineType)
                }
                if !Self.supportedLineTypes.contains(type) {
                    Text(Self.title(for: type)).tag(type)
                }
            }
            .onChange(of: type) { previousType, nextType in
                protocolDidChange(from: previousType, to: nextType)
            }
            EditorProblemCaption(problems, .type)
            Toggle("启用该线路", isOn: $enabled)
            if existingLine == nil {
                Text(EditorNewObjectID.footnote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The user picked another protocol. The one `secretInput` field stands for something else under
    /// some protocols (`XDialEditorReload.SecretMeaning`): text typed for one meaning must not be saved
    /// under another (a proxy password as a VPN login, say), so a change that crosses them empties it.
    private func protocolDidChange(from previousType: String, to nextType: String) {
        if let reloaded = typeSetByReload {
            typeSetByReload = nil
            // "载入最新值" put the library's protocol here, together with its credentials.
            if reloaded == nextType {
                return
            }
        }
        // What the load said about the protocol it brought is past once the user picks another one.
        reloadCredentialNotice = nil
        // "不再使用" was said about the old protocol's secrets; it must not drop a value typed for the new one.
        clearedSecretRefs.removeAll()
        if existingLine == nil {
            tlsEnabled = Self.defaultTLSEnabled(for: nextType)
            // A port that is still the old protocol's pre-fill follows the protocol; a typed one stays.
            serverPortText = XDialEditorValidation.portTextAfterTypeChange(serverPortText, from: previousType, to: nextType)
        }

        let previousMeaning = XDialEditorReload.secretMeaning(ofType: previousType)
        let nextMeaning = XDialEditorReload.secretMeaning(ofType: nextType)
        guard previousMeaning != nextMeaning else { return }
        if nextType == existingLine?.type {
            // Back on the stored protocol: its own secret belongs in the field again.
            secretInput = openedSecretInput
            secretClearedNotice = nil
            return
        }
        guard !secretInput.isEmpty else {
            secretClearedNotice = nil
            return
        }
        secretInput = ""
        let clearedLabel = previousMeaning.label ?? "密码"
        let nextTitle = Self.title(for: nextType)
        if let nextLabel = nextMeaning.label {
            secretClearedNotice = "已清空刚才填写的\(clearedLabel)：切换到 \(nextTitle) 后，这一栏要填的是\(nextLabel)，请重新填写。"
        } else {
            secretClearedNotice = "已清空刚才填写的\(clearedLabel)：\(nextTitle) 不使用它。"
        }
    }

    @ViewBuilder
    private var secretClearedNoticeText: some View {
        if let secretClearedNotice {
            Text(secretClearedNotice)
                .font(.caption)
                .foregroundStyle(XDialTheme.connecting)
        }
    }

    private var usesUUIDField: Bool {
        type == XDialConstants.lineTypeVMess
            || type == XDialConstants.lineTypeVLESS
            || type == XDialConstants.lineTypeTUIC
    }

    private var secretFieldTitle: String {
        switch type {
        case XDialConstants.lineTypeShadowsocks:
            // Encryption "none" takes no password (`mainSecretIsOptional`, the shared rules).
            return method.trimmed.lowercased() == "none" ? "密码（可选，存于钥匙串）" : "密码（存于钥匙串）"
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

    /// A reference of the opened line, while the form still shows that protocol, whose secret the
    /// keychain no longer had when the form was filled (a credential reset, a lost keychain item): its
    /// field showed empty. Left empty, the saved line keeps the reference and the shared rules ask to
    /// type it again. Nothing once the keychain has a value for it again (written back elsewhere
    /// meanwhile): it is no longer lost, saving keeps it (`XDialEditorReload.clearedReferencesForMerge`),
    /// and "已在别处更新" offers to show it (as on iOS).
    private func lostSecretRef(_ ref: String?) -> String? {
        guard let ref = openedWithoutSecret(ref), (store.credentials[ref] ?? "").isEmpty else {
            return nil
        }
        return ref
    }

    /// A reference of the opened line, while the form still shows that protocol, whose secret the
    /// keychain did not have when the form was filled but has again now (written back elsewhere).
    private func restoredSecretRef(_ ref: String?) -> String? {
        guard let ref = openedWithoutSecret(ref), !(store.credentials[ref] ?? "").isEmpty else {
            return nil
        }
        return ref
    }

    private func openedWithoutSecret(_ ref: String?) -> String? {
        guard let existingLine, existingLine.type == type,
              let ref = ref?.trimmed.nilIfEmpty, (openedSecrets[ref] ?? "").isEmpty else {
            return nil
        }
        return ref
    }

    /// The main reference of a TUIC line laid out as UUID + password whose password the keychain lost
    /// (the shared `XDialEditorMerge.tuicLostPasswordReference`), while the form shows TUIC.
    private var tuicLostPasswordReference: String? {
        guard type == XDialConstants.lineTypeTUIC else {
            return nil
        }
        return XDialEditorMerge.tuicLostPasswordReference(original: existingLine, openedSecrets: openedSecrets)
    }

    /// What the field of the main secret (`credential_ref`) holds and calls it, under the current protocol.
    private var mainSecretField: (text: String, label: String) {
        switch type {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            return (uuid, "UUID")
        case XDialConstants.lineTypeTUIC:
            return tuicLostPasswordReference == nil ? (uuid, "UUID") : (secretInput, "密码")
        case XDialConstants.lineTypeSSH:
            return (sshUsesPrivateKey ? sshPrivateKeyDraft : secretInput, "密码或私钥")
        default:
            return (secretInput, "密码")
        }
    }

    /// Under a secret field whose stored value is gone: says so and, for a secret the line can do
    /// without (`optional`), offers to give it up ("不再使用", undoable), which saving turns into
    /// dropping the reference. A required one can only be typed again; `withoutIt` says how to do
    /// without the feature that needs it, where there is such a way. Typing a value supersedes all of
    /// this. Nothing while the field holds text or the secret is stored (again). `saysRestored`: a
    /// secret written back meanwhile is said to be kept, for a row the form keeps as it was filled until
    /// "载入最新值" (the second and later peers).
    @ViewBuilder
    private func lostSecretNote(
        _ ref: String?,
        label: String,
        fieldText: String,
        optional: Bool = true,
        withoutIt: String? = nil,
        saysRestored: Bool = false
    ) -> some View {
        if saysRestored, restoredSecretRef(ref) != nil, fieldText.trimmed.isEmpty {
            // Kept by saving also after a "不再使用" (`XDialEditorReload.clearedReferencesForMerge`).
            Label("\(label)已在别处恢复，保存时保留", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if let ref = lostSecretRef(ref), fieldText.trimmed.isEmpty {
            HStack(spacing: 8) {
                // Also when the secret became required after it was given up (a mode switched on
                // since): the shared rules then say what is missing, and this undoes it.
                if clearedSecretRefs.contains(ref) {
                    Text("保存后不再使用之前的\(label)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("撤销") {
                        clearedSecretRefs.remove(ref)
                    }
                    .buttonStyle(.borderless)
                } else if optional {
                    Label("钥匙串里已没有之前保存的\(label)，请重新填写", systemImage: "key.slash")
                        .font(.caption)
                        .foregroundStyle(XDialTheme.connecting)
                    Spacer(minLength: 8)
                    Button("不再使用") {
                        clearedSecretRefs.insert(ref)
                    }
                    .buttonStyle(.borderless)
                    .help("不再需要它就点这里：保存后这条线路不再引用它")
                } else {
                    Label(
                        "钥匙串里已没有之前保存的\(label)，请重新填写" + (withoutIt.map { "；\($0)" } ?? ""),
                        systemImage: "key.slash"
                    )
                    .font(.caption)
                    .foregroundStyle(XDialTheme.connecting)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The opened VMess / VLESS line keeps its UUID in plain text on the line (no keychain reference).
    private var hasPlainUUIDOnLine: Bool {
        guard let existingLine, existingLine.type == type else {
            return false
        }
        return existingLine.uuid?.trimmed.nilIfEmpty != nil && existingLine.credentialRef?.trimmed.nilIfEmpty == nil
    }

    /// Whether the line can do without its main secret under the current protocol (the shared rules
    /// ask for it otherwise): only then is "不再使用" offered for it.
    private var mainSecretIsOptional: Bool {
        switch type {
        case XDialConstants.lineTypeShadowsocks:
            return method.trimmed.lowercased() == "none"
        case XDialConstants.lineTypeTrojan,
             XDialConstants.lineTypeAnyTLS,
             XDialConstants.lineTypeVMess,
             XDialConstants.lineTypeVLESS:
            return false
        case XDialConstants.lineTypeTUIC:
            // The password next to a UUID on the line; a UUID-only line's secret IS its UUID.
            return tuicLostPasswordReference != nil
        default:
            // Hysteria2, SOCKS, HTTP, SSH.
            return true
        }
    }

    /// The private key this SSH line had in the keychain when the sheet opened, if any. Never shown in
    /// the UI. Read from what was captured then, not from the store: a line deleted meanwhile has its
    /// secrets cleaned up, and "另存为新线路" (`lineCopy`) still has to copy the key.
    private var storedSSHPrivateKey: String? {
        guard let existingLine,
              existingLine.type == XDialConstants.lineTypeSSH,
              let stored = existingLine.credentialRef.flatMap({ openedSecrets[$0] }),
              XDialEditorValidation.looksLikeSSHPrivateKey(stored) else {
            return nil
        }
        return stored
    }

    @ViewBuilder
    private func proxySection(_ problems: [XDialEditorProblem]) -> some View {
        Section("服务器与凭据") {
            TextField("服务器地址", text: $server)
            EditorProblemCaption(problems, .server)
            TextField("端口", text: $serverPortText)
            EditorProblemCaption(problems, .port)
            if let hopping = portHopping {
                Label(hopping.summary, systemImage: "arrow.left.arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if usesUUIDField {
                TextField("UUID", text: $uuid)
                    .autocorrectionDisabled()
                EditorProblemCaption(problems, .uuid)
            }
            if type == XDialConstants.lineTypeVLESS {
                Picker("Flow", selection: $flow) {
                    Text("不使用").tag("")
                    choiceOptions(XDialEditorValidation.vlessFlows, current: flow)
                }
                EditorProblemCaption(problems, .flow)
            }
            if type == XDialConstants.lineTypeShadowsocks {
                Picker("加密方式 (method)", selection: $method) {
                    if method.isEmpty {
                        Text("请选择").tag("")
                    }
                    choiceOptions(XDialEditorValidation.shadowsocksMethods, current: method)
                }
                EditorProblemCaption(problems, .method)
            }
            if type == XDialConstants.lineTypeSOCKS || type == XDialConstants.lineTypeHTTP || type == XDialConstants.lineTypeSSH {
                TextField("用户名（可选）", text: $username)
            }
            if type == XDialConstants.lineTypeSSH {
                sshCredentialFields
            } else if type != XDialConstants.lineTypeVMess && type != XDialConstants.lineTypeVLESS {
                SecureField(secretFieldTitle, text: $secretInput)
                    .onChange(of: secretInput) { _, typed in
                        if !typed.isEmpty {
                            secretClearedNotice = nil
                        }
                    }
            }
            EditorProblemCaption(problems, .secret)
            lostSecretNote(
                existingLine?.credentialRef,
                label: mainSecretField.label,
                fieldText: mainSecretField.text,
                optional: mainSecretIsOptional
            )
            secretClearedNoticeText
            if type == XDialConstants.lineTypeVMess || type == XDialConstants.lineTypeVLESS {
                // `XDialEditorMerge.lineUpdate` leaves a plain UUID where it is unless it is changed.
                Text(hasPlainUUIDOnLine
                    ? "这条线路的 UUID 原本明文记在配置库里：不改动就原样保留；改了之后存到钥匙串。"
                    : "UUID 保存在钥匙串，不写入配置库明文。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if type == XDialConstants.lineTypeTUIC {
                Text("未填密码时 UUID 保存在钥匙串；同时填了密码时，钥匙串存密码，UUID 记在配置库里。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        protocolOptionsSection(problems)
        tlsSection(problems)
        transportSection(problems)
    }

    /// The entries of a picker over one of the shared value tables. A stored value the table does not
    /// hold is listed as well, so the line shows what it has; the shared rules say whether it can stay.
    @ViewBuilder
    private func choiceOptions(_ choices: [String], current: String, titles: [String: String] = [:]) -> some View {
        ForEach(choices, id: \.self) { choice in
            Text(titles[choice] ?? choice).tag(choice)
        }
        if !current.isEmpty, !choices.contains(current) {
            Text(current).tag(current)
        }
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
                .onChange(of: secretInput) { _, typed in
                    if !typed.isEmpty {
                        secretClearedNotice = nil
                    }
                }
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
            if XDialEditorValidation.normalizedSSHPrivateKey(stored).pem == nil {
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
                    Text(storedSSHPrivateKey == nil
                        ? "存于钥匙串。需要不带口令保护的私钥（这里没有填写私钥口令的地方）。"
                        : "存于钥匙串。需要不带口令保护的私钥；留空则保留已保存的私钥。")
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

    /// The options only one protocol has. Every field here is one `core/compiler` reads for that protocol.
    @ViewBuilder
    private func protocolOptionsSection(_ problems: [XDialEditorProblem]) -> some View {
        if type == XDialConstants.lineTypeShadowsocks {
            Section("Shadowsocks 选项") {
                Picker("插件 (plugin)", selection: $ssPlugin) {
                    Text("不使用").tag("")
                    choiceOptions(XDialEditorValidation.shadowsocksPlugins, current: ssPlugin)
                }
                if !ssPlugin.isEmpty || !ssPluginOpts.trimmed.isEmpty {
                    TextField("插件参数 (plugin_opts)", text: $ssPluginOpts, prompt: Text("可选，如 obfs=http;obfs-host=example.com"))
                        .autocorrectionDisabled()
                }
                EditorProblemCaption(problems, .plugin)
            }
        } else if type == XDialConstants.lineTypeVMess {
            Section("VMess 选项") {
                Picker("加密方式 (security)", selection: $vmessSecurity) {
                    Text("默认 (auto)").tag("")
                    choiceOptions(XDialEditorValidation.vmessSecurities, current: vmessSecurity)
                }
                TextField("Alter ID", text: $vmessAlterIDText, prompt: Text("留空为 0（AEAD）"))
                EditorProblemCaption(problems, .security)
            }
        } else if type == XDialConstants.lineTypeHysteria2 {
            Section("Hysteria2 选项") {
                Picker("混淆 (obfs)", selection: $obfsType) {
                    Text("不使用").tag("")
                    choiceOptions(XDialEditorValidation.hysteria2ObfsTypes, current: obfsType)
                }
                if !obfsType.isEmpty {
                    SecureField("混淆密码（存于钥匙串）", text: $obfsPasswordInput)
                    // Required while obfuscation is on; switching it off drops the lost password.
                    lostSecretNote(
                        existingLine?.obfsPasswordRef,
                        label: "混淆密码",
                        fieldText: obfsPasswordInput,
                        optional: false,
                        withoutIt: "不用混淆就把上面的“混淆”改为“不使用”"
                    )
                }
                EditorProblemCaption(problems, .obfs)
                TextField("上行带宽 (Mbps)", text: $upMbpsText, prompt: Text("留空则不限定（使用 BBR）"))
                TextField("下行带宽 (Mbps)", text: $downMbpsText, prompt: Text("留空则不限定（使用 BBR）"))
                EditorProblemCaption(problems, .extra)
            }
        } else if type == XDialConstants.lineTypeTUIC {
            Section("TUIC 选项") {
                Picker("拥塞控制 (congestion_control)", selection: $tuicCongestionControl) {
                    Text("默认 (cubic)").tag("")
                    choiceOptions(XDialEditorValidation.tuicCongestionControls, current: tuicCongestionControl)
                }
                EditorProblemCaption(problems, .congestionControl)
                Picker("UDP 中继模式 (udp_relay_mode)", selection: $tuicUDPRelayMode) {
                    Text("默认 (native)").tag("")
                    choiceOptions(Self.tuicUDPRelayChoices, current: tuicUDPRelayMode)
                }
                Toggle("0-RTT 握手 (zero_rtt_handshake)", isOn: $tuicZeroRTT)
                Toggle("UDP over Stream (udp_over_stream)", isOn: $udpOverTCP)
                EditorProblemCaption(problems, .udpRelay)
            }
        }
    }

    @ViewBuilder
    private func tlsSection(_ problems: [XDialEditorProblem]) -> some View {
        let mode = Self.tlsMode(for: type)
        if mode != .unused {
            Section(mode == .forced ? "TLS（该协议始终启用）" : "TLS") {
                if mode == .optional {
                    Toggle("启用 TLS", isOn: $tlsEnabled)
                }
                if mode == .forced || tlsEnabled {
                    TextField("SNI (server_name)", text: $tlsServerName)
                    TextField("ALPN", text: $alpnText, prompt: Text("可选，逗号分隔，如 h2, http/1.1"))
                        .autocorrectionDisabled()
                    if Self.supportsUTLS(type) {
                        Picker("uTLS 指纹", selection: $utlsFingerprint) {
                            // With Reality on, an empty fingerprint is not "none": the compiler uses chrome.
                            Text(realityEnabled ? "默认 (chrome)" : "不使用").tag("")
                            choiceOptions(XDialEditorValidation.utlsFingerprints, current: utlsFingerprint)
                        }
                        EditorProblemCaption(problems, .tls)
                    } else if let note = quicTLSCleanupNote {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(XDialTheme.connecting)
                    }
                    Toggle("跳过证书校验 (insecure)", isOn: $tlsInsecure)
                    if Self.supportsUTLS(type), Self.offersReality(type) || realityEnabled {
                        realityFields
                        EditorProblemCaption(problems, .reality)
                    }
                    certificateField(title: "自定义证书 (certificate，PEM，可选)", text: $certificatePEMText)
                }
            }
        }
    }

    @ViewBuilder
    private var realityFields: some View {
        // No fingerprint needed: with Reality on, an empty one means chrome (the compiler's default),
        // which the uTLS picker above says.
        Toggle("Reality", isOn: $realityEnabled)
        if realityEnabled {
            TextField("Reality 公钥 (public_key)", text: $realityPublicKey, prompt: Text("必填"))
                .autocorrectionDisabled()
            TextField("Short ID (short_id)", text: $realityShortID, prompt: Text("可选"))
                .autocorrectionDisabled()
            Text("Reality 需要 uTLS 指纹；上面留空时连接会默认用 chrome。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func certificateField(title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: text)
                .font(.system(.caption, design: .monospaced))
                .autocorrectionDisabled()
                .frame(minHeight: 44)
        }
    }

    /// uTLS and Reality belong to TCP-based TLS. A QUIC line that still carries them (an import, or a
    /// protocol change made here) has them removed on save; this says so beforehand.
    private var quicTLSCleanupNote: String? {
        guard !Self.supportsUTLS(type) else { return nil }
        var leftovers: [String] = []
        let fingerprint = utlsFingerprint.trimmed
        if !fingerprint.isEmpty {
            leftovers.append("uTLS 指纹（\(fingerprint)）")
        }
        if realityEnabled || !realityPublicKey.trimmed.isEmpty || !realityShortID.trimmed.isEmpty {
            leftovers.append("Reality 参数")
        }
        guard !leftovers.isEmpty else { return nil }
        return "\(Self.title(for: type)) 基于 QUIC，此线路原有的\(leftovers.joined(separator: "和"))对它不起作用，保存后会清除。"
    }

    private static let transportTitles: [String: String] = [
        "ws": "WebSocket (ws)",
        "grpc": "gRPC (grpc)",
        "http": "HTTP/2 (http)",
        "httpupgrade": "HTTPUpgrade",
        "quic": "QUIC"
    ]

    @ViewBuilder
    private func transportSection(_ problems: [XDialEditorProblem]) -> some View {
        if Self.supportsTransport(type) {
            Section("传输层") {
                Picker("传输协议", selection: $transportType) {
                    Text("直连 TCP").tag("")
                    choiceOptions(XDialEditorValidation.transportTypes, current: transportType, titles: Self.transportTitles)
                }
                EditorProblemCaption(problems, .transport)
                if Self.transportUsesHTTPFields(transportType) {
                    TextField("路径 (path)", text: $transportPath)
                        .autocorrectionDisabled()
                    TextField(
                        "Host",
                        text: $transportHostText,
                        prompt: Text(transportType == "http" ? "可选，多个用逗号分隔" : "可选，如 cdn.example.com")
                    )
                    .autocorrectionDisabled()
                    if let note = transportHostNote {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(XDialTheme.connecting)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("请求头 (headers) · 可选，每行一条，格式 Name: Value")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $transportHeadersText)
                            .font(.system(.caption, design: .monospaced))
                            .autocorrectionDisabled()
                            .frame(minHeight: 44)
                    }
                    if transportType == "ws" {
                        TextField("Early Data 上限 (max_early_data)", text: $wsMaxEarlyDataText, prompt: Text("可选，字节数，如 2048"))
                        TextField(
                            "Early Data 请求头 (early_data_header_name)",
                            text: $wsEarlyDataHeaderName,
                            prompt: Text("可选，如 Sec-WebSocket-Protocol")
                        )
                        .autocorrectionDisabled()
                    }
                } else if transportType == "grpc" {
                    TextField("Service Name", text: $transportServiceName)
                        .autocorrectionDisabled()
                }
            }
        }
    }

    /// Where what is typed for Host differs from what the compiler will send.
    private var transportHostNote: String? {
        let hosts = parseCommaList(transportHostText) ?? []
        guard !hosts.isEmpty else { return nil }
        if transportType == "ws",
           case .success(let headers) = Self.parseHeaders(transportHeadersText),
           headers?["Host"] != nil {
            return "请求头里已经有 Host，这里填的 Host 不会生效。"
        }
        if transportType != "http", hosts.count > 1 {
            return "该传输协议只使用第一个 Host（\(hosts[0])）。"
        }
        return nil
    }

    /// Options that are not tied to one protocol: all of them are read by `core/compiler`.
    @ViewBuilder
    private func advancedSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("高级") {
            if Self.readsNetwork(type) {
                Picker("网络 (network)", selection: $network) {
                    Text("默认（TCP 和 UDP）").tag("")
                    ForEach(Self.networkChoices, id: \.id) { choice in
                        Text(choice.title).tag(choice.id)
                    }
                    if !network.isEmpty, !Self.networkChoices.contains(where: { $0.id == network }) {
                        Text(network).tag(network)
                    }
                }
                EditorProblemCaption(problems, .network)
            }
            if type == XDialConstants.lineTypeShadowsocks || type == XDialConstants.lineTypeSOCKS {
                Toggle("UDP over TCP (udp_over_tcp)", isOn: $udpOverTCP)
            }
            if Self.readsMultiplex(type) {
                Toggle("多路复用 (multiplex)", isOn: $muxEnabled)
                if muxEnabled {
                    Picker("复用协议 (protocol)", selection: $muxProtocol) {
                        Text("默认 (h2mux)").tag("")
                        choiceOptions(XDialEditorValidation.multiplexProtocols, current: muxProtocol)
                    }
                    TextField("最大连接数 (max_connections)", text: $muxMaxConnectionsText, prompt: Text("可选"))
                    Toggle("填充 (padding)", isOn: $muxPadding)
                }
                EditorProblemCaption(problems, .multiplex)
            }
            if type == XDialConstants.lineTypeAnyTLS {
                EditorProblemCaption(problems, .extra)
            }
            Picker("前置代理", selection: $detourID) {
                Text("不使用").tag("")
                if detourID == XDialConstants.lineDirect {
                    Text(XDialConstants.lineTypeDisplayName(XDialConstants.lineDirect)).tag(detourID)
                }
                ForEach(detourCandidates, id: \.id) { candidate in
                    Text(exits.optionTitle(candidate.title, id: candidate.id, selectedID: detourID))
                        .tag(candidate.id)
                        // Shown with the reason, not offered as a new choice; the current value stays.
                        .selectionDisabled(exits.reason(for: candidate.id) != nil && candidate.id != detourID)
                }
                if let staleTitle = staleDetourTitle {
                    Text(staleTitle).tag(detourID)
                }
            }
            EditorProblemCaption(problems, .detour)
            if !detourID.isEmpty {
                Text("此线路的连接先经过所选线路或线路组，再到达它自己的服务器。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let detourNote = refreshDetourNote {
                Label(detourNote, systemImage: "arrow.uturn.backward")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.connecting)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Every group and every other line. Whether a choice would close a loop is the store's call when saving.
    private var detourCandidates: [(id: String, title: String)] {
        let ownID = existingLine?.id
        var out: [(id: String, title: String)] = []
        for group in store.library.groups {
            out.append((group.id, "线路组 · \(group.name)"))
        }
        for line in store.library.lines where line.id != ownID {
            out.append((line.id, line.name))
        }
        return out
    }

    /// The picker entry for a front proxy that is none of the choices: one that is gone, the line
    /// itself or `block` (all refused by the shared rules when saving). `nil` when there is none.
    private var staleDetourTitle: String? {
        guard !detourID.isEmpty, detourID != XDialConstants.lineDirect,
              !detourCandidates.contains(where: { $0.id == detourID }) else {
            return nil
        }
        if detourID == existingLine?.id {
            return "这条线路自己（已失效：不能作为前置代理）"
        }
        if detourID == XDialConstants.lineBlock {
            return "阻断（已失效：不能作为前置代理）"
        }
        return "已删除的出口"
    }

    @ViewBuilder
    private func openConnectSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("OpenConnect / AnyConnect") {
            TextField("网关地址 (server)", text: $server)
            EditorProblemCaption(problems, .server)
            TextField("端口（留空默认 443）", text: $serverPortText)
            EditorProblemCaption(problems, .port)
            TextField("用户名（可选）", text: $username)
            SecureField("密码（可选，存于钥匙串）", text: $secretInput)
                .onChange(of: secretInput) { _, typed in
                    if !typed.isEmpty {
                        secretClearedNotice = nil
                    }
                }
            EditorProblemCaption(problems, .secret)
            lostSecretNote(existingLine?.credentialRef, label: "登录密码", fieldText: secretInput)
            secretClearedNoticeText
            Picker("网关类型 (flavor)", selection: $ocFlavor) {
                Text("默认 (anyconnect)").tag("")
                choiceOptions(XDialEditorValidation.openConnectFlavors, current: ocFlavor, titles: Self.openConnectFlavorTitles)
            }
            EditorProblemCaption(problems, .openConnectFlavor)
            TextField("认证组 (auth_group)", text: $ocAuthGroup)
            Picker("令牌模式 (token_mode)", selection: $ocTokenMode) {
                Text("不使用软件令牌").tag("")
                choiceOptions(XDialEditorValidation.openConnectTokenModes, current: ocTokenMode)
            }
            SecureField("令牌密钥（TOTP 等，可选，存于钥匙串）", text: $totpSecretInput)
            EditorProblemCaption(problems, .openConnectToken)
            // Required while a token mode is chosen (the engine refuses a software token without one).
            lostSecretNote(
                existingLine?.openconnect?.totpCredentialRef,
                label: "令牌密钥",
                fieldText: totpSecretInput,
                optional: ocTokenMode.trimmed.isEmpty,
                withoutIt: "不用软件令牌就把令牌模式改为“不使用软件令牌”"
            )
            SecureField("Cookie（SSO 可选）", text: $ocCookieInput)
            EditorProblemCaption(problems, .openConnectCookie)
            lostSecretNote(existingLine?.openconnect?.cookieRef, label: "Cookie", fieldText: ocCookieInput)
            Toggle("禁用 UDP (no_udp)", isOn: $ocNoUDP)
            TextField("内网域名后缀（逗号分隔）", text: $ocDomainsText)
        }

        Section("客户端标识与保活") {
            TextField("上报的系统 (reported_os)", text: $ocReportedOS, prompt: Text("可选，如 mac-intel / win / linux-64"))
                .autocorrectionDisabled()
            TextField("User-Agent", text: $ocUserAgent, prompt: Text("可选，留空使用引擎默认值"))
                .autocorrectionDisabled()
            TextField("DPD 间隔 (dpd_interval)", text: $ocDPDInterval, prompt: Text("可选，如 30s"))
                .autocorrectionDisabled()
            EditorProblemCaption(problems, .openConnectDPD)
        }

        Section("网关证书") {
            Toggle("跳过证书校验（自签证书网关）", isOn: $ocTLSInsecure)
            TextField("SNI（可选，证书域名与网关地址不同时填写）", text: $ocTLSServerName)
            certificateField(title: "自定义 CA 证书 (PEM，可选)", text: $ocCACertificatePEMText)
        }
    }

    @ViewBuilder
    private func tailscaleSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("Tailscale 端点") {
            TextField("设备主机名（可选）", text: $tsHostname)
            TextField("Control URL（留空使用官方）", text: $tsControlURL)
            EditorProblemCaption(problems, .tailscaleControlURL)
            SecureField("Auth Key（留空则走浏览器扫码登录）", text: $secretInput)
                .onChange(of: secretInput) { _, typed in
                    if !typed.isEmpty {
                        secretClearedNotice = nil
                    }
                }
            EditorProblemCaption(problems, .tailscaleAuthKey)
            lostSecretNote(existingLine?.tailscale?.authKeyRef, label: "Auth Key", fieldText: secretInput)
            secretClearedNoticeText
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
    private func wireGuardSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("WireGuard 端点") {
            TextField("本机地址 CIDR（逗号分隔）", text: $wgLocalAddressText, prompt: Text("服务端分配的地址，如 10.0.0.2/32"))
                .autocorrectionDisabled()
            EditorProblemCaption(problems, .wireGuardLocalAddress)
            SecureField("私钥（存于钥匙串）", text: $wgPrivateKeyInput)
            EditorProblemCaption(problems, .wireGuardPrivateKey)
            lostSecretNote(existingLine?.wireguard?.privateKeyRef, label: "私钥", fieldText: wgPrivateKeyInput, optional: false)
            TextField("MTU", text: $wgMTUText, prompt: Text("可选，留空使用引擎默认值"))
            EditorProblemCaption(problems, .extra)
            secretClearedNoticeText
        }

        Section("Peer") {
            TextField("Peer 服务器地址", text: $wgPeerServer)
            TextField("Peer 端口", text: $wgPeerPortText)
            TextField("Peer 公钥", text: $wgPeerPublicKey)
                .autocorrectionDisabled()
            SecureField("预共享密钥（可选，存于钥匙串）", text: $wgPeerPSKInput)
            lostSecretNote(existingLine?.wireguard?.peers.first?.preSharedKeyRef, label: "预共享密钥", fieldText: wgPeerPSKInput)
            TextField("Allowed IPs", text: $wgPeerAllowedIPsText, prompt: Text("逗号分隔，单个地址可不带 /32、/128；全部流量走隧道填 0.0.0.0/0, ::/0"))
                .autocorrectionDisabled()
            TextField("Keepalive（秒）", text: $wgPeerKeepaliveText, prompt: Text("可选，如 25"))
            TextField("Reserved", text: $wgPeerReservedText, prompt: Text("可选，0–255 的数字，逗号分隔，如 1, 2, 3"))
            EditorProblemCaption(problems, .wireGuardPeer)
        }

        if type == XDialConstants.lineTypeWireGuard,
           existingLine?.type == XDialConstants.lineTypeWireGuard,
           (existingLine?.wireguard?.peers.count ?? 0) > 1 {
            Section("其余 Peer") {
                Text("这里只完整编辑第一个 Peer。其余 Peer 保存时原样保留；它们的预共享密钥丢失时可以在下面重新填写或选择不再使用，也可以删掉不用的 Peer。要改它们的其它设置，请通过分享链接或订阅重新导入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(wireGuardExtraPeers, id: \.index) { entry in
                    wireGuardExtraPeerRow(entry)
                }
                if !wgRemovedExtraPeers.isEmpty {
                    HStack {
                        Text("已删除 \(wgRemovedExtraPeers.count) 个 Peer，保存后生效")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("恢复") {
                            wgRemovedExtraPeers.removeAll()
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    /// A second or later peer of the line as opened and still kept, with the number it has in the line
    /// that would be saved (the shared messages count peers the same way).
    private struct WireGuardExtraPeer {
        let index: Int
        let number: Int
        let peer: XDialWireGuardPeer
        /// Its pre-shared key reference names a value the keychain did not have when the form was filled:
        /// the key has to be entered again (or the peer removed).
        let isPreSharedKeyMissing: Bool
    }

    private var wireGuardExtraPeers: [WireGuardExtraPeer] {
        guard let existingLine, existingLine.type == XDialConstants.lineTypeWireGuard,
              let peers = existingLine.wireguard?.peers, peers.count > 1 else {
            return []
        }
        var result: [WireGuardExtraPeer] = []
        var number = 1
        for (index, peer) in peers.enumerated().dropFirst() where !wgRemovedExtraPeers.contains(index) {
            number += 1
            // By what the keychain had when the form was filled (`openedSecrets`; empty counts as missing,
            // as in `AppStore.linesMissingCredentials`), not by the keychain now: a key that comes back
            // or goes meanwhile must not make the row (and its "不再使用" / typed key) appear or vanish
            // under the user. That change shows as "已在别处更新" (`loadedPeerSignatures`), and
            // "载入最新值" brings the rows up to date.
            let missing = peer.preSharedKeyRef?.trimmed.nilIfEmpty.map { ref in
                (openedSecrets[ref] ?? "").isEmpty
            } ?? false
            result.append(WireGuardExtraPeer(index: index, number: number, peer: peer, isPreSharedKeyMissing: missing))
        }
        return result
    }

    @ViewBuilder
    private func wireGuardExtraPeerRow(_ entry: WireGuardExtraPeer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("第 \(entry.number) 个 Peer：\(entry.peer.server):\(entry.peer.serverPort)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("删除这个 Peer", role: .destructive) {
                    wgRemovedExtraPeers.insert(entry.index)
                    wgExtraPeerPSKInputs.removeValue(forKey: entry.index)
                }
                .buttonStyle(.borderless)
            }
            if entry.isPreSharedKeyMissing {
                let input = wgExtraPeerPSKInputs[entry.index] ?? ""
                SecureField(
                    "第 \(entry.number) 个 Peer 的预共享密钥（可选，存于钥匙串）",
                    text: Binding(
                        get: { wgExtraPeerPSKInputs[entry.index] ?? "" },
                        set: { wgExtraPeerPSKInputs[entry.index] = $0 }
                    )
                )
                // Given up by its reference name, so removing other peers in the same save cannot make
                // it land on another peer.
                lostSecretNote(
                    entry.peer.preSharedKeyRef,
                    label: "第 \(entry.number) 个 Peer 的预共享密钥",
                    fieldText: input,
                    saysRestored: true
                )
            }
        }
    }

    /// The port hopping of the line as stored (kept by saving, `extra` goes over as it is), while the
    /// form still shows Hysteria2. Set only by imports; there is no field for it.
    private var portHopping: XDialPortHopping? {
        guard let existingLine, existingLine.type == type else { return nil }
        return existingLine.hysteria2PortHopping
    }

    /// `extra` is merged verbatim into the engine configuration and has no form of its own here. Port
    /// hopping is said next to the port field instead; the front proxy has its own picker.
    private var preservedSettingsNote: String? {
        guard let existingLine, existingLine.type == type else { return nil }
        let excluded = portHopping == nil ? ["detour"] : XDialLine.portHoppingExtraKeys.union(["detour"])
        let names = existingLine.extraDisplayNames(excluding: excluded)
        guard !names.isEmpty else { return nil }
        return "此线路还带有编辑器没有提供入口的附加参数（\(names.joined(separator: "、"))），保存时原样保留；这类参数需通过分享链接/订阅导入。"
    }

    /// Settings the selected protocol never reads and that saving therefore drops; surfaced so the cleanup is not silent.
    private var droppedSettingsNote: String? {
        guard let existingLine else { return nil }
        var notes: [String] = []
        var dropped: [String] = []
        let readsTLS = Self.tlsMode(for: type) != .unused || type == XDialConstants.lineTypeOpenConnect
        if existingLine.tls != nil && !readsTLS {
            dropped.append("TLS")
        }
        if existingLine.transport != nil && !Self.supportsTransport(type) {
            dropped.append("传输层")
        }
        if existingLine.multiplex != nil && !Self.readsMultiplex(type) {
            dropped.append("多路复用")
        }
        if !dropped.isEmpty {
            notes.append("当前协议不使用\(dropped.joined(separator: "、"))设置，此线路原有的相关设置会在保存后清除。")
        }
        if existingLine.type != type {
            let names = existingLine.extraDisplayNames()
            if !names.isEmpty {
                notes.append("原协议的附加参数（\(names.joined(separator: "、"))）不适用于新协议，保存后会清除。")
            }
        }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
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

    // MARK: Request headers

    private static func headersText(_ headers: [String: String]?) -> String {
        (headers ?? [:])
            .sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "\n")
    }

    /// One `Name: Value` per line. `.success(nil)` when nothing is entered. Turning the text into a
    /// map is input conversion: the shared rules see the map, not the text.
    private static func parseHeaders(_ text: String) -> Result<[String: String]?, XDialEditorProblem> {
        var headers: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            let entry = rawLine.trimmed
            if entry.isEmpty {
                continue
            }
            guard let colon = entry.firstIndex(of: ":") else {
                return .failure(XDialEditorProblem(.transport, "请求头「\(entry)」格式不正确：每行一条，写成 Name: Value"))
            }
            let headerName = String(entry[..<colon]).trimmed
            let headerValue = String(entry[entry.index(after: colon)...]).trimmed
            guard !headerName.isEmpty else {
                return .failure(XDialEditorProblem(.transport, "请求头「\(entry)」格式不正确：缺少名称，每行一条，写成 Name: Value"))
            }
            guard headers[headerName] == nil else {
                return .failure(XDialEditorProblem(.transport, "请求头 \(headerName) 重复了，请只保留一条"))
            }
            headers[headerName] = headerValue
        }
        return .success(headers.isEmpty ? nil : headers)
    }

    /// An optional whole number typed into a text field: `nil` when the field is left empty. Text that
    /// is not a number is reported under `field` (where the editor shows it) and read as empty.
    private static func optionalNumber<Value: FixedWidthInteger>(
        _ text: String,
        label: String,
        field: XDialEditorProblem.Field,
        problems: inout [XDialEditorProblem]
    ) -> Value? {
        let clean = text.trimmed
        if clean.isEmpty {
            return nil
        }
        guard let value = Value(clean), value >= 0 else {
            problems.append(XDialEditorProblem(field, "\(label)格式不正确：应为不小于 0 的整数，或留空"))
            return nil
        }
        return value
    }

    // MARK: Saving

    /// The form as a line, and what its secret fields hold keyed by that line's references (the
    /// `edited` / `editedSecrets` of `XDialEditorMerge.lineUpdate`; for a new line, what is written).
    private struct Draft: Equatable {
        var line: XDialLine
        var credentials: [String: String]
    }

    /// The form turned into a line. `inputProblems` are fields whose text could not be turned into a
    /// value at all (a port that is not a number, a malformed request header...); `redundant` are the
    /// shared problems such a failure makes pointless (the same port reported as missing as well).
    private struct DraftResult {
        var draft: Draft
        var inputProblems: [XDialEditorProblem]
        var redundant: Set<XDialEditorProblem>
    }

    private struct PreparedSave {
        /// What saving writes: from the shared `XDialEditorMerge` (the edit merged over the line as the
        /// library holds it now, with exactly the secrets that change), or the new line as it is.
        var edit: XDialLineEdit
        /// Everything that stops the save: input conversion first, then the shared rules applied to
        /// exactly what would be written.
        var problems: [XDialEditorProblem]
        /// The line was deleted from the library while this sheet was open (checked as the new manual
        /// line it would be saved as).
        var lineWasDeleted: Bool
    }

    /// `problems` as the bar at the bottom lists them. A later peer's pre-shared key that went from the
    /// keychain while the sheet was open has no field here until "载入最新值" brings that peer's row up
    /// to date (`wireGuardExtraPeers` follows what the form was filled with): while the banner offering
    /// it shows, its message says to press it first. `savedLine` is the line the problems are about
    /// (their peer numbers count its peers).
    private func problemsForBar(_ problems: [XDialEditorProblem], savedLine: XDialLine) -> [XDialEditorProblem] {
        guard !isClosing, libraryUpdate != nil,
              type == XDialConstants.lineTypeWireGuard,
              let peers = savedLine.wireguard?.peers, peers.count > 1 else {
            return problems
        }
        // The first peer's key has its field in the form at all times.
        let peersWithoutField: [(number: Int, ref: String)] = peers.enumerated().dropFirst().compactMap { index, peer in
            guard let ref = peer.preSharedKeyRef?.trimmed.nilIfEmpty,
                  !wireGuardExtraPeers.contains(where: { $0.isPreSharedKeyMissing && $0.peer.preSharedKeyRef?.trimmed == ref }) else {
                return nil
            }
            return (index + 1, ref)
        }
        guard !peersWithoutField.isEmpty else {
            return problems
        }
        return problems.map { problem in
            // The shared message for a lost key: "请重新填写第 N 个 Peer 的预共享密钥：之前保存的值已经不在钥匙串里".
            guard problem.field == .wireGuardPeer,
                  peersWithoutField.contains(where: { problem.message.hasPrefix("请重新填写第 \($0.number) 个 Peer 的预共享密钥") }) else {
                return problem
            }
            return XDialEditorProblem(.wireGuardPeer, problem.message + "，先点上方「载入最新值」")
        }
    }

    /// Builds what saving would write and checks it with the shared editor validation
    /// (`XDialEditorValidation.problems(for:credentials:in:isNew:)`); the form adds no rules of its own.
    private func prepareSave(recreatingDeletedLine: Bool) -> PreparedSave {
        let built = makeDraft()
        var lineWasDeleted = false
        var typeProblem: XDialEditorProblem?
        let edit: XDialLineEdit
        if let existingLine {
            if let current = store.library.lines.first(where: { $0.id == existingLine.id }) {
                // The library changed the protocol (or the SSH login) since the form was filled and the
                // user kept it: their edits merged onto it would make a line whose type and contents
                // disagree. Not saved; "载入最新值" first (the shared rule).
                typeProblem = XDialEditorReload.typeChangedElsewhere(
                    original: existingLine,
                    openedSecrets: openedSecrets,
                    current: current,
                    currentSecrets: XDialEditorReload.storedSecrets(of: current, in: store.credentials),
                    edited: built.draft.line,
                    editedUsesSSHPrivateKey: sshUsesPrivateKey
                )
                // Only what was changed here goes over the line as the library holds it now; a secret
                // is written only when retyped, deleted only when a field that showed it was emptied
                // (or a lost one was given up with "不再使用").
                edit = XDialEditorMerge.lineUpdate(
                    original: existingLine,
                    // Without the secrets that went from the keychain meanwhile: what their fields still
                    // show counts as typed, and is written back.
                    openedSecrets: XDialEditorReload.storedSecretsForMerge(
                        opened: openedSecrets,
                        currentLine: current,
                        credentials: store.credentials
                    ),
                    edited: built.draft.line,
                    editedSecrets: built.draft.credentials,
                    current: current,
                    // Matched by name; a field typed into again after "不再使用" wins over it, and a
                    // secret that came back to the keychain meanwhile is no longer lost and stays.
                    clearedReferences: XDialEditorReload.clearedReferencesForMerge(
                        cleared: clearedSecretRefs,
                        currentLine: current,
                        credentials: store.credentials
                    )
                )
            } else {
                // Deleted while open: saved as a NEW manual line (`lineCopy`), never as the old one
                // again. It gets an ID of its own (from the name, clear of every taken one), references
                // of its own with the values copied (the form's, else those read when the sheet
                // opened), and no source: nothing written can land on a secret another line still
                // shares, and the next refresh of the old source cannot delete it again.
                lineWasDeleted = !recreatingDeletedLine
                edit = XDialEditorMerge.lineCopy(
                    built.draft.line,
                    editedSecrets: built.draft.credentials,
                    fallbackSecrets: openedSecrets,
                    newID: store.suggestedObjectID(basedOn: built.draft.line.name, kind: .line),
                    // Reference names some line of the library already holds are not handed to the copy.
                    in: store.library,
                    // A secret already lost when the sheet opened, left untouched and not given up with
                    // "不再使用", gets a new reference without a value: the rules ask for it again,
                    // as when saving over the line.
                    original: existingLine,
                    clearedReferences: clearedSecretRefs
                )
            }
        } else {
            edit = XDialLineEdit(line: built.draft.line, credentials: built.draft.credentials, isNew: true)
        }
        let shared = XDialEditorValidation.problems(
            for: edit.line,
            credentials: edit.effectiveCredentials(over: store.credentials),
            in: store.library,
            isNew: edit.isNew
        )
        return PreparedSave(
            edit: edit,
            problems: mergingInputProblems(
                built.inputProblems,
                with: (typeProblem.map { [$0] } ?? []) + shared,
                redundant: built.redundant
            ),
            lineWasDeleted: lineWasDeleted
        )
    }

    private func save(recreatingDeletedLine: Bool = false) {
        // Saved already and closing: a second "保存" must not write again.
        guard !isClosing else { return }
        errorMessage = nil
        hasAttemptedSave = true
        let prepared = prepareSave(recreatingDeletedLine: recreatingDeletedLine)
        if prepared.lineWasDeleted {
            showDeletedPrompt = true
            return
        }
        // Every problem is marked next to its field and listed at the bottom of the sheet.
        guard prepared.problems.isEmpty else { return }
        let edit = prepared.edit
        do {
            if edit.isNew {
                // Refuses an ID that a line, a group or the engine already uses instead of replacing it.
                try store.createLine(edit.line, credentials: edit.credentials)
            } else {
                try store.upsertLine(edit.line, credentials: edit.credentials)
            }
            close()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Closes the sheet, once: nothing in it acts during the closing animation (`isClosing`).
    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }

    /// Builds the line from the form. Only converts text into values: whether the line can be saved is
    /// the shared validation's call (`prepareSave`). Empty fields stay empty, nothing is defaulted.
    private func makeDraft() -> DraftResult {
        var inputProblems: [XDialEditorProblem] = []
        var redundant: Set<XDialEditorProblem> = []
        let typedID = id.trimmed
        let cleanName = name.trimmed
        let cleanServer = server.trimmed

        let isOpenConnect = type == XDialConstants.lineTypeOpenConnect
        let isTailscale = type == XDialConstants.lineTypeTailscale
        let isWireGuard = type == XDialConstants.lineTypeWireGuard
        let isProxy = !Self.isEndpointType(type)
        let isShadowsocks = type == XDialConstants.lineTypeShadowsocks
        let isVMess = type == XDialConstants.lineTypeVMess
        let isHysteria2 = type == XDialConstants.lineTypeHysteria2
        let isTUIC = type == XDialConstants.lineTypeTUIC

        var resolvedServerPort: UInt16?
        if isProxy || isOpenConnect {
            resolvedServerPort = convertedPort(serverPortText, field: .port, problems: &inputProblems, redundant: &redundant)
        }

        // Start from the line the sheet was opened with, so anything without a field here survives.
        // When the protocol itself changes, what is left belongs to the old protocol — `extra` is merged
        // verbatim into the sing-box outbound and would be rejected there — so the line is rebuilt and
        // only what the form shows carries over.
        var line: XDialLine
        if let existingLine, existingLine.type == type {
            line = existingLine
        } else if let existingLine {
            line = XDialLine(id: existingLine.id, name: cleanName, sourceID: existingLine.sourceID, type: type)
            line.enabled = existingLine.enabled
        } else {
            // A taken or malformed typed ID is reported by the shared rules (`isNew`), and refused again
            // by `createLine`.
            let newID = EditorNewObjectID.resolved(typed: typedID, name: cleanName, kind: .line, store: store)
            line = XDialLine(id: newID, name: cleanName, type: type)
        }
        line.name = cleanName
        line.type = type
        line.enabled = mergedFlag(enabled, original: line.enabled, defaultValue: true)
        if isProxy || isOpenConnect {
            line.server = cleanServer.nilIfEmpty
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
        line.method = isShadowsocks ? method.trimmed.nilIfEmpty : nil
        line.flow = type == XDialConstants.lineTypeVLESS ? flow.trimmed.nilIfEmpty : nil

        // Protocol options: written for the protocol that reads them, cleared for every other one.
        line.plugin = isShadowsocks ? ssPlugin.trimmed.nilIfEmpty : nil
        line.pluginOpts = isShadowsocks ? ssPluginOpts.trimmed.nilIfEmpty : nil
        line.security = isVMess ? vmessSecurity.nilIfEmpty : nil
        line.alterID = isVMess
            ? Self.optionalNumber(vmessAlterIDText, label: "Alter ID ", field: .security, problems: &inputProblems)
            : nil
        line.network = Self.readsNetwork(type) ? network.nilIfEmpty : nil
        line.udpOverTCP = Self.readsUDPOverTCP(type)
            ? mergedFlag(udpOverTCP, original: line.udpOverTCP, defaultValue: false)
            : nil
        line.upMbps = isHysteria2
            ? Self.optionalNumber(upMbpsText, label: "上行带宽", field: .extra, problems: &inputProblems)
            : nil
        line.downMbps = isHysteria2
            ? Self.optionalNumber(downMbpsText, label: "下行带宽", field: .extra, problems: &inputProblems)
            : nil
        line.congestionControl = isTUIC ? tuicCongestionControl.nilIfEmpty : nil
        line.udpRelayMode = isTUIC ? tuicUDPRelayMode.nilIfEmpty : nil
        line.zeroRTTHandshake = isTUIC
            ? mergedFlag(tuicZeroRTT, original: line.zeroRTTHandshake, defaultValue: false)
            : nil

        if Self.readsMultiplex(type) {
            let baseMultiplex = line.multiplex
            var multiplex = baseMultiplex ?? XDialMultiplexOptions()
            multiplex.enabled = mergedFlag(muxEnabled, original: multiplex.enabled, defaultValue: false)
            multiplex.protocolName = muxProtocol.nilIfEmpty
            multiplex.maxConnections = Self.optionalNumber(
                muxMaxConnectionsText,
                label: "多路复用最大连接数",
                field: .multiplex,
                problems: &inputProblems
            )
            multiplex.padding = mergedFlag(muxPadding, original: multiplex.padding, defaultValue: false)
            line.multiplex = (baseMultiplex == nil && multiplex == XDialMultiplexOptions()) ? nil : multiplex
        } else {
            line.multiplex = nil
        }

        // Main credential (`credential_ref`) and the plaintext `uuid` field.
        let cleanUUID = uuid.trimmed
        let cleanSecret = secretInput.trimmed
        var mainSecret: String?
        /// The line keeps its main reference although nothing is written for it (a lost TUIC password).
        var keepsLostMainReference = false
        switch type {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            // Same shape as subscription imports: the UUID lives in the keychain only, and the compiler
            // reads the credential whenever the plaintext `uuid` field is empty. Any text is a valid UUID
            // here (upstream maps it to a UUIDv5); an empty one is reported by the shared rules. A line
            // that has its UUID in plain text and is saved with it unchanged keeps it there
            // (`XDialEditorMerge.lineUpdate`).
            line.uuid = nil
            mainSecret = cleanUUID.nilIfEmpty
        case XDialConstants.lineTypeTUIC:
            // The shared mapping of the two fields: UUID + password, UUID-only, or (password lost and
            // not given up with "不再使用") UUID + the lost password's reference, asked for again.
            let layout = XDialEditorMerge.tuicCredentialLayout(
                uuid: uuid,
                password: secretInput,
                original: existingLine,
                openedSecrets: openedSecrets,
                clearedReferences: clearedSecretRefs
            )
            line.uuid = layout.uuid
            mainSecret = layout.mainSecret
            keepsLostMainReference = layout.keepsLostPassword
        case XDialConstants.lineTypeSSH:
            line.uuid = nil
            if sshUsesPrivateKey {
                if sshPrivateKeyDraft.trimmed.isEmpty {
                    // Nothing pasted (also after "替换…"): the stored key goes back exactly as it is,
                    // never through a text field. Pressing "替换…" alone must not delete it.
                    mainSecret = storedSSHPrivateKey
                    if mainSecret == nil {
                        // The form says "private key" but holds none. A line without any credential is
                        // fine (the shared rules allow it), but it is made with the password option,
                        // not by leaving this box empty, which would drop a stored password unnoticed.
                        inputProblems.append(XDialEditorProblem(.secret, "请粘贴 SSH 私钥；不用私钥或密码登录请把认证方式切回“密码”并留空"))
                    }
                } else {
                    let checked = XDialEditorValidation.normalizedSSHPrivateKey(sshPrivateKeyDraft)
                    if let pem = checked.pem {
                        mainSecret = pem
                    } else {
                        inputProblems.append(XDialEditorProblem(.secret, "SSH 私钥格式不正确：\(checked.problem ?? "无法识别")"))
                        mainSecret = nil
                    }
                }
            } else {
                // A key pasted here has lost its line breaks; the shared rules say so.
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
        } else if keepsLostMainReference, let lostRef = existingLine?.credentialRef?.trimmed.nilIfEmpty {
            line.credentialRef = lostRef
        } else {
            line.credentialRef = nil
        }

        // Hysteria2 obfuscation: the compiler reads the password only while a type is set.
        if isHysteria2, let obfs = obfsType.nilIfEmpty {
            line.obfsType = obfs
            if let obfsPassword = obfsPasswordInput.trimmed.nilIfEmpty {
                let ref = line.obfsPasswordRef?.trimmed.nilIfEmpty ?? "line:\(line.id):obfs"
                line.obfsPasswordRef = ref
                lineCredentials[ref] = obfsPassword
            } else {
                // The shared rules ask for it.
                line.obfsPasswordRef = nil
            }
        } else {
            line.obfsType = nil
            line.obfsPasswordRef = nil
        }

        // TLS: written only where the compiler reads it.
        let tlsMode = Self.tlsMode(for: type)
        let cleanCertificate = certificatePEMText.trimmed
        if isOpenConnect {
            let baseTLS = existingLine?.type == type ? existingLine?.tls : nil
            var tls = baseTLS ?? XDialTLSOptions()
            tls.insecure = mergedFlag(ocTLSInsecure, original: tls.insecure, defaultValue: false)
            tls.serverName = ocTLSServerName.trimmed.nilIfEmpty
            let cleanCACertificate = ocCACertificatePEMText.trimmed
            if cleanCACertificate != (tls.certificatePEM ?? "").trimmed {
                tls.certificatePEM = cleanCACertificate.nilIfEmpty
            }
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
                tls.alpn = parseCommaList(alpnText)
                if cleanCertificate != (tls.certificatePEM ?? "").trimmed {
                    tls.certificatePEM = cleanCertificate.nilIfEmpty
                }
                if Self.supportsUTLS(type) {
                    tls.utlsFingerprint = utlsFingerprint.trimmed.nilIfEmpty
                    if realityEnabled {
                        var reality = tls.reality ?? XDialRealityOptions()
                        reality.enabled = true
                        // An empty key is reported by the shared rules.
                        reality.publicKey = realityPublicKey.trimmed.nilIfEmpty
                        reality.shortID = realityShortID.trimmed.nilIfEmpty
                        tls.reality = reality
                    } else if tls.reality?.enabled == true {
                        // Switched off: the key and short ID stay for later.
                        tls.reality?.enabled = false
                    }
                } else {
                    // QUIC: neither a uTLS fingerprint nor Reality applies.
                    tls.utlsFingerprint = nil
                    tls.reality = nil
                }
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
                // Switched off: keep SNI / ALPN / certificate for later, but Reality must go off too,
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
            var transport = (baseTransport?.type == transportType ? baseTransport : nil)
                ?? XDialTransportOptions(type: transportType)
            transport.type = transportType
            if Self.transportUsesHTTPFields(transportType) {
                transport.path = transportPath.trimmed.nilIfEmpty
                transport.host = parseCommaList(transportHostText)
                switch Self.parseHeaders(transportHeadersText) {
                case .success(let headers):
                    transport.headers = headers
                case .failure(let problem):
                    inputProblems.append(problem)
                    transport.headers = nil
                }
                transport.serviceName = nil
            } else if transportType == "grpc" {
                transport.serviceName = transportServiceName.trimmed.nilIfEmpty
                transport.path = nil
                transport.host = nil
                transport.headers = nil
            } else {
                transport.path = nil
                transport.host = nil
                transport.headers = nil
                transport.serviceName = nil
            }
            if transportType == "ws" {
                transport.maxEarlyData = Self.optionalNumber(
                    wsMaxEarlyDataText,
                    label: "Early Data 上限",
                    field: .transport,
                    problems: &inputProblems
                )
                transport.earlyDataHeaderName = wsEarlyDataHeaderName.trimmed.nilIfEmpty
            } else {
                transport.maxEarlyData = nil
                transport.earlyDataHeaderName = nil
            }
            line.transport = transport
        } else {
            line.transport = nil
        }

        if isOpenConnect {
            var oc = line.openconnect ?? XDialOpenConnectOptions()
            oc.flavor = ocFlavor.trimmed.nilIfEmpty
            oc.authGroup = ocAuthGroup.trimmed.nilIfEmpty
            oc.reportedOS = ocReportedOS.trimmed.nilIfEmpty
            oc.userAgent = ocUserAgent.trimmed.nilIfEmpty
            oc.noUDP = mergedFlag(ocNoUDP, original: oc.noUDP, defaultValue: false)
            oc.dpdInterval = ocDPDInterval.trimmed.nilIfEmpty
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
            let localAddress = parseCommaList(wgLocalAddressText) ?? []
            let privateKey = wgPrivateKeyInput.trimmed
            let peerServer = wgPeerServer.trimmed
            let peerPublicKey = wgPeerPublicKey.trimmed

            var wg = line.wireguard ?? XDialWireGuardOptions(localAddress: localAddress, privateKeyRef: "", peers: [])
            wg.localAddress = localAddress
            if privateKey.isEmpty {
                // No reference without a key: the shared rules then ask for the key instead of saying a
                // stored one went missing.
                wg.privateKeyRef = ""
            } else {
                // The store matches secrets to the line by the trimmed reference name.
                wg.privateKeyRef = wg.privateKeyRef.trimmed.nilIfEmpty ?? "line:\(line.id):wg-priv"
                lineCredentials[wg.privateKeyRef] = privateKey
            }
            wg.mtu = Self.optionalNumber(wgMTUText, label: "MTU ", field: .extra, problems: &inputProblems)

            // The shared rules name the peer the way they count them: "Peer " alone, "第 1 个 Peer 的" among several.
            // (Counted as saved: without the later peers removed here.)
            let keptPeerCount = wg.peers.isEmpty
                ? 1
                : 1 + wg.peers.indices.dropFirst().filter { !wgRemovedExtraPeers.contains($0) }.count
            let peerLabel = keptPeerCount > 1 ? "第 1 个 Peer 的" : "Peer "
            let peerPort = convertedPort(
                wgPeerPortText,
                label: "\(peerLabel)端口",
                field: .wireGuardPeer,
                problems: &inputProblems,
                redundant: &redundant
            ) ?? 0
            var reserved: [UInt8]? = []
            for token in parseCommaList(wgPeerReservedText) ?? [] {
                guard let byte = UInt8(token) else {
                    inputProblems.append(XDialEditorProblem(.wireGuardPeer, "Reserved 格式不正确：「\(token)」不是 0–255 之间的整数"))
                    reserved = nil
                    break
                }
                reserved?.append(byte)
            }

            var peer = wg.peers.first
                ?? XDialWireGuardPeer(server: peerServer, serverPort: peerPort, publicKey: peerPublicKey)
            peer.server = peerServer
            peer.serverPort = peerPort
            peer.publicKey = peerPublicKey
            peer.allowedIPs = parseCommaList(wgPeerAllowedIPsText)
            peer.persistentKeepalive = Self.optionalNumber(
                wgPeerKeepaliveText,
                label: "Keepalive ",
                field: .wireGuardPeer,
                problems: &inputProblems
            )
            peer.reserved = (reserved?.isEmpty ?? true) ? nil : reserved
            if let preSharedKey = wgPeerPSKInput.trimmed.nilIfEmpty {
                let ref = peer.preSharedKeyRef?.trimmed.nilIfEmpty ?? "line:\(line.id):wg-psk"
                peer.preSharedKeyRef = ref
                lineCredentials[ref] = preSharedKey
            } else {
                peer.preSharedKeyRef = nil
            }
            // The second and later peers stay as they are, except the ones removed here and a lost
            // pre-shared key entered again.
            var extraPeers: [XDialWireGuardPeer] = []
            for (index, var extra) in wg.peers.enumerated().dropFirst() where !wgRemovedExtraPeers.contains(index) {
                if let typed = wgExtraPeerPSKInputs[index]?.trimmed.nilIfEmpty {
                    let ref = extra.preSharedKeyRef?.trimmed.nilIfEmpty ?? "line:\(line.id):wg-psk-\(index + 1)"
                    extra.preSharedKeyRef = ref
                    lineCredentials[ref] = typed
                }
                extraPeers.append(extra)
            }
            wg.peers = [peer] + extraPeers
            line.wireguard = wg
        } else {
            line.wireguard = nil
        }

        // Front proxy: lives in `extra`, next to whatever else is passed through there.
        if detourID != (line.detourTargetID ?? "") {
            var extra = line.extra ?? [:]
            if detourID.isEmpty {
                extra.removeValue(forKey: "detour")
            } else {
                extra["detour"] = .string(detourID)
            }
            line.extra = extra.isEmpty ? nil : extra
        }

        // The fields are trimmed above. One still showing what was stored is handed over exactly as
        // stored, so an untouched secret is never taken for a retyped one (and rewritten trimmed).
        for (ref, value) in lineCredentials {
            if let opened = openedSecrets[ref], opened != value, opened.trimmed == value {
                lineCredentials[ref] = opened
            }
        }

        return DraftResult(
            draft: Draft(line: line, credentials: lineCredentials),
            inputProblems: inputProblems,
            redundant: redundant
        )
    }
}

// MARK: - Group Editor Sheet

struct GroupEditorSheet: View {
    @Bindable var store: AppStore
    /// The group as the sheet opened it, or as last brought up to date with "载入最新值": what the form
    /// was filled from and what saving merges against. `nil` for a new group. Kept as state: the
    /// workspace re-creates this view whenever the library changes, and the baseline must not move.
    @State private var baseGroup: XDialLineGroup?
    private var existingGroup: XDialLineGroup? { baseGroup }
    /// Every field as it was filled in from `baseGroup` (see `libraryUpdate`).
    @State private var loadedFields: FormFields
    /// Said by "载入最新值" when the group's mode changed elsewhere and settings of the old mode the
    /// user had changed were not carried over (`XDialEditorReload.groupOutcomeOfReload`).
    @State private var reloadModeNotice: String?
    /// Saved, or given up, and on the way out: "保存" and "取消" do nothing more, and the store change
    /// the save itself made is not reported as "已在别处更新" during the closing animation.
    @State private var isClosing = false
    @Environment(\.dismiss) private var dismiss

    @State private var id: String
    /// A new group's ID is derived from its name until the user types one of their own.
    @State private var idFollowsName: Bool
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
    /// Store errors of the last save (the shared validation's problems are computed, not stored).
    @State private var errorMessage: String?
    /// Set by the first press of "保存": from then on the problems follow what is typed.
    @State private var hasAttemptedSave = false
    /// The group was deleted from the library while this sheet was open; asks what to do with the edit.
    @State private var showDeletedPrompt = false
    /// Why a line or group cannot be a member of this group in its current mode, as the shared group
    /// rules say it (see `memberRuleProblems`). Recomputed when the mode or the library changes.
    @State private var memberRuleProblems: [String: String]
    /// Whether each line and group can carry traffic right now; rebuilt when the library changes.
    @State private var exits: ExitAvailabilityTable

    private struct MemberInfo {
        let title: String
        let badge: String
        /// Breaks the shared group rules: the group cannot be saved with this member.
        let ruleProblem: String?
        /// Allowed, but cannot carry traffic right now ("已停用", "没有可用成员", ...).
        let unavailableReason: String?
    }

    private struct MemberCandidate: Identifiable {
        let id: String
        let info: MemberInfo

        /// Why it cannot be added; such a candidate is listed greyed out with this text.
        var reason: String? { info.ruleProblem ?? info.unavailableReason }
    }

    init(store: AppStore, existingGroup: XDialLineGroup?) {
        self.store = store
        _baseGroup = State(initialValue: existingGroup)
        let fields = Self.formFields(for: existingGroup)
        _loadedFields = State(initialValue: fields)

        // A new group starts without an ID: it follows the name, and one left empty is generated on save.
        _id = State(initialValue: existingGroup?.id ?? "")
        _idFollowsName = State(initialValue: existingGroup == nil)
        _name = State(initialValue: fields.name)
        _mode = State(initialValue: fields.mode)
        _memberOrder = State(initialValue: fields.memberOrder)
        _followSourceID = State(initialValue: fields.followSourceID)
        _defaultSelected = State(initialValue: fields.defaultSelected)
        _testURL = State(initialValue: fields.testURL)
        _interval = State(initialValue: fields.interval)
        _toleranceText = State(initialValue: fields.toleranceText)
        _memberRuleProblems = State(initialValue: Self.memberRuleProblems(
            groupID: existingGroup?.id,
            mode: fields.mode,
            members: fields.memberOrder,
            library: store.library
        ))
        _exits = State(initialValue: ExitAvailabilityTable(library: store.library))
    }

    /// The form filled in from `group` (`nil`: a new group, with the new-group defaults).
    private static func formFields(for group: XDialLineGroup?) -> FormFields {
        var seenMembers: Set<String> = []
        let orderedMembers = (group?.members ?? []).filter { seenMembers.insert($0).inserted }
        // An existing group shows what is stored (empty = engine default); only new groups are pre-filled.
        let isNew = group == nil
        return FormFields(
            name: group?.name ?? "",
            mode: group?.mode ?? XDialConstants.groupModeSelector,
            memberOrder: orderedMembers,
            followSourceID: group?.followSourceID ?? "",
            defaultSelected: group?.selected ?? "",
            testURL: group?.testURL ?? (isNew ? "https://www.gstatic.com/generate_204" : ""),
            interval: group?.interval ?? (isNew ? "5m" : ""),
            // Empty means the default (50 ms), for a new group as well.
            toleranceText: group?.toleranceMS.map(String.init) ?? ""
        )
    }

    /// What the form shows for the object: every field the sheet has, as filled in when it opens.
    private struct FormFields: Equatable {
        var name: String
        var mode: String
        var memberOrder: [String]
        var followSourceID: String
        var defaultSelected: String
        var testURL: String
        var interval: String
        var toleranceText: String
    }

    /// Every field still showing what it was loaded with (`loaded`) takes its value from `next`; a
    /// field the user changed keeps what they typed.
    private func takeUntouchedFields(from next: FormFields, loaded: FormFields) {
        if name == loaded.name {
            name = next.name
        }
        if mode == loaded.mode {
            mode = next.mode
        }
        if memberOrder == loaded.memberOrder {
            memberOrder = next.memberOrder
        }
        if followSourceID == loaded.followSourceID {
            followSourceID = next.followSourceID
        }
        if defaultSelected == loaded.defaultSelected {
            defaultSelected = next.defaultSelected
        }
        if testURL == loaded.testURL {
            testURL = next.testURL
        }
        if interval == loaded.interval {
            interval = next.interval
        }
        if toleranceText == loaded.toleranceText {
            toleranceText = next.toleranceText
        }
    }

    /// The group as the library holds it now, when it differs from what the form was loaded with in
    /// a field the form shows (a subscription refresh, an edit elsewhere). `nil` otherwise, and for a new
    /// or deleted one.
    private var libraryUpdate: (object: XDialLineGroup, fields: FormFields)? {
        guard let existingGroup, let current = store.library.groups.first(where: { $0.id == existingGroup.id }) else {
            return nil
        }
        let fields = Self.formFields(for: current)
        return fields == loadedFields ? nil : (current, fields)
    }

    /// A setting of either mode (the selected member; test URL, interval, tolerance) differs from what
    /// the form was filled with. Members belong to both modes and are not counted.
    private var modeSettingsWereEdited: Bool {
        let loaded = loadedFields
        return defaultSelected != loaded.defaultSelected || testURL != loaded.testURL
            || interval != loaded.interval || toleranceText != loaded.toleranceText
    }

    /// "载入最新值": the untouched fields show the library's values, the changed ones stay, and the
    /// group as the library holds it now becomes what saving merges against.
    private func loadLatestValues() {
        guard let update = libraryUpdate else {
            return
        }
        let next = update.fields
        // Before the fields change. The mode changed elsewhere and this load brings it into the form:
        // the settings of the mode all take the library's values, nothing set for the old mode is
        // carried over (the shared rule); a mode the user picked here themselves stays, with its
        // settings. Members follow the usual rule either way.
        let outcome = XDialEditorReload.groupOutcomeOfReload(
            base: existingGroup,
            latest: update.object,
            formMode: mode,
            settingsWereEdited: modeSettingsWereEdited
        )
        if outcome.contentsFollowLibrary {
            defaultSelected = next.defaultSelected
            testURL = next.testURL
            interval = next.interval
            toleranceText = next.toleranceText
        }
        reloadModeNotice = outcome.notice
        baseGroup = update.object
        takeUntouchedFields(from: next, loaded: loadedFields)
        loadedFields = next
        refreshMemberRuleProblems()
    }

    // MARK: Member model

    /// For every line and group (plus `direct` and the given members), what the shared group rules say
    /// about a group of this ID and mode holding just that one member: gone, `block`, the group itself,
    /// a kind the mode cannot hold, a loop back to the group. The judgement is entirely the shared
    /// `XDialEditorValidation.groupProblems`; only its messages about the members are kept.
    private static func memberRuleProblems(
        groupID: String?,
        mode: String,
        members: [String],
        library: XDialLibrary
    ) -> [String: String] {
        // A group nobody has saved yet cannot be referenced; it is checked under an ID nothing uses.
        let probeID = groupID ?? library.uniqueID(basedOn: "editor-probe", kind: .group)
        var candidates = [XDialConstants.lineDirect]
        candidates.append(contentsOf: library.groups.map(\.id))
        candidates.append(contentsOf: library.lines.map(\.id))
        candidates.append(contentsOf: members)
        var seen: Set<String> = []
        var result: [String: String] = [:]
        for memberID in candidates where seen.insert(memberID).inserted {
            let probe = XDialLineGroup(id: probeID, name: "probe", mode: mode, members: [memberID])
            let messages = XDialEditorValidation.problems(for: probe, in: library)
                .filter { $0.field == .members }
                .map(\.message)
            if !messages.isEmpty {
                result[memberID] = messages.joined(separator: "；")
            }
        }
        return result
    }

    private func refreshMemberRuleProblems() {
        memberRuleProblems = Self.memberRuleProblems(
            groupID: existingGroup?.id,
            mode: mode,
            members: memberOrder,
            library: store.library
        )
    }

    private func memberInfo(_ memberID: String) -> MemberInfo {
        let library = store.library
        let title: String
        let badge: String
        if memberID == XDialConstants.lineDirect || memberID == XDialConstants.lineBlock {
            title = library.displayName(forTargetID: memberID)
            badge = "内置"
        } else if let line = library.lines.first(where: { $0.id == memberID }) {
            title = line.name
            badge = line.typeDisplayName
        } else if let group = library.groups.first(where: { $0.id == memberID }) {
            title = group.name
            badge = "线路组 · \(group.modeDisplayName)"
        } else {
            title = "已删除的成员"
            badge = "已删除"
        }
        return MemberInfo(
            title: title,
            badge: badge,
            ruleProblem: memberRuleProblems[memberID],
            unavailableReason: exits.reason(for: memberID)
        )
    }

    /// The group as the form describes it, before any check: what is saved and what is validated.
    private func draftGroup(id groupID: String, name cleanName: String, tolerance: UInt16?) -> XDialLineGroup {
        var group = existingGroup ?? XDialLineGroup(id: groupID, name: cleanName, mode: mode)
        group.name = cleanName
        group.mode = mode
        group.members = memberOrder.isEmpty ? nil : memberOrder
        group.followSourceID = followSourceID.nilIfEmpty
        if mode == XDialConstants.groupModeURLTest {
            group.selected = nil
            group.testURL = testURL.trimmed.nilIfEmpty
            group.interval = interval.trimmed.nilIfEmpty
            group.toleranceMS = tolerance
        } else {
            // Test parameters mean nothing to a selector; whatever is stored stays untouched.
            group.selected = defaultSelected.nilIfEmpty
        }
        return group
    }

    /// The members a selector would offer, from the shared `effectiveGroupMembers`: the explicit ones,
    /// then the followed source's lines.
    private var defaultCandidateIDs: [String] {
        let probe = XDialLineGroup(
            id: existingGroup?.id ?? "",
            name: "",
            mode: mode,
            members: memberOrder,
            followSourceID: followSourceID.nilIfEmpty
        )
        return store.library.effectiveGroupMembers(probe)
    }

    private var addableCandidates: [MemberCandidate] {
        let query = memberSearchText.trimmed
        let selected = Set(memberOrder)
        var out: [MemberCandidate] = []

        func consider(_ memberID: String, searchable: [String]) {
            // The group itself is never a choice.
            guard !selected.contains(memberID), memberID != existingGroup?.id else { return }
            let info = memberInfo(memberID)
            if !query.isEmpty {
                let haystack = searchable + [info.title, info.badge]
                guard haystack.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { return }
            }
            out.append(MemberCandidate(id: memberID, info: info))
        }

        consider(XDialConstants.lineDirect, searchable: [])
        for group in store.library.groups {
            consider(group.id, searchable: ["线路组"])
        }
        for line in store.library.lines {
            consider(line.id, searchable: [line.server ?? "", line.type])
        }
        return out
    }

    // MARK: Body

    var body: some View {
        let problems = hasAttemptedSave ? prepareSave(recreatingDeletedGroup: false).problems : []
        return NavigationStack {
            Form {
                if !isClosing, libraryUpdate != nil {
                    EditorExternalUpdateNotice(objectNoun: "这个线路组", onLoadLatest: loadLatestValues)
                }
                if let reloadModeNotice {
                    Section {
                        Label(reloadModeNotice, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(XDialTheme.connecting)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                infoSection(problems)
                if mode == XDialConstants.groupModeURLTest {
                    testSection(problems)
                }
                selectedMembersSection(problems)
                addMembersSection
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                EditorSaveProblemsBar(problems: problems, errorMessage: errorMessage)
            }
            .navigationTitle(existingGroup == nil ? "新建线路组" : "编辑线路组")
            .onChange(of: mode) { _, _ in
                refreshMemberRuleProblems()
            }
            .onChange(of: store.library) { _, library in
                exits = ExitAvailabilityTable(library: library)
                refreshMemberRuleProblems()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { close() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isClosing)
                }
            }
        }
        .xdialSheetFrame(width: 540, height: 600)
        .xdialOpaqueSheetSurface()
        .deletedWhileEditingPrompt(
            isPresented: $showDeletedPrompt,
            kind: .group,
            objectName: existingGroup?.name ?? "",
            onSaveAsNew: { save(recreatingDeletedGroup: true) },
            onDiscard: { close() }
        )
    }

    @ViewBuilder
    private func infoSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("线路组信息") {
            if existingGroup == nil {
                TextField(
                    "组 ID",
                    text: EditorNewObjectID.typedBinding(id: $id, followsName: $idFollowsName),
                    prompt: Text(EditorNewObjectID.prompt)
                )
                .autocorrectionDisabled()
            } else {
                TextField("组 ID", text: $id)
                    .disabled(true)
            }
            EditorProblemCaption(problems, .objectID)
            TextField("名称", text: $name)
                .onChange(of: name) { _, nextName in
                    if existingGroup == nil, idFollowsName {
                        id = EditorNewObjectID.followingName(nextName, kind: .group, store: store)
                    }
                }
            EditorProblemCaption(problems, .name)
            // Set this way only by the user (a load sets `mode` directly): their own pick makes what
            // the load said about the mode it brought past.
            Picker("模式", selection: Binding(
                get: { mode },
                set: { picked in
                    mode = picked
                    reloadModeNotice = nil
                }
            )) {
                Text(XDialConstants.groupModeDisplayName(XDialConstants.groupModeSelector))
                    .tag(XDialConstants.groupModeSelector)
                Text(XDialConstants.groupModeDisplayName(XDialConstants.groupModeURLTest))
                    .tag(XDialConstants.groupModeURLTest)
                if mode != XDialConstants.groupModeSelector, mode != XDialConstants.groupModeURLTest {
                    Text(XDialConstants.groupModeDisplayName(mode)).tag(mode)
                }
            }
            EditorProblemCaption(problems, .mode)
            Picker("自动收录来源", selection: $followSourceID) {
                Text("不自动收录").tag("")
                ForEach(store.library.sources) { source in
                    Text(source.name).tag(source.id)
                }
                if !followSourceID.isEmpty, !store.library.sources.contains(where: { $0.id == followSourceID }) {
                    Text("已删除的来源").tag(followSourceID)
                }
            }
            EditorProblemCaption(problems, .followSource)
            if mode == XDialConstants.groupModeSelector {
                defaultSelectedPicker
                EditorProblemCaption(problems, .selected)
            }
            if existingGroup == nil {
                Text(EditorNewObjectID.footnote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The selector's default: one of its members. Members that cannot carry traffic (or break the group
    /// rules) are shown with the reason and not offered; a default that left the members stays visible,
    /// marked, until another one is chosen (saving with it is refused by the shared rules).
    @ViewBuilder
    private var defaultSelectedPicker: some View {
        let candidates = defaultCandidateIDs
        Picker("默认选中项", selection: $defaultSelected) {
            Text("自动 / 第一个成员").tag("")
            ForEach(candidates, id: \.self) { memberID in
                let info = memberInfo(memberID)
                let reason = info.ruleProblem.map { _ in "不能放进本组" } ?? info.unavailableReason
                Text(Self.optionTitle(info.title, reason: reason, isCurrent: memberID == defaultSelected))
                    .tag(memberID)
                    .selectionDisabled(reason != nil && memberID != defaultSelected)
            }
            if !defaultSelected.isEmpty, !candidates.contains(defaultSelected) {
                Text(Self.optionTitle(
                    memberInfo(defaultSelected).title,
                    reason: "已不在成员里",
                    isCurrent: true
                ))
                .tag(defaultSelected)
            }
        }
    }

    private static func optionTitle(_ title: String, reason: String?, isCurrent: Bool) -> String {
        guard let reason else { return title }
        return isCurrent ? "\(title)（已失效：\(reason)）" : "\(title)（\(reason)）"
    }

    @ViewBuilder
    private func testSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("测速参数（留空使用引擎默认值）") {
            TextField("Test URL", text: $testURL, prompt: Text("https://www.gstatic.com/generate_204"))
                .autocorrectionDisabled()
            EditorProblemCaption(problems, .testURL)
            TextField("间隔", text: $interval, prompt: Text("例如 5m"))
                .autocorrectionDisabled()
            EditorProblemCaption(problems, .interval)
            TextField("容差 (ms)", text: $toleranceText, prompt: Text("留空使用默认 50 毫秒"))
            EditorProblemCaption(problems, .tolerance)
        }
    }

    @ViewBuilder
    private func selectedMembersSection(_ problems: [XDialEditorProblem]) -> some View {
        let breakingRules = memberOrder.filter { memberRuleProblems[$0] != nil }
        Section {
            if memberOrder.isEmpty {
                Text(followSourceID.isEmpty ? "还没有成员，从下方添加。" : "没有固定成员，仅使用自动收录来源的线路。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(memberOrder.enumerated()), id: \.element) { index, memberID in
                    selectedMemberRow(index: index, memberID: memberID, info: memberInfo(memberID))
                }
            }
            if !breakingRules.isEmpty {
                Button("移除全部不能留在本组的成员（\(breakingRules.count)）", role: .destructive) {
                    let removed = Set(breakingRules)
                    memberOrder.removeAll { removed.contains($0) }
                }
            }
            EditorProblemCaption(problems, .members)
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
                if let problem = info.ruleProblem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(XDialTheme.failed)
                } else if let reason = info.unavailableReason {
                    Text("\(reason)：暂时不能承载流量，可以保留在组里")
                        .font(.caption)
                        .foregroundStyle(XDialTheme.connecting)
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
    private var addMembersSection: some View {
        let candidates = addableCandidates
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
                                .foregroundStyle(candidate.reason == nil ? XDialTheme.accent : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                memberTitle(title: candidate.info.title, badge: candidate.info.badge)
                                if let reason = candidate.reason {
                                    Text(reason)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(candidate.reason != nil)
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

    /// The write a save performs.
    private enum SaveWrite {
        case create(XDialLineGroup)
        case update(XDialLineGroup)
    }

    private struct PreparedSave {
        var write: SaveWrite
        /// Input conversion first, then the shared rules applied to exactly what would be written.
        var problems: [XDialEditorProblem]
        /// The group was deleted from the library while this sheet was open (checked as recreated).
        var groupWasDeleted: Bool
    }

    /// Builds what saving would write and checks it with the shared group rules
    /// (`XDialEditorValidation.problems(for:in:isNew:)`); the form adds no rules of its own.
    private func prepareSave(recreatingDeletedGroup: Bool) -> PreparedSave {
        // The shared tolerance rule: empty or 0 = the default (stored as nothing), 1–65535 ms. A malformed
        // text is reported by `groupProblems(toleranceText:)` below. Text that still reads as what was
        // stored keeps the stored value as it is.
        let tolerance: UInt16?
        if toleranceText.trimmed == (existingGroup?.toleranceMS.map(String.init) ?? "") {
            tolerance = existingGroup?.toleranceMS
        } else if case .success(let normalized) = XDialEditorValidation.normalizedTolerance(toleranceText) {
            tolerance = normalized
        } else {
            tolerance = existingGroup?.toleranceMS
        }

        let cleanName = name.trimmed
        let newID = existingGroup == nil
            ? EditorNewObjectID.resolved(typed: id.trimmed, name: cleanName, kind: .group, store: store)
            : ""
        let group = draftGroup(id: newID, name: cleanName, tolerance: tolerance)

        let write: SaveWrite
        let checked: XDialLineGroup
        let isNew: Bool
        var groupWasDeleted = false
        var typeProblem: XDialEditorProblem?
        if let existingGroup,
           let current = store.library.groups.first(where: { $0.id == existingGroup.id }) {
            // The library changed the mode since the form was filled and the user kept it: not saved,
            // "载入最新值" first (the shared rule).
            typeProblem = XDialEditorReload.typeChangedElsewhere(original: existingGroup, current: current, edited: group)
            // Only what was changed here goes over the group as the library holds it now, so a member
            // picked from the menu bar or the CLI in the meantime is not undone.
            var merged = XDialEditorMerge.mergingGroup(original: existingGroup, edited: group, current: current)
            if let selected = merged.selected, selected != group.selected,
               !store.library.effectiveGroupMembers(merged).contains(selected) {
                // A pick made elsewhere meanwhile, of a member this edit removed.
                merged.selected = nil
            }
            write = .update(merged)
            checked = merged
            isNew = false
        } else {
            // Deleted while open: saving it means creating it again, so it is checked as new.
            groupWasDeleted = existingGroup != nil && !recreatingDeletedGroup
            write = .create(group)
            checked = group
            isNew = true
        }
        let shared = XDialEditorValidation.problems(
            for: checked,
            in: store.library,
            isNew: isNew,
            toleranceText: toleranceText
        )
        return PreparedSave(
            write: write,
            problems: (typeProblem.map { [$0] } ?? []) + shared,
            groupWasDeleted: groupWasDeleted
        )
    }

    private func save(recreatingDeletedGroup: Bool = false) {
        // Saved already and closing: a second "保存" must not write again.
        guard !isClosing else { return }
        errorMessage = nil
        hasAttemptedSave = true
        let prepared = prepareSave(recreatingDeletedGroup: recreatingDeletedGroup)
        if prepared.groupWasDeleted {
            showDeletedPrompt = true
            return
        }
        guard prepared.problems.isEmpty else { return }
        do {
            switch prepared.write {
            case .create(let group):
                // Refuses an ID that a line, a group or the engine already uses instead of replacing it.
                try store.createGroup(group)
            case .update(let group):
                try store.upsertGroup(group)
            }
            close()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Closes the sheet, once: nothing in it acts during the closing animation (`isClosing`).
    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }
}

// MARK: - RuleSet Editor Sheet

struct RuleSetEditorSheet: View {
    @Bindable var store: AppStore
    /// The rule set as the sheet opened it, or as last brought up to date with "载入最新值": what the
    /// form was filled from and what saving merges against. `nil` for a new rule set. Kept as state:
    /// the workspace re-creates this view whenever the library changes, and the baseline must not move.
    @State private var baseRuleSet: XDialRuleSet?
    private var existingRuleSet: XDialRuleSet? { baseRuleSet }
    /// Every field as it was filled in from `baseRuleSet` (see `libraryUpdate`).
    @State private var loadedFields: FormFields
    /// Said by "载入最新值" when the rule set's type changed elsewhere and content the user had changed
    /// was not carried over to it (`XDialEditorReload.ruleSetOutcomeOfReload`).
    @State private var reloadKindNotice: String?
    /// Saved, or given up, and on the way out: "保存" and "取消" do nothing more, and the store change
    /// the save itself made is not reported as "已在别处更新" during the closing animation.
    @State private var isClosing = false
    @Environment(\.dismiss) private var dismiss

    @State private var id: String
    /// A new rule set's ID is derived from its name until the user types one of their own.
    @State private var idFollowsName: Bool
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
    /// Store errors of the last save (the shared validation's problems are computed, not stored).
    @State private var errorMessage: String?
    /// Set by the first press of "保存": from then on the problems follow what is typed.
    @State private var hasAttemptedSave = false
    /// The rule set was deleted from the library while this sheet was open; asks what to do with the edit.
    @State private var showDeletedPrompt = false
    /// What the download-exit picker may offer; rebuilt when the library changes.
    @State private var exits: ExitAvailabilityTable

    init(store: AppStore, existingRuleSet: XDialRuleSet?) {
        self.store = store
        _baseRuleSet = State(initialValue: existingRuleSet)
        let fields = Self.formFields(for: existingRuleSet)
        _loadedFields = State(initialValue: fields)
        // A new rule set starts without an ID: it follows the name, and one left empty is generated on save.
        _id = State(initialValue: existingRuleSet?.id ?? "")
        _idFollowsName = State(initialValue: existingRuleSet == nil)
        _name = State(initialValue: fields.name)
        _kind = State(initialValue: fields.kind)
        _domainsText = State(initialValue: fields.domainsText)
        _suffixesText = State(initialValue: fields.suffixesText)
        _keywordsText = State(initialValue: fields.keywordsText)
        _regexesText = State(initialValue: fields.regexesText)
        _ipCIDRsText = State(initialValue: fields.ipCIDRsText)
        _portsText = State(initialValue: fields.portsText)
        _portRangesText = State(initialValue: fields.portRangesText)
        _remoteURL = State(initialValue: fields.remoteURL)
        _remoteFormat = State(initialValue: fields.remoteFormat)
        _downloadDetour = State(initialValue: fields.downloadDetour)
        _updateInterval = State(initialValue: fields.updateInterval)
        _exits = State(initialValue: ExitAvailabilityTable(library: store.library))
    }

    /// The form filled in from `ruleSet` (`nil`: a new rule set, with the new-rule-set defaults).
    private static func formFields(for ruleSet: XDialRuleSet?) -> FormFields {
        FormFields(
            name: ruleSet?.name ?? "",
            kind: ruleSet?.kind ?? XDialConstants.ruleSetInline,
            domainsText: (ruleSet?.domains ?? []).joined(separator: "\n"),
            suffixesText: (ruleSet?.domainSuffixes ?? []).joined(separator: "\n"),
            keywordsText: (ruleSet?.domainKeywords ?? []).joined(separator: "\n"),
            regexesText: (ruleSet?.domainRegexes ?? []).joined(separator: "\n"),
            ipCIDRsText: (ruleSet?.ipCIDRs ?? []).joined(separator: "\n"),
            portsText: (ruleSet?.ports ?? []).map(String.init).joined(separator: ", "),
            portRangesText: (ruleSet?.portRanges ?? []).joined(separator: ", "),
            remoteURL: ruleSet?.url ?? "",
            // Empty format = let the engine decide from the URL extension (the model and compiler both allow it).
            remoteFormat: ruleSet?.format ?? "",
            downloadDetour: ruleSet?.downloadDetour ?? "",
            updateInterval: ruleSet?.updateInterval ?? (ruleSet == nil ? "1d" : "")
        )
    }

    /// What the form shows for the object: every field the sheet has, as filled in when it opens.
    private struct FormFields: Equatable {
        var name: String
        var kind: String
        var domainsText: String
        var suffixesText: String
        var keywordsText: String
        var regexesText: String
        var ipCIDRsText: String
        var portsText: String
        var portRangesText: String
        var remoteURL: String
        var remoteFormat: String
        var downloadDetour: String
        var updateInterval: String
    }

    /// Every field still showing what it was loaded with (`loaded`) takes its value from `next`; a
    /// field the user changed keeps what they typed.
    private func takeUntouchedFields(from next: FormFields, loaded: FormFields) {
        if name == loaded.name {
            name = next.name
        }
        if kind == loaded.kind {
            kind = next.kind
        }
        if domainsText == loaded.domainsText {
            domainsText = next.domainsText
        }
        if suffixesText == loaded.suffixesText {
            suffixesText = next.suffixesText
        }
        if keywordsText == loaded.keywordsText {
            keywordsText = next.keywordsText
        }
        if regexesText == loaded.regexesText {
            regexesText = next.regexesText
        }
        if ipCIDRsText == loaded.ipCIDRsText {
            ipCIDRsText = next.ipCIDRsText
        }
        if portsText == loaded.portsText {
            portsText = next.portsText
        }
        if portRangesText == loaded.portRangesText {
            portRangesText = next.portRangesText
        }
        if remoteURL == loaded.remoteURL {
            remoteURL = next.remoteURL
        }
        if remoteFormat == loaded.remoteFormat {
            remoteFormat = next.remoteFormat
        }
        if downloadDetour == loaded.downloadDetour {
            downloadDetour = next.downloadDetour
        }
        if updateInterval == loaded.updateInterval {
            updateInterval = next.updateInterval
        }
    }

    /// The rule set as the library holds it now, when it differs from what the form was loaded with in
    /// a field the form shows (a subscription refresh, an edit elsewhere). `nil` otherwise, and for a new
    /// or deleted one.
    private var libraryUpdate: (object: XDialRuleSet, fields: FormFields)? {
        guard let existingRuleSet, let current = store.library.ruleSets.first(where: { $0.id == existingRuleSet.id }) else {
            return nil
        }
        let fields = Self.formFields(for: current)
        return fields == loadedFields ? nil : (current, fields)
    }

    /// The content of either type (inline conditions, remote download settings) differs from what the
    /// form was filled with.
    private var contentWasEdited: Bool {
        let loaded = loadedFields
        return domainsText != loaded.domainsText || suffixesText != loaded.suffixesText
            || keywordsText != loaded.keywordsText || regexesText != loaded.regexesText
            || ipCIDRsText != loaded.ipCIDRsText || portsText != loaded.portsText
            || portRangesText != loaded.portRangesText || remoteURL != loaded.remoteURL
            || remoteFormat != loaded.remoteFormat || downloadDetour != loaded.downloadDetour
            || updateInterval != loaded.updateInterval
    }

    /// "载入最新值": the untouched fields show the library's values, the changed ones stay, and the
    /// rule set as the library holds it now becomes what saving merges against.
    private func loadLatestValues() {
        guard let update = libraryUpdate else {
            return
        }
        let next = update.fields
        // Before the fields change. The type changed elsewhere and this load brings it into the form:
        // nothing typed for the old type is carried over (the shared rule, as for a line's protocol);
        // a type the user picked here themselves stays, with what they typed for it.
        let outcome = XDialEditorReload.ruleSetOutcomeOfReload(
            base: existingRuleSet,
            latest: update.object,
            formKind: kind,
            contentsWereEdited: contentWasEdited
        )
        if outcome.contentsFollowLibrary {
            domainsText = next.domainsText
            suffixesText = next.suffixesText
            keywordsText = next.keywordsText
            regexesText = next.regexesText
            ipCIDRsText = next.ipCIDRsText
            portsText = next.portsText
            portRangesText = next.portRangesText
            remoteURL = next.remoteURL
            remoteFormat = next.remoteFormat
            downloadDetour = next.downloadDetour
            updateInterval = next.updateInterval
        }
        reloadKindNotice = outcome.notice
        baseRuleSet = update.object
        takeUntouchedFields(from: next, loaded: loadedFields)
        loadedFields = next
    }

    var body: some View {
        let problems = hasAttemptedSave ? prepareSave(recreatingDeletedRuleSet: false).problems : []
        return NavigationStack {
            Form {
                if !isClosing, libraryUpdate != nil {
                    EditorExternalUpdateNotice(objectNoun: "这个规则集", onLoadLatest: loadLatestValues)
                }
                if let reloadKindNotice {
                    Section {
                        Label(reloadKindNotice, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(XDialTheme.connecting)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section("规则集基本信息") {
                    if existingRuleSet == nil {
                        TextField(
                            "规则集 ID",
                            text: EditorNewObjectID.typedBinding(id: $id, followsName: $idFollowsName),
                            prompt: Text(EditorNewObjectID.prompt)
                        )
                        .autocorrectionDisabled()
                    } else {
                        TextField("规则集 ID", text: $id)
                            .disabled(true)
                    }
                    EditorProblemCaption(problems, .objectID)
                    TextField("名称", text: $name)
                        .onChange(of: name) { _, nextName in
                            if existingRuleSet == nil, idFollowsName {
                                id = EditorNewObjectID.followingName(nextName, kind: .ruleSet, store: store)
                            }
                        }
                    EditorProblemCaption(problems, .name)
                    // Set this way only by the user (a load sets `kind` directly): their own pick makes
                    // what the load said about the type it brought past.
                    Picker("类型", selection: Binding(
                        get: { kind },
                        set: { picked in
                            kind = picked
                            reloadKindNotice = nil
                        }
                    )) {
                        Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetInline))
                            .tag(XDialConstants.ruleSetInline)
                        Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetRemote))
                            .tag(XDialConstants.ruleSetRemote)
                        if kind != XDialConstants.ruleSetInline, kind != XDialConstants.ruleSetRemote {
                            Text(XDialConstants.ruleSetKindDisplayName(kind)).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    EditorProblemCaption(problems, .kind)
                    if existingRuleSet == nil {
                        Text(EditorNewObjectID.footnote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if kind == XDialConstants.ruleSetRemote {
                    remoteSection(problems)
                } else {
                    inlineSection(problems)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                EditorSaveProblemsBar(problems: problems, errorMessage: errorMessage)
            }
            .onChange(of: store.library) { _, library in
                exits = ExitAvailabilityTable(library: library)
            }
            .navigationTitle(existingRuleSet == nil ? "新建规则集" : "编辑规则集")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { close() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isClosing)
                }
            }
        }
        .xdialSheetFrame(width: 540, height: 560)
        .xdialOpaqueSheetSurface()
        .deletedWhileEditingPrompt(
            isPresented: $showDeletedPrompt,
            kind: .ruleSet,
            objectName: existingRuleSet?.name ?? "",
            onSaveAsNew: { save(recreatingDeletedRuleSet: true) },
            onDiscard: { close() }
        )
    }

    private func inlineSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("匹配条件（每行一条，也可用逗号分隔；正则只能每行一条）") {
            multilineField("精确域名 (domains)", text: $domainsText)
            multilineField("域名后缀 (domain_suffixes)", text: $suffixesText)
            multilineField("域名关键词 (domain_keywords)", text: $keywordsText)
            multilineField("域名正则 (domain_regexes) · 每行一条，逗号属于正则本身", text: $regexesText)
            multilineField("IP / CIDR (ip_cidrs)", text: $ipCIDRsText)
            TextField("端口（逗号分隔，例如 80, 443）", text: $portsText)
            TextField("端口范围（逗号分隔，例如 1000:2000）", text: $portRangesText)
            EditorProblemCaption(problems, .conditions)
        }
    }

    private func remoteSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("远程规则集") {
            TextField("规则集 URL（.srs / .json）", text: $remoteURL)
                .autocorrectionDisabled()
            EditorProblemCaption(problems, .url)
            Picker("格式", selection: $remoteFormat) {
                Text("自动（按扩展名）").tag("")
                Text("二进制 (.srs)").tag("binary")
                Text("源码 (.json)").tag("source")
                if !remoteFormat.isEmpty, remoteFormat != "binary", remoteFormat != "source" {
                    Text(remoteFormat).tag(remoteFormat)
                }
            }
            EditorProblemCaption(problems, .format)
            if remoteFormat.isEmpty {
                Text("按 URL 的 .srs / .json 扩展名识别；扩展名无法识别时按二进制处理。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("下载出口", selection: $downloadDetour) {
                Text("默认").tag("")
                Text(XDialConstants.lineTypeDisplayName(XDialConstants.lineDirect)).tag(XDialConstants.lineDirect)
                ForEach(store.library.groups) { group in
                    downloadExitOption("线路组 · \(group.name)", id: group.id)
                }
                ForEach(store.library.lines) { line in
                    downloadExitOption(line.name, id: line.id)
                }
                if let staleTitle = staleDownloadDetourTitle {
                    Text(staleTitle).tag(downloadDetour)
                }
            }
            EditorProblemCaption(problems, .downloadDetour)
            TextField("更新周期", text: $updateInterval, prompt: Text("留空默认 1d"))
                .autocorrectionDisabled()
            EditorProblemCaption(problems, .updateInterval)
        }
    }

    /// One download exit: unusable ones carry the reason and are not offered; the current one stays.
    private func downloadExitOption(_ title: String, id targetID: String) -> some View {
        Text(exits.optionTitle(title, id: targetID, selectedID: downloadDetour))
            .tag(targetID)
            .selectionDisabled(exits.reason(for: targetID) != nil && targetID != downloadDetour)
    }

    /// The entry for a download exit that is none of the choices (gone, or `block`); `nil` otherwise.
    private var staleDownloadDetourTitle: String? {
        guard !downloadDetour.isEmpty, downloadDetour != XDialConstants.lineDirect else { return nil }
        if downloadDetour == XDialConstants.lineBlock {
            return "阻断（已失效：不能作为下载出口）"
        }
        guard !exits.exists(downloadDetour) else { return nil }
        return "已删除的出口"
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

    /// The write a save performs.
    private enum SaveWrite {
        case create(XDialRuleSet)
        case update(XDialRuleSet)
    }

    private struct PreparedSave {
        var write: SaveWrite
        /// Input conversion first, then the shared rules applied to exactly what would be written.
        var problems: [XDialEditorProblem]
        /// The rule set was deleted from the library while this sheet was open (checked as recreated).
        var ruleSetWasDeleted: Bool
    }

    /// Builds what saving would write and checks it with the shared rule-set rules
    /// (`XDialEditorValidation.problems(for:in:isNew:)`); the form adds no rules of its own.
    private func prepareSave(recreatingDeletedRuleSet: Bool) -> PreparedSave {
        var inputProblems: [XDialEditorProblem] = []
        let cleanName = name.trimmed

        var rs = existingRuleSet ?? XDialRuleSet(
            id: EditorNewObjectID.resolved(typed: id.trimmed, name: cleanName, kind: .ruleSet, store: store),
            name: cleanName,
            kind: kind
        )
        rs.name = cleanName
        rs.kind = kind

        if kind == XDialConstants.ruleSetRemote {
            rs.url = remoteURL.trimmed.nilIfEmpty
            rs.format = remoteFormat.nilIfEmpty
            rs.downloadDetour = downloadDetour.nilIfEmpty
            rs.updateInterval = updateInterval.trimmed.nilIfEmpty

            rs.domains = nil
            rs.domainSuffixes = nil
            rs.domainKeywords = nil
            rs.domainRegexes = nil
            rs.ipCIDRs = nil
            rs.ports = nil
            rs.portRanges = nil
        } else {
            // Only turning the text into numbers; which port numbers are allowed is the shared rules' call.
            var parsedPorts: [UInt16] = []
            for token in parseMultiList(portsText) ?? [] {
                if let port = UInt16(token) {
                    parsedPorts.append(port)
                } else {
                    inputProblems.append(XDialEditorProblem(.conditions, "端口格式不正确：「\(token)」不是 1–65535 之间的整数"))
                }
            }
            rs.domains = parseMultiList(domainsText)
            rs.domainSuffixes = parseMultiList(suffixesText)
            rs.domainKeywords = parseMultiList(keywordsText)
            // A regex may contain commas itself (`{1,3}`), so this field is split by line only.
            rs.domainRegexes = parseLineList(regexesText)
            rs.ipCIDRs = parseMultiList(ipCIDRsText)
            rs.ports = parsedPorts.isEmpty ? nil : parsedPorts
            rs.portRanges = parseMultiList(portRangesText)

            rs.url = nil
            rs.format = nil
            rs.downloadDetour = nil
            rs.updateInterval = nil
        }

        let write: SaveWrite
        let checked: XDialRuleSet
        let isNew: Bool
        var ruleSetWasDeleted = false
        var typeProblem: XDialEditorProblem?
        if let existingRuleSet,
           let current = store.library.ruleSets.first(where: { $0.id == existingRuleSet.id }) {
            // The library changed the type (inline / remote) since the form was filled and the user
            // kept it: their content would land in a rule set that never reads it. Not saved,
            // "载入最新值" first (the shared rule).
            typeProblem = XDialEditorReload.typeChangedElsewhere(original: existingRuleSet, current: current, edited: rs)
            // Only what was changed here goes over the rule set as the library holds it now.
            let merged = XDialEditorMerge.mergingRuleSet(original: existingRuleSet, edited: rs, current: current)
            write = .update(merged)
            checked = merged
            isNew = false
        } else {
            // Deleted while open: saving it means creating it again, so it is checked as new.
            ruleSetWasDeleted = existingRuleSet != nil && !recreatingDeletedRuleSet
            write = .create(rs)
            checked = rs
            isNew = true
        }
        // A port that is not a number also leaves the inline set without that condition; the shared
        // "no condition at all" message would then only repeat it.
        let redundant: Set<XDialEditorProblem> = inputProblems.isEmpty
            ? []
            : [XDialEditorProblem(.conditions, "请至少填写一项匹配条件（域名、IP 段或端口）")]
        let shared = XDialEditorValidation.problems(for: checked, in: store.library, isNew: isNew)
        return PreparedSave(
            write: write,
            problems: mergingInputProblems(inputProblems, with: (typeProblem.map { [$0] } ?? []) + shared, redundant: redundant),
            ruleSetWasDeleted: ruleSetWasDeleted
        )
    }

    private func save(recreatingDeletedRuleSet: Bool = false) {
        // Saved already and closing: a second "保存" must not write again.
        guard !isClosing else { return }
        errorMessage = nil
        hasAttemptedSave = true
        let prepared = prepareSave(recreatingDeletedRuleSet: recreatingDeletedRuleSet)
        if prepared.ruleSetWasDeleted {
            showDeletedPrompt = true
            return
        }
        guard prepared.problems.isEmpty else { return }
        do {
            switch prepared.write {
            case .create(let ruleSet):
                // Refuses an ID that is already taken instead of replacing the rule set that owns it.
                try store.createRuleSet(ruleSet)
            case .update(let ruleSet):
                try store.upsertRuleSet(ruleSet)
            }
            close()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Closes the sheet, once: nothing in it acts during the closing animation (`isClosing`).
    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }
}

// MARK: - Source Editor Sheet

struct SourceEditorSheet: View {
    @Bindable var store: AppStore
    /// The source as the sheet opened it, or as last brought up to date with "载入最新值": what the form
    /// was filled from and what saving merges against. Kept as state: the workspace re-creates this
    /// view whenever the library changes, and the baseline must not move with it.
    @State private var baseSource: XDialSource
    private var existingSource: XDialSource { baseSource }
    /// Every field as it was filled in from `baseSource` (see `libraryUpdate`).
    @State private var loadedFields: FormFields
    /// Saved, or given up, and on the way out: "保存" and "取消" do nothing more, and the store change
    /// the save itself made is not reported as "已在别处更新" during the closing animation.
    @State private var isClosing = false
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var urlString: String
    @State private var autoUpdateMinutesText: String
    /// Store errors of the last save (the shared validation's problems are computed, not stored).
    @State private var errorMessage: String?
    /// Set by the first press of "保存": from then on the problems follow what is typed.
    @State private var hasAttemptedSave = false
    /// The source was deleted from the library while this sheet was open; asks what to do with the edit.
    @State private var showDeletedPrompt = false

    init(store: AppStore, existingSource: XDialSource) {
        self.store = store
        _baseSource = State(initialValue: existingSource)
        let fields = Self.formFields(for: existingSource)
        _loadedFields = State(initialValue: fields)
        _name = State(initialValue: fields.name)
        _urlString = State(initialValue: fields.urlString)
        _autoUpdateMinutesText = State(initialValue: fields.autoUpdateMinutesText)
    }

    /// The form filled in from `source`. Its update time and warnings are not fields: a refresh that
    /// only changes those is not "updated elsewhere".
    private static func formFields(for source: XDialSource) -> FormFields {
        FormFields(
            name: source.name,
            urlString: source.url ?? "",
            autoUpdateMinutesText: source.autoUpdateIntervalMinutes.map(String.init) ?? ""
        )
    }

    /// What the form shows for the object: every field the sheet has, as filled in when it opens.
    private struct FormFields: Equatable {
        var name: String
        var urlString: String
        var autoUpdateMinutesText: String
    }

    /// Every field still showing what it was loaded with (`loaded`) takes its value from `next`; a
    /// field the user changed keeps what they typed.
    private func takeUntouchedFields(from next: FormFields, loaded: FormFields) {
        if name == loaded.name {
            name = next.name
        }
        if urlString == loaded.urlString {
            urlString = next.urlString
        }
        if autoUpdateMinutesText == loaded.autoUpdateMinutesText {
            autoUpdateMinutesText = next.autoUpdateMinutesText
        }
    }

    /// The source as the library holds it now, when it differs from what the form was loaded with in
    /// a field the form shows (an edit from the menu bar or the command line; a refresh does not change
    /// the name, link or interval). `nil` otherwise (also when it was deleted).
    private var libraryUpdate: (object: XDialSource, fields: FormFields)? {
        guard let current = store.library.sources.first(where: { $0.id == existingSource.id }) else {
            return nil
        }
        let fields = Self.formFields(for: current)
        return fields == loadedFields ? nil : (current, fields)
    }

    /// "载入最新值": the untouched fields show the library's values, the changed ones stay, and the
    /// source as the library holds it now becomes what saving merges against.
    private func loadLatestValues() {
        guard let update = libraryUpdate else {
            return
        }
        baseSource = update.object
        takeUntouchedFields(from: update.fields, loaded: loadedFields)
        loadedFields = update.fields
    }

    var body: some View {
        let problems = hasAttemptedSave ? prepareSave(recreatingDeletedSource: false).problems : []
        return NavigationStack {
            Form {
                if !isClosing, libraryUpdate != nil {
                    EditorExternalUpdateNotice(objectNoun: "这个来源", example: nil, onLoadLatest: loadLatestValues)
                }
                Section("来源配置") {
                    LabeledContent("来源 ID", value: existingSource.id)
                    TextField("显示名称", text: $name)
                    EditorProblemCaption(problems, .name)
                    TextField("订阅 URL（可选，https://...）", text: $urlString)
                        .autocorrectionDisabled()
                    EditorProblemCaption(problems, .url, .kind)
                }

                Section {
                    TextField("自动更新间隔（分钟）", text: $autoUpdateMinutesText, prompt: Text("不自动更新"))
                    EditorProblemCaption(problems, .autoUpdateInterval)
                } header: {
                    Text("自动更新")
                } footer: {
                    Text("分钟，App 运行期间检查，\(XDialEditorValidation.autoUpdateMinimumMinutes)–\(XDialEditorValidation.autoUpdateMaximumMinutes)；留空或 0 表示不自动更新。")
                }

                updateStatusSection
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .textFieldStyle(.roundedBorder)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                EditorSaveProblemsBar(problems: problems, errorMessage: errorMessage)
            }
            .navigationTitle("编辑订阅来源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { close() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isClosing)
                }
            }
        }
        .xdialSheetFrame(width: 500, height: 440)
        .xdialOpaqueSheetSurface()
        .deletedWhileEditingPrompt(
            isPresented: $showDeletedPrompt,
            kind: .source,
            objectName: existingSource.name,
            note: "它的线路已随来源一起删除；另存的来源不含线路，保存后可以手动更新重新拉取。",
            onSaveAsNew: { save(recreatingDeletedSource: true) },
            onDiscard: { close() }
        )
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

    /// The write a save performs.
    private enum SaveWrite {
        case create(XDialSource)
        case update(XDialSource)
    }

    private struct PreparedSave {
        var write: SaveWrite
        /// Input conversion first, then the shared rules applied to exactly what would be written.
        var problems: [XDialEditorProblem]
        /// The source was deleted from the library while this sheet was open (checked as recreated).
        var sourceWasDeleted: Bool
    }

    /// Builds what saving would write and checks it with the shared source rules
    /// (`XDialEditorValidation.problems(for:in:isNew:)`); the form adds no rules of its own.
    private func prepareSave(recreatingDeletedSource: Bool) -> PreparedSave {
        var inputProblems: [XDialEditorProblem] = []
        let cleanURL = urlString.trimmed

        // Text to minutes (empty or 0 = off) with the shared bounds.
        var intervalMinutes: Int?
        switch XDialEditorValidation.normalizedAutoUpdateMinutes(autoUpdateMinutesText) {
        case .success(let minutes):
            intervalMinutes = minutes
        case .failure(let problem):
            inputProblems.append(problem)
            intervalMinutes = nil
        }

        var nextKind = existingSource.kind
        if !cleanURL.isEmpty && existingSource.kind == XDialConstants.sourceImported {
            nextKind = XDialConstants.sourceSubscription
        } else if cleanURL.isEmpty && existingSource.kind == XDialConstants.sourceSubscription {
            nextKind = XDialConstants.sourceImported
        }

        var updated = existingSource
        updated.name = name.trimmed
        updated.kind = nextKind
        updated.url = cleanURL.nilIfEmpty
        updated.autoUpdateIntervalMinutes = intervalMinutes

        let write: SaveWrite
        let checked: XDialSource
        let isNew: Bool
        var sourceWasDeleted = false
        if let current = store.library.sources.first(where: { $0.id == existingSource.id }) {
            // Only what was changed here goes over the source as the library holds it now, so an
            // update that ran in the meantime keeps its timestamp and warnings.
            let merged = XDialEditorMerge.mergingSource(original: existingSource, edited: updated, current: current)
            write = .update(merged)
            checked = merged
            isNew = false
        } else {
            sourceWasDeleted = !recreatingDeletedSource
            // The lines went with the source; what was imported back then no longer describes it.
            updated.updatedAt = nil
            updated.importWarnings = nil
            write = .create(updated)
            checked = updated
            isNew = true
        }
        let shared = XDialEditorValidation.problems(for: checked, in: store.library, isNew: isNew)
        return PreparedSave(
            write: write,
            problems: mergingInputProblems(inputProblems, with: shared),
            sourceWasDeleted: sourceWasDeleted
        )
    }

    private func save(recreatingDeletedSource: Bool = false) {
        // Saved already and closing: a second "保存" must not write again.
        guard !isClosing else { return }
        errorMessage = nil
        hasAttemptedSave = true
        let prepared = prepareSave(recreatingDeletedSource: recreatingDeletedSource)
        if prepared.sourceWasDeleted {
            showDeletedPrompt = true
            return
        }
        guard prepared.problems.isEmpty else { return }
        do {
            switch prepared.write {
            case .create(let source):
                try store.createSource(source)
            case .update(let source):
                try store.upsertSource(source)
            }
            close()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Closes the sheet, once: nothing in it acts during the closing animation (`isClosing`).
    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }
}

// MARK: - New Object IDs

/// The ID field of a new object: it follows the name until the user types one of their own. Whether an
/// ID can be used (shape, reserved, taken) is the shared rule `XDialEditorValidation.newObjectIDProblem`,
/// checked with everything else when saving (`isNew: true`).
enum EditorNewObjectID {
    /// Placeholder of a new object's ID field.
    static let prompt = "留空则按名称自动生成"
    /// Shown under the fields of a new object.
    static let footnote = "ID 默认随名称生成，也可以自己填写，保存后不能再改；日志和命令行输出都用它来指代这个对象。"

    /// The ID a new object takes from its name while the user has not typed one: the same derivation
    /// iOS and tvOS use (`line-hk-01` for "HK 01"). Empty when the name has no ID-safe characters (all
    /// CJK, or still blank): the field then stays empty and the ID is generated on save, instead of a
    /// different random one appearing with every keystroke.
    @MainActor
    static func followingName(_ name: String, kind: XDialObjectKind, store: AppStore) -> String {
        guard !XDialLibrary.slugifiedID(from: name).isEmpty else {
            return ""
        }
        return store.suggestedObjectID(basedOn: name, kind: kind)
    }

    /// The ID to create a new object with: the one typed, or one derived from the name.
    @MainActor
    static func resolved(typed: String, name: String, kind: XDialObjectKind, store: AppStore) -> String {
        typed.isEmpty ? store.suggestedObjectID(basedOn: name, kind: kind) : typed
    }

    /// Binding for the ID field of a new object. Typing an ID ends its link to the name; emptying the
    /// field hands it back to the name.
    @MainActor
    static func typedBinding(id: Binding<String>, followsName: Binding<Bool>) -> Binding<String> {
        Binding(
            get: { id.wrappedValue },
            set: { typed in
                guard typed != id.wrappedValue else { return }
                id.wrappedValue = typed
                followsName.wrappedValue = typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        )
    }
}

// MARK: - Exit Availability

/// `XDialLibrary.exitAvailability(forTargetID:)` answered once per line and group, so a picker that lists
/// every exit (and is built for every rule row) looks each one up instead of searching the library again.
/// The judgement itself is the shared one; nothing here decides what is usable.
struct ExitAvailabilityTable {
    let library: XDialLibrary
    private let table: [String: XDialExitAvailability]

    init(library: XDialLibrary) {
        self.library = library
        var table: [String: XDialExitAvailability] = [:]
        table.reserveCapacity(library.lines.count + library.groups.count)
        for line in library.lines {
            table[line.id] = library.exitAvailability(forTargetID: line.id)
        }
        for group in library.groups {
            table[group.id] = library.exitAvailability(forTargetID: group.id)
        }
        self.table = table
    }

    func availability(of targetID: String) -> XDialExitAvailability {
        table[targetID] ?? library.exitAvailability(forTargetID: targetID)
    }

    /// Why `targetID` cannot be picked, `nil` when it can. An empty ID is "not chosen", not a problem.
    func reason(for targetID: String) -> String? {
        guard !targetID.isEmpty else { return nil }
        return availability(of: targetID).reason
    }

    /// `direct`, `block`, or a line or group the library holds.
    func exists(_ targetID: String) -> Bool {
        targetID == XDialConstants.lineDirect || targetID == XDialConstants.lineBlock || table[targetID] != nil
    }

    /// The text of one picker entry: unusable entries say why, and the one that is selected right now
    /// is marked "已失效" on top of that.
    func optionTitle(_ title: String, id targetID: String, selectedID: String) -> String {
        guard let reason = reason(for: targetID) else { return title }
        return targetID == selectedID ? "\(title)（已失效：\(reason)）" : "\(title)（\(reason)）"
    }
}

// MARK: - Showing Validation Problems

/// Top of an editor whose object changed in the library since the sheet opened it (or since it was last
/// brought up to date), in a field the editor shows: a subscription refresh, an edit from the menu bar or
/// the command line. Saving already takes the latest value for every field left alone; this says so, and
/// "载入最新值" shows those values in the form (fields the user changed keep what they typed).
struct EditorExternalUpdateNotice: View {
    /// "这条线路", "这个线路组"...
    let objectNoun: String
    /// How that typically happens, said in brackets; `nil` where a refresh never changes what the
    /// editor shows (a source's name, link and interval).
    var example: String? = "例如订阅刷新"
    let onLoadLatest: () -> Void

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Label(
                    "\(objectNoun)已在别处更新\(example.map { "（\($0)）" } ?? "")。你没改动的项保存时会采用最新值",
                    systemImage: "arrow.triangle.2.circlepath"
                )
                    .font(.callout)
                    .foregroundStyle(XDialTheme.connecting)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("载入最新值", action: onLoadLatest)
                    .help("把你没改动的项换成最新值显示出来；你改过的项保持不变")
            }
        }
    }
}

/// The messages of the shared editor validation that belong to `fields`, shown right below their input.
struct EditorProblemCaption: View {
    let problems: [XDialEditorProblem]
    let fields: Set<XDialEditorProblem.Field>

    init(_ problems: [XDialEditorProblem], _ fields: XDialEditorProblem.Field...) {
        self.problems = problems
        self.fields = Set(fields)
    }

    var body: some View {
        let matching = problems.filter { fields.contains($0.field) }
        if !matching.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(matching.enumerated()), id: \.offset) { _, problem in
                    Label(problem.message, systemImage: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(XDialTheme.failed)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Pinned to the bottom of an editor sheet while something stops it from saving: every problem the
/// shared validation found (each is also marked next to its input) and any error the store reported.
struct EditorSaveProblemsBar: View {
    let problems: [XDialEditorProblem]
    let errorMessage: String?

    var body: some View {
        if !problems.isEmpty || errorMessage != nil {
            VStack(alignment: .leading, spacing: 4) {
                if !problems.isEmpty {
                    Text(problems.count == 1 ? "还不能保存：" : "还不能保存，有 \(problems.count) 处需要修改：")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(XDialTheme.failed)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                                Text("• \(problem.message)")
                                    .font(.caption)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxHeight: 96)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(XDialTheme.failed)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    XDialTheme.elevatedSurface
                    XDialTheme.failed.opacity(0.08)
                }
            }
            .overlay(alignment: .top) {
                Divider()
            }
        }
    }
}

/// Input conversion problems followed by the shared validation's, without the shared ones a failed
/// conversion already explains: a port that is not a number is reported as such, not a second time as
/// "missing". `supersededFields` drops every shared problem of a field that has an input problem;
/// `redundant` drops exactly those problems.
private func mergingInputProblems(
    _ inputProblems: [XDialEditorProblem],
    with sharedProblems: [XDialEditorProblem],
    supersededFields: Set<XDialEditorProblem.Field> = [],
    redundant: Set<XDialEditorProblem> = []
) -> [XDialEditorProblem] {
    let superseded = Set(inputProblems.map(\.field)).intersection(supersededFields)
    let alreadyListed = Set(inputProblems)
    return inputProblems + sharedProblems.filter { problem in
        !superseded.contains(problem.field) && !redundant.contains(problem) && !alreadyListed.contains(problem)
    }
}

/// The text of a port field as a port, for an editor that then checks the object with the shared
/// rules. Empty text is `nil` (the shared rules decide whether a port is needed); text that is not a
/// port is reported here, with the shared "missing" message it makes redundant.
private func convertedPort(
    _ text: String,
    label: String = "端口",
    field: XDialEditorProblem.Field,
    problems: inout [XDialEditorProblem],
    redundant: inout Set<XDialEditorProblem>
) -> UInt16? {
    guard !text.trimmed.isEmpty else { return nil }
    if let port = XDialEditorValidation.parsePort(text) {
        return port
    }
    if let message = XDialEditorValidation.portProblem(text, label: label) {
        problems.append(XDialEditorProblem(field, message))
    }
    if let missing = XDialEditorValidation.portProblem("", label: label) {
        redundant.insert(XDialEditorProblem(field, missing))
    }
    return nil
}

private extension View {
    /// Asked when saving finds that the object being edited is no longer in the library.
    func deletedWhileEditingPrompt(
        isPresented: Binding<Bool>,
        kind: XDialObjectKind,
        objectName: String,
        note: String? = nil,
        onSaveAsNew: @escaping () -> Void,
        onDiscard: @escaping () -> Void
    ) -> some View {
        alert("「\(objectName)」已被删除", isPresented: isPresented) {
            Button("另存为新\(kind.displayName)") { onSaveAsNew() }
            Button("放弃修改", role: .destructive) { onDiscard() }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text(
                "在你编辑期间，这个\(kind.displayName)已经从配置库中删除（订阅更新、命令行或别处的操作）。"
                    + "可以把现在填写的内容另存为一个新的\(kind.displayName)，也可以放弃这次修改。"
                    + (note.map { "\n\n\($0)" } ?? "")
            )
        }
    }
}

// MARK: - Source Auto-Update Status

/// Display-only description of a source's automatic update, shared by the source list and the source editor.
/// Scheduling lives in `AppStore`; this only words what the store says (interval floor, next due date
/// including the back-off after a failure, last failure).
struct SourceAutoUpdateStatus {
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
        let floorMinutes = Int(AppStore.subscriptionAutoUpdateMinimumInterval / 60)
        let every = Self.intervalDescription(minutes: max(minutes, floorMinutes))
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
        } else if let retry = store.subscriptionAutoUpdateRetryDate(forSourceID: source.id), retry >= next {
            // Backing off after a failure, and the retry is what runs next (the store's own answer,
            // not guessed from the last error).
            scheduleText = "\(prefix)· 下次重试 \(retry.formatted(date: .abbreviated, time: .shortened))"
        } else {
            scheduleText = "\(prefix)· 下次 \(next.formatted(date: .abbreviated, time: .shortened))"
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

// MARK: - Sheet Height on Short Screens

extension View {
    /// A `width` × `height` sheet that gets shorter when the screen below its window has less room (a
    /// 768-point-high display, a window placed low), so that its buttons stay on screen; its form scrolls.
    func xdialSheetFrame(width: CGFloat, height: CGFloat) -> some View {
        modifier(ScreenFittedSheetFrame(width: width, height: height))
    }
}

private struct ScreenFittedSheetFrame: ViewModifier {
    let width: CGFloat
    let height: CGFloat
    @State private var room: CGFloat?

    func body(content: Content) -> some View {
        content
            .frame(width: width, height: min(height, room ?? Self.firstRoom()))
            .background(SheetRoomReader { room = $0 })
    }

    /// The room before the sheet is there to be measured, below the window it is about to hang from. The
    /// sheet has to fit from the start: one first shown past the bottom of the usable area has AppKit move
    /// its window down by as much when it closes. What the sheet adds is taken a little high (it is 65
    /// points on macOS 26) and measured right after.
    private static func firstRoom() -> CGFloat {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return .infinity }
        return SheetRoomReader.room(below: window.sheetParent ?? window, chrome: 72) ?? .infinity
    }
}

/// Reports how tall the content of the sheet it sits in can be: from where a sheet hangs (the top of its
/// parent's content area, or centred on the parent) down to the bottom of the screen's usable area, less
/// what the sheet adds around its content (its title and button bars).
private struct SheetRoomReader: NSViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var watchesParent = false
        /// What the sheet adds around its content.
        private var chrome: CGFloat?
        private var pendingMeasure: Task<Void, Never>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers = []
            watchesParent = false
            chrome = nil
            pendingMeasure?.cancel()
            guard let sheet = window else { return }
            // A sheet is attached to its parent only after this view is in it; shown, it is key. Its own
            // resizes are measured again (see `measure`).
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResizeNotification] {
                watch(name, of: sheet)
            }
            scheduleMeasure()
        }

        private func watch(_ name: Notification.Name, of window: NSWindow) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleMeasure()
                }
            })
        }

        /// A sheet and its content take a new height a moment apart; they are compared once both have.
        private func scheduleMeasure() {
            pendingMeasure?.cancel()
            pendingMeasure = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                self?.measure()
            }
        }

        private func measure() {
            guard let sheet = window, let parent = sheet.sheetParent, let screen = parent.screen else { return }
            if !watchesParent {
                watchesParent = true
                for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
                    watch(name, of: parent)
                }
            }
            let visible = screen.visibleFrame
            // AppKit cuts a sheet taller than the usable area down to it, which hides part of what the sheet
            // adds: that gives only a first guess, and the next, shorter sheet the real figure.
            if chrome == nil || sheet.frame.height < visible.height {
                chrome = max(0, sheet.frame.height - bounds.height)
            }
            if let chrome, let room = SheetRoomReader.room(below: parent, chrome: chrome) {
                onChange?(room)
            }
        }
    }

    /// How tall the content of a sheet of `parent` can be, given what the sheet adds around it.
    @MainActor
    static func room(below parent: NSWindow, chrome: CGFloat) -> CGFloat? {
        guard let screen = parent.screen else { return nil }
        // A sheet is centred on its window, and moved down to start below the toolbar when that would put
        // its top higher. It has to end above the bottom of the screen's usable area.
        let top = parent.frame.minY + parent.contentLayoutRect.maxY
        let bottom = screen.visibleFrame.minY + 8
        let centred = 2 * (parent.frame.midY - bottom)
        let fits = centred >= 2 * (top - parent.frame.midY) ? top - bottom : centred
        return max(240, (fits - chrome).rounded(.down))
    }
}
