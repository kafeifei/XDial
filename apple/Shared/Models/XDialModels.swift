import Foundation

// MARK: - AnyCodableValue

/// Lossless JSON value wrapper used for preserving `Line.extra` protocol fields across Go and Swift.
public enum AnyCodableValue: Codable, Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AnyCodableValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: AnyCodableValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value in AnyCodableValue"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

// MARK: - Canonical Constants

public enum XDialConstants {
    public static let currentSchemaVersion = 1

    public static let lineDirect = "direct"
    public static let lineBlock = "block"

    public static let lineTypeShadowsocks = "shadowsocks"
    public static let lineTypeTrojan = "trojan"
    public static let lineTypeVMess = "vmess"
    public static let lineTypeVLESS = "vless"
    public static let lineTypeHysteria2 = "hysteria2"
    public static let lineTypeTUIC = "tuic"
    public static let lineTypeAnyTLS = "anytls"
    public static let lineTypeSOCKS = "socks"
    public static let lineTypeHTTP = "http"
    public static let lineTypeSSH = "ssh"
    public static let lineTypeOpenConnect = "openconnect"
    public static let lineTypeTailscale = "tailscale"
    public static let lineTypeWireGuard = "wireguard"

    public static let groupModeSelector = "selector"
    public static let groupModeURLTest = "urltest"

    public static let ruleSetInline = "inline"
    public static let ruleSetRemote = "remote"

    public static let sourceManual = "manual"
    public static let sourceSubscription = "subscription"
    public static let sourceImported = "imported"
    public static let sourceSeed = "seed"
}

// MARK: - Domain Configuration Models (Schema v1)

public struct XDialLibrary: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var sources: [XDialSource]
    public var lines: [XDialLine]
    public var groups: [XDialLineGroup]
    public var ruleSets: [XDialRuleSet]
    public var scenarios: [XDialScenario]
    public var settings: XDialSettings

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sources
        case lines
        case groups
        case ruleSets = "rule_sets"
        case scenarios
        case settings
    }

    public init(
        schemaVersion: Int = XDialConstants.currentSchemaVersion,
        sources: [XDialSource] = [],
        lines: [XDialLine] = [],
        groups: [XDialLineGroup] = [],
        ruleSets: [XDialRuleSet] = [],
        scenarios: [XDialScenario] = [],
        settings: XDialSettings = XDialSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.sources = sources
        self.lines = lines
        self.groups = groups
        self.ruleSets = ruleSets
        self.scenarios = scenarios
        self.settings = settings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        self.schemaVersion = decodedVersion == 0 ? XDialConstants.currentSchemaVersion : decodedVersion
        self.sources = try container.decodeIfPresent([XDialSource].self, forKey: .sources) ?? []
        self.lines = try container.decodeIfPresent([XDialLine].self, forKey: .lines) ?? []
        self.groups = try container.decodeIfPresent([XDialLineGroup].self, forKey: .groups) ?? []
        self.ruleSets = try container.decodeIfPresent([XDialRuleSet].self, forKey: .ruleSets) ?? []
        self.scenarios = try container.decodeIfPresent([XDialScenario].self, forKey: .scenarios) ?? []
        self.settings = try container.decodeIfPresent(XDialSettings.self, forKey: .settings) ?? XDialSettings()
    }

    public static func defaultLibrary() -> XDialLibrary {
        XDialLibrary(
            schemaVersion: XDialConstants.currentSchemaVersion,
            scenarios: [
                XDialScenario(
                    id: "default",
                    name: "默认直连",
                    icon: "globe",
                    rules: [],
                    finalLineID: XDialConstants.lineDirect
                )
            ],
            settings: XDialSettings(
                activeScenarioID: "default",
                ipv6Mode: "auto",
                remoteDNSServer: "1.1.1.1",
                remoteDNSPath: "/dns-query",
                updateChannel: "stable"
            )
        )
    }

    public func activeScenario() -> XDialScenario? {
        if let activeID = settings.activeScenarioID,
           let matched = scenarios.first(where: { $0.id == activeID }) {
            return matched
        }
        return scenarios.first
    }

    /// The name of an exit target this library knows (a line, a group, 直连, 阻断), or `nil` when it
    /// is not there (deleted). Prefer it over `displayName(forTargetID:)` in sentences for people,
    /// which falls back to the bare ID.
    public func knownTargetName(_ targetID: String) -> String? {
        switch targetID {
        case XDialConstants.lineDirect, XDialConstants.lineBlock:
            return displayName(forTargetID: targetID)
        default:
            if let line = lines.first(where: { $0.id == targetID }) {
                return line.name
            }
            return groups.first(where: { $0.id == targetID })?.name
        }
    }

    public func displayName(forTargetID targetID: String) -> String {
        switch targetID {
        case XDialConstants.lineDirect:
            return "直连"
        case XDialConstants.lineBlock:
            return "阻断"
        default:
            if let line = lines.first(where: { $0.id == targetID }) {
                return line.name
            }
            if let group = groups.first(where: { $0.id == targetID }) {
                return group.name
            }
            return targetID
        }
    }

    /// Precomputes an O(1) target ID -> display name lookup table for large list/grid views.
    public func targetDisplayNameMap() -> [String: String] {
        var map: [String: String] = [
            XDialConstants.lineDirect: "直连",
            XDialConstants.lineBlock: "阻断"
        ]
        map.reserveCapacity(lines.count + groups.count + 2)
        for group in groups {
            map[group.id] = group.name
        }
        for line in lines {
            map[line.id] = line.name
        }
        return map
    }

    /// Precomputes an O(1) rule-set ID -> display name lookup table.
    public func ruleSetNameMap() -> [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(ruleSets.count)
        for rs in ruleSets {
            map[rs.id] = rs.name
        }
        return map
    }

    public func effectiveGroupMembers(_ group: XDialLineGroup) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for member in group.members ?? [] where seen.insert(member).inserted {
            out.append(member)
        }
        if let followSourceID = group.followSourceID, !followSourceID.isEmpty {
            for line in lines {
                guard line.sourceID == followSourceID,
                      line.isEnabled,
                      !seen.contains(line.id) else {
                    continue
                }
                if group.mode == XDialConstants.groupModeURLTest,
                   line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale {
                    continue
                }
                seen.insert(line.id)
                out.append(line.id)
            }
        }
        return out
    }

    public func referencesToTarget(_ targetID: String) -> [String] {
        var refs: [String] = []
        let ruleSetNames = Dictionary(uniqueKeysWithValues: ruleSets.map { ($0.id, $0.name) })

        for scenario in scenarios {
            if scenario.finalLineID == targetID {
                refs.append("场景「\(scenario.name)」兜底出口")
            }
            for rule in scenario.rules where rule.lineID == targetID {
                let rsName = ruleSetNames[rule.ruleSetID] ?? rule.ruleSetID
                refs.append("场景「\(scenario.name)」规则（\(rsName)）")
            }
        }
        for group in groups where (group.members ?? []).contains(targetID) {
            refs.append("线路组「\(group.name)」成员")
        }
        for line in lines where line.detourTargetID == targetID {
            refs.append("线路「\(line.name)」前置代理")
        }
        for ruleSet in ruleSets where ruleSet.downloadDetour == targetID {
            refs.append("规则集「\(ruleSet.name)」下载经由")
        }
        return refs
    }

    public func referencesToRuleSet(_ ruleSetID: String) -> [String] {
        scenarios.compactMap { scenario in
            guard scenario.rules.contains(where: { $0.ruleSetID == ruleSetID }) else {
                return nil
            }
            return "场景「\(scenario.name)」规则"
        }
    }

    /// Returns the ordered closure of `XDialLineGroup`s actually referenced by the given scenario
    /// (matching `core/compiler`'s `collectClosure` traversal across enabled rules, `download_detour`,
    /// `final_line_id`, nested group members, and line `detour` chains).
    public func referencedGroups(forScenarioID scenarioID: String? = nil) -> [XDialLineGroup] {
        let resolvedID = scenarioID ?? settings.activeScenarioID
        guard let scenario = scenarios.first(where: { $0.id == resolvedID }) ?? activeScenario() else {
            return []
        }

        let lineMap = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, $0) })
        let groupMap = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        let ruleSetMap = Dictionary(uniqueKeysWithValues: ruleSets.map { ($0.id, $0) })

        var visitedTargets: Set<String> = []
        var orderedGroups: [XDialLineGroup] = []

        func visitTarget(_ targetID: String) {
            guard !targetID.isEmpty,
                  targetID != XDialConstants.lineDirect,
                  targetID != XDialConstants.lineBlock,
                  visitedTargets.insert(targetID).inserted else {
                return
            }

            if let line = lineMap[targetID] {
                guard line.isEnabled else { return }
                if let detour = line.detourTargetID {
                    visitTarget(detour)
                }
                return
            }

            if let group = groupMap[targetID] {
                let enabledMembers = effectiveGroupMembers(group).filter { memberID in
                    if let line = lineMap[memberID] {
                        return line.isEnabled
                    }
                    return true
                }
                guard !enabledMembers.isEmpty else { return }
                orderedGroups.append(group)
                for memberID in enabledMembers {
                    visitTarget(memberID)
                }
            }
        }

        for rule in scenario.rules where rule.isEnabled {
            visitTarget(rule.lineID)
            if let rs = ruleSetMap[rule.ruleSetID],
               rs.kind == XDialConstants.ruleSetRemote,
               let detour = rs.downloadDetour,
               !detour.isEmpty {
                visitTarget(detour)
            }
        }
        let finalTarget = scenario.finalLineID.isEmpty ? XDialConstants.lineDirect : scenario.finalLineID
        visitTarget(finalTarget)

        return orderedGroups
    }
}

public struct XDialSource: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var kind: String
    public var url: String?
    public var updatedAt: Int64?
    public var autoUpdateIntervalMinutes: Int?
    public var importWarnings: [String]?

    public enum CodingKeys: String, CodingKey {
        case id
        case name
        case kind
        case url
        case updatedAt = "updated_at"
        case autoUpdateIntervalMinutes = "auto_update_interval_minutes"
        case importWarnings = "import_warnings"
    }

    public init(
        id: String,
        name: String,
        kind: String = XDialConstants.sourceManual,
        url: String? = nil,
        updatedAt: Int64? = nil,
        autoUpdateIntervalMinutes: Int? = nil,
        importWarnings: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.url = url
        self.updatedAt = updatedAt
        self.autoUpdateIntervalMinutes = autoUpdateIntervalMinutes
        self.importWarnings = importWarnings
    }
}

