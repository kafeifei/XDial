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
        if let engine = humanizeEngineError(raw, library: library) {
            return engine
        }
        if let missing = humanizeMissingCredential(raw, library: library) {
            return missing
        }
        if let (lead, wrapped) = splitWrapper(raw), let readable = humanize(wrapped, library: library) {
            // "刷新订阅后配置校验失败：场景「工作」的兜底出口：…"; a list goes on after a comma.
            return readable.hasPrefix("配置有 ") ? "\(lead)，\(readable)" : "\(lead)：\(readable)"
        }
        let segments = splitIssues(raw)
        var readable: [String] = []
        let names = NameIndex(library: library)
        for segment in segments {
            if let (path, message) = splitPath(segment), let subject = describe(path: path, library: library) {
                let text = namingQuotedIDs(in: message, names: names)
                // "场景「工作」：场景「工作」引用的…" says the same thing twice; so does a bare kind in
                // front of a sentence that names it ("groups: 线路或线路组存在循环引用：「A」→「B」→「A」",
                // where A and B may well be lines).
                let isBareKind = path.count == 1 && path[0].index == nil
                let repeatsSubject = text.hasPrefix(subject) || (isBareKind && text.contains(subject))
                readable.append(subject.isEmpty || repeatsSubject ? text : "\(subject)：\(text)")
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

    // MARK: Missing secrets

    /// The compiler refusing a line whose secret has no stored value
    /// (`core/compiler/compile.go` `resolveCredential`: "线路 hk (trojan) 缺少凭据 \"hk:pw\"",
    /// "WireGuard 私钥 wg 缺少凭据 \"…\"", "OpenConnect Token oc 缺少凭据 \"…\"" …): the line by
    /// name and what to do. The reference is looked up in the library, so the label's wording does
    /// not matter. `nil` when `raw` is not such an error or no line holds the reference.
    static func humanizeMissingCredential(_ raw: String, library: XDialLibrary) -> String? {
        guard let marker = raw.range(of: "缺少凭据 \""),
              let close = raw[marker.upperBound...].firstIndex(of: "\"") else {
            return nil
        }
        let ref = String(raw[marker.upperBound..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        let holders = library.lines.filter { $0.credentialRefs.contains(ref) }
        let before = raw[..<marker.lowerBound]
        // The label carries the line's ID ("线路 hk (trojan)", "WireGuard 私钥 wg"): prefer that line
        // when several share the secret.
        guard let line = holders.first(where: { before.contains(" \($0.id) ") })
                ?? holders.first else {
            return nil
        }
        // Keeps "缺少": `NetworkRecoveryCoordinator.classifyFailure` stops retrying on it.
        return "线路「\(line.name)」缺少密码或密钥：之前保存的值已经不在钥匙串里，请在线路设置里重新填写后再连接"
    }

    // MARK: Engine errors

    /// What the engine (sing-box) says when it refuses a compiled configuration, either when the
    /// core checks it before handing it over
    ///
    ///     生成的 sing-box 配置校验未通过: validate sing-box instance: initialize outbound[3]: …
    ///     生成的 sing-box 配置校验未通过: decode sing-box config: endpoints[0].peers[1].allowed_ips: …
    ///
    /// or when the tunnel starts it (`start or reload service: start outbound/urltest[grp]: …`).
    /// Not translated phrase by phrase (the causes are open-ended English): one Chinese sentence
    /// saying the engine refused it, naming the line or group when the error carries its tag
    /// (`outbound/<type>[<tag>]`, `endpoint/<type>[<tag>]`; tags are the library's IDs), and the
    /// engine's own innermost words as the detail. Whatever stood in front of the engine's text
    /// ("启动隧道失败：") stays in front. `nil` when `raw` is not an engine error.
    public static func humanizeEngineError(_ raw: String, library: XDialLibrary) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = engineMarkers.compactMap({ text.range(of: $0)?.lowerBound }).min() else {
            return nil
        }
        var lead = String(text[text.startIndex..<start]).trimmingCharacters(in: .whitespaces)
        if lead.hasSuffix(":") || lead.hasSuffix("：") {
            lead.removeLast()
            lead = lead.trimmingCharacters(in: .whitespaces)
        }
        // The core's own wrapper says nothing the sentence below does not.
        if lead == compileCheckWrapper {
            lead = ""
        }
        let engineText = String(text[start...])
        let cause = innermostEngineCause(engineText)

        var sentence = "引擎拒绝了这份配置"
        if let subject = engineSubject(in: engineText, library: library) {
            sentence += "：\(subject)无法使用，请检查它的设置"
        } else {
            sentence += "，请检查最近改动的线路、线路组或规则集设置"
        }
        if !lead.isEmpty {
            sentence = "\(lead)：\(sentence)"
        }
        return cause.isEmpty ? sentence : "\(sentence)\n引擎原文：\(cause)"
    }

    private static let compileCheckWrapper = "生成的 sing-box 配置校验未通过"

    /// Where the engine's own text begins.
    private static let engineMarkers = [
        compileCheckWrapper,
        "validate sing-box instance: ",
        "decode sing-box config: ",
        "start or reload service: ",
        "start service: ",
        "initialize outbound[",
        "initialize endpoint[",
        "initialize inbound[",
        "start outbound/",
        "start endpoint/",
    ]

    /// `engineText` without the stages it went through: "validate sing-box instance: initialize
    /// outbound[3]: missing password" -> "missing password".
    static func innermostEngineCause(_ engineText: String) -> String {
        var text = engineText.trimmingCharacters(in: .whitespacesAndNewlines)
        let plainStages = [
            compileCheckWrapper + ": ",
            "validate sing-box instance: ",
            "decode sing-box config: ",
            "start or reload service: ",
            "start service: ",
        ]
        // "initialize outbound[3]: ", "start outbound/urltest[grp]: ", "outbounds[3].", ...
        let bracketedStages = ["initialize outbound[", "initialize endpoint[", "initialize inbound[",
                               "start outbound/", "start endpoint/", "start inbound/",
                               "outbounds[", "endpoints[", "inbounds["]
        var changed = true
        while changed {
            changed = false
            for stage in plainStages where text.hasPrefix(stage) {
                text = String(text.dropFirst(stage.count))
                changed = true
            }
            for stage in bracketedStages where text.hasPrefix(stage) {
                guard let close = text.firstIndex(of: "]") else {
                    continue
                }
                var rest = text[text.index(after: close)...]
                if rest.hasPrefix(":") || rest.hasPrefix(".") {
                    rest = rest.dropFirst()
                }
                let trimmedRest = rest.trimmingCharacters(in: .whitespaces)
                if !trimmedRest.isEmpty {
                    text = trimmedRest
                    changed = true
                }
            }
        }
        return text
    }

    /// "线路「香港」（Trojan）" / "线路组「自动」" for the first `[tag]` in `engineText` that is the ID
    /// of a line or group of `library`; `nil` when there is none (positions like `outbound[3]` do
    /// not say which object they are).
    static func engineSubject(in engineText: String, library: XDialLibrary) -> String? {
        var index = engineText.startIndex
        while let open = engineText[index...].firstIndex(of: "[") {
            guard let close = engineText[open...].firstIndex(of: "]") else {
                break
            }
            let tag = String(engineText[engineText.index(after: open)..<close])
            index = engineText.index(after: close)
            guard !tag.isEmpty, !tag.allSatisfy(\.isNumber) else {
                continue
            }
            if let line = library.lines.first(where: { $0.id == tag }) {
                let name = line.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return "线路「\(name.isEmpty ? tag : name)」（\(XDialConstants.lineTypeDisplayName(line.type))）"
            }
            if let group = library.groups.first(where: { $0.id == tag }) {
                let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return "线路组「\(name.isEmpty ? tag : name)」"
            }
        }
        return nil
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

    /// The core wrapping a validation error ("刷新订阅后配置校验失败：scenarios[1]…",
    /// "合并订阅后配置校验失败：…", "解析配置失败: lines[0]…"): the wrapper and what it wraps, when
    /// the wrapped text starts with a library path. `nil` when `raw` itself starts with one or wraps
    /// nothing of the kind.
    static func splitWrapper(_ raw: String) -> (lead: String, wrapped: String)? {
        guard !startsWithLibraryPath(raw) else {
            return nil
        }
        let separators = ["：", ": "].compactMap { raw.range(of: $0) }
        guard let separator = separators.min(by: { $0.lowerBound < $1.lowerBound }) else {
            return nil
        }
        let lead = raw[raw.startIndex..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
        let wrapped = raw[separator.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !lead.isEmpty, startsWithLibraryPath(wrapped) else {
            return nil
        }
        return (lead, wrapped)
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
        // A line's own `type` is what the editors call its protocol ("协议"); a rule set's or a
        // source's `kind` stays "类型", a group's `mode` "模式".
        if root.name == "lines", rest.count == 1, rest[0].name == "type", rest[0].index == nil {
            parts.append("协议")
            return parts.joined(separator: "的")
        }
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
        "detour": "前置代理",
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
        if let label = fieldLabels[component.name] {
            return label
        }
        // A line's engine option in `extra` (`lines[0].extra.tcp_fast_open`): the name the editors
        // show for it ("TCP 快速打开（TFO）").
        if root == "lines", let extraName = XDialLine.extraKeyDisplayNames[component.name] {
            return extraName
        }
        return component.name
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
            // The word closest to the quote decides: in "场景「工作」引用的线路组 "g"" it is 线路组.
            let hints: [(word: String, names: [String: String])] = [
                ("规则集", ruleSets), ("场景", scenarios), ("来源", sources),
                ("出口", targets), ("线路", targets), ("成员", targets), ("选中项", targets), ("目标", targets),
            ]
            var closest: (end: String.Index, names: [String: String])?
            for hint in hints {
                if let range = tail.range(of: hint.word, options: .backwards),
                   closest.map({ range.upperBound > $0.end }) ?? true {
                    closest = (range.upperBound, hint.names)
                }
            }
            let resolved: String?
            if let closest {
                resolved = closest.names[id]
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

        /// Whether `id` is the ID of anything in the library, of any kind.
        func isKnown(_ id: String) -> Bool {
            targets[id] != nil || ruleSets[id] != nil || scenarios[id] != nil || sources[id] != nil
        }
    }

    /// In a sentence about something that no longer exists ("出口 \"gone\" 不存在", "引用了不存在的成员
    /// \"gone\"", "找不到场景 \"x\""), the deleted object's ID means nothing to the user and has no
    /// name to replace it: it is left out ("出口不存在").
    static func isAboutSomethingMissing(_ message: String) -> Bool {
        message.contains("不存在") || message.contains("找不到")
    }

    /// Replaces `"id"` (Go's `%q`) by `「name」` wherever the ID names an object of the library. In a
    /// sentence about something missing, a quoted ID the library does not know is left out. What
    /// the core already put in 「」 is a name and stays as it is, quotes and all (a line called
    /// `备用 "hk"` next to a line whose ID is `hk`).
    static func namingQuotedIDs(in message: String, names: NameIndex) -> String {
        let dropsUnknownIDs = isAboutSomethingMissing(message)
        var output = ""
        var index = message.startIndex
        var lastNamedLineID: String?
        var nameDepth = 0
        while index < message.endIndex {
            let character = message[index]
            if character == "「" {
                nameDepth += 1
            } else if character == "」" {
                nameDepth = max(0, nameDepth - 1)
            }
            guard character == "\"", nameDepth == 0, let (content, end) = quotedContent(in: message, from: index) else {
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
            } else if dropsUnknownIDs, !names.isKnown(content), looksLikeID(content) {
                // "出口 "gone" 不存在" -> "出口不存在"; "不存在的成员 "gone"" -> "不存在的成员".
                if output.hasSuffix(" ") {
                    output.removeLast()
                }
                index = end
                if index < message.endIndex, message[index] == " " {
                    index = message.index(after: index)
                }
            } else {
                output += String(message[index..<end])
                index = end
            }
        }
        return output
    }

    /// The shape of a library ID (`core/model` `validIDPattern`); user-typed values with spaces,
    /// slashes and the like are not taken for one.
    private static func looksLikeID(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, text.unicodeScalars.count <= 128 else {
            return false
        }
        func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
            (scalar.value >= 0x30 && scalar.value <= 0x39) || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        }
        return isAlphanumeric(first) && text.unicodeScalars.allSatisfy { isAlphanumeric($0) || ".:_-".unicodeScalars.contains($0) }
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
