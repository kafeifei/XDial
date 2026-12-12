import CryptoKit
import Foundation

// MARK: - Deletion Impact

/// What deleting one library object would do, computed without touching the library. Host UIs use
/// it to preview a delete instead of re-implementing the cascade rules.
public struct DeletionImpact: Sendable, Hashable {
    public struct ObjectRef: Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// A surviving scenario that references something being removed.
    public struct ScenarioChange: Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        /// The fallback exit points at a removed line or group. A forced delete resets it to direct.
        public var resetsFinalLineToDirect: Bool
        /// Rules that reference a removed line, group or rule set. A forced delete removes them.
        public var removedRuleCount: Int

        public init(id: String, name: String, resetsFinalLineToDirect: Bool, removedRuleCount: Int) {
            self.id = id
            self.name = name
            self.resetsFinalLineToDirect = resetsFinalLineToDirect
            self.removedRuleCount = removedRuleCount
        }
    }

    /// A surviving group that loses members. Never blocks a delete on its own.
    public struct GroupChange: Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        public var removedMemberIDs: [String]
        /// True when the current `selected` member is removed.
        public var selectionChanges: Bool
        /// The member `selected` falls back to (first remaining usable member), `nil` when none is left.
        public var newSelected: String?

        public init(
            id: String,
            name: String,
            removedMemberIDs: [String],
            selectionChanges: Bool,
            newSelected: String?
        ) {
            self.id = id
            self.name = name
            self.removedMemberIDs = removedMemberIDs
            self.selectionChanges = selectionChanges
            self.newSelected = newSelected
        }
    }

    public var kind: XDialObjectKind
    public var objectID: String
    public var objectName: String
    /// False when the object does not exist (everything else is then empty).
    public var exists: Bool

    // What disappears together with the object.
    public var removedLines: [ObjectRef] = []
    /// Groups removed in the cascade: the source's own groups (the ones the import generated for
    /// it, see `XDialLibrary.isGroupOwned(_:bySourceID:)`) plus `emptiedGroups`.
    public var removedGroups: [ObjectRef] = []
    /// Groups of the user's own that are removed only because the delete leaves them without any
    /// usable member (subset of `removedGroups`). Source deletion only.
    public var emptiedGroups: [ObjectRef] = []
    public var removedRuleSets: [ObjectRef] = []
    /// The scenario a subscription import created for the source
    /// (`XDialLibrary.ownedScenarioID(forSourceID:)`).
    public var removedScenarios: [ObjectRef] = []

    // What survives but references something that disappears.
    public var affectedScenarios: [ScenarioChange] = []
    /// Lines whose front proxy (`detour`) points at a removed target. A forced delete clears the detour.
    public var affectedLines: [ObjectRef] = []
    /// Rule sets downloaded through a removed target. A forced delete clears the download detour.
    public var affectedRuleSets: [ObjectRef] = []
    public var prunedGroups: [GroupChange] = []
    /// Line deletion only: groups still reachable from a scenario that would be left without any
    /// usable member. They block the delete and cannot be forced.
    public var unusableGroups: [ObjectRef] = []

    /// Whether this kind of object has a forced variant (`deleteSource(forceCascade:)`,
    /// `deleteRuleSet(removeReferencingRules:)`). Lines and groups have none.
    public var supportsForce: Bool = false
    /// Line deletion: how the line comes back (`XDialLineRefresh.deletionNote`), `nil` for none.
    public var restoreNote: String?
    /// Scenario deletion: the scenario's own rules, which go with it.
    public var removedRuleCount = 0
    /// A removed scenario is the one the connection runs (`AppStore`'s previews set it): the
    /// connection keeps it until "立即应用".
    public var removesRunningScenario = false

    public init(kind: XDialObjectKind, objectID: String, objectName: String, exists: Bool) {
        self.kind = kind
        self.objectID = objectID
        self.objectName = objectName
        self.exists = exists
    }

    /// A plain (non-forced) delete would be rejected: something survives that still uses the object
    /// (`holderNames`), or a line delete leaves a group a scenario reaches without a usable member.
    public var isBlocked: Bool {
        exists && (!holderNames.isEmpty || !unusableGroups.isEmpty)
    }

    /// The delete is rejected unless the caller forces it, and forcing is possible.
    public var requiresForce: Bool {
        isBlocked && supportsForce && unusableGroups.isEmpty
    }

    /// Nothing else is removed or rewritten: only the object itself goes away.
    public var isIsolated: Bool {
        removedLines.count + removedGroups.count + removedRuleSets.count + removedScenarios.count <= 1
            && affectedScenarios.isEmpty
            && affectedLines.isEmpty
            && affectedRuleSets.isEmpty
            && prunedGroups.isEmpty
            && unusableGroups.isEmpty
    }

    /// The message a plain delete fails with, `nil` when it would succeed: "「低延迟」还被「日常分流」的
    /// 规则用着，先在场景里换掉它".
    public var blockedMessage: String? {
        blockedReason.map { "「\(objectName)」" + $0 }
    }

    /// `blockedMessage` without the object's name, for under a title that has it ("不能删除「X」").
    public var blockedReason: String? {
        guard isBlocked else {
            return nil
        }
        let holders = holderNames
        if holders.isEmpty {
            return "删除后，\(Self.quoted(unusableGroups))就没有可用成员了"
        }
        let names = holders.map(\.name).joined(separator: "、")
        return "还被\(names)用着，" + (holders.allSatisfy(\.isScenario) ? "先在场景里换掉它" : "先换掉它")
    }

    /// "删除线路「德国 01」？"; "不能删除「德国 01」" when a plain delete is rejected and cannot be forced
    /// (`confirmationMessage` then says why).
    public var confirmationTitle: String {
        isBlocked && !requiresForce ? "不能删除「\(objectName)」" : "删除\(kind.displayName)「\(objectName)」？"
    }

    /// The body of the delete confirmation, `nil` when the delete does nothing the user would not
    /// expect (then the dialog has only its title). Says what a forced delete rewrites, what goes
    /// with the object (`summaryLines`), how a line comes back (`restoreNote`), the rules a
    /// scenario takes along, and that the connection keeps a running scenario until "立即应用".
    public var confirmationMessage: String? {
        guard exists else {
            return nil
        }
        if isBlocked && !requiresForce {
            return blockedReason
        }
        var paragraphs: [String] = []
        var list = summaryLines.map { "• \($0)" }
        if requiresForce {
            list.insert("还被\(holderNames.map(\.name).joined(separator: "、"))用着，继续会把这些引用一起改掉：", at: 0)
        }
        if !list.isEmpty {
            paragraphs.append(list.joined(separator: "\n"))
        }
        if let restoreNote {
            paragraphs.append(restoreNote)
        }
        if removedRuleCount > 0 {
            paragraphs.append("它的 \(removedRuleCount) 条规则会一起删除")
        }
        if removesRunningScenario {
            let running = kind == .scenario ? "它" : removedScenarios.first.map { "场景「\($0.name)」" } ?? "它"
            paragraphs.append("连接会继续用\(running)，直到点「立即应用」")
        }
        return paragraphs.isEmpty ? nil : paragraphs.joined(separator: "\n")
    }

    /// What a (forced) delete takes along or rewrites, one item each: "会一并删除 3 条线路和 2 个线路组",
    /// "「流媒体」「低延迟」各少 1 个成员".
    public var summaryLines: [String] {
        guard exists else {
            return []
        }
        var lines: [String] = []
        var removed: [String] = []
        let ownLineCount = removedLines.filter { !(kind == .line && $0.id == objectID) }.count
        let ownGroupCount = removedGroups.filter { !(kind == .group && $0.id == objectID) }.count
        let ownRuleSetCount = removedRuleSets.filter { !(kind == .ruleSet && $0.id == objectID) }.count
        let ownScenarioCount = removedScenarios.filter { !(kind == .scenario && $0.id == objectID) }.count
        if ownLineCount > 0 { removed.append("\(ownLineCount) 条线路") }
        if ownGroupCount > 0 { removed.append("\(ownGroupCount) 个线路组") }
        if ownRuleSetCount > 0 { removed.append("\(ownRuleSetCount) 个规则集") }
        if ownScenarioCount > 0 { removed.append("\(ownScenarioCount) 个场景") }
        if !removed.isEmpty {
            lines.append("会一并删除 " + Self.listed(removed))
        }
        if !emptiedGroups.isEmpty {
            lines.append("\(Self.quoted(emptiedGroups))没有可用成员了，会一并删除")
        }
        for scenario in affectedScenarios {
            var parts: [String] = []
            if scenario.resetsFinalLineToDirect { parts.append("兜底出口改为直连") }
            if scenario.removedRuleCount > 0 { parts.append("删掉 \(scenario.removedRuleCount) 条规则") }
            lines.append("「\(scenario.name)」" + parts.joined(separator: "，"))
        }
        if !affectedLines.isEmpty {
            lines.append("\(Self.quoted(affectedLines))不再使用前置代理")
        }
        if !affectedRuleSets.isEmpty {
            lines.append("\(Self.quoted(affectedRuleSets))不再经由它下载")
        }
        // Groups that only lose members, those losing as many together: "「流媒体」「低延迟」各少 1 个成员".
        let plain = prunedGroups.filter { !$0.selectionChanges && !$0.removedMemberIDs.isEmpty }
        for count in Set(plain.map(\.removedMemberIDs.count)).sorted() {
            let names = plain.filter { $0.removedMemberIDs.count == count }
            lines.append(Self.quoted(names.map { ObjectRef(id: $0.id, name: $0.name) })
                + (names.count > 1 ? "各" : "") + "少 \(count) 个成员")
        }
        for group in prunedGroups where group.selectionChanges {
            let lost = group.removedMemberIDs.isEmpty ? "" : "少 \(group.removedMemberIDs.count) 个成员，"
            let selection = group.newSelected == nil ? "不再有选中的成员" : "改选第一个可用成员"
            lines.append("「\(group.name)」" + lost + selection)
        }
        if !unusableGroups.isEmpty {
            lines.append("\(Self.quoted(unusableGroups))没有可用成员了")
        }
        return lines
    }

    /// Who still uses the object, for "还被…用着", and what makes a plain delete fail: a scenario as
    /// "「日常分流」的规则" / "「日常分流」的兜底出口" ("「日常分流」" for both), groups of the user's own a
    /// source delete leaves empty, groups that hold a deleted group (a group losing a line or a source's
    /// node does not block), lines that use it as front proxy, rule sets downloaded through it.
    private var holderNames: [(name: String, isScenario: Bool)] {
        var holders: [(name: String, isScenario: Bool)] = emptiedGroups.map { ("「\($0.name)」", false) }
        for scenario in affectedScenarios {
            switch (scenario.resetsFinalLineToDirect, scenario.removedRuleCount > 0) {
            case (true, true): holders.append(("「\(scenario.name)」", true))
            case (true, false): holders.append(("「\(scenario.name)」的兜底出口", true))
            default: holders.append(("「\(scenario.name)」的规则", true))
            }
        }
        if kind == .group {
            holders += prunedGroups.filter { !$0.removedMemberIDs.isEmpty }.map { ("「\($0.name)」", false) }
        }
        holders += affectedLines.map { ("「\($0.name)」", false) }
        holders += affectedRuleSets.map { ("「\($0.name)」", false) }
        return holders
    }

    /// "「流媒体」「低延迟」".
    private static func quoted(_ refs: [ObjectRef]) -> String {
        refs.map { "「\($0.name)」" }.joined()
    }

    /// "3 条线路、2 个线路组和 1 个场景": 「、」 between items, 「和」 before the last. A number or a Latin
    /// word after 「和」 gets the same space as anywhere else between Chinese and digits.
    static func listed(_ items: [String]) -> String {
        guard let last = items.last else { return "" }
        guard items.count > 1 else { return last }
        let spacer = last.first.map { $0.isASCII && ($0.isNumber || $0.isLetter) } == true ? " " : ""
        return items.dropLast().joined(separator: "、") + "和" + spacer + last
    }
}