public struct XDialLine: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var sourceID: String?
    public var type: String
    public var enabled: Bool?
    public var server: String?
    public var serverPort: UInt16?
    public var username: String?
    public var credentialRef: String?

    public var uuid: String?
    public var method: String?
    public var alterID: Int?
    public var security: String?
    public var flow: String?
    public var plugin: String?
    public var pluginOpts: String?
    public var network: String?
    public var upMbps: Int?
    public var downMbps: Int?
    public var congestionControl: String?
    public var udpRelayMode: String?
    public var zeroRTTHandshake: Bool?
    public var udpOverTCP: Bool?
    public var obfsType: String?
    public var obfsPasswordRef: String?

    public var tls: XDialTLSOptions?
    public var transport: XDialTransportOptions?
    public var multiplex: XDialMultiplexOptions?
    public var openconnect: XDialOpenConnectOptions?
    public var tailscale: XDialTailscaleOptions?
    public var wireguard: XDialWireGuardOptions?

    public var extra: [String: AnyCodableValue]?

    public enum CodingKeys: String, CodingKey {
        case id
        case name
        case sourceID = "source_id"
        case type
        case enabled
        case server
        case serverPort = "server_port"
        case username
        case credentialRef = "credential_ref"
        case uuid
        case method
        case alterID = "alter_id"
        case security
        case flow
        case plugin
        case pluginOpts = "plugin_opts"
        case network
        case upMbps = "up_mbps"
        case downMbps = "down_mbps"
        case congestionControl = "congestion_control"
        case udpRelayMode = "udp_relay_mode"
        case zeroRTTHandshake = "zero_rtt_handshake"
        case udpOverTCP = "udp_over_tcp"
        case obfsType = "obfs_type"
        case obfsPasswordRef = "obfs_password_ref"
        case tls
        case transport
        case multiplex
        case openconnect
        case tailscale
        case wireguard
        case extra
    }

    public init(
        id: String,
        name: String,
        sourceID: String? = nil,
        type: String,
        enabled: Bool? = nil,
        server: String? = nil,
        serverPort: UInt16? = nil,
        username: String? = nil,
        credentialRef: String? = nil,
        uuid: String? = nil,
        method: String? = nil,
        alterID: Int? = nil,
        security: String? = nil,
        flow: String? = nil,
        plugin: String? = nil,
        pluginOpts: String? = nil,
        network: String? = nil,
        upMbps: Int? = nil,
        downMbps: Int? = nil,
        congestionControl: String? = nil,
        udpRelayMode: String? = nil,
        zeroRTTHandshake: Bool? = nil,
        udpOverTCP: Bool? = nil,
        obfsType: String? = nil,
        obfsPasswordRef: String? = nil,
        tls: XDialTLSOptions? = nil,
        transport: XDialTransportOptions? = nil,
        multiplex: XDialMultiplexOptions? = nil,
        openconnect: XDialOpenConnectOptions? = nil,
        tailscale: XDialTailscaleOptions? = nil,
        wireguard: XDialWireGuardOptions? = nil,
        extra: [String: AnyCodableValue]? = nil
    ) {
        self.id = id
        self.name = name
        self.sourceID = sourceID
        self.type = type
        self.enabled = enabled
        self.server = server
        self.serverPort = serverPort
        self.username = username
        self.credentialRef = credentialRef
        self.uuid = uuid
        self.method = method
        self.alterID = alterID
        self.security = security
        self.flow = flow
        self.plugin = plugin
        self.pluginOpts = pluginOpts
        self.network = network
        self.upMbps = upMbps
        self.downMbps = downMbps
        self.congestionControl = congestionControl
        self.udpRelayMode = udpRelayMode
        self.zeroRTTHandshake = zeroRTTHandshake
        self.udpOverTCP = udpOverTCP
        self.obfsType = obfsType
        self.obfsPasswordRef = obfsPasswordRef
        self.tls = tls
        self.transport = transport
        self.multiplex = multiplex
        self.openconnect = openconnect
        self.tailscale = tailscale
        self.wireguard = wireguard
        self.extra = extra
    }

    public var isEnabled: Bool {
        enabled ?? true
    }

    public var isEndpoint: Bool {
        type == XDialConstants.lineTypeOpenConnect
            || type == XDialConstants.lineTypeTailscale
            || type == XDialConstants.lineTypeWireGuard
    }

    public var detourTargetID: String? {
        guard case .string(let raw) = extra?["detour"] else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The references the compiler actually reads for this line's protocol, trimmed: the main
    /// secret (not for WireGuard / Tailscale), the Hysteria2 obfuscation password when an
    /// obfuscation type is set, the OpenConnect token secret and cookie, the Tailscale auth key, the
    /// WireGuard private key and pre-shared keys. A reference left on a field the protocol does not
    /// use is not in here (it is in `credentialRefs`).
    ///
    /// The compiler refuses a line whose reference here has no stored value ("缺少凭据"), whether
    /// the protocol needs that secret or not. `AppStore.linesMissingCredentials` and the editor rules
    /// ("请重新填写…：之前保存的值已经不在钥匙串里") look at exactly these references.
    public var credentialRefsInUse: Set<String> {
        var candidates: [String?] = []
        switch type {
        case XDialConstants.lineTypeWireGuard:
            candidates.append(wireguard?.privateKeyRef)
            candidates += wireguard?.peers.map(\.preSharedKeyRef) ?? []
        case XDialConstants.lineTypeTailscale:
            candidates.append(tailscale?.authKeyRef)
        case XDialConstants.lineTypeOpenConnect:
            candidates += [credentialRef, openconnect?.totpCredentialRef, openconnect?.cookieRef]
        case XDialConstants.lineTypeHysteria2:
            candidates.append(credentialRef)
            if !(obfsType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                candidates.append(obfsPasswordRef)
            }
        default:
            candidates.append(credentialRef)
        }
        var refs: Set<String> = []
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                refs.insert(trimmed)
            }
        }
        return refs
    }

    /// Every reference this line holds, trimmed, whether its protocol reads it or not (what keeps a
    /// secret in the keychain). See `credentialRefsInUse` for the ones the compiler reads.
    public var credentialRefs: Set<String> {
        var refs: Set<String> = []
        let candidates: [String?] = [
            credentialRef,
            obfsPasswordRef,
            openconnect?.totpCredentialRef,
            openconnect?.cookieRef,
            tailscale?.authKeyRef,
            wireguard?.privateKeyRef
        ] + (wireguard?.peers.map(\.preSharedKeyRef) ?? [])
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                refs.insert(trimmed)
            }
        }
        return refs
    }

    /// Clears every `*_ref` field of this line that holds `ref`: the line stops using that secret
    /// (the secret itself is not touched). Blank `ref` does nothing.
    public mutating func removeCredentialReference(_ ref: String) {
        let target = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            return
        }
        func holds(_ value: String?) -> Bool {
            value?.trimmingCharacters(in: .whitespacesAndNewlines) == target
        }
        if holds(credentialRef) { credentialRef = nil }
        if holds(obfsPasswordRef) { obfsPasswordRef = nil }
        if var oc = openconnect {
            if holds(oc.totpCredentialRef) { oc.totpCredentialRef = nil }
            if holds(oc.cookieRef) { oc.cookieRef = nil }
            openconnect = oc
        }
        if var ts = tailscale, holds(ts.authKeyRef) {
            ts.authKeyRef = nil
            tailscale = ts
        }
        if var wg = wireguard {
            if holds(wg.privateKeyRef) { wg.privateKeyRef = "" }
            for index in wg.peers.indices where holds(wg.peers[index].preSharedKeyRef) {
                wg.peers[index].preSharedKeyRef = nil
            }
            wireguard = wg
        }
    }
}

public struct XDialTLSOptions: Codable, Sendable, Hashable {
    public var enabled: Bool?
    public var serverName: String?
    public var insecure: Bool?
    public var alpn: [String]?
    public var utlsFingerprint: String?
    public var certificatePEM: String?
    public var reality: XDialRealityOptions?

    public enum CodingKeys: String, CodingKey {
        case enabled
        case serverName = "server_name"
        case insecure
        case alpn
        case utlsFingerprint = "utls_fingerprint"
        case certificatePEM = "certificate_pem"
        case reality
    }

    public init(
        enabled: Bool? = nil,
        serverName: String? = nil,
        insecure: Bool? = nil,
        alpn: [String]? = nil,
        utlsFingerprint: String? = nil,
        certificatePEM: String? = nil,
        reality: XDialRealityOptions? = nil
    ) {
        self.enabled = enabled
        self.serverName = serverName
        self.insecure = insecure
        self.alpn = alpn
        self.utlsFingerprint = utlsFingerprint
        self.certificatePEM = certificatePEM
        self.reality = reality
    }
}

public struct XDialRealityOptions: Codable, Sendable, Hashable {
    public var enabled: Bool?
    public var publicKey: String?
    public var shortID: String?

    public enum CodingKeys: String, CodingKey {
        case enabled
        case publicKey = "public_key"
        case shortID = "short_id"
    }

    public init(enabled: Bool? = nil, publicKey: String? = nil, shortID: String? = nil) {
        self.enabled = enabled
        self.publicKey = publicKey
        self.shortID = shortID
    }
}

public struct XDialTransportOptions: Codable, Sendable, Hashable {
    public var type: String
    public var path: String?
    public var host: [String]?
    public var headers: [String: String]?
    public var serviceName: String?
    public var maxEarlyData: UInt32?
    public var earlyDataHeaderName: String?

    public enum CodingKeys: String, CodingKey {
        case type
        case path
        case host
        case headers
        case serviceName = "service_name"
        case maxEarlyData = "max_early_data"
        case earlyDataHeaderName = "early_data_header_name"
    }

    public init(
        type: String,
        path: String? = nil,
        host: [String]? = nil,
        headers: [String: String]? = nil,
        serviceName: String? = nil,
        maxEarlyData: UInt32? = nil,
        earlyDataHeaderName: String? = nil
    ) {
        self.type = type
        self.path = path
        self.host = host
        self.headers = headers
        self.serviceName = serviceName
        self.maxEarlyData = maxEarlyData
        self.earlyDataHeaderName = earlyDataHeaderName
    }
}

public struct XDialMultiplexOptions: Codable, Sendable, Hashable {
    public var enabled: Bool?
    public var protocolName: String?
    public var maxConnections: Int?
    public var padding: Bool?

    public enum CodingKeys: String, CodingKey {
        case enabled
        case protocolName = "protocol"
        case maxConnections = "max_connections"
        case padding
    }

    public init(
        enabled: Bool? = nil,
        protocolName: String? = nil,
        maxConnections: Int? = nil,
        padding: Bool? = nil
    ) {
        self.enabled = enabled
        self.protocolName = protocolName
        self.maxConnections = maxConnections
        self.padding = padding
    }
}

public struct XDialOpenConnectOptions: Codable, Sendable, Hashable {
    public var flavor: String?
    public var authGroup: String?
    public var reportedOS: String?
    public var userAgent: String?
    public var noUDP: Bool?
    public var dpdInterval: String?
    public var totpCredentialRef: String?
    public var tokenMode: String?
    public var cookieRef: String?
    public var domains: [String]?

    public enum CodingKeys: String, CodingKey {
        case flavor
        case authGroup = "auth_group"
        case reportedOS = "reported_os"
        case userAgent = "user_agent"
        case noUDP = "no_udp"
        case dpdInterval = "dpd_interval"
        case totpCredentialRef = "totp_credential_ref"
        case tokenMode = "token_mode"
        case cookieRef = "cookie_ref"
        case domains
    }

    public init(
        flavor: String? = nil,
        authGroup: String? = nil,
        reportedOS: String? = nil,
        userAgent: String? = nil,
        noUDP: Bool? = nil,
        dpdInterval: String? = nil,
        totpCredentialRef: String? = nil,
        tokenMode: String? = nil,
        cookieRef: String? = nil,
        domains: [String]? = nil
    ) {
        self.flavor = flavor
        self.authGroup = authGroup
        self.reportedOS = reportedOS
        self.userAgent = userAgent
        self.noUDP = noUDP
        self.dpdInterval = dpdInterval
        self.totpCredentialRef = totpCredentialRef
        self.tokenMode = tokenMode
        self.cookieRef = cookieRef
        self.domains = domains
    }
}

public struct XDialTailscaleOptions: Codable, Sendable, Hashable {
    public var stateDirectory: String?
    public var controlURL: String?
    public var hostname: String?
    public var acceptRoutes: Bool?
    public var exitNode: String?
    public var exitNodeAllowLAN: Bool?
    public var authKeyRef: String?
    public var ephemeral: Bool?
    public var domains: [String]?

