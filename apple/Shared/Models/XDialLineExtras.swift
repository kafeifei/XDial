import Foundation

/// Port hopping of a Hysteria2 line: the engine options `server_ports`, `hop_interval` and
/// `hop_interval_max` that `core/subscription` keeps in the line's `extra` (Clash `ports` /
/// `hop-interval`, share links `mport`...). With `server_ports` set the engine only dials those
/// ports; the line's own port (`server_port`) takes no part in connecting.
public struct XDialPortHopping: Sendable, Hashable {
    /// The port ranges as stored, in the engine's form: `"20000:30000"`, `"443"`.
    public var ports: [String]
    /// How long the engine stays on one port, as stored (a duration such as `"30s"`). `nil`: the
    /// engine's default, `defaultInterval`.
    public var interval: String?
    /// With `interval`, the longest wait: the engine picks a wait between the two each time.
    public var intervalMax: String?

    /// The engine's interval when none is set (sing-box `hysteria2` `hop_interval`).
    public static let defaultInterval = "30s"

    public init(ports: [String], interval: String? = nil, intervalMax: String? = nil) {
        self.ports = ports
        self.interval = interval
        self.intervalMax = intervalMax
    }

    /// The ports for people: `"20000–30000、443"`. A single port is stored as a range of one
    /// (`"443:443"`, as `core/subscription` writes it) and shown as that port; a comma list in one
    /// entry (`"443,8443"`, hand-edited) is shown entry by entry.
    public var portsText: String {
        ports
            .flatMap { $0.components(separatedBy: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { range in
                for separator in [":", "-"] {
                    let bounds = range.components(separatedBy: separator).map { $0.trimmingCharacters(in: .whitespaces) }
                    if bounds.count == 2 {
                        return bounds[0] == bounds[1] ? bounds[0] : "\(bounds[0])–\(bounds[1])"
                    }
                }
                return range
            }
            .joined(separator: "、")
    }

    /// How often it hops, for people: `"每 30 秒换一次"`, `"每 30–60 秒换一次"`,
    /// `"每 1 分 30 秒至 2 分钟换一次"`, `"默认每 30 秒换一次"` (nothing set).
    public var intervalText: String {
        guard let interval = Self.nonEmpty(interval) else {
            return "默认每 \(Self.durationText(Self.defaultInterval))换一次"
        }
        if let intervalMax = Self.nonEmpty(intervalMax), intervalMax != interval {
            let low = Self.seconds(of: interval)
            let high = Self.seconds(of: intervalMax)
            if let low, let high, low <= 60, high <= 60 {
                return "每 \(low)–\(high) 秒换一次"
            }
            return "每 \(Self.durationText(interval))至 \(Self.durationText(intervalMax))换一次"
        }
        return "每 \(Self.durationText(interval))换一次"
    }

    /// The sentence editors and detail views show for such a line:
    /// "已启用端口跳跃（20000–30000，每 30 秒换一次）：连接时只使用跳跃端口，「端口」一栏的端口不参与连接".
    public var summary: String {
        "已启用端口跳跃（\(portsText)，\(intervalText)）：连接时只使用跳跃端口，「端口」一栏的端口不参与连接"
    }

    private static func nonEmpty(_ text: String?) -> String? {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Whole seconds of a Go duration made of hours, minutes and seconds (`"30s"`, `"1m30s"`,
    /// `"2m"`), or of a bare number of seconds. `nil` for anything else (`"500ms"`...).
    static func seconds(of duration: String) -> Int? {
        let text = duration.trimmingCharacters(in: .whitespacesAndNewlines)
        if let plain = Int(text), plain >= 0 {
            return plain
        }
        var total = 0
        var number = ""
        var sawUnit = false
        for character in text {
            if character.isASCII, character.isNumber {
                number.append(character)
                continue
            }
            guard let value = Int(number) else {
                return nil
            }
            switch character {
            case "h": total += value * 3600
            case "m": total += value * 60
            case "s": total += value
            default: return nil
            }
            number = ""
            sawUnit = true
        }
        return sawUnit && number.isEmpty ? total : nil
    }

    /// `"30 秒"`, `"2 分钟"`, `"1 分 30 秒"`, `"1 小时"`; the text as it is when it cannot be read.
    static func durationText(_ duration: String) -> String {
        guard let total = seconds(of: duration) else {
            return duration.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let hours = total / 3600
        let minutes = total % 3600 / 60
        let seconds = total % 60
        switch (hours, minutes, seconds) {
        case (0, 0, _): return "\(seconds) 秒"
        case (0, _, 0): return "\(minutes) 分钟"
        case (0, _, _): return "\(minutes) 分 \(seconds) 秒"
        case (_, 0, 0): return "\(hours) 小时"
        default:
            return [hours > 0 ? "\(hours) 小时" : nil, minutes > 0 ? "\(minutes) 分" : nil, seconds > 0 ? "\(seconds) 秒" : nil]
                .compactMap { $0 }.joined(separator: " ")
        }
    }
}

extension XDialLine {
    /// The `extra` keys of port hopping (`XDialPortHopping`).
    public static let portHoppingExtraKeys: Set<String> = ["server_ports", "hop_interval", "hop_interval_max"]

    /// The port hopping of a Hysteria2 line, `nil` when it has none (no `server_ports`, or another
    /// protocol). Read-only: it is set by imports (and kept by saves, `extra` is merged as it is).
    ///
    /// Usage: show `hopping.summary` next to the port field (or on the detail page) instead of
    /// listing `server_ports` / `hop_interval` / `hop_interval_max` as raw extra keys, e.g.
    /// `line.extraDisplayNames(excluding: XDialLine.portHoppingExtraKeys.union(["detour"]))`.
    public var hysteria2PortHopping: XDialPortHopping? {
        guard type == XDialConstants.lineTypeHysteria2, let extra else {
            return nil
        }
        let ports: [String]
        switch extra["server_ports"] {
        case .array(let values):
            ports = values.compactMap(Self.extraText)
        case let value?:
            ports = Self.extraText(value).map { [$0] } ?? []
        case nil:
            ports = []
        }
        let cleanPorts = ports.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { entry in
            entry.split(separator: ",").contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        guard !cleanPorts.isEmpty else {
            return nil
        }
        return XDialPortHopping(
            ports: cleanPorts,
            interval: extra["hop_interval"].flatMap(Self.extraDuration),
            intervalMax: extra["hop_interval_max"].flatMap(Self.extraDuration)
        )
    }

    /// The name people see for a key of `extra` (the engine options a line carries without a form
    /// field of its own): `server_ports` → "跳跃端口", `detour` → "前置代理"... A key not known
    /// here is returned as it is.
    public static func extraKeyDisplayName(_ key: String) -> String {
        extraKeyDisplayNames[key] ?? key
    }

    /// The names (`extraKeyDisplayName`) of this line's `extra` keys, except `excluding`, in the
    /// order of the keys. For sentences such as "此线路还带有附加参数（跳跃端口、跳跃间隔）…".
    /// The front proxy (`detour`) has a picker of its own: excluded by default.
    public func extraDisplayNames(excluding: Set<String> = ["detour"]) -> [String] {
        (extra ?? [:]).keys.filter { !excluding.contains($0) }.sorted().map(Self.extraKeyDisplayName)
    }

    /// Keys `core/subscription` and `core/legacy` put into `extra`, and the common engine dial
    /// options a hand-edited or migrated line may carry.
    static let extraKeyDisplayNames: [String: String] = [
        "detour": "前置代理",
        // Hysteria2 port hopping.
        "server_ports": "跳跃端口",
        "hop_interval": "跳跃间隔",
        "hop_interval_max": "最长跳跃间隔",
        // Dial options.
        "tcp_fast_open": "TCP 快速打开（TFO）",
        "tcp_multi_path": "多路径 TCP（MPTCP）",
        "udp_fragment": "UDP 分片",
        "connect_timeout": "连接超时",
        "domain_strategy": "域名解析策略",
        "fallback_delay": "回退等待时间",
        "bind_interface": "绑定网卡",
        "inet4_bind_address": "IPv4 绑定地址",
        "inet6_bind_address": "IPv6 绑定地址",
        "routing_mark": "路由标记",
        "reuse_addr": "地址复用",
        // Protocol options.
        "packet_encoding": "UDP 包编码",
        "global_padding": "全局填充",
        "authenticated_length": "认证长度",
        "idle_session_check_interval": "空闲会话检查间隔",
        "idle_session_timeout": "空闲会话超时",
        "min_idle_session": "最少空闲会话数",
        "heartbeat": "心跳间隔",
        "version": "协议版本",
        "path": "路径",
        "headers": "请求头",
        "brutal": "Brutal 拥塞控制",
        // SSH.
        "host_key": "SSH 主机公钥",
        "host_key_algorithms": "SSH 主机密钥算法",
        "client_version": "SSH 客户端版本",
        "private_key": "SSH 私钥",
        "private_key_path": "SSH 私钥文件",
        "private_key_passphrase": "SSH 私钥密码",
    ]

    private static func extraText(_ value: AnyCodableValue) -> String? {
        switch value {
        case .string(let text): return text
        case .int(let number): return String(number)
        default: return nil
        }
    }

    /// A duration option: a Go duration string, or a bare number of seconds.
    private static func extraDuration(_ value: AnyCodableValue) -> String? {
        switch value {
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .int(let seconds):
            return "\(seconds)s"
        case .double(let seconds) where seconds == seconds.rounded():
            return "\(Int64(seconds))s"
        default:
            return nil
        }
    }
}