// MARK: - Planner

/// A library seen "as if" a set of lines and groups were already gone.
private struct LibraryRemovalView {
    let library: XDialLibrary
    let removedLineIDs: Set<String>
    let removedGroupIDs: Set<String>
    let lineByID: [String: XDialLine]
    let groupByID: [String: XDialLineGroup]

    init(library: XDialLibrary, removedLineIDs: Set<String>, removedGroupIDs: Set<String>) {
        self.library = library
        self.removedLineIDs = removedLineIDs
        self.removedGroupIDs = removedGroupIDs
        self.lineByID = Dictionary(
            library.lines.filter { !removedLineIDs.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        self.groupByID = Dictionary(
            library.groups.filter { !removedGroupIDs.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func isRemovedTarget(_ id: String) -> Bool {
        removedLineIDs.contains(id) || removedGroupIDs.contains(id)
    }

    func effectiveMembers(of group: XDialLineGroup) -> [String] {
        library.effectiveGroupMembers(group).filter { !isRemovedTarget($0) }
    }

    /// Mirrors `groupHasEnabledMember` in `core/model/validate.go`: a group is usable when it can
    /// reach direct or an enabled line, possibly through nested groups.
    func hasUsableMember(_ groupID: String) -> Bool {
        var visiting: Set<String> = []
        return hasUsableMember(groupID, visiting: &visiting)
    }

    private func hasUsableMember(_ groupID: String, visiting: inout Set<String>) -> Bool {
        guard let group = groupByID[groupID], visiting.insert(groupID).inserted else {
            return false
        }
        defer { visiting.remove(groupID) }
        for member in effectiveMembers(of: group) {
            if member == XDialConstants.lineDirect {
                return true
            }
            if let line = lineByID[member] {
                if line.isEnabled {
                    return true
                }
                continue
            }
            if groupByID[member] != nil, hasUsableMember(member, visiting: &visiting) {
                return true
            }
        }
        return false
    }

    /// Whether a single member would be accepted as a selector's `selected` value.
    func isUsableMember(_ member: String) -> Bool {
        if member == XDialConstants.lineDirect {
            return true
        }
        if let line = lineByID[member] {
            return line.isEnabled
        }
        return groupByID[member] != nil
    }

    /// Groups reachable from any surviving scenario (enabled rules, remote rule-set download detours,
    /// fallback exit, nested members, line detours), mirroring the validator's `visitForGroups`.
    func scenarioReachableGroupIDs(excludingScenarioIDs: Set<String> = []) -> Set<String> {
        let ruleSetByID = Dictionary(
            library.ruleSets.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var visited: Set<String> = []
        var reachable: Set<String> = []

        func visit(_ targetID: String) {
            guard !targetID.isEmpty,
                  targetID != XDialConstants.lineDirect,
                  targetID != XDialConstants.lineBlock,
                  visited.insert(targetID).inserted else {
                return
            }
            if let line = lineByID[targetID] {
                guard line.isEnabled else { return }
                if let detour = line.detourTargetID {
                    visit(detour)
                }
                return
            }
            if let group = groupByID[targetID] {
                reachable.insert(group.id)
                for member in effectiveMembers(of: group) {
                    if let line = lineByID[member], !line.isEnabled {
                        continue
                    }
                    visit(member)
                }
            }
        }

        for scenario in library.scenarios where !excludingScenarioIDs.contains(scenario.id) {
            for rule in scenario.rules where rule.isEnabled {
                visit(rule.lineID)
                if let ruleSet = ruleSetByID[rule.ruleSetID],
                   ruleSet.kind == XDialConstants.ruleSetRemote,
                   let detour = ruleSet.downloadDetour,
                   !detour.isEmpty {
                    visit(detour)
                }
            }
            visit(scenario.finalLineID.isEmpty ? XDialConstants.lineDirect : scenario.finalLineID)
        }
        return reachable
    }
}

struct SourceDeletionPlan {
    var impact: DeletionImpact
    var removedLines: [XDialLine]
    var removedLineIDs: Set<String>
    var removedGroupIDs: Set<String>
    var removedRuleSetIDs: Set<String>
    var ownedScenarioID: String

    var removedTargetIDs: Set<String> { removedLineIDs.union(removedGroupIDs) }
}

public extension XDialLibrary {
    // MARK: What a subscription import generates for a source
    //
    // Mirrors of `core/subscription/parser.go` / `merge.go`. The importer does not record which
    // groups and which scenario it generated for a source: they are recognized by their IDs, so the
    // derivation here has to stay byte-for-byte the same as the Go one.

    /// `sanitizeSlug`: lower case, every run of characters outside `a-z0-9` becomes one `-`, no
    /// `-` at either end, cut to `maxLength` (0 = unlimited) and trimmed of a trailing `-` again.
    static func subscriptionSlug(_ text: String, maxLength: Int = 0) -> String {
        var slug = ""
        var pendingSeparator = false
        for original in text.unicodeScalars {
            // Go lowercases scalar by scalar (simple case mapping): "İ" becomes "i", not "i" + dot.
            let scalar = original.properties.lowercaseMapping.unicodeScalars.first ?? original
            let isSlugCharacter = (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
            if isSlugCharacter {
                if pendingSeparator, !slug.isEmpty {
                    slug.append("-")
                }
                pendingSeparator = false
                slug.unicodeScalars.append(scalar)
            } else {
                pendingSeparator = true
            }
        }
        if maxLength > 0, slug.count > maxLength {
            slug = String(slug.prefix(maxLength))
            while slug.hasSuffix("-") {
                slug.removeLast()
            }
        }
        return slug
    }

    /// `sourceIDSlug`: the source part every generated line, group and rule-set ID starts with.
    static func sourceIDSlug(_ sourceID: String) -> String {
        let slug = subscriptionSlug(sourceID, maxLength: 20)
        return slug.isEmpty ? "sub" : slug
    }

    /// `ownedGroupIDPrefix`: the prefix of every group ID the importer generates for a source
    /// (`<slug of the source ID, 20 characters>-grp-`).
    static func ownedGroupIDPrefix(forSourceID sourceID: String) -> String {
        sourceIDSlug(sourceID) + "-grp-"
    }

    /// `shortHash`: the first `length` hex digits of the SHA-256 of the UTF-8 bytes of `text`.
    static func subscriptionShortHash(_ text: String, length: Int) -> String {
        let hex = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        return length > 0 && length < hex.count ? String(hex.prefix(length)) : hex
    }

    /// `groupIDBase`: the ID the importer gives a group called `name` of the source, before a
    /// collision suffix: `<source slug>-grp-<name slug, 32>-<sha256(sourceID + "\0group\0" + name), 6>`
    /// (without the name part when the name has no slug characters), cut to 120 characters.
    static func generatedGroupIDBase(sourceID: String, name: String) -> String {
        let nameSlug = subscriptionSlug(name, maxLength: 32)
        let hash = subscriptionShortHash(sourceID + "\u{0}group\u{0}" + name, length: 6)
        let base = nameSlug.isEmpty
            ? "\(sourceIDSlug(sourceID))-grp-\(hash)"
            : "\(sourceIDSlug(sourceID))-grp-\(nameSlug)-\(hash)"
        // `capGeneratedID` (all of it is ASCII, so characters are bytes).
        guard base.count > 120 else {
            return base
        }
        var capped = String(base.prefix(120))
        while capped.hasSuffix("-") {
            capped.removeLast()
        }
        return capped
    }

    /// `isGeneratedIDFrom`: `id` is `base` itself or `base` with a collision suffix `-<digits>`.
    static func isGeneratedID(_ id: String, from base: String) -> Bool {
        if id == base {
            return true
        }
        guard id.hasPrefix(base + "-") else {
            return false
        }
        let rest = id.unicodeScalars.dropFirst(base.unicodeScalars.count + 1)
        return !rest.isEmpty && rest.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
    }

    /// `isGeneratedGroupOf`: `group` carries exactly the ID the importer gives a group with its name
    /// for the source: a proxy group of the subscription or the default auto-test group (hashed on
    /// their own name), or the default selector, which is named like the source and hashed on that
    /// name plus " 节点选择". A group the user renamed no longer verifies.
    static func isGeneratedGroup(_ group: XDialLineGroup, ofSourceID sourceID: String) -> Bool {
        let name = goTrimSpace(group.name)
        return isGeneratedID(group.id, from: generatedGroupIDBase(sourceID: sourceID, name: name))
            || isGeneratedID(group.id, from: generatedGroupIDBase(sourceID: sourceID, name: name + " 节点选择"))
    }

    /// `strings.TrimSpace`: trims Unicode White_Space at both ends (what Go's `unicode.IsSpace` is).
    private static func goTrimSpace(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let last = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else {
            return ""
        }
        return String(scalars[first...last])
    }

    /// `generatedGroupOwner`: the source of this library a parse of which generates exactly the ID of
    /// `group`, or `nil` when none verifies (a renamed group, or one that was never generated).
    func generatedGroupOwner(_ group: XDialLineGroup) -> String? {
        sources.first { source in
            group.id.hasPrefix(Self.ownedGroupIDPrefix(forSourceID: source.id))
                && Self.isGeneratedGroup(group, ofSourceID: source.id)
        }?.id
    }

    /// `generatedScenarioID`: the ID of the scenario the importer generates for a source. A source
    /// ID whose slug fits into 32 characters gives `<slug>-scenario`; a longer one is cut to 32
    /// characters and carries a short hash of the full source ID (`<slug32>-<hash6>-scenario`).
    ///
    /// Prefer the `scenario_id` the bridge returns from an import; this derivation is for the places
    /// that have no import result at hand (deleting a source).
    static func ownedScenarioID(forSourceID sourceID: String) -> String {
        guard subscriptionSlug(sourceID).count > ownedScenarioSlugLength else {
            return legacyOwnedScenarioID(forSourceID: sourceID)
        }
        let digest = SHA256.hash(data: Data(sourceID.utf8))
        let hash = digest.map { String(format: "%02x", $0) }.joined().prefix(6)
        return "\(subscriptionSlug(sourceID, maxLength: ownedScenarioSlugLength))-\(hash)-scenario"
    }

    /// `legacyGeneratedScenarioID`: what every source got before long source IDs carried a hash.
    private static func legacyOwnedScenarioID(forSourceID sourceID: String) -> String {
        let slug = subscriptionSlug(sourceID, maxLength: ownedScenarioSlugLength)
        return (slug.isEmpty ? "sub" : slug) + "-scenario"
    }

    private static let ownedScenarioSlugLength = 32

    /// The scenario the importer generated for this source, when the library still has it: the one
    /// with the current ID, else the one with the legacy ID (builds before the hash was added). The
    /// legacy ID of a long source ID is only its first 32 characters, so it is not attributed to
    /// this source while another source would claim the same ID.
    func ownedScenario(forSourceID sourceID: String) -> XDialScenario? {
        let currentID = Self.ownedScenarioID(forSourceID: sourceID)
        if let scenario = scenarios.first(where: { $0.id == currentID }) {
            return scenario
        }
        let legacyID = Self.legacyOwnedScenarioID(forSourceID: sourceID)
        guard legacyID != currentID, let scenario = scenarios.first(where: { $0.id == legacyID }) else {
            return nil
        }
        let isAmbiguous = sources.contains { other in
            other.id != sourceID
                && (Self.ownedScenarioID(forSourceID: other.id) == legacyID
                    || Self.legacyOwnedScenarioID(forSourceID: other.id) == legacyID)
        }
        return isAmbiguous ? nil : scenario
    }

    /// Whether the importer generated `group` for the source. Same decision as `sourceGroupIDs` in
    /// `core/subscription/merge.go`, rule for rule:
    ///
    /// 1. `follow_source_id == sourceID` (the default group of a lines-only import): owned.
    /// 2. It follows another source, or its ID does not start with
    ///    `ownedGroupIDPrefix(forSourceID:)`, or its ID is exactly what ANOTHER source of the library
    ///    generates for its name (`generatedGroupOwner`; the prefix carries only the first 20 slug
    ///    characters of the source ID, so two sources may share it): not owned.
    /// 3. Its ID is exactly what this source generates for its name (`isGeneratedGroup`: the name,
    ///    or the name plus " 节点选择" for the default selector, hashed with the full source ID):
    ///    owned, whatever it holds.
    /// 4. No source verifies (the user renamed the group): owned when it holds a line of this
    ///    source, or holds no line of anyone else (only `direct` / `block`, other groups, IDs that no
    ///    longer exist).
    func isGroupOwned(_ group: XDialLineGroup, bySourceID sourceID: String) -> Bool {
        ownedGroupIDs(forSourceID: sourceID).contains(group.id)
    }

    /// The groups the importer generated for the source (see `isGroupOwned(_:bySourceID:)`), in
    /// library order.
    func groupsOwned(bySourceID sourceID: String) -> [XDialLineGroup] {
        let owned = ownedGroupIDs(forSourceID: sourceID)
        return groups.filter { owned.contains($0.id) }
    }

    private func ownedGroupIDs(forSourceID sourceID: String) -> Set<String> {
        // Not a source ID anything can carry (Go would take every unfollowed group for it).
        guard !sourceID.isEmpty else {
            return []
        }
        let prefix = Self.ownedGroupIDPrefix(forSourceID: sourceID)
        let sourceLineIDs = Set(lines.lazy.filter { $0.sourceID == sourceID }.map(\.id))
        let allLineIDs = Set(lines.map(\.id))
        var owned: Set<String> = []
        for group in groups {
            let followed = group.followSourceID ?? ""
            if followed == sourceID {
                owned.insert(group.id)
                continue
            }
            guard followed.isEmpty, group.id.hasPrefix(prefix) else {
                continue
            }
            if let owner = generatedGroupOwner(group) {
                // Proven by the hash: this source's, or another one's with the same prefix.
                if owner == sourceID {
                    owned.insert(group.id)
                }
                continue
            }
            var hasOwnLine = false
            var hasForeignLine = false
            for member in group.members ?? [] {
                if sourceLineIDs.contains(member) {
                    hasOwnLine = true
                } else if allLineIDs.contains(member) {
                    hasForeignLine = true
                }
            }
            if hasOwnLine || !hasForeignLine {
                owned.insert(group.id)
            }
        }
        return owned
    }

    // MARK: Source

    func sourceDeletionImpact(sourceID: String) -> DeletionImpact {
        sourceDeletionPlan(sourceID: sourceID).impact
    }

    // MARK: Line

    func lineDeletionImpact(lineID: String) -> DeletionImpact {
        guard let line = lines.first(where: { $0.id == lineID }) else {
            return DeletionImpact(kind: .line, objectID: lineID, objectName: lineID, exists: false)
        }
        var impact = DeletionImpact(kind: .line, objectID: lineID, objectName: line.name, exists: true)
        impact.supportsForce = false
        impact.removedLines = [.init(id: line.id, name: line.name)]
        impact.restoreNote = XDialLineRefresh.deletionNote(for: line, in: self)

        for scenario in scenarios {
            let resetsFinal = scenario.finalLineID == lineID
            let matchingRules = scenario.rules.filter { $0.lineID == lineID }
            if resetsFinal || !matchingRules.isEmpty {
                impact.affectedScenarios.append(.init(
                    id: scenario.id,
                    name: scenario.name,
                    resetsFinalLineToDirect: resetsFinal,
                    removedRuleCount: matchingRules.count
                ))
            }
        }
        for ruleSet in ruleSets where ruleSet.downloadDetour == lineID {
            impact.affectedRuleSets.append(.init(id: ruleSet.id, name: ruleSet.name))
        }
        for other in lines where other.id != lineID && other.detourTargetID == lineID {
            impact.affectedLines.append(.init(id: other.id, name: other.name))
        }

        let before = LibraryRemovalView(library: self, removedLineIDs: [], removedGroupIDs: [])
        let after = LibraryRemovalView(library: self, removedLineIDs: [lineID], removedGroupIDs: [])
        impact.prunedGroups = prunedGroupChanges(view: after)

        let reachable = after.scenarioReachableGroupIDs()
        for group in groups where reachable.contains(group.id) {
            if before.hasUsableMember(group.id), !after.hasUsableMember(group.id) {
                impact.unusableGroups.append(.init(id: group.id, name: group.name))
            }
        }
        return impact
    }

    // MARK: Group

    func groupDeletionImpact(groupID: String) -> DeletionImpact {
        guard let group = groups.first(where: { $0.id == groupID }) else {
            return DeletionImpact(kind: .group, objectID: groupID, objectName: groupID, exists: false)
        }
        var impact = DeletionImpact(kind: .group, objectID: groupID, objectName: group.name, exists: true)
        impact.supportsForce = false
        impact.removedGroups = [.init(id: group.id, name: group.name)]

        for scenario in scenarios {
            let resetsFinal = scenario.finalLineID == groupID
            let ruleCount = scenario.rules.filter { $0.lineID == groupID }.count
            if resetsFinal || ruleCount > 0 {
                impact.affectedScenarios.append(.init(
                    id: scenario.id,
                    name: scenario.name,
                    resetsFinalLineToDirect: resetsFinal,
                    removedRuleCount: ruleCount
                ))
            }
        }
        for line in lines where line.detourTargetID == groupID {
            impact.affectedLines.append(.init(id: line.id, name: line.name))
        }
        for ruleSet in ruleSets where ruleSet.downloadDetour == groupID {
            impact.affectedRuleSets.append(.init(id: ruleSet.id, name: ruleSet.name))
        }
        let after = LibraryRemovalView(library: self, removedLineIDs: [], removedGroupIDs: [groupID])
        impact.prunedGroups = prunedGroupChanges(view: after)
        return impact
    }

    // MARK: Scenario

    /// Nothing references a scenario: deleting it takes only its own rules along.
    func scenarioDeletionImpact(scenarioID: String) -> DeletionImpact {
        guard let scenario = scenarios.first(where: { $0.id == scenarioID }) else {
            return DeletionImpact(kind: .scenario, objectID: scenarioID, objectName: scenarioID, exists: false)
        }
        var impact = DeletionImpact(kind: .scenario, objectID: scenarioID, objectName: scenario.name, exists: true)
        impact.removedScenarios = [.init(id: scenario.id, name: scenario.name)]
        impact.removedRuleCount = scenario.rules.count
        return impact
    }

    // MARK: Rule Set

    func ruleSetDeletionImpact(ruleSetID: String) -> DeletionImpact {
        guard let ruleSet = ruleSets.first(where: { $0.id == ruleSetID }) else {
            return DeletionImpact(kind: .ruleSet, objectID: ruleSetID, objectName: ruleSetID, exists: false)
        }
        var impact = DeletionImpact(kind: .ruleSet, objectID: ruleSetID, objectName: ruleSet.name, exists: true)
        impact.supportsForce = true
        impact.removedRuleSets = [.init(id: ruleSet.id, name: ruleSet.name)]
        for scenario in scenarios {
            let ruleCount = scenario.rules.filter { $0.ruleSetID == ruleSetID }.count
            if ruleCount > 0 {
                impact.affectedScenarios.append(.init(
                    id: scenario.id,
                    name: scenario.name,
                    resetsFinalLineToDirect: false,
                    removedRuleCount: ruleCount
                ))
            }
        }
        return impact
    }
}

extension XDialLibrary {
    /// Explicit members a surviving group loses, and where its selection falls back to.
    fileprivate func prunedGroupChanges(view: LibraryRemovalView) -> [DeletionImpact.GroupChange] {
        var changes: [DeletionImpact.GroupChange] = []
        for group in groups where !view.removedGroupIDs.contains(group.id) {
            let removedMembers = (group.members ?? []).filter { view.isRemovedTarget($0) }
            let selectionRemoved = group.selected.map { view.isRemovedTarget($0) } ?? false
            guard !removedMembers.isEmpty || selectionRemoved else {
                continue
            }
            let fallback = selectionRemoved
                ? view.effectiveMembers(of: group).first(where: { view.isUsableMember($0) })
                : group.selected
            changes.append(.init(
                id: group.id,
                name: group.name,
                removedMemberIDs: removedMembers,
                selectionChanges: selectionRemoved,
                newSelected: fallback
            ))
        }
        return changes
    }

    func sourceDeletionPlan(sourceID: String) -> SourceDeletionPlan {
        // The scenario the importer generated for the source, under whichever ID it was given.
        let ownedScenarioID = ownedScenario(forSourceID: sourceID)?.id ?? Self.ownedScenarioID(forSourceID: sourceID)
        guard let source = sources.first(where: { $0.id == sourceID }) else {
            return SourceDeletionPlan(
                impact: DeletionImpact(kind: .source, objectID: sourceID, objectName: sourceID, exists: false),
                removedLines: [],
                removedLineIDs: [],
                removedGroupIDs: [],
                removedRuleSetIDs: [],
                ownedScenarioID: ownedScenarioID
            )
        }

        let ownedLines = lines.filter { $0.sourceID == sourceID }
        let ownedLineIDs = Set(ownedLines.map(\.id))
        // The groups the import generated for the source go with it, whatever they still hold (a
        // static Clash group keeps `direct` after its nodes are gone and would be left as an orphan).
        let ownedGroups = groupsOwned(bySourceID: sourceID)
        let ownedRuleSets = ruleSets.filter { $0.sourceID == sourceID }
        let ownedRuleSetIDs = Set(ownedRuleSets.map(\.id))

        // Removing the source's groups can leave a group of the user's own without any usable member
        // (it only nested the source's groups, or only held its lines); removing that one can in turn
        // empty the next. Iterate to a fixed point.
        var removedGroupIDs = Set(ownedGroups.map(\.id))
        var emptiedGroupIDs: [String] = []
        var changed = true
        while changed {
            changed = false
            let view = LibraryRemovalView(
                library: self,
                removedLineIDs: ownedLineIDs,
                removedGroupIDs: removedGroupIDs
            )
            for group in groups where !removedGroupIDs.contains(group.id) {
                let lostMember = (group.members ?? []).contains { view.isRemovedTarget($0) }
                guard lostMember, !view.hasUsableMember(group.id) else {
                    continue
                }
                removedGroupIDs.insert(group.id)
                emptiedGroupIDs.append(group.id)
                changed = true
                break
            }
        }

        let view = LibraryRemovalView(
            library: self,
            removedLineIDs: ownedLineIDs,
            removedGroupIDs: removedGroupIDs
        )
        let removedTargets = ownedLineIDs.union(removedGroupIDs)

        var impact = DeletionImpact(kind: .source, objectID: sourceID, objectName: source.name, exists: true)
        impact.supportsForce = true
        impact.removedLines = ownedLines.map { .init(id: $0.id, name: $0.name) }
        impact.removedGroups = groups
            .filter { removedGroupIDs.contains($0.id) }
            .map { .init(id: $0.id, name: $0.name) }
        let emptiedSet = Set(emptiedGroupIDs)
        impact.emptiedGroups = groups
            .filter { emptiedSet.contains($0.id) }
            .map { .init(id: $0.id, name: $0.name) }
        // Removing a group of the user's own is never done behind their back: it needs a forced delete
        // (`emptiedGroups` block a plain one).
        impact.removedRuleSets = ownedRuleSets.map { .init(id: $0.id, name: $0.name) }
        impact.removedScenarios = scenarios
            .filter { $0.id == ownedScenarioID }
            .map { .init(id: $0.id, name: $0.name) }

        for scenario in scenarios where scenario.id != ownedScenarioID {
            let resetsFinal = removedTargets.contains(scenario.finalLineID)
            let ruleCount = scenario.rules.filter { rule in
                removedTargets.contains(rule.lineID) || ownedRuleSetIDs.contains(rule.ruleSetID)
            }.count
            if resetsFinal || ruleCount > 0 {
                impact.affectedScenarios.append(.init(
                    id: scenario.id,
                    name: scenario.name,
                    resetsFinalLineToDirect: resetsFinal,
                    removedRuleCount: ruleCount
                ))
            }
        }
        for ruleSet in ruleSets where ruleSet.sourceID != sourceID {
            if let detour = ruleSet.downloadDetour, removedTargets.contains(detour) {
                impact.affectedRuleSets.append(.init(id: ruleSet.id, name: ruleSet.name))
            }
        }
        for line in lines where line.sourceID != sourceID {
            if let detour = line.detourTargetID, removedTargets.contains(detour) {
                impact.affectedLines.append(.init(id: line.id, name: line.name))
            }
        }
        impact.prunedGroups = prunedGroupChanges(view: view)

        return SourceDeletionPlan(
            impact: impact,
            removedLines: ownedLines,
            removedLineIDs: ownedLineIDs,
            removedGroupIDs: removedGroupIDs,
            removedRuleSetIDs: ownedRuleSetIDs,
            ownedScenarioID: ownedScenarioID
        )
    }

    /// The library after the planned source deletion. Surviving references to removed targets
    /// (scenario exits and rules, line detours, rule-set download detours) are always rewritten, so
    /// the result never holds a dangling reference; a plain delete is only applied when there are none.
    func applying(_ plan: SourceDeletionPlan) -> XDialLibrary {
        guard plan.impact.exists else {
            return self
        }
        let sourceID = plan.impact.objectID
        let removedTargets = plan.removedTargetIDs
        let sourceName = sources.first(where: { $0.id == sourceID })?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let defaultScenario = XDialLibrary.defaultLibrary().scenarios[0]
        var next = self

        next.sources.removeAll { $0.id == sourceID }
        next.lines.removeAll { $0.sourceID == sourceID }
        next.ruleSets.removeAll { $0.sourceID == sourceID }
        next.groups.removeAll { plan.removedGroupIDs.contains($0.id) }
        next.pruneGroupReferences(toRemovedLineIDs: plan.removedLineIDs, removedGroupIDs: plan.removedGroupIDs)
        next.scenarios.removeAll { $0.id == plan.ownedScenarioID }

        for index in next.lines.indices {
            if let detour = next.lines[index].detourTargetID, removedTargets.contains(detour) {
                next.lines[index].extra?.removeValue(forKey: "detour")
                if next.lines[index].extra?.isEmpty == true {
                    next.lines[index].extra = nil
                }
            }
        }
        for index in next.ruleSets.indices {
            if let detour = next.ruleSets[index].downloadDetour, removedTargets.contains(detour) {
                next.ruleSets[index].downloadDetour = nil
            }
        }
        for index in next.scenarios.indices {
            next.scenarios[index].rules.removeAll { rule in
                removedTargets.contains(rule.lineID) || plan.removedRuleSetIDs.contains(rule.ruleSetID)
            }
            if removedTargets.contains(next.scenarios[index].finalLineID) {
                next.scenarios[index].finalLineID = XDialConstants.lineDirect
                // The default scenario a lines-only first import named after this source
                // (`activateImportedSubscription`) is the plain default scenario again: its name back.
                if next.scenarios[index].id == defaultScenario.id,
                   !sourceName.isEmpty,
                   next.scenarios[index].name == sourceName,
                   next.scenarios[index].rules.isEmpty {
                    next.scenarios[index].name = defaultScenario.name
                }
            }
        }

        if next.scenarios.isEmpty {
            next.scenarios = XDialLibrary.defaultLibrary().scenarios
        }
        if next.settings.activeScenarioID == nil
            || !next.scenarios.contains(where: { $0.id == next.settings.activeScenarioID }) {
            next.settings.activeScenarioID = next.scenarios.first?.id
        }
        return next
    }

    /// Drops explicit memberships of removed lines / groups from every remaining group and moves a
    /// `selected` that pointed at a removed member to the first remaining usable member.
    /// Call after the removed lines and groups have already been taken out of `self`.
    mutating func pruneGroupReferences(toRemovedLineIDs removedLineIDs: Set<String>, removedGroupIDs: Set<String>) {
        let removedTargets = removedLineIDs.union(removedGroupIDs)
        guard !removedTargets.isEmpty else {
            return
        }
        for index in groups.indices {
            groups[index].members?.removeAll { removedTargets.contains($0) }
        }
        let view = LibraryRemovalView(library: self, removedLineIDs: [], removedGroupIDs: [])
        for index in groups.indices {
            guard let selected = groups[index].selected, removedTargets.contains(selected) else {
                continue
            }
            groups[index].selected = view.effectiveMembers(of: groups[index])
                .first(where: { view.isUsableMember($0) })
        }
    }
}