    public enum CodingKeys: String, CodingKey {
        case stateDirectory = "state_directory"
        case controlURL = "control_url"
        case hostname
        case acceptRoutes = "accept_routes"
        case exitNode = "exit_node"
        case exitNodeAllowLAN = "exit_node_allow_lan"
        case authKeyRef = "auth_key_ref"
        case ephemeral
        case domains
    }

    public init(
        stateDirectory: String? = nil,
        controlURL: String? = nil,
        hostname: String? = nil,
        acceptRoutes: Bool? = nil,
        exitNode: String? = nil,
        exitNodeAllowLAN: Bool? = nil,
        authKeyRef: String? = nil,
        ephemeral: Bool? = nil,
        domains: [String]? = nil
    ) {
        self.stateDirectory = stateDirectory
        self.controlURL = controlURL
        self.hostname = hostname
        self.acceptRoutes = acceptRoutes
        self.exitNode = exitNode
        self.exitNodeAllowLAN = exitNodeAllowLAN
        self.authKeyRef = authKeyRef
        self.ephemeral = ephemeral
        self.domains = domains
    }
}

public struct XDialWireGuardOptions: Codable, Sendable, Hashable {
    public var localAddress: [String]
    public var privateKeyRef: String
    public var mtu: UInt32?
    public var peers: [XDialWireGuardPeer]

    public enum CodingKeys: String, CodingKey {
        case localAddress = "local_address"
        case privateKeyRef = "private_key_ref"
        case mtu
        case peers
    }

    public init(
        localAddress: [String],
        privateKeyRef: String,
        mtu: UInt32? = nil,
        peers: [XDialWireGuardPeer]
    ) {
        self.localAddress = localAddress
        self.privateKeyRef = privateKeyRef
        self.mtu = mtu
        self.peers = peers
    }

    /// The Go model writes `local_address` and `peers` without `omitempty`: a WireGuard line that
    /// has none yet (a draft, or a line some tool created half-filled) is stored as
    /// `"local_address": null, "peers": null`. That must decode (to empty, which validation then
    /// reports as "missing") instead of making the whole library unreadable.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.localAddress = try container.decodeIfPresent([String].self, forKey: .localAddress) ?? []
        self.privateKeyRef = try container.decodeIfPresent(String.self, forKey: .privateKeyRef) ?? ""
        self.mtu = try container.decodeIfPresent(UInt32.self, forKey: .mtu)
        self.peers = try container.decodeIfPresent([XDialWireGuardPeer].self, forKey: .peers) ?? []
    }
}

public struct XDialWireGuardPeer: Codable, Sendable, Hashable {
    public var server: String
    public var serverPort: UInt16
    public var publicKey: String
    public var preSharedKeyRef: String?
    public var allowedIPs: [String]?
    public var reserved: [UInt8]?
    public var persistentKeepalive: UInt16?

    public enum CodingKeys: String, CodingKey {
        case server
        case serverPort = "server_port"
        case publicKey = "public_key"
        case preSharedKeyRef = "pre_shared_key_ref"
        case allowedIPs = "allowed_ips"
        case reserved
        case persistentKeepalive = "persistent_keepalive"
    }

    public init(
        server: String,
        serverPort: UInt16,
        publicKey: String,
        preSharedKeyRef: String? = nil,
        allowedIPs: [String]? = nil,
        reserved: [UInt8]? = nil,
        persistentKeepalive: UInt16? = nil
    ) {
        self.server = server
        self.serverPort = serverPort
        self.publicKey = publicKey
        self.preSharedKeyRef = preSharedKeyRef
        self.allowedIPs = allowedIPs
        self.reserved = reserved
        self.persistentKeepalive = persistentKeepalive
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Missing values decode to "empty" like the Go model does; validation reports them.
        self.server = try container.decodeIfPresent(String.self, forKey: .server) ?? ""
        self.serverPort = try container.decodeIfPresent(UInt16.self, forKey: .serverPort) ?? 0
        self.publicKey = try container.decodeIfPresent(String.self, forKey: .publicKey) ?? ""
        self.preSharedKeyRef = try container.decodeIfPresent(String.self, forKey: .preSharedKeyRef)
        self.allowedIPs = try container.decodeIfPresent([String].self, forKey: .allowedIPs)
        self.reserved = try Self.decodeReserved(from: container)
        self.persistentKeepalive = try container.decodeIfPresent(UInt16.self, forKey: .persistentKeepalive)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(server, forKey: .server)
        try container.encode(serverPort, forKey: .serverPort)
        try container.encode(publicKey, forKey: .publicKey)
        try container.encodeIfPresent(preSharedKeyRef, forKey: .preSharedKeyRef)
        try container.encodeIfPresent(allowedIPs, forKey: .allowedIPs)
        // Always a JSON number array (what sing-box documents), never a base64 string.
        try container.encodeIfPresent(reserved, forKey: .reserved)
        try container.encodeIfPresent(persistentKeepalive, forKey: .persistentKeepalive)
    }

    /// `reserved` is a JSON number array. Output of older Go builds (the core bridge, CLI exports,
    /// library files) carried Go's default `[]uint8` encoding instead, a base64 string; accept both.
    private static func decodeReserved(from container: KeyedDecodingContainer<CodingKeys>) throws -> [UInt8]? {
        guard container.contains(.reserved), try !container.decodeNil(forKey: .reserved) else {
            return nil
        }
        if let numbers = try? container.decode([UInt8].self, forKey: .reserved) {
            return numbers
        }
        guard let text = try? container.decode(String.self, forKey: .reserved) else {
            throw DecodingError.typeMismatch(
                [UInt8].self,
                DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.reserved],
                    debugDescription: "reserved 必须是 0-255 的数字数组或 base64 字符串"
                )
            )
        }
        var normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        if normalized.isEmpty {
            return nil
        }
        while normalized.count % 4 != 0 {
            normalized.append("=")
        }
        guard let data = Data(base64Encoded: normalized) else {
            throw DecodingError.dataCorruptedError(
                forKey: .reserved,
                in: container,
                debugDescription: "reserved 不是有效的 base64 字符串"
            )
        }
        return [UInt8](data)
    }
}

public struct XDialLineGroup: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var mode: String
    public var members: [String]?
    public var followSourceID: String?
    public var selected: String?
    public var testURL: String?
    public var interval: String?
    public var toleranceMS: UInt16?

    public enum CodingKeys: String, CodingKey {
        case id
        case name
        case mode
        case members
        case followSourceID = "follow_source_id"
        case selected
        case testURL = "test_url"
        case interval
        case toleranceMS = "tolerance_ms"
    }

    public init(
        id: String,
        name: String,
        mode: String = XDialConstants.groupModeSelector,
        members: [String]? = nil,
        followSourceID: String? = nil,
        selected: String? = nil,
        testURL: String? = nil,
        interval: String? = nil,
        toleranceMS: UInt16? = nil
    ) {
        self.id = id
        self.name = name
        self.mode = mode
        self.members = members
        self.followSourceID = followSourceID
        self.selected = selected
        self.testURL = testURL
        self.interval = interval
        self.toleranceMS = toleranceMS
    }
}

public struct XDialRuleSet: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var sourceID: String?
    public var kind: String
    public var domains: [String]?
    public var domainSuffixes: [String]?
    public var domainKeywords: [String]?
    public var domainRegexes: [String]?
    public var ipCIDRs: [String]?
    public var ports: [UInt16]?
    public var portRanges: [String]?
    public var url: String?
    public var format: String?
    public var downloadDetour: String?
    public var updateInterval: String?

    public enum CodingKeys: String, CodingKey {
        case id
        case name
        case sourceID = "source_id"
        case kind
        case domains
        case domainSuffixes = "domain_suffixes"
        case domainKeywords = "domain_keywords"
        case domainRegexes = "domain_regexes"
        case ipCIDRs = "ip_cidrs"
        case ports
        case portRanges = "port_ranges"
        case url
        case format
        case downloadDetour = "download_detour"
        case updateInterval = "update_interval"
    }

    public init(
        id: String,
        name: String,
        sourceID: String? = nil,
        kind: String = XDialConstants.ruleSetInline,
        domains: [String]? = nil,
        domainSuffixes: [String]? = nil,
        domainKeywords: [String]? = nil,
        domainRegexes: [String]? = nil,
        ipCIDRs: [String]? = nil,
        ports: [UInt16]? = nil,
        portRanges: [String]? = nil,
        url: String? = nil,
        format: String? = nil,
        downloadDetour: String? = nil,
        updateInterval: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sourceID = sourceID
        self.kind = kind
        self.domains = domains
        self.domainSuffixes = domainSuffixes
        self.domainKeywords = domainKeywords
        self.domainRegexes = domainRegexes
        self.ipCIDRs = ipCIDRs
        self.ports = ports
        self.portRanges = portRanges
        self.url = url
        self.format = format
        self.downloadDetour = downloadDetour
        self.updateInterval = updateInterval
    }
}

public struct XDialScenario: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var icon: String?
    public var rules: [XDialScenarioRule]
    public var finalLineID: String

    public enum CodingKeys: String, CodingKey {
        case id
        case name
        case icon
        case rules
        case finalLineID = "final_line_id"
    }

    public init(
        id: String,
        name: String,
        icon: String? = nil,
        rules: [XDialScenarioRule] = [],
        finalLineID: String = XDialConstants.lineDirect
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.rules = rules
        self.finalLineID = finalLineID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.icon = try container.decodeIfPresent(String.self, forKey: .icon)
        self.rules = try container.decodeIfPresent([XDialScenarioRule].self, forKey: .rules) ?? []
        self.finalLineID = try container.decodeIfPresent(String.self, forKey: .finalLineID) ?? XDialConstants.lineDirect
    }

    /// Rules that take part in routing.
    public var enabledRuleCount: Int {
        rules.reduce(0) { $0 + ($1.isEnabled ? 1 : 0) }
    }

    /// Rules that are kept in the scenario but switched off.
    public var disabledRuleCount: Int {
        rules.count - enabledRuleCount
    }

    /// The one way every surface states how many rules a scenario has: the number that is in
    /// effect, with the switched-off ones mentioned separately so the two never get mixed up.
    /// "3 条规则", "3 条规则（另 2 条停用）", "没有规则", "没有生效的规则（2 条停用）".
    public var ruleCountSummary: String {
        let enabled = enabledRuleCount
        let disabled = disabledRuleCount
        switch (enabled, disabled) {
        case (0, 0):
            return "没有规则"
        case (0, _):
            return "没有生效的规则（\(disabled) 条停用）"
        case (_, 0):
            return "\(enabled) 条规则"
        default:
            return "\(enabled) 条规则（另 \(disabled) 条停用）"
        }
    }
}

public struct XDialScenarioRule: Codable, Sendable, Hashable, Identifiable {
    public var ruleSetID: String
    public var lineID: String
    public var enabled: Bool?
    public var invert: Bool?

    public let id: String

    public var isEnabled: Bool {
        enabled ?? true
    }

    public enum CodingKeys: String, CodingKey {
        case ruleSetID = "rule_set_id"
        case lineID = "line_id"
        case enabled
        case invert
    }

