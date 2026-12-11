import Foundation

/// Turns the Go core's validation errors into something a person can act on.
///
/// The core reports problems by position and by ID:
///
///     lines[3].server_port: 端口不能为空; scenarios[1].rules[2].line_id: 出口 "hk-01-a8f3" 不存在
///
/// which is exact but unreadable in an alert: nobody knows which line is `lines[3]` or what
/// `hk-01-a8f3` is called. With the library the error is about at hand, positions become names
/// ("线路「香港 01」的端口"), quoted IDs become the names of the objects they stand for, and several
/// problems go on separate lines. The original text is never thrown away: callers keep it next to
/// the readable one (`CoreBridgeError.validationFailed`).
public enum CoreErrorHumanizer {
    /// At most this many problems are spelled out; the rest is counted.
    static let maximumListedIssues = 8

    /// The readable form of `raw`, or `nil` when there is nothing to improve (no part of it is
    /// addressed by a library path and no quoted ID names an object of the library): such text is
    /// left alone.
    ///
    /// `library` must be the library the error is about, since positions are resolved against it.
    public static func humanize(_ raw: String, library: XDialLibrary) -> String? {
        let segments = splitIssues(raw)
        var readable: [String] = []
        let names = NameIndex(library: library)
        for segment in segments {
            if let (path, message) = splitPath(segment), let subject = describe(path: path, library: library) {
                let text = namingQuotedIDs(in: message, names: names)
                readable.append(subject.isEmpty ? text : "\(subject)：\(text)")
            } else {
                readable.append(namingQuotedIDs(in: segment, names: names))
            }
        }
        guard readable != [raw] else {
            return nil
        }
        if readable.count == 1 {
            return readable[0]
        }
        var lines = readable.prefix(maximumListedIssues).map { "• \($0)" }
        if readable.count > maximumListedIssues {
            lines.append("…… 另有 \(readable.count - maximumListedIssues) 个问题")
        }
        return "配置有 \(readable.count) 个问题：\n" + lines.joined(separator: "\n")
    }

    // MARK: Splitting

    private static let rootNames = ["sources", "lines", "groups", "rule_sets", "scenarios", "settings", "schema_version"]

    /// The core joins issues with "; " (and callers sometimes put several errors on separate lines).
    /// A message may contain "; " too (a quoted regular expression, say), so only a "; " that is
    /// followed by a library path starts a new issue; every non-empty line is handled on its own.
    static func splitIssues(_ raw: String) -> [String] {
        var issues: [String] = []
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines {
            var current = ""
            for part in line.components(separatedBy: "; ") {
                if current.isEmpty {
                    current = part
                } else if startsWithLibraryPath(part) {
                    issues.append(current)
                    current = part
                } else {
                    current += "; " + part
                }
            }
            if !current.isEmpty {
                issues.append(current)
            }
        }
        return issues.isEmpty ? [raw] : issues
    }

    private static func startsWithLibraryPath(_ text: String) -> Bool {
        splitPath(text) != nil
    }

    /// "lines[3].server_port: 端口不能为空" -> (["lines[3]", "server_port"], "端口不能为空").
    /// A wrapper in front ("解析配置失败: lines[0]...") is not a path and yields `nil`.
    static func splitPath(_ segment: String) -> (path: [PathComponent], message: String)? {
        guard let separator = segment.range(of: ": ") else {
            // A path with nothing after it is not what the core emits.
            return nil
        }
        let rawPath = String(segment[segment.startIndex..<separator.lowerBound])
        guard !rawPath.isEmpty, !rawPath.contains(" ") else {
            return nil
        }
        var components: [PathComponent] = []
        for piece in rawPath.split(separator: ".", omittingEmptySubsequences: false) {
            guard let component = PathComponent(String(piece)) else {
                return nil
            }
            components.append(component)
        }
        guard let root = components.first, rootNames.contains(root.name) else {
            return nil
        }
        return (components, String(segment[separator.upperBound...]))
    }

    struct PathComponent: Equatable {
        var name: String
        var index: Int?

