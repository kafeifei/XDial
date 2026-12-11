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
        /// The default exit points at a removed line or group. A forced delete resets it to direct.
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
    /// Groups removed in the cascade: the source's own groups plus `emptiedGroups`.
    public var removedGroups: [ObjectRef] = []
    /// Groups of the user's own that are removed only because the delete leaves them without any
    /// usable member (subset of `removedGroups`). Source deletion only.
    public var emptiedGroups: [ObjectRef] = []
    public var removedRuleSets: [ObjectRef] = []
    /// The scenario a subscription import created for the source (`<sourceID>-scenario`).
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

    /// Human-readable list of the references that make a plain delete fail. Empty = deletable as is.
    public var blockingReferences: [String] = []
    /// Whether this kind of object has a forced variant (`deleteSource(forceCascade:)`,
    /// `deleteRuleSet(removeReferencingRules:)`). Lines and groups have none.
    public var supportsForce: Bool = false

    public init(kind: XDialObjectKind, objectID: String, objectName: String, exists: Bool) {
        self.kind = kind
        self.objectID = objectID
        self.objectName = objectName
        self.exists = exists
    }

    /// A plain (non-forced) delete would be rejected.
    public var isBlocked: Bool {
        exists && (!blockingReferences.isEmpty || !unusableGroups.isEmpty)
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

    /// The message a plain delete fails with, `nil` when it would succeed.
    public var blockedMessage: String? {
        guard isBlocked else {
            return nil
        }
        let joined = blockingReferences.joined(separator: "、")
        switch kind {
        case .source:
            return "无法删除来源：仍被 \(joined) 引用，请先调整对应配置或使用强制删除"
        case .line:
            if !blockingReferences.isEmpty {
                return "无法删除线路：仍被 \(joined) 引用，请先修改对应场景或规则集出口"
            }
            let groupNames = unusableGroups.map { "「\($0.name)」" }.joined(separator: "、")
            return "无法删除线路：移除后线路组\(groupNames)将没有可用的有效成员"
        case .group:
            return "无法删除线路组：仍被 \(joined) 引用，请先修改对应配置"
        case .ruleSet:
            return "无法删除规则集：仍被 \(joined) 引用"
        case .scenario:
            return "无法删除场景：仍被 \(joined) 引用"
        }
    }

    /// One-paragraph description of everything a (forced) delete does, for confirmation dialogs.
    public var summaryLines: [String] {
        guard exists else {
            return []
        }
        var lines: [String] = []
        var removed: [String] = []
        let ownLineCount = removedLines.filter { !(kind == .line && $0.id == objectID) }.count
        let ownGroupCount = removedGroups.filter { !(kind == .group && $0.id == objectID) }.count
        let ownRuleSetCount = removedRuleSets.filter { !(kind == .ruleSet && $0.id == objectID) }.count
        if ownLineCount > 0 { removed.append("\(ownLineCount) 条线路") }
        if ownGroupCount > 0 { removed.append("\(ownGroupCount) 个线路组") }
        if ownRuleSetCount > 0 { removed.append("\(ownRuleSetCount) 个规则集") }
        if !removedScenarios.isEmpty { removed.append("\(removedScenarios.count) 个自带场景") }
        if !removed.isEmpty {
            lines.append("将一并删除 \(removed.joined(separator: "、"))")
        }
        if !emptiedGroups.isEmpty {
            let names = emptiedGroups.map { "「\($0.name)」" }.joined(separator: "、")
            lines.append("线路组\(names)将没有可用成员，会被一并删除")
        }
        for scenario in affectedScenarios {
            var parts: [String] = []
            if scenario.resetsFinalLineToDirect { parts.append("默认出口改为直连") }
            if scenario.removedRuleCount > 0 { parts.append("移除 \(scenario.removedRuleCount) 条规则") }
            lines.append("场景「\(scenario.name)」：\(parts.joined(separator: "，"))")
        }
        if !affectedLines.isEmpty {
            let names = affectedLines.map { "「\($0.name)」" }.joined(separator: "、")
            lines.append("线路\(names)的前置代理将被清除")
        }
        if !affectedRuleSets.isEmpty {
            let names = affectedRuleSets.map { "「\($0.name)」" }.joined(separator: "、")
            lines.append("规则集\(names)的下载出口将被清除")
        }
        for group in prunedGroups {
            var text = "线路组「\(group.name)」移除 \(group.removedMemberIDs.count) 个成员"
            if group.selectionChanges {
                text += group.newSelected == nil ? "，当前选中项被清空" : "，当前选中项改为其余首个可用成员"
            }
            lines.append(text)
        }
        if !unusableGroups.isEmpty {
            let names = unusableGroups.map { "「\($0.name)」" }.joined(separator: "、")
            lines.append("线路组\(names)将没有可用成员")
        }
        return lines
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
    /// default exit, nested members, line detours), mirroring the validator's `visitForGroups`.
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
    /// ID of the scenario a subscription import creates for a source.
    static func ownedScenarioID(forSourceID sourceID: String) -> String {
        "\(sourceID)-scenario"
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

        let ruleSetNames = ruleSetNameMap()
        for scenario in scenarios {
            let resetsFinal = scenario.finalLineID == lineID
            let matchingRules = scenario.rules.filter { $0.lineID == lineID }
            if resetsFinal {
                impact.blockingReferences.append("场景「\(scenario.name)」默认出口")
            }
            for rule in matchingRules {
                let ruleSetName = ruleSetNames[rule.ruleSetID] ?? rule.ruleSetID
                impact.blockingReferences.append("场景「\(scenario.name)」规则（\(ruleSetName)）")
            }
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
            impact.blockingReferences.append("规则集「\(ruleSet.name)」下载经由")
            impact.affectedRuleSets.append(.init(id: ruleSet.id, name: ruleSet.name))
        }
        for other in lines where other.id != lineID && other.detourTargetID == lineID {
            impact.blockingReferences.append("线路「\(other.name)」前置代理")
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
        impact.blockingReferences = referencesToTarget(groupID)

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

    // MARK: Rule Set

    func ruleSetDeletionImpact(ruleSetID: String) -> DeletionImpact {
        guard let ruleSet = ruleSets.first(where: { $0.id == ruleSetID }) else {
            return DeletionImpact(kind: .ruleSet, objectID: ruleSetID, objectName: ruleSetID, exists: false)
        }
        var impact = DeletionImpact(kind: .ruleSet, objectID: ruleSetID, objectName: ruleSet.name, exists: true)
        impact.supportsForce = true
        impact.removedRuleSets = [.init(id: ruleSet.id, name: ruleSet.name)]
        impact.blockingReferences = referencesToRuleSet(ruleSetID)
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
        let ownedScenarioID = Self.ownedScenarioID(forSourceID: sourceID)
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
        let ownedGroups = groups.filter { $0.followSourceID == sourceID }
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
        // Removing a group of the user's own is never done behind their back: it needs a forced delete.
        for group in impact.emptiedGroups {
            impact.blockingReferences.append("线路组「\(group.name)」（删除后将没有可用成员）")
        }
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
                impact.blockingReferences.append("场景「\(scenario.name)」")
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
                impact.blockingReferences.append("规则集「\(ruleSet.name)」")
                impact.affectedRuleSets.append(.init(id: ruleSet.id, name: ruleSet.name))
            }
        }
        for line in lines where line.sourceID != sourceID {
            if let detour = line.detourTargetID, removedTargets.contains(detour) {
                impact.blockingReferences.append("线路「\(line.name)」")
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