    public init(
        ruleSetID: String,
        lineID: String,
        enabled: Bool? = nil,
        invert: Bool? = nil
    ) {
        self.ruleSetID = ruleSetID
        self.lineID = lineID
        self.enabled = enabled
        self.invert = invert
        self.id = UUID().uuidString
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ruleSetID = try container.decode(String.self, forKey: .ruleSetID)
        self.lineID = try container.decode(String.self, forKey: .lineID)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
        self.invert = try container.decodeIfPresent(Bool.self, forKey: .invert)
        self.id = UUID().uuidString
    }

    public static func == (lhs: XDialScenarioRule, rhs: XDialScenarioRule) -> Bool {
        lhs.ruleSetID == rhs.ruleSetID
            && lhs.lineID == rhs.lineID
            && lhs.enabled == rhs.enabled
            && lhs.invert == rhs.invert
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ruleSetID)
        hasher.combine(lineID)
        hasher.combine(enabled)
        hasher.combine(invert)
    }
}

public struct XDialSettings: Codable, Sendable, Hashable {
    public var activeScenarioID: String?
    public var localMixedPort: UInt16?
    public var ipv6Mode: String?
    public var remoteDNSServer: String?
    public var remoteDNSPath: String?
    public var updateChannel: String?
    /// 已不使用，仅为兼容保留；登录项状态以系统为准。
    ///
    /// Nothing reads or writes this any more: whether XDial opens at login is whatever the system
    /// says (`SMAppService` on macOS), which the user can also change in System Settings behind the
    /// app's back. The field only stays so that libraries written by earlier builds, and by the Go
    /// side (`launch_at_login`), keep round-tripping unchanged.
    public var launchAtLogin: Bool?

    public enum CodingKeys: String, CodingKey {
        case activeScenarioID = "active_scenario_id"
        case localMixedPort = "local_mixed_port"
        case ipv6Mode = "ipv6_mode"
        case remoteDNSServer = "remote_dns_server"
        case remoteDNSPath = "remote_dns_path"
        case updateChannel = "update_channel"
        case launchAtLogin = "launch_at_login"
    }

    public init(
        activeScenarioID: String? = nil,
        localMixedPort: UInt16? = nil,
        ipv6Mode: String? = nil,
        remoteDNSServer: String? = nil,
        remoteDNSPath: String? = nil,
        updateChannel: String? = nil,
        launchAtLogin: Bool? = nil
    ) {
        self.activeScenarioID = activeScenarioID
        self.localMixedPort = localMixedPort
        self.ipv6Mode = ipv6Mode
        self.remoteDNSServer = remoteDNSServer
        self.remoteDNSPath = remoteDNSPath
        self.updateChannel = updateChannel
        self.launchAtLogin = launchAtLogin
    }
}

// MARK: - Runtime State Models

public enum TunnelConnectionPhase: Sendable, Hashable {
    case disconnected
    case connecting
    case connected
    case reasserting
    case disconnecting
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self {
            return true
        }
        return false
    }

    public var isActive: Bool {
        switch self {
        case .connecting, .connected, .reasserting:
            return true
        case .disconnected, .disconnecting, .failed:
            return false
        }
    }

    public var localizedLabel: String {
        switch self {
        case .disconnected:
            return "未连接"
        case .connecting:
            return "正在连接"
        case .connected:
            return "已连接"
        case .reasserting:
            return "正在重连"
        case .disconnecting:
            return "正在断开"
        case .failed(let message):
            return "连接失败：\(message)"
        }
    }
}

public struct RuntimeTrafficSnapshot: Sendable, Hashable {
    public var uplinkBytesPerSecond: Int64
    public var downlinkBytesPerSecond: Int64
    public var uplinkTotalBytes: Int64
    public var downlinkTotalBytes: Int64
    public var memoryBytes: Int64
    public var connectionsIn: Int32
    public var connectionsOut: Int32
    public var trafficAvailable: Bool

    public init(
        uplinkBytesPerSecond: Int64 = 0,
        downlinkBytesPerSecond: Int64 = 0,
        uplinkTotalBytes: Int64 = 0,
        downlinkTotalBytes: Int64 = 0,
        memoryBytes: Int64 = 0,
        connectionsIn: Int32 = 0,
        connectionsOut: Int32 = 0,
        trafficAvailable: Bool = false
    ) {
        self.uplinkBytesPerSecond = uplinkBytesPerSecond
        self.downlinkBytesPerSecond = downlinkBytesPerSecond
        self.uplinkTotalBytes = uplinkTotalBytes
        self.downlinkTotalBytes = downlinkTotalBytes
        self.memoryBytes = memoryBytes
        self.connectionsIn = connectionsIn
        self.connectionsOut = connectionsOut
        self.trafficAvailable = trafficAvailable
    }
}

public struct RuntimeGroupMemberSnapshot: Sendable, Hashable, Identifiable {
    public var tag: String
    public var type: String
    public var urlTestTime: Int64
    public var urlTestDelayMS: Int32

    public var id: String { tag }

    public init(
        tag: String,
        type: String = "",
        urlTestTime: Int64 = 0,
        urlTestDelayMS: Int32 = 0
    ) {
        self.tag = tag
        self.type = type
        self.urlTestTime = urlTestTime
        self.urlTestDelayMS = urlTestDelayMS
    }
}

public struct RuntimeGroupSnapshot: Sendable, Hashable, Identifiable {
    public var tag: String
    public var type: String
    public var selectable: Bool
    public var selected: String
    public var members: [RuntimeGroupMemberSnapshot]

    public var id: String { tag }

    public init(
        tag: String,
        type: String,
        selectable: Bool,
        selected: String,
        members: [RuntimeGroupMemberSnapshot]
    ) {
        self.tag = tag
        self.type = type
        self.selectable = selectable
        self.selected = selected
        self.members = members
    }
}

public struct TailscalePeerSnapshot: Sendable, Hashable, Identifiable {
    public var stableID: String
    public var hostName: String
    public var dnsName: String
    public var os: String
    public var tailscaleIPs: [String]
    public var online: Bool
    public var isExitNode: Bool
    public var isExitNodeOption: Bool
    public var active: Bool
    public var rxBytes: Int64
    public var txBytes: Int64

    public var id: String { stableID }

    public init(
        stableID: String,
        hostName: String,
        dnsName: String = "",
        os: String = "",
        tailscaleIPs: [String] = [],
        online: Bool = false,
        isExitNode: Bool = false,
        isExitNodeOption: Bool = false,
        active: Bool = false,
        rxBytes: Int64 = 0,
        txBytes: Int64 = 0
    ) {
        self.stableID = stableID
        self.hostName = hostName
        self.dnsName = dnsName
        self.os = os
        self.tailscaleIPs = tailscaleIPs
        self.online = online
        self.isExitNode = isExitNode
        self.isExitNodeOption = isExitNodeOption
        self.active = active
        self.rxBytes = rxBytes
        self.txBytes = txBytes
    }
}

public struct TailscaleRuntimeSnapshot: Sendable, Hashable, Identifiable {
    public var endpointTag: String
    /// Name of the Tailscale line behind `endpointTag` (the tag is the line ID). Filled in by
    /// `AppStore.tailscaleEndpoints`; `nil` when the line is not in the library (any more).
    public var lineName: String?
    public var backendState: String
    public var stateText: String
    public var authURL: String?
    public var networkName: String?
    public var magicDNSSuffix: String?
    public var selfPeer: TailscalePeerSnapshot?
    public var exitNode: TailscalePeerSnapshot?
    public var peers: [TailscalePeerSnapshot]

    public var id: String { endpointTag }

    public init(
        endpointTag: String,
        backendState: String,
        stateText: String = "",
        authURL: String? = nil,
        networkName: String? = nil,
        magicDNSSuffix: String? = nil,
        selfPeer: TailscalePeerSnapshot? = nil,
        exitNode: TailscalePeerSnapshot? = nil,
        peers: [TailscalePeerSnapshot] = []
    ) {
        self.endpointTag = endpointTag
        self.backendState = backendState
        self.stateText = stateText
        self.authURL = authURL
        self.networkName = networkName
        self.magicDNSSuffix = magicDNSSuffix
        self.selfPeer = selfPeer
        self.exitNode = exitNode
        self.peers = peers
    }
}

public struct OpenConnectAuthChoiceSnapshot: Sendable, Hashable, Identifiable {
    public var value: String
    public var label: String

    public var id: String { value }

    public init(value: String, label: String) {
        self.value = value
        self.label = label
    }
}

public struct OpenConnectAuthFormFieldSnapshot: Sendable, Hashable, Identifiable {
    public var submissionKey: String
    public var name: String
    public var label: String
    public var kind: String
    public var value: String
    public var options: [OpenConnectAuthChoiceSnapshot]

    public var id: String { submissionKey.isEmpty ? name : submissionKey }

    public init(
        submissionKey: String,
        name: String,
        label: String,
        kind: String,
        value: String = "",
        options: [OpenConnectAuthChoiceSnapshot] = []
    ) {
        self.submissionKey = submissionKey
        self.name = name
        self.label = label
        self.kind = kind
        self.value = value
        self.options = options
    }
}

public struct OpenConnectBrowserRequestSnapshot: Sendable, Hashable {
    public var url: String
    public var finalURL: String
    public var cacheID: String
    public var cookieNames: [String]
    public var earlyCookieNames: [String]
    public var headerNames: [String]
    public var callbackURLPrefixes: [String]

    public init(
        url: String,
        finalURL: String = "",
        cacheID: String = "",
        cookieNames: [String] = [],
        earlyCookieNames: [String] = [],
        headerNames: [String] = [],
        callbackURLPrefixes: [String] = []
    ) {
        self.url = url
        self.finalURL = finalURL
        self.cacheID = cacheID
        self.cookieNames = cookieNames
        self.earlyCookieNames = earlyCookieNames
        self.headerNames = headerNames
        self.callbackURLPrefixes = callbackURLPrefixes
    }
}

public struct OpenConnectAuthChallengeSnapshot: Sendable, Hashable, Identifiable {
    public var id: String
    public var banner: String
    public var message: String
    public var error: String?
    public var formFields: [OpenConnectAuthFormFieldSnapshot]
    public var browserRequest: OpenConnectBrowserRequestSnapshot?

    public init(
        id: String,
        banner: String = "",
        message: String = "",
        error: String? = nil,
        formFields: [OpenConnectAuthFormFieldSnapshot] = [],
        browserRequest: OpenConnectBrowserRequestSnapshot? = nil
    ) {
        self.id = id
        self.banner = banner
        self.message = message
        self.error = error
        self.formFields = formFields
        self.browserRequest = browserRequest
    }
}

public struct OpenConnectRuntimeSnapshot: Sendable, Hashable, Identifiable {
    public var endpointTag: String
    /// Name of the OpenConnect line behind `endpointTag` (the tag is the line ID). Filled in by
    /// `AppStore.openConnectEndpoints`; `nil` when the line is not in the library (any more).
    public var lineName: String?
    public var state: String
    public var stateText: String
    public var error: String?
    public var ipv4: [String]
    public var ipv6: [String]
    public var dns: [String]
    public var mtu: Int32
    public var connectedSince: Int64
    public var authChallenge: OpenConnectAuthChallengeSnapshot?

    public var id: String { endpointTag }

    public init(
        endpointTag: String,
        state: String,
        stateText: String = "",
        error: String? = nil,
        ipv4: [String] = [],
        ipv6: [String] = [],
        dns: [String] = [],
        mtu: Int32 = 0,
        connectedSince: Int64 = 0,
        authChallenge: OpenConnectAuthChallengeSnapshot? = nil
    ) {
        self.endpointTag = endpointTag
        self.state = state
        self.stateText = stateText
        self.error = error
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.dns = dns
        self.mtu = mtu
        self.connectedSince = connectedSince
        self.authChallenge = authChallenge
    }
}