        init?(_ raw: String) {
            guard !raw.isEmpty else {
                return nil
            }
            if let open = raw.firstIndex(of: "["), raw.hasSuffix("]") {
                let name = String(raw[raw.startIndex..<open])
                let digits = raw[raw.index(after: open)..<raw.index(before: raw.endIndex)]
                guard !name.isEmpty, let index = Int(digits), index >= 0 else {
                    return nil
                }
                self.name = name
                self.index = index
            } else {
                self.name = raw
                self.index = nil
            }
            guard self.name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else {
                return nil
            }
        }
    }

    // MARK: Paths

    /// "线路「香港 01」的端口" for `lines[3].server_port`. `nil` when the root is unknown; an index
    /// that is not in the library falls back to its position ("第 4 条线路").
    static func describe(path: [PathComponent], library: XDialLibrary) -> String? {
        guard let root = path.first else {
            return nil
        }
        var parts: [String] = []
        switch root.name {
        case "sources":
            parts.append(named("来源", "个", root.index, library.sources.map(\.name)))
        case "lines":
            parts.append(named("线路", "条", root.index, library.lines.map(\.name)))
        case "groups":
            parts.append(named("线路组", "个", root.index, library.groups.map(\.name)))
        case "rule_sets":
            parts.append(named("规则集", "个", root.index, library.ruleSets.map(\.name)))
        case "scenarios":
            parts.append(named("场景", "个", root.index, library.scenarios.map(\.name)))
        case "settings":
            parts.append("设置")
        case "schema_version":
            parts.append("配置版本")
        default:
            return nil
        }
        var rest = Array(path.dropFirst())
        // Containers that add nothing on their own.
        if root.name == "lines", let first = rest.first, first.index == nil,
           ["wireguard", "tls", "reality", "transport", "multiplex", "openconnect", "tailscale", "extra"].contains(first.name),
           rest.count > 1 {
            rest.removeFirst()
        }
        for component in rest {
            parts.append(label(for: component, root: root.name))
        }
        return parts.joined(separator: "的")
    }

    private static func named(_ kind: String, _ counter: String, _ index: Int?, _ names: [String]) -> String {
        guard let index else {
            return kind
        }
        if index < names.count {
            let name = names[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return "\(kind)「\(name)」"
            }
        }
        return "第 \(index + 1) \(counter)\(kind)"
    }

    private static let indexedLabels: [String: (counter: String, noun: String)] = [
        "members": ("个", "成员"),
        "rules": ("条", "规则"),
        "peers": ("个", "Peer"),
        "local_address": ("个", "本机地址"),
        "allowed_ips": ("条", "Allowed IPs"),
        "ip_cidrs": ("条", "IP 段"),
        "domains": ("个", "域名"),
        "domain_suffixes": ("个", "域名后缀"),
        "domain_keywords": ("个", "域名关键词"),
        "domain_regexes": ("条", "域名正则"),
        "ports": ("个", "端口"),
        "port_ranges": ("个", "端口范围")
    ]

    private static let fieldLabels: [String: String] = [
        "id": "ID",
        "name": "名称",
        "kind": "类型",
        "type": "类型",
        "mode": "模式",
        "url": "地址",
        "format": "格式",
        "server": "服务器地址",
        "server_port": "端口",
        "username": "用户名",
        "uuid": "UUID",
        "method": "加密方式",
        "credential_ref": "密码",
        "source_id": "所属来源",
        "follow_source_id": "跟随的来源",
        "members": "成员",
        "selected": "默认选中项",
        "final_line_id": "兜底出口",
        "rule_set_id": "规则集",
        "line_id": "出口",
        "download_detour": "下载出口",
        "detour": "前置出口",
        "public_key": "公钥",
        "private_key_ref": "私钥",
        "local_address": "本机地址",
        "peers": "Peer",
        "wireguard": "WireGuard 设置",
        "openconnect": "OpenConnect 设置",
        "tailscale": "Tailscale 设置",
        "tls": "TLS 设置",
        "reality": "REALITY 设置",
        "transport": "传输层设置",
        "multiplex": "多路复用设置",
        "active_scenario_id": "当前场景",
        "ipv6_mode": "IPv6 策略",
        "update_channel": "更新通道",
        "local_mixed_port": "本地混合端口",
        "remote_dns_server": "远端 DNS 服务器",
        "remote_dns_path": "远端 DNS 路径",
        "interval": "测速间隔",
        "test_url": "测速地址",
        "tolerance": "切换容差"
    ]