public struct RuntimeLogEntry: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var timestamp: Date
    public var level: Int32
    public var message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: Int32,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.message = message
    }
}

// MARK: - Compiler, Explain, Subscription & Migration Payloads

public struct CompiledScenarioPayload: Codable, Sendable, Hashable {
    public var scenarioID: String
    public var scenarioName: String
    public var runtimeFingerprint: String
    public var singBoxJSON: String
    public var activeLineIDs: [String]
    public var activeGroupIDs: [String]
    public var ruleSetIDs: [String]
    public var warnings: [String]

    public enum CodingKeys: String, CodingKey {
        case scenarioID = "scenario_id"
        case scenarioName = "scenario_name"
        case runtimeFingerprint = "runtime_fingerprint"
        case singBoxJSON = "sing_box_json"
        case activeLines = "active_lines"
        case activeLineIDs = "active_line_ids"
        case activeGroupIDs = "active_groups"
        case ruleSetIDs = "rule_sets"
        case warnings
    }

    public init(
        scenarioID: String,
        scenarioName: String,
        runtimeFingerprint: String = "",
        singBoxJSON: String,
        activeLineIDs: [String] = [],
        activeGroupIDs: [String] = [],
        ruleSetIDs: [String] = [],
        warnings: [String] = []
    ) {
        self.scenarioID = scenarioID
        self.scenarioName = scenarioName
        self.runtimeFingerprint = runtimeFingerprint
        self.singBoxJSON = singBoxJSON
        self.activeLineIDs = activeLineIDs
        self.activeGroupIDs = activeGroupIDs
        self.ruleSetIDs = ruleSetIDs
        self.warnings = warnings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.scenarioID = try container.decodeIfPresent(String.self, forKey: .scenarioID) ?? ""
        self.scenarioName = try container.decodeIfPresent(String.self, forKey: .scenarioName) ?? ""
        self.runtimeFingerprint = try container.decodeIfPresent(String.self, forKey: .runtimeFingerprint) ?? ""
        self.singBoxJSON = try container.decode(String.self, forKey: .singBoxJSON)
        if let activeLines = try container.decodeIfPresent([String].self, forKey: .activeLines) {
            self.activeLineIDs = activeLines
        } else {
            self.activeLineIDs = try container.decodeIfPresent([String].self, forKey: .activeLineIDs) ?? []
        }
        self.activeGroupIDs = try container.decodeIfPresent([String].self, forKey: .activeGroupIDs) ?? []
        self.ruleSetIDs = try container.decodeIfPresent([String].self, forKey: .ruleSetIDs) ?? []
        self.warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scenarioID, forKey: .scenarioID)
        try container.encode(scenarioName, forKey: .scenarioName)
        try container.encode(runtimeFingerprint, forKey: .runtimeFingerprint)
        try container.encode(singBoxJSON, forKey: .singBoxJSON)
        try container.encode(activeLineIDs, forKey: .activeLines)
        try container.encode(activeGroupIDs, forKey: .activeGroupIDs)
        try container.encode(ruleSetIDs, forKey: .ruleSetIDs)
        try container.encode(warnings, forKey: .warnings)
    }
}

public struct ExplainReport: Codable, Sendable, Hashable {
    public var scenarioID: String
    public var target: String
    public var targetKind: String
    public var matchedRuleSetID: String?
    public var matchedRuleSetName: String?
    public var matchedCondition: String?
    public var routeTargetID: String
    public var routeTargetName: String
    public var dnsServerTag: String
    public var dnsResolutionDescription: String
    /// True only when the target certainly ends at the scenario's final exit: nothing matched and
    /// no remote rule set stood in the way.
    public var isFallback: Bool
    public var notes: [String]
    /// Name of the scenario the verdict was computed for ("" when the core did not say).
    public var scenarioName: String
    /// Remote rule sets ordered before the verdict. Their content is only known to the running
    /// engine, so a non-empty list means the verdict is NOT certain: any of them may match first
    /// and send the target to its own exit.
    public var candidateRemoteRuleSetIDs: [String]
    /// Display names for `candidateRemoteRuleSetIDs`, same order (filled in by `AppStore`).
    public var candidateRemoteRuleSetNames: [String]
    /// Set by `AppStore` when, at the time of the analysis, the tunnel was running something else
    /// than the saved configuration the verdict was computed from (edits not applied yet, or another
    /// scenario running): the real traffic may go elsewhere. `nil` when the two agreed.
    public var runtimeDivergenceNote: String?
    /// The core already wrote `matchedCondition` and `dnsResolutionDescription` with names
    /// ("命中规则集「Local」域名后缀 local.example", "经出口「Proxy」隧道加密 DoH 解析") and sent the
    /// names itself (`selected_line_name`, `matched_rule_set_name`, `candidate_remote_rule_set_names`).
    /// Older cores wrote IDs there ("命中规则集 rs-local 域名后缀 …"), which `AppStore` then
    /// replaces by names; with this set it leaves the prose alone. Not encoded.
    public internal(set) var coreProseUsesNames: Bool = false

    /// How sure the verdict is and where it comes from.
    public enum Verdict: Sendable, Hashable {
        /// A scenario rule matched and nothing can get in before it.
        case ruleMatched
        /// A built-in rule decided (intranet suffixes of Tailscale / OpenConnect, their subnets,
        /// the LAN and localhost protection).
        case builtIn
        /// Nothing matched: the scenario's final exit, for certain.
        case fallback
        /// A remote rule set ordered before the verdict may match first; `routeTargetID` is only
        /// where the target goes if none of them does.
        case uncertain
    }

    public var isUncertain: Bool {
        !candidateRemoteRuleSetIDs.isEmpty
    }

    public var verdict: Verdict {
        if isUncertain {
            return .uncertain
        }
        if isFallback {
            return .fallback
        }
        return (matchedRuleSetID ?? "").isEmpty ? .builtIn : .ruleMatched
    }

    /// Short label for `verdict`.
    public var verdictLabel: String {
        switch verdict {
        case .ruleMatched:
            return "规则命中"
        case .builtIn:
            return "内置规则"
        case .fallback:
            return "兜底出口"
        case .uncertain:
            return "结果不确定"
        }
    }

    /// The remote rule sets that may decide before the verdict, as the user knows them:
    /// "「广告拦截」「流媒体」". Empty when the verdict is certain.
    public var candidateRemoteRuleSetsDescription: String {
        let names = candidateRemoteRuleSetIDs.enumerated().map { index, id in
            index < candidateRemoteRuleSetNames.count && !candidateRemoteRuleSetNames[index].isEmpty
                ? candidateRemoteRuleSetNames[index]
                : id
        }
        return names.map { "「\($0)」" }.joined()
    }

    /// Why the verdict is not certain and what the shown exit means then. `nil` when it is certain.
    public var uncertaintyExplanation: String? {
        guard isUncertain else {
            return nil
        }
        let sets = candidateRemoteRuleSetsDescription
        let outcome = endsAtFallbackUnlessACandidateMatches
            ? "下面的出口是它们都没命中时走的兜底出口"
            : "下面的出口是它们都没命中时的结果"
        return "排在前面的远程规则集\(sets)的内容只有运行中的引擎知道，这里无法判断它们会不会先命中；\(outcome)。"
    }

    /// The uncertain verdict in one line: "不确定：可能命中远程规则集「广告」「流媒体」，否则走兜底出口「香港」".
    /// `nil` when the verdict is certain.
    public var uncertainSummary: String? {
        guard isUncertain else {
            return nil
        }
        let exitName = "「\(routeTargetName.isEmpty ? routeTargetID : routeTargetName)」"
        let otherwise = endsAtFallbackUnlessACandidateMatches ? "否则走兜底出口\(exitName)" : "否则走\(exitName)"
        return "不确定：可能命中远程规则集\(candidateRemoteRuleSetsDescription)，\(otherwise)"
    }

    /// Nothing decidable offline matched: without a candidate matching, the scenario's fallback exit.
    private var endsAtFallbackUnlessACandidateMatches: Bool {
        (matchedRuleSetID ?? "").isEmpty && !isBuiltInMatch
    }

    /// The core's reason names a built-in rule rather than "nothing matched".
    private var isBuiltInMatch: Bool {
        let reason = matchedCondition ?? ""
        return reason.hasPrefix("命中") || reason.contains("第一层")
    }

    public enum CodingKeys: String, CodingKey {
        case scenarioID = "scenario_id"
        case target
        case targetKind = "target_kind"
        case matchedRuleSetID = "matched_rule_set_id"
        case matchedRuleSetName = "matched_rule_set_name"
        case matchedCondition = "matched_condition"
        case routeTargetID = "route_target_id"
        case routeTargetName = "route_target_name"
        case dnsServerTag = "dns_server_tag"
        case dnsResolutionDescription = "dns_resolution_description"
        case isFallback = "is_fallback"
        case notes
        case scenarioName = "scenario_name"
        case candidateRemoteRuleSetNames = "candidate_remote_rule_set_names"
        case runtimeDivergenceNote = "runtime_divergence_note"
    }

    private enum GoCodingKeys: String, CodingKey {
        case parsedHost = "parsed_host"
        case parsedIP = "parsed_ip"
        case parsedPort = "parsed_port"
        case matchedRuleIndex = "matched_rule_index"
        case matchedReason = "matched_reason"
        case selectedLineID = "selected_line_id"
        case selectedLineName = "selected_line_name"
        case selectedLineType = "selected_line_type"
        case dnsPerspective = "dns_perspective"
        case candidateRemoteRuleSets = "candidate_remote_rule_sets"
    }

    public init(
        scenarioID: String,
        target: String,
        targetKind: String = "domain",
        matchedRuleSetID: String? = nil,
        matchedRuleSetName: String? = nil,
        matchedCondition: String? = nil,
        routeTargetID: String,
        routeTargetName: String = "",
        dnsServerTag: String = "",
        dnsResolutionDescription: String = "",
        isFallback: Bool = false,
        notes: [String] = [],
        scenarioName: String = "",
        candidateRemoteRuleSetIDs: [String] = [],
        candidateRemoteRuleSetNames: [String] = [],
        runtimeDivergenceNote: String? = nil
    ) {
        self.scenarioName = scenarioName
        self.candidateRemoteRuleSetIDs = candidateRemoteRuleSetIDs
        self.candidateRemoteRuleSetNames = candidateRemoteRuleSetNames
        self.runtimeDivergenceNote = runtimeDivergenceNote
        self.scenarioID = scenarioID
        self.target = target
        self.targetKind = targetKind
        self.matchedRuleSetID = matchedRuleSetID
        self.matchedRuleSetName = matchedRuleSetName
        self.matchedCondition = matchedCondition
        self.routeTargetID = routeTargetID
        self.routeTargetName = routeTargetName.isEmpty ? routeTargetID : routeTargetName
        self.dnsServerTag = dnsServerTag
        self.dnsResolutionDescription = dnsResolutionDescription
        self.isFallback = isFallback
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let goContainer = try decoder.container(keyedBy: GoCodingKeys.self)

        self.scenarioID = try container.decodeIfPresent(String.self, forKey: .scenarioID) ?? ""
        self.target = try container.decodeIfPresent(String.self, forKey: .target) ?? ""
        self.scenarioName = try container.decodeIfPresent(String.self, forKey: .scenarioName) ?? ""
        self.candidateRemoteRuleSetIDs = try goContainer
            .decodeIfPresent([String].self, forKey: .candidateRemoteRuleSets) ?? []
        self.candidateRemoteRuleSetNames = try container
            .decodeIfPresent([String].self, forKey: .candidateRemoteRuleSetNames) ?? []
        self.runtimeDivergenceNote = try container.decodeIfPresent(String.self, forKey: .runtimeDivergenceNote)

        let parsedHost = try goContainer.decodeIfPresent(String.self, forKey: .parsedHost)
        let parsedIP = try goContainer.decodeIfPresent(String.self, forKey: .parsedIP)
        if let decodedTargetKind = try container.decodeIfPresent(String.self, forKey: .targetKind),
           !decodedTargetKind.isEmpty {
            self.targetKind = decodedTargetKind
        } else if let parsedIP, !parsedIP.isEmpty, (parsedHost ?? "").isEmpty {
            self.targetKind = "ip"
        } else {
            self.targetKind = "domain"
        }

        self.matchedRuleSetID = try container.decodeIfPresent(String.self, forKey: .matchedRuleSetID)
        self.matchedRuleSetName = try container.decodeIfPresent(String.self, forKey: .matchedRuleSetName)
        self.matchedCondition = try goContainer.decodeIfPresent(String.self, forKey: .matchedReason)
            ?? container.decodeIfPresent(String.self, forKey: .matchedCondition)

        self.routeTargetID = try goContainer.decodeIfPresent(String.self, forKey: .selectedLineID)
            ?? container.decodeIfPresent(String.self, forKey: .routeTargetID)
            ?? XDialConstants.lineDirect
        // The core's own name for the exit first (`selected_line_name`, the ID when the object has
        // no name), then the name an encoded report carries.
        let coreRouteTargetName = try goContainer.decodeIfPresent(String.self, forKey: .selectedLineName)
        let decodedRouteTargetName = try container.decodeIfPresent(String.self, forKey: .routeTargetName)
        if let coreRouteTargetName, !coreRouteTargetName.isEmpty {
            self.routeTargetName = coreRouteTargetName
        } else if let decodedRouteTargetName, !decodedRouteTargetName.isEmpty {
            self.routeTargetName = decodedRouteTargetName
        } else {
            self.routeTargetName = self.routeTargetID
        }
        // Only a core that names things itself sends `selected_line_name` (always, also for
        // direct); the other two name fields share their keys with an encoded report.
        self.coreProseUsesNames = goContainer.contains(.selectedLineName)

        self.dnsServerTag = try container.decodeIfPresent(String.self, forKey: .dnsServerTag) ?? ""
        self.dnsResolutionDescription = try goContainer.decodeIfPresent(String.self, forKey: .dnsPerspective)
            ?? container.decodeIfPresent(String.self, forKey: .dnsResolutionDescription)
            ?? ""

        if let explicitFallback = try container.decodeIfPresent(Bool.self, forKey: .isFallback) {
            // The core says so itself (and says `false` for every verdict that is not certain).
            self.isFallback = explicitFallback
        } else if let matchedRuleIndex = try goContainer.decodeIfPresent(Int.self, forKey: .matchedRuleIndex) {
            // A core that does not emit `is_fallback` yet: nothing matched, no built-in rule
            // decided, and no remote rule set could still get in the way.
            let reason = self.matchedCondition ?? ""
            self.isFallback = matchedRuleIndex < 0
                && (self.matchedRuleSetID ?? "").isEmpty
                && !reason.contains("第一层")
                && !reason.hasPrefix("命中")
                && self.candidateRemoteRuleSetIDs.isEmpty
        } else {
            self.isFallback = false
        }

        // The candidate remote rule sets are a state of their own (`isUncertain`), shown with their
        // names; they are no longer folded into the notes as a line of raw IDs.
        self.notes = try container.decodeIfPresent([String].self, forKey: .notes) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scenarioID, forKey: .scenarioID)
        try container.encode(target, forKey: .target)
        try container.encode(targetKind, forKey: .targetKind)
        try container.encodeIfPresent(matchedRuleSetID, forKey: .matchedRuleSetID)
        try container.encodeIfPresent(matchedRuleSetName, forKey: .matchedRuleSetName)
        try container.encodeIfPresent(matchedCondition, forKey: .matchedCondition)
        try container.encode(routeTargetID, forKey: .routeTargetID)
        try container.encode(routeTargetName, forKey: .routeTargetName)
        try container.encode(dnsServerTag, forKey: .dnsServerTag)
        try container.encode(dnsResolutionDescription, forKey: .dnsResolutionDescription)
        try container.encode(isFallback, forKey: .isFallback)
        try container.encode(notes, forKey: .notes)
        if !scenarioName.isEmpty {
            try container.encode(scenarioName, forKey: .scenarioName)
        }
        if !candidateRemoteRuleSetIDs.isEmpty {
            var goContainer = encoder.container(keyedBy: GoCodingKeys.self)
            try goContainer.encode(candidateRemoteRuleSetIDs, forKey: .candidateRemoteRuleSets)
        }
        if !candidateRemoteRuleSetNames.isEmpty {
            try container.encode(candidateRemoteRuleSetNames, forKey: .candidateRemoteRuleSetNames)
        }
        try container.encodeIfPresent(runtimeDivergenceNote, forKey: .runtimeDivergenceNote)
    }
}

public struct SubscriptionImportResult: Codable, Sendable, Hashable {
    public var source: XDialSource
    public var lines: [XDialLine]
    public var groups: [XDialLineGroup]
    public var ruleSets: [XDialRuleSet]
    public var scenario: XDialScenario?
    public var credentials: [String: String]
    public var warnings: [String]
    /// What the import did, for information only (`AppStore.importSubscription` fills it from the
    /// core's import; parsing alone has none). Never counted as warnings.
    public var notes: [String]

    public enum CodingKeys: String, CodingKey {
        case source
        case lines
        case groups
        case ruleSets = "rule_sets"
        case scenario
        case credentials
        case warnings
        case notes
    }

    public init(
        source: XDialSource,
        lines: [XDialLine] = [],
        groups: [XDialLineGroup] = [],
        ruleSets: [XDialRuleSet] = [],
        scenario: XDialScenario? = nil,
        credentials: [String: String] = [:],
        warnings: [String] = [],
        notes: [String] = []
    ) {
        self.source = source
        self.lines = lines
        self.groups = groups
        self.ruleSets = ruleSets
        self.scenario = scenario
        self.credentials = credentials
        self.warnings = warnings
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.source = try container.decode(XDialSource.self, forKey: .source)
        self.lines = try container.decodeIfPresent([XDialLine].self, forKey: .lines) ?? []
        self.groups = try container.decodeIfPresent([XDialLineGroup].self, forKey: .groups) ?? []
        self.ruleSets = try container.decodeIfPresent([XDialRuleSet].self, forKey: .ruleSets) ?? []
        self.scenario = try container.decodeIfPresent(XDialScenario.self, forKey: .scenario)
        self.credentials = try container.decodeIfPresent([String: String].self, forKey: .credentials) ?? [:]
        self.warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
        self.notes = try container.decodeIfPresent([String].self, forKey: .notes) ?? []
    }
}

public struct SubscriptionImportApplyResult: Codable, Sendable, Hashable {
    public var library: XDialLibrary
    public var credentials: [String: String]
    public var source: XDialSource
    public var importedLines: Int
    public var importedGroups: Int
    public var importedRuleSets: Int
    public var scenarioID: String?
    /// What needs the user's attention (a node refused, a scenario exit that had to change...).
    /// `source.importWarnings` keeps these, and only these.
    public var warnings: [String]
    /// What the import did, for information only (the source already existed and the user's
    /// changes were kept, new nodes joined a group...). Never counted as warnings. Empty from a core
    /// that does not report them.
    public var notes: [String]

    public enum CodingKeys: String, CodingKey {
        case library
        case credentials
        case source
        case importedLines = "imported_lines"
        case importedGroups = "imported_groups"
        case importedRuleSets = "imported_rule_sets"
        case scenarioID = "scenario_id"
        case warnings
        case notes
    }

    public init(
        library: XDialLibrary,
        credentials: [String: String] = [:],
        source: XDialSource,
        importedLines: Int = 0,
        importedGroups: Int = 0,
        importedRuleSets: Int = 0,
        scenarioID: String? = nil,
        warnings: [String] = [],
        notes: [String] = []
    ) {
        self.library = library
        self.credentials = credentials
        self.source = source
        self.importedLines = importedLines
        self.importedGroups = importedGroups
        self.importedRuleSets = importedRuleSets
        self.scenarioID = scenarioID
        self.warnings = warnings
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.library = try container.decode(XDialLibrary.self, forKey: .library)
        self.credentials = try container.decodeIfPresent([String: String].self, forKey: .credentials) ?? [:]
        self.source = try container.decode(XDialSource.self, forKey: .source)
        self.importedLines = try container.decodeIfPresent(Int.self, forKey: .importedLines) ?? 0
        self.importedGroups = try container.decodeIfPresent(Int.self, forKey: .importedGroups) ?? 0
        self.importedRuleSets = try container.decodeIfPresent(Int.self, forKey: .importedRuleSets) ?? 0
        let decodedScenarioID = try container.decodeIfPresent(String.self, forKey: .scenarioID)
        self.scenarioID = (decodedScenarioID?.isEmpty == false) ? decodedScenarioID : nil
        self.warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
        self.notes = try container.decodeIfPresent([String].self, forKey: .notes) ?? []
    }
}

public struct CachedRuleSetMeta: Codable, Sendable, Hashable {
    public var url: String
    public var format: String
    public var filePath: String
    public var sizeBytes: Int
    public var hasDomain: Bool
    public var hasIP: Bool
    public var hasOther: Bool
    public var updatedAt: Int64

    public enum CodingKeys: String, CodingKey {
        case url
        case format
        case filePath = "file_path"
        case sizeBytes = "size_bytes"
        case hasDomain = "has_domain"
        case hasIP = "has_ip"
        case hasOther = "has_other"
        case updatedAt = "updated_at"
    }

    public init(
        url: String,
        format: String,
        filePath: String,
        sizeBytes: Int,
        hasDomain: Bool,
        hasIP: Bool,
        hasOther: Bool,
        updatedAt: Int64
    ) {
        self.url = url
        self.format = format
        self.filePath = filePath
        self.sizeBytes = sizeBytes
        self.hasDomain = hasDomain
        self.hasIP = hasIP
        self.hasOther = hasOther
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.format = try container.decodeIfPresent(String.self, forKey: .format) ?? ""
        self.filePath = try container.decodeIfPresent(String.self, forKey: .filePath) ?? ""
        self.sizeBytes = try container.decodeIfPresent(Int.self, forKey: .sizeBytes) ?? 0
        self.hasDomain = try container.decodeIfPresent(Bool.self, forKey: .hasDomain) ?? false
        self.hasIP = try container.decodeIfPresent(Bool.self, forKey: .hasIP) ?? false
        self.hasOther = try container.decodeIfPresent(Bool.self, forKey: .hasOther) ?? false
        self.updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
    }
}

public struct SubscriptionRefreshResult: Codable, Sendable, Hashable {
    public var library: XDialLibrary
    public var credentials: [String: String]
    /// What needs the user's attention (see `SubscriptionImportApplyResult.warnings`).
    public var warnings: [String]
    /// What the refresh did, for information only (new nodes joined a group, migrated nodes were
    /// matched...). Never counted as warnings. Empty from a core that does not report them.
    public var notes: [String]

    public enum CodingKeys: String, CodingKey {
        case library
        case credentials
        case warnings
        case notes
    }