    private static func label(for component: PathComponent, root: String) -> String {
        if let index = component.index {
            if let indexed = indexedLabels[component.name] {
                return "第 \(index + 1) \(indexed.counter)\(indexed.noun)"
            }
            return "\(fieldLabels[component.name] ?? component.name)第 \(index + 1) 项"
        }
        if root == "scenarios", component.name == "download_detour" {
            return "规则集下载出口"
        }
        return fieldLabels[component.name] ?? component.name
    }

    // MARK: Quoted IDs

    struct NameIndex {
        var targets: [String: String]
        var ruleSets: [String: String]
        var scenarios: [String: String]
        var sources: [String: String]
        var lineTypes: [String: String]

        init(library: XDialLibrary) {
            targets = library.targetDisplayNameMap()
            ruleSets = library.ruleSetNameMap()
            scenarios = Dictionary(library.scenarios.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            sources = Dictionary(library.sources.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            lineTypes = Dictionary(library.lines.map { ($0.id, $0.type) }, uniquingKeysWith: { first, _ in first })
        }

        /// The name the quoted `id` stands for, judged by the words in front of it. `nil` when it
        /// names nothing in the library (a reference to something that does not exist, a value
        /// that is not an ID at all) or when the text is about the ID itself.
        func name(for id: String, precededBy context: String) -> String? {
            let tail = String(context.suffix(14))
            // "重复的线路 ID "x"": the ID is the point, a name would hide it.
            if tail.trimmingCharacters(in: .whitespaces).hasSuffix("ID") {
                return nil
            }
            let resolved: String?
            if tail.contains("规则集") {
                resolved = ruleSets[id]
            } else if tail.contains("场景") {
                resolved = scenarios[id]
            } else if tail.contains("来源") {
                resolved = sources[id]
            } else if ["出口", "线路", "成员", "选中项", "目标"].contains(where: tail.contains) {
                resolved = targets[id]
            } else {
                // No hint: only a name that is unambiguous across all kinds may be used.
                let candidates = [targets[id], ruleSets[id], scenarios[id], sources[id]].compactMap { $0 }
                resolved = candidates.count == 1 ? candidates[0] : nil
            }
            guard let resolved else {
                return nil
            }
            let trimmed = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    /// Replaces `"id"` (Go's `%q`) by `「name」` wherever the ID names an object of the library.
    static func namingQuotedIDs(in message: String, names: NameIndex) -> String {
        var output = ""
        var index = message.startIndex
        var lastNamedLineID: String?
        while index < message.endIndex {
            let character = message[index]
            guard character == "\"", let (content, end) = quotedContent(in: message, from: index) else {
                output.append(character)
                index = message.index(after: index)
                continue
            }
            if let name = names.name(for: content, precededBy: output) {
                // The space the core puts around a quoted value is not wanted around 「」.
                if output.hasSuffix(" ") {
                    output.removeLast()
                }
                output += "「\(name)」"
                lastNamedLineID = content
                index = end
                if index < message.endIndex, message[index] == " " {
                    let afterSpace = message.index(after: index)
                    // "... "ts" (tailscale)": the raw type value of the line just named.
                    if let lineID = lastNamedLineID,
                       let type = names.lineTypes[lineID],
                       message[afterSpace...].hasPrefix("(\(type))") {
                        output += "（\(XDialConstants.lineTypeDisplayName(type))）"
                        index = message.index(afterSpace, offsetBy: type.count + 2)
                    } else {
                        index = afterSpace
                    }
                }
            } else {
                output += String(message[index..<end])
                index = end
            }
        }
        return output
    }

    /// The unescaped content of the Go-quoted string starting at `start` (which holds the opening
    /// quote) and the index after its closing quote. `nil` when it is not closed.
    private static func quotedContent(in text: String, from start: String.Index) -> (String, String.Index)? {
        var content = ""
        var index = text.index(after: start)
        while index < text.endIndex {
            let character = text[index]
            if character == "\\" {
                let next = text.index(after: index)
                guard next < text.endIndex else {
                    return nil
                }
                content.append(text[next])
                index = text.index(after: next)
                continue
            }
            if character == "\"" {
                return (content, text.index(after: index))
            }
            content.append(character)
            index = text.index(after: index)
        }
        return nil
    }
}