    public init(
        library: XDialLibrary,
        credentials: [String: String] = [:],
        warnings: [String] = [],
        notes: [String] = []
    ) {
        self.library = library
        self.credentials = credentials
        self.warnings = warnings
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.library = try container.decode(XDialLibrary.self, forKey: .library)
        self.credentials = try container.decodeIfPresent([String: String].self, forKey: .credentials) ?? [:]
        self.warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
        self.notes = try container.decodeIfPresent([String].self, forKey: .notes) ?? []
    }
}

/// What a legacy-library migration produced: the new library, the secrets that go to the keychain,
/// and the counts of the Go core's `MigrationReport` (`sources`, `lines`, `groups`, `rule_sets`,
/// `scenarios`, `secrets`, `skipped`).
public struct MigrationSummary: Codable, Sendable, Hashable {
    public var library: XDialLibrary
    public var credentials: [String: String]
    /// Number of migrated SOURCES (the report's `sources`). The name is historical: one "profile"
    /// of the legacy app becomes one source of the new library. Prefer `importedSources`.
    public var importedProfiles: Int
    /// Number of migrated lines (the report's `lines`).
    public var importedLines: Int
    /// Number of migrated line groups (the report's `groups`).
    public var importedGroups: Int
    /// Number of migrated rule sets (the report's `rule_sets`).
    public var importedRuleSets: Int
    /// Number of migrated scenarios (the report's `scenarios`).
    public var importedScenarios: Int
    /// Number of passwords, keys and tokens moved into the keychain (the report's `secrets`).
    public var importedSecrets: Int
    /// One line per item the migration had to skip ("name：reason").
    public var warnings: [String]

    /// Number of migrated sources. Same value as `importedProfiles`, under the name the UI uses.
    public var importedSources: Int {
        get { importedProfiles }
        set { importedProfiles = newValue }
    }

    private struct GoSkippedItem: Decodable {
        var name: String
        var reason: String
    }

    private struct GoMigrationReport: Decodable {
        var sources: Int?
        var lines: Int?
        var groups: Int?
        var ruleSets: Int?
        var scenarios: Int?
        var secrets: Int?
        var skipped: [GoSkippedItem]?

        enum CodingKeys: String, CodingKey {
            case sources
            case lines
            case groups
            case ruleSets = "rule_sets"
            case scenarios
            case secrets
            case skipped
        }
    }

    public enum CodingKeys: String, CodingKey {
        case library
        case credentials
        case report
        case importedProfiles = "imported_profiles"
        case importedLines = "imported_lines"
        case importedGroups = "imported_groups"
        case importedRuleSets = "imported_rule_sets"
        case importedScenarios = "imported_scenarios"
        case importedSecrets = "imported_secrets"
        case warnings
    }

    public init(
        library: XDialLibrary,
        credentials: [String: String] = [:],
        importedProfiles: Int = 0,
        importedLines: Int = 0,
        importedGroups: Int = 0,
        importedRuleSets: Int = 0,
        importedScenarios: Int = 0,
        importedSecrets: Int = 0,
        warnings: [String] = []
    ) {
        self.library = library
        self.credentials = credentials
        self.importedProfiles = importedProfiles
        self.importedLines = importedLines
        self.importedGroups = importedGroups
        self.importedRuleSets = importedRuleSets
        self.importedScenarios = importedScenarios
        self.importedSecrets = importedSecrets
        self.warnings = warnings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.library = try container.decode(XDialLibrary.self, forKey: .library)
        self.credentials = try container.decodeIfPresent([String: String].self, forKey: .credentials) ?? [:]
        if let report = try container.decodeIfPresent(GoMigrationReport.self, forKey: .report) {
            self.importedProfiles = report.sources ?? 0
            self.importedLines = report.lines ?? 0
            self.importedGroups = report.groups ?? 0
            self.importedRuleSets = report.ruleSets ?? 0
            self.importedScenarios = report.scenarios ?? 0
            self.importedSecrets = report.secrets ?? 0
            self.warnings = (report.skipped ?? []).map { "\($0.name)：\($0.reason)" }
        } else {
            self.importedProfiles = try container.decodeIfPresent(Int.self, forKey: .importedProfiles) ?? 0
            self.importedLines = try container.decodeIfPresent(Int.self, forKey: .importedLines) ?? 0
            self.importedGroups = try container.decodeIfPresent(Int.self, forKey: .importedGroups) ?? 0
            self.importedRuleSets = try container.decodeIfPresent(Int.self, forKey: .importedRuleSets) ?? 0
            self.importedScenarios = try container.decodeIfPresent(Int.self, forKey: .importedScenarios) ?? 0
            self.importedSecrets = try container.decodeIfPresent(Int.self, forKey: .importedSecrets) ?? 0
            self.warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(library, forKey: .library)
        try container.encode(credentials, forKey: .credentials)
        try container.encode(importedProfiles, forKey: .importedProfiles)
        try container.encode(importedLines, forKey: .importedLines)
        try container.encode(importedGroups, forKey: .importedGroups)
        try container.encode(importedRuleSets, forKey: .importedRuleSets)
        try container.encode(importedScenarios, forKey: .importedScenarios)
        try container.encode(importedSecrets, forKey: .importedSecrets)
        try container.encode(warnings, forKey: .warnings)
    }

    /// "4 个来源、288 条线路、12 个线路组、132 个规则集、10 个场景": what was migrated, in the words
    /// the rest of the UI uses. Sources and lines are always named, the rest only when there are any.
    public var countsDescription: String {
        var parts = ["\(importedProfiles) 个来源", "\(importedLines) 条线路"]
        if importedGroups > 0 {
            parts.append("\(importedGroups) 个线路组")
        }
        if importedRuleSets > 0 {
            parts.append("\(importedRuleSets) 个规则集")
        }
        if importedScenarios > 0 {
            parts.append("\(importedScenarios) 个场景")
        }
        return parts.joined(separator: "、")
    }

    /// One-time notice posted right after a migration.
    public var migrationNotice: String {
        "\(Self.migrationNoticePrefix) \(importedProfiles) 个来源、\(importedLines) 条线路"
    }

    /// What `migrationNotice` starts with (hosts that show their own migration banner use it to
    /// tell the notice apart from others).
    public static let migrationNoticePrefix = "已从旧版配置库迁移"
}

// MARK: - IPv6 Policy (shared by all three host UIs)

/// User-facing IPv6 policy. The compiler treats the stored values `auto` and the legacy `prefer_ipv4`
/// identically, so the UI offers only two choices and folds `prefer_ipv4` into `.automatic`.
public enum XDialIPv6Mode: String, CaseIterable, Sendable, Hashable, Identifiable {
    case automatic = "auto"
    case ipv4Only = "ipv4_only"

    /// Stored value still accepted by the model that behaves exactly like `auto`.
    public static let legacyPreferIPv4StoredValue = "prefer_ipv4"

    /// Ordered list for pickers.
    public static var selectableModes: [XDialIPv6Mode] { [.automatic, .ipv4Only] }

    public var id: String { rawValue }

    /// Value written to `XDialSettings.ipv6Mode`.
    public var storedValue: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic:
            return "自动"
        case .ipv4Only:
            return "仅 IPv4（屏蔽 IPv6）"
        }
    }

    public var detail: String {
        switch self {
        case .automatic:
            return "物理网络具备公网 IPv6 时启用双栈，否则只走 IPv4"
        case .ipv4Only:
            return "不下发 IPv6 地址与路由，所有 IPv6 流量被屏蔽"
        }
    }

    /// Maps any stored value (`nil`, empty, `auto`, legacy `prefer_ipv4`, unknown) onto a selectable mode.
    public init(storedValue: String?) {
        let trimmed = (storedValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = trimmed == XDialIPv6Mode.ipv4Only.rawValue ? .ipv4Only : .automatic
    }

    public static func displayName(forStoredValue storedValue: String?) -> String {
        XDialIPv6Mode(storedValue: storedValue).displayName
    }
}

public extension XDialSettings {
    /// Picker-friendly view of `ipv6Mode`. Reading folds the legacy `prefer_ipv4` into `.automatic`;
    /// writing the mode that is already in effect leaves the stored string untouched.
    var normalizedIPv6Mode: XDialIPv6Mode {
        get { XDialIPv6Mode(storedValue: ipv6Mode) }
        set {
            guard newValue != XDialIPv6Mode(storedValue: ipv6Mode) else { return }
            ipv6Mode = newValue.storedValue
        }
    }
}

// MARK: - Object Identity Helpers (editors)

public enum XDialObjectKind: String, Sendable, Hashable, CaseIterable {
    case source
    case line
    case group
    case ruleSet
    case scenario

    public var displayName: String {
        switch self {
        case .source:
            return "来源"
        case .line:
            return "线路"
        case .group:
            return "线路组"
        case .ruleSet:
            return "规则集"
        case .scenario:
            return "场景"
        }
    }

    /// Prefix used when a name yields no usable ID characters.
    public var defaultIDPrefix: String {
        switch self {
        case .source:
            return "src"
        case .line:
            return "line"
        case .group:
            return "grp"
        case .ruleSet:
            return "rs"
        case .scenario:
            return "scn"
        }
    }
}

public extension XDialLibrary {
    /// IDs the engine reserves for itself; never usable for lines or groups.
    static let reservedTargetIDs: Set<String> = [
        XDialConstants.lineDirect,
        XDialConstants.lineBlock,
        "tun-in",
        "mixed-in",
        "dns-direct",
        "dns-bootstrap"
    ]

    /// Whether `id` is already taken for an object of `kind`. Lines and groups share one namespace
    /// (both are route targets) together with the reserved engine IDs, mirroring `core/model` validation.
    func containsObject(id: String, kind: XDialObjectKind) -> Bool {
        switch kind {
        case .source:
            return sources.contains { $0.id == id }
        case .line, .group:
            return Self.reservedTargetIDs.contains(id)
                || lines.contains { $0.id == id }
                || groups.contains { $0.id == id }
        case .ruleSet:
            return ruleSets.contains { $0.id == id }
        case .scenario:
            return scenarios.contains { $0.id == id }
        }
    }

    /// Human-readable description of what currently owns `id`, or `nil` when it is free.
    func conflictDescription(forID id: String, kind: XDialObjectKind) -> String? {
        switch kind {
        case .source:
            return sources.first { $0.id == id }.map { "来源「\($0.name)」" }
        case .line, .group:
            if Self.reservedTargetIDs.contains(id) {
                // Read in "ID「direct」已被系统占用".
                return "系统"
            }
            if let line = lines.first(where: { $0.id == id }) {
                return "线路「\(line.name)」"
            }
            return groups.first { $0.id == id }.map { "线路组「\($0.name)」" }
        case .ruleSet:
            return ruleSets.first { $0.id == id }.map { "规则集「\($0.name)」" }
        case .scenario:
            return scenarios.first { $0.id == id }.map { "场景「\($0.name)」" }
        }
    }

    /// Lowercases `name` into the model's ID alphabet (`[A-Za-z0-9._:-]`, must start alphanumeric).
    /// Returns an empty string when nothing usable is left (for example an all-CJK name).
    static func slugifiedID(from name: String, maxLength: Int = 48) -> String {
        var slug = ""
        var lastWasSeparator = true
        for scalar in name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().unicodeScalars {
            let isASCIIAlphanumeric = scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar))
            if isASCIIAlphanumeric {
                slug.unicodeScalars.append(scalar)
                lastWasSeparator = false
            } else if !lastWasSeparator {
                slug.append("-")
                lastWasSeparator = true
            }
            if slug.count >= maxLength {
                break
            }
        }
        while slug.hasSuffix("-") {
            slug.removeLast()
        }
        return slug
    }

    /// Returns an ID derived from `name` that does not collide with any existing object of `kind`.
    /// This is how a new object gets its ID: users never type one. It is deterministic (the same
    /// name in the same library always gives the same ID, so checking and saving agree) and readable
    /// where the name allows: "HK 01" gives `line-hk-01`. A name without ASCII letters or digits
    /// (all CJK, say) gives `<prefix>-` and 6 hex digits of the name's SHA-256 (`line-3fa2c1`):
    /// transliteration would depend on the OS's tables and guess at readings. Free of the reserved
    /// engine IDs and of every ID in the library, whatever its kind (only lines and groups have to
    /// differ by the model's rules); `-2`, `-3`, ... on collision. `additionallyReserved` lets a
    /// caller reserve IDs it is about to create in the same batch.
    func uniqueID(
        basedOn name: String,
        kind: XDialObjectKind,
        prefix: String? = nil,
        additionallyReserved: Set<String> = []
    ) -> String {
        let resolvedPrefix = (prefix ?? kind.defaultIDPrefix)
        let slug = Self.slugifiedID(from: name)
        let isTaken: (String) -> Bool = { candidate in
            additionallyReserved.contains(candidate)
                || XDialObjectKind.allCases.contains { self.containsObject(id: candidate, kind: $0) }
        }

        let base: String
        if slug.isEmpty {
            let hash = XDialLineRefresh.shortHash(name.trimmingCharacters(in: .whitespacesAndNewlines), length: 6)
            base = resolvedPrefix.isEmpty ? hash : "\(resolvedPrefix)-\(hash)"
        } else {
            base = resolvedPrefix.isEmpty || slug.hasPrefix("\(resolvedPrefix)-") ? slug : "\(resolvedPrefix)-\(slug)"
        }
        if !isTaken(base) {
            return base
        }
        var counter = 2
        while true {
            let candidate = "\(base)-\(counter)"
            if !isTaken(candidate) {
                return candidate
            }
            counter += 1
        }
    }
}

// MARK: - Tailscale Exit Node Helpers

public extension TailscalePeerSnapshot {
    /// Value to persist as the library's `exit_node` for this peer. The engine configuration only
    /// understands a Tailscale IP or a host name (upstream `SetExitNodeIP`), never a StableID.
    /// Prefers IPv4, then IPv6, then the MagicDNS name, then the host name.
    var exitNodeConfigurationValue: String? {
        let addresses = tailscaleIPs
            .map { Self.strippingPrefixLength($0) }
            .filter { !$0.isEmpty }
        if let ipv4 = addresses.first(where: { !$0.contains(":") }) {
            return ipv4
        }
        if let ipv6 = addresses.first {
            return ipv6
        }
        let trimmedDNS = Self.normalizedHostName(dnsName)
        if !trimmedDNS.isEmpty {
            return trimmedDNS
        }
        let trimmedHost = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedHost.isEmpty ? nil : trimmedHost
    }

    /// Whether a stored `exit_node` value designates this peer. Accepts a Tailscale IP (with or
    /// without prefix length), the MagicDNS / host name, and StableIDs written by older builds.
    func matchesStoredExitNode(_ stored: String?) -> Bool {
        let value = (stored ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            return false
        }
        if value == stableID {
            return true
        }
        let address = Self.strippingPrefixLength(value).lowercased()
        if tailscaleIPs.contains(where: { Self.strippingPrefixLength($0).lowercased() == address }) {
            return true
        }
        let host = Self.normalizedHostName(value)
        if !host.isEmpty {
            if host == Self.normalizedHostName(dnsName) {
                return true
            }
            if host == hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                return true
            }
        }
        return false
    }

    private static func strippingPrefixLength(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.firstIndex(of: "/") else {
            return trimmed
        }
        return String(trimmed[..<slash])
    }

    private static func normalizedHostName(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix(".") {
            value.removeLast()
        }
        return value
    }
}

public extension TailscaleRuntimeSnapshot {
    /// Resolves the peer designated by a stored `exit_node` value (IP, host name or legacy StableID).
    func peer(matchingStoredExitNode stored: String?) -> TailscalePeerSnapshot? {
        peers.first { $0.matchesStoredExitNode(stored) }
    }

    func peer(stableID: String) -> TailscalePeerSnapshot? {
        guard !stableID.isEmpty else { return nil }
        return peers.first { $0.stableID == stableID }
    }
}

// MARK: - OpenConnect Browser Authentication Helpers

/// How a browser (SSO) challenge is completed. Mirrors upstream `sing-openconnect`
/// `validateBrowserRequest`: a request selects exactly one mode.
public enum OpenConnectBrowserCompletionMode: Sendable, Hashable {
    /// The browser is redirected to a URL starting with one of `callbackURLPrefixes`.
    case callback
    /// The browser reaches `finalURL` while holding the cookies named in `cookieNames`.
    case cookies
    /// A response carries the HTTP headers named in `headerNames`.
    case headers
    /// The request mixes or omits modes; upstream rejects it before it ever reaches the UI.
    case unsupported
}

/// A browser authentication result shaped so that upstream `validateBrowserResponse` accepts it.
public struct OpenConnectBrowserAuthResult: Sendable, Hashable {
    public struct Pair: Sendable, Hashable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public var finalURL: String
    public var cookies: [Pair]
    public var headers: [Pair]

    public init(finalURL: String, cookies: [Pair] = [], headers: [Pair] = []) {
        self.finalURL = finalURL
        self.cookies = cookies
        self.headers = headers
    }

    public var cookieTuples: [(String, String)] { cookies.map { ($0.name, $0.value) } }
    public var headerTuples: [(String, String)] { headers.map { ($0.name, $0.value) } }
}

public enum OpenConnectBrowserAuthError: Error, LocalizedError, Sendable, Hashable {
    case unsupportedRequest
    case callbackURLMismatch([String])
    case missingCookies([String])
    case missingHeaders([String])

    public var errorDescription: String? {
        switch self {
        case .unsupportedRequest:
            return "服务端下发的浏览器认证请求不完整，无法手动完成"
        case .callbackURLMismatch(let prefixes):
            return "回调地址必须以 \(prefixes.joined(separator: " 或 ")) 开头"
        case .missingCookies(let names):
            return "请填写 Cookie：\(names.joined(separator: "、"))"
        case .missingHeaders(let names):
            return "请至少填写一个响应头：\(names.joined(separator: "、"))"
        }
    }
}

public extension OpenConnectBrowserRequestSnapshot {
    var completionMode: OpenConnectBrowserCompletionMode {
        let callbackMode = !callbackURLPrefixes.isEmpty
        let cookieMode = !finalURL.isEmpty || !cookieNames.isEmpty || !earlyCookieNames.isEmpty
        let headerMode = !headerNames.isEmpty
        switch (callbackMode, cookieMode, headerMode) {
        case (true, false, false):
            return .callback
        case (false, true, false):
            return (finalURL.isEmpty || cookieNames.isEmpty) ? .unsupported : .cookies
        case (false, false, true):
            return .headers
        default:
            return .unsupported
        }
    }

    /// Upstream matches callback prefixes with a case-sensitive `strings.HasPrefix`.
    func matchesCallbackPrefix(_ urlString: String) -> Bool {
        callbackURLPrefixes.contains { !$0.isEmpty && urlString.hasPrefix($0) }
    }

    /// Callback mode: the redirect target only, without cookies or headers.
    func callbackResult(redirectURL: String) throws -> OpenConnectBrowserAuthResult {
        let trimmed = redirectURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard completionMode == .callback else {
            throw OpenConnectBrowserAuthError.unsupportedRequest
        }
        guard matchesCallbackPrefix(trimmed) else {
            throw OpenConnectBrowserAuthError.callbackURLMismatch(callbackURLPrefixes)
        }
        return OpenConnectBrowserAuthResult(finalURL: trimmed)
    }

    /// Cookie mode: the server-mandated `finalURL` verbatim plus every requested cookie under the
    /// exact name the server asked for. Lookup of supplied names is case-insensitive; cookies the
    /// server did not request are dropped (upstream rejects them).
    func cookieResult(cookies supplied: [(name: String, value: String)]) throws -> OpenConnectBrowserAuthResult {
        guard completionMode == .cookies else {
            throw OpenConnectBrowserAuthError.unsupportedRequest
        }
        var collected: [OpenConnectBrowserAuthResult.Pair] = []
        var missing: [String] = []
        for requested in cookieNames {
            let match = supplied.first { $0.name == requested && !$0.value.isEmpty }
                ?? supplied.first { $0.name.caseInsensitiveCompare(requested) == .orderedSame && !$0.value.isEmpty }
            if let match {
                collected.append(.init(name: requested, value: match.value))
            } else {
                missing.append(requested)
            }
        }
        guard missing.isEmpty, !collected.isEmpty else {
            throw OpenConnectBrowserAuthError.missingCookies(missing.isEmpty ? cookieNames : missing)
        }
        return OpenConnectBrowserAuthResult(finalURL: finalURL, cookies: collected)
    }

    /// Cookie mode, early exit: upstream accepts exactly one non-empty "early" cookie (for AnyConnect
    /// the SSO error cookie) with an empty final URL, so failures surface without waiting.
    func earlyCookieResult(cookies supplied: [(name: String, value: String)]) -> OpenConnectBrowserAuthResult? {
        guard completionMode == .cookies else {
            return nil
        }
        for requested in earlyCookieNames {
            if let match = supplied.first(where: { $0.name == requested && !$0.value.isEmpty }) {
                return OpenConnectBrowserAuthResult(
                    finalURL: "",
                    cookies: [.init(name: requested, value: match.value)]
                )
            }
        }
        return nil
    }

    /// Header mode: only requested headers (case-insensitive), at least one, no URL and no cookies.
    func headerResult(headers supplied: [(name: String, value: String)]) throws -> OpenConnectBrowserAuthResult {
        guard completionMode == .headers else {
            throw OpenConnectBrowserAuthError.unsupportedRequest
        }
        var collected: [OpenConnectBrowserAuthResult.Pair] = []
        for requested in headerNames {
            if let match = supplied.first(where: {
                $0.name.caseInsensitiveCompare(requested) == .orderedSame && !$0.value.isEmpty
            }) {
                collected.append(.init(name: requested, value: match.value))
            }
        }
        guard !collected.isEmpty else {
            throw OpenConnectBrowserAuthError.missingHeaders(headerNames)
        }
        return OpenConnectBrowserAuthResult(finalURL: "", headers: collected)
    }

    /// Whether a page URL counts as "the browser reached the final URL" in cookie mode. Query and
    /// fragment are ignored because identity providers commonly append state to the landing page.
    func hasReachedFinalURL(_ urlString: String) -> Bool {
        guard !finalURL.isEmpty else {
            return false
        }
        if urlString == finalURL {
            return true
        }
        func canonical(_ raw: String) -> String? {
            guard var components = URLComponents(string: raw) else { return nil }
            components.query = nil
            components.fragment = nil
            components.scheme = components.scheme?.lowercased()
            components.host = components.host?.lowercased()
            var path = components.path
            while path.count > 1, path.hasSuffix("/") {
                path.removeLast()
            }
            components.path = path
            return components.string
        }
        guard let lhs = canonical(urlString), let rhs = canonical(finalURL) else {
            return false
        }
        return lhs == rhs
    }
}
