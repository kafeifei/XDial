import SwiftUI
import UniformTypeIdentifiers

struct IOSConfigView: View {
    @Bindable var store: AppStore
    /// Errors raised from the list itself go to the root-level status bar so they stay visible on every tab.
    @Binding var actionError: String?

    @State private var showImportSheet = false
    @State private var showFileImporter = false
    @State private var editingSource: XDialSource?
    @State private var editingLine: LineSheetTarget?
    @State private var editingGroup: GroupSheetTarget?
    @State private var editingRuleSet: RuleSetSheetTarget?
    @State private var showNewScenarioAlert = false
    @State private var newScenarioName = ""

    @State private var lineSearchText = ""
    @State private var lineTypeFilter = ""
    @State private var lineSourceFilter = ""

    @State private var pendingDeletion: IOSPendingDeletion?
    /// Second question, asked when the store refuses a confirmed delete because the library changed meanwhile.
    @State private var followUpDeletion: IOSPendingDeletion?

    enum LineSheetTarget: Identifiable {
        case create
        case edit(XDialLine)

        var id: String {
            switch self {
            case .create: return "create-line"
            case .edit(let line): return line.id
            }
        }
    }

    enum GroupSheetTarget: Identifiable {
        case create
        case edit(XDialLineGroup)

        var id: String {
            switch self {
            case .create: return "create-group"
            case .edit(let group): return group.id
            }
        }
    }

    enum RuleSetSheetTarget: Identifiable {
        case create
        case edit(XDialRuleSet)

        var id: String {
            switch self {
            case .create: return "create-ruleset"
            case .edit(let ruleSet): return ruleSet.id
            }
        }
    }

    private var showsLineFilterBar: Bool {
        store.library.lines.count > 10
    }

    private var visibleLines: [XDialLine] {
        guard showsLineFilterBar else { return store.library.lines }
        let query = lineSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var sourceNamesByID: [String: String] = [:]
        if !query.isEmpty {
            for source in store.library.sources {
                sourceNamesByID[source.id] = source.name
            }
        }
        return store.library.lines.filter { line in
            if !lineTypeFilter.isEmpty && line.type != lineTypeFilter {
                return false
            }
            if !lineSourceFilter.isEmpty && (line.sourceID ?? "") != lineSourceFilter {
                return false
            }
            if query.isEmpty {
                return true
            }
            let sourceName = line.sourceID.flatMap { sourceNamesByID[$0] } ?? ""
            return line.name.localizedCaseInsensitiveContains(query)
                || line.type.localizedCaseInsensitiveContains(query)
                || (line.server?.localizedCaseInsensitiveContains(query) ?? false)
                || sourceName.localizedCaseInsensitiveContains(query)
        }
    }

    private var availableLineTypesInLibrary: [String] {
        var seen = Set<String>()
        return store.library.lines.compactMap { line in
            seen.insert(line.type).inserted ? line.type : nil
        }
    }

    var body: some View {
        NavigationStack {
            List {
                sourcesSection
                scenariosSection
                linesSection
                groupsSection
                ruleSetsSection
            }
            .navigationTitle("配置")
            .sheet(isPresented: $showImportSheet) {
                IOSSubscriptionImportSheet(store: store)
            }
            .sheet(item: $editingSource) { source in
                IOSSourceEditorSheet(store: store, source: source)
            }
            .sheet(item: $editingLine) { target in
                switch target {
                case .create:
                    IOSLineEditorSheet(store: store, existingLine: nil)
                case .edit(let line):
                    IOSLineEditorSheet(store: store, existingLine: line)
                }
            }
            .sheet(item: $editingGroup) { target in
                switch target {
                case .create:
                    IOSGroupEditorSheet(store: store, existingGroup: nil)
                case .edit(let group):
                    IOSGroupEditorSheet(store: store, existingGroup: group)
                }
            }
            .sheet(item: $editingRuleSet) { target in
                switch target {
                case .create:
                    IOSRuleSetEditorSheet(store: store, existingRuleSet: nil)
                case .edit(let ruleSet):
                    IOSRuleSetEditorSheet(store: store, existingRuleSet: ruleSet)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.yaml, .plainText, .json, .data],
                allowsMultipleSelection: false
            ) { result in
                handleImportedFile(result)
            }
            .alert("新建场景", isPresented: $showNewScenarioAlert) {
                TextField("场景名称", text: $newScenarioName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    createScenario()
                }
                .disabled(newScenarioName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .modifier(IOSDeletionAlert(pending: $pendingDeletion) { deletion in
                performDeletion(deletion, isFollowUp: false)
            })
            .modifier(IOSDeletionAlert(pending: $followUpDeletion) { deletion in
                performDeletion(deletion, isFollowUp: true)
            })
        }
    }

    // MARK: - Sections

    private var sourcesSection: some View {
        Section {
            Button {
                showImportSheet = true
            } label: {
                Label("导入订阅（URL 或文本）", systemImage: "square.and.arrow.down")
            }

            Button {
                showFileImporter = true
            } label: {
                Label("从本地文件导入订阅 / 配置", systemImage: "doc.badge.plus")
            }
            .disabled(store.isBusy)

            ForEach(store.library.sources) { source in
                HStack {
                    Button {
                        editingSource = source
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            if let url = source.url, !url.isEmpty {
                                Text(url)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text(sourceKindLabel(source.kind, hasURL: false))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let interval = source.autoUpdateIntervalMinutes, interval > 0 {
                                Text("自动更新：每 \(interval) 分钟（App 打开时检查）")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let updatedText = sourceUpdatedText(source) {
                                Text(updatedText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let failure = store.subscriptionAutoUpdateErrors[source.id] {
                                Text("上次自动更新失败：\(failure)")
                                    .font(.caption2)
                                    .foregroundStyle(XDialTheme.failed)
                                    .lineLimit(3)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if source.url?.isEmpty == false {
                        Button("刷新") {
                            Task {
                                actionError = nil
                                do {
                                    _ = try await store.refreshSubscription(sourceID: source.id)
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isBusy)
                    }
                }
                .modifier(IOSConfirmedDeleteSwipe { requestDeleteSource(source) })
            }
        } header: {
            Text("订阅来源 (\(store.library.sources.count))")
        } footer: {
            if let text = nextAutoUpdateText {
                Text(text)
            }
        }
    }

    /// The store schedules automatic updates itself (only while the app is open); this just shows when the
    /// earliest one is due.
    private var nextAutoUpdateText: String? {
        guard let due = store.nextSubscriptionAutoUpdateDate() else {
            return nil
        }
        if due <= Date() {
            return "有订阅已到自动更新时间，App 打开期间会自动刷新。"
        }
        return "下次自动更新：\(due.formatted(date: .abbreviated, time: .shortened))（只在 App 打开时进行）。"
    }

    private var scenariosSection: some View {
        Section {
            ForEach(store.library.scenarios) { scenario in
                NavigationLink {
                    IOSScenarioEditorView(store: store, scenario: scenario)
                } label: {
                    HStack {
                        Image(systemName: ScenarioIconCatalog.symbolName(for: scenario))
                            .foregroundStyle(XDialTheme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scenario.name)
                            Text("兜底：\(store.library.displayName(forTargetID: scenario.finalLineID)) · \(scenario.rules.count) 条规则")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Button {
                newScenarioName = ""
                showNewScenarioAlert = true
            } label: {
                Label("新建场景", systemImage: "plus")
            }
        } header: {
            Text("场景 (\(store.library.scenarios.count))")
        }
    }

    private var linesSection: some View {
        let linesToShow = visibleLines
        return Section {
            if showsLineFilterBar {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("搜索名称、类型、地址或来源", text: $lineSearchText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !lineSearchText.isEmpty {
                            Button {
                                lineSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    HStack(spacing: 10) {
                        Menu {
                            Button("全部类型") { lineTypeFilter = "" }
                            ForEach(availableLineTypesInLibrary, id: \.self) { lineType in
                                Button(lineType) { lineTypeFilter = lineType }
                            }
                        } label: {
                            Label(lineTypeFilter.isEmpty ? "类型：全部" : "类型：\(lineTypeFilter)", systemImage: "line.3.horizontal.decrease.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)

                        if !store.library.sources.isEmpty {
                            Menu {
                                Button("全部来源") { lineSourceFilter = "" }
                                ForEach(store.library.sources) { source in
                                    Button(source.name) { lineSourceFilter = source.id }
                                }
                            } label: {
                                let sourceName = store.library.sources.first(where: { $0.id == lineSourceFilter })?.name ?? "全部"
                                Label("来源：\(sourceName)", systemImage: "tray.full")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }

                        Spacer()
                        if !lineTypeFilter.isEmpty || !lineSourceFilter.isEmpty {
                            Button("重置") {
                                lineTypeFilter = ""
                                lineSourceFilter = ""
                            }
                            .font(.caption)
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            ForEach(linesToShow) { line in
                Button {
                    editingLine = .edit(line)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(line.name)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                if !line.isEnabled {
                                    Text("已停用")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text("\(line.type)\(line.server.map { " · \($0)\(line.serverPort.map { ":\($0)" } ?? "")" } ?? "")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(IOSConfirmedDeleteSwipe { requestDeleteLine(line) })
            }

            Button {
                editingLine = .create
            } label: {
                Label("新建线路", systemImage: "plus")
            }
        } header: {
            if showsLineFilterBar && linesToShow.count != store.library.lines.count {
                Text("线路 (\(linesToShow.count) / \(store.library.lines.count))")
            } else {
                Text("线路 (\(store.library.lines.count))")
            }
        }
    }

    private var groupsSection: some View {
        Section {
            ForEach(store.library.groups) { group in
                Button {
                    editingGroup = .edit(group)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            let effectiveCount = store.library.effectiveGroupMembers(group).count
                            Text("\(group.mode) · 成员 \(effectiveCount)\(group.followSourceID != nil ? "（自动收录）" : "")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(IOSConfirmedDeleteSwipe { requestDeleteGroup(group) })
            }

            Button {
                editingGroup = .create
            } label: {
                Label("新建线路组", systemImage: "plus")
            }
        } header: {
            Text("线路组 (\(store.library.groups.count))")
        }
    }

    private var ruleSetsSection: some View {
        Section {
            ForEach(store.library.ruleSets) { rs in
                Button {
                    editingRuleSet = .edit(rs)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rs.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(ruleSetSummary(rs))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(IOSConfirmedDeleteSwipe { requestDeleteRuleSet(rs) })
            }

            Button {
                editingRuleSet = .create
            } label: {
                Label("新建规则集", systemImage: "plus")
            }
        } header: {
            Text("规则集 (\(store.library.ruleSets.count))")
        }
    }

    // MARK: - Actions

    private func ruleSetSummary(_ rs: XDialRuleSet) -> String {
        if rs.kind == XDialConstants.ruleSetRemote {
            return rs.url ?? "remote"
        }
        let parts = [
            rs.domains.map { "域名 \($0.count)" },
            rs.domainSuffixes.map { "后缀 \($0.count)" },
            rs.domainKeywords.map { "关键词 \($0.count)" },
            rs.domainRegexes.map { "正则 \($0.count)" },
            rs.ipCIDRs.map { "CIDR \($0.count)" },
            rs.ports.map { "端口 \($0.count)" },
            rs.portRanges.map { "端口段 \($0.count)" }
        ].compactMap { $0 }
        return parts.isEmpty ? "内联规则" : parts.joined(separator: " · ")
    }

    private func createScenario() {
        let clean = newScenarioName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let sc = XDialScenario(
            id: store.suggestedObjectID(basedOn: clean, kind: .scenario),
            name: clean,
            icon: nil,
            finalLineID: XDialConstants.lineDirect
        )
        do {
            try store.createScenario(sc)
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func handleImportedFile(_ result: Result<[URL], Error>) {
        actionError = nil
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task {
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer {
                            if accessed { url.stopAccessingSecurityScopedResource() }
                        }
                        return try Data(contentsOf: url)
                    }.value
                    let fallbackName = url.deletingPathExtension().lastPathComponent
                    let cleanName = fallbackName.isEmpty ? "本地导入" : fallbackName
                    _ = try await store.importSubscriptionAsync(
                        content: data,
                        name: cleanName,
                        activateAfterImport: true
                    )
                } catch {
                    actionError = error.localizedDescription
                }
            }
        case .failure(let error):
            actionError = error.localizedDescription
        }
    }

    // MARK: - Deletion (always confirmed, with the knock-on effects spelled out)

    private func requestDeleteSource(_ source: XDialSource) {
        requestDeletion(
            impact: store.sourceDeletionImpact(sourceID: source.id),
            plainAction: .source(id: source.id, forceCascade: false),
            forcedAction: .source(id: source.id, forceCascade: true),
            into: $pendingDeletion
        )
    }

    private func requestDeleteLine(_ line: XDialLine) {
        requestDeletion(
            impact: store.lineDeletionImpact(lineID: line.id),
            extraNote: line.sourceID != nil ? "这条线路来自订阅，下次刷新订阅时可能会被重新加回来。" : nil,
            plainAction: .line(id: line.id),
            forcedAction: nil,
            into: $pendingDeletion
        )
    }

    private func requestDeleteGroup(_ group: XDialLineGroup) {
        requestDeletion(
            impact: store.groupDeletionImpact(groupID: group.id),
            plainAction: .group(id: group.id),
            forcedAction: nil,
            into: $pendingDeletion
        )
    }

    private func requestDeleteRuleSet(_ ruleSet: XDialRuleSet) {
        requestDeletion(
            impact: store.ruleSetDeletionImpact(ruleSetID: ruleSet.id),
            plainAction: .ruleSet(id: ruleSet.id, removeReferencingRules: false),
            forcedAction: .ruleSet(id: ruleSet.id, removeReferencingRules: true),
            into: $pendingDeletion
        )
    }

    /// Turns the store's own preview of a delete (`DeletionImpact`) into the question to ask: what goes away with
    /// the object, what gets rewritten, and whether the delete is refused or has to be forced. The cascade rules
    /// live in the shared layer only; nothing is recomputed here.
    private func requestDeletion(
        impact: DeletionImpact,
        extraNote: String? = nil,
        plainAction: IOSPendingDeletion.Action,
        forcedAction: IOSPendingDeletion.Action?,
        into slot: Binding<IOSPendingDeletion?>
    ) {
        guard impact.exists else { return }
        let kindName = impact.kind.displayName
        let subject = "\(kindName)「\(impact.objectName)」"
        let needsForce = impact.requiresForce && forcedAction != nil

        if impact.isBlocked, !needsForce {
            slot.wrappedValue = IOSPendingDeletion(
                title: "暂时不能删除\(kindName)",
                message: impact.blockedMessage ?? "\(subject)仍被其它配置引用。",
                confirmLabel: "",
                action: nil
            )
            return
        }

        var paragraphs: [String] = []
        if needsForce {
            let references = impact.blockingReferences.joined(separator: "、")
            paragraphs.append("\(subject)仍被 \(references) 引用，普通删除会被拒绝。强制删除会连这些引用一起改掉：")
        } else {
            paragraphs.append("确定删除\(subject)？")
        }
        if !impact.summaryLines.isEmpty {
            paragraphs.append(impact.summaryLines.map { "· \($0)" }.joined(separator: "\n"))
        }
        if let extraNote {
            paragraphs.append(extraNote)
        }
        paragraphs.append("此操作无法撤销。")

        slot.wrappedValue = IOSPendingDeletion(
            title: needsForce ? "强制删除\(kindName)" : "删除\(kindName)",
            message: paragraphs.joined(separator: "\n\n"),
            confirmLabel: needsForce ? "强制删除" : "删除",
            action: needsForce ? forcedAction : plainAction
        )
    }

    private func performDeletion(_ deletion: IOSPendingDeletion, isFollowUp: Bool) {
        guard let action = deletion.action else { return }
        actionError = nil
        do {
            switch action {
            case .source(let id, let forceCascade):
                try store.deleteSource(id: id, forceCascade: forceCascade)
                if lineSourceFilter == id {
                    lineSourceFilter = ""
                }
            case .line(let id):
                try store.deleteLine(id: id)
            case .group(let id):
                try store.deleteGroup(id: id)
            case .ruleSet(let id, let removeReferencingRules):
                try store.deleteRuleSet(id: id, removeReferencingRules: removeReferencingRules)
            }
        } catch {
            guard !isFollowUp, let impact = AppStoreError.blockedDeletionImpact(from: error) else {
                actionError = error.localizedDescription
                return
            }
            // The library changed between the preview and the confirmation (subscription refresh, another
            // editor) and the store now refuses. Ask again with its up-to-date verdict: the forced variant when
            // there is one, otherwise what still references the object. The store's copy of the message in
            // `lastError` would only repeat the alert in the status bar.
            store.clearError()
            var forcedAction: IOSPendingDeletion.Action?
            if AppStoreError.isDeletionRequiringForce(error) {
                switch action {
                case .source(let id, _):
                    forcedAction = .source(id: id, forceCascade: true)
                case .ruleSet(let id, _):
                    forcedAction = .ruleSet(id: id, removeReferencingRules: true)
                case .line, .group:
                    forcedAction = nil
                }
            }
            requestDeletion(impact: impact, plainAction: action, forcedAction: forcedAction, into: $followUpDeletion)
        }
    }

    private func sourceUpdatedText(_ source: XDialSource) -> String? {
        formattedSourceUpdateTime(source).map { "上次更新：\($0)" }
    }
}

// MARK: - Deletion Confirmation

/// A delete the user asked for, waiting for confirmation. `action == nil` means the delete is refused (the object
/// is still referenced and there is no forced variant) and the alert only explains why.
private struct IOSPendingDeletion: Identifiable {
    enum Action {
        case source(id: String, forceCascade: Bool)
        case line(id: String)
        case group(id: String)
        case ruleSet(id: String, removeReferencingRules: Bool)
    }

    let id = UUID()
    let title: String
    let message: String
    let confirmLabel: String
    let action: Action?
}

/// Swipe-to-delete for rows whose delete is confirmed first. `.onDelete` must not be used for those: the system
/// takes the row out of the list as soon as it is swiped, and when the data still holds it (the confirmation is
/// only being asked) the list's row count no longer matches and UIKit aborts the app. A plain red button has no
/// such built-in removal.
private struct IOSConfirmedDeleteSwipe: ViewModifier {
    let onRequest: () -> Void

    func body(content: Content) -> some View {
        content.swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(action: onRequest) {
                Label("删除", systemImage: "trash")
            }
            .tint(.red)
        }
    }
}

private struct IOSDeletionAlert: ViewModifier {
    @Binding var pending: IOSPendingDeletion?
    let onConfirm: (IOSPendingDeletion) -> Void

    func body(content: Content) -> some View {
        content.alert(
            pending?.title ?? "",
            isPresented: Binding(
                get: { pending != nil },
                set: { isPresented in
                    if !isPresented {
                        pending = nil
                    }
                }
            ),
            presenting: pending
        ) { deletion in
            if deletion.action != nil {
                Button("取消", role: .cancel) {}
                Button(deletion.confirmLabel, role: .destructive) {
                    onConfirm(deletion)
                }
            } else {
                Button("好", role: .cancel) {}
            }
        } message: { deletion in
            Text(deletion.message)
        }
    }
}

// MARK: - Scenario Editor

/// Draft-based editor: every change (name, icon, exits, rule list) stays in `draft` until "保存";
/// leaving with unsaved changes asks before discarding. A failed save keeps the draft and leaves the library untouched.
private struct IOSScenarioEditorView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    private let scenarioID: String
    @State private var draft: XDialScenario
    /// The scenario as currently stored in the library (what "还原" goes back to).
    @State private var baseline: XDialScenario
    @State private var newRuleSetID = ""
    @State private var newTargetID = XDialConstants.lineDirect
    @State private var newRuleInvert = false
    @State private var showDeleteConfirm = false
    @State private var showDiscardConfirm = false
    @State private var showSaveFailure = false
    @State private var isClosing = false
    @State private var errorMessage: String?
    @State private var noticeMessage: String?
    @State private var exitPicker: ExitPickerTarget?
    @FocusState private var isNameFieldFocused: Bool

    /// Which exit the picker sheet is choosing.
    private enum ExitPickerTarget: Identifiable {
        case fallback
        case newRule
        case rule(String)

        var id: String {
            switch self {
            case .fallback: return "fallback"
            case .newRule: return "new-rule"
            case .rule(let ruleID): return "rule:\(ruleID)"
            }
        }
    }

    init(store: AppStore, scenario: XDialScenario) {
        self.store = store
        self.scenarioID = scenario.id
        _draft = State(initialValue: scenario)
        _baseline = State(initialValue: scenario)
    }

    private var isDirty: Bool {
        Self.comparable(draft) != Self.comparable(baseline)
    }

    /// Normalizes representation-only differences (explicit `enabled: true` vs absent, surrounding spaces)
    /// so toggling something off and on again does not count as a change.
    private static func comparable(_ scenario: XDialScenario) -> XDialScenario {
        var normalized = scenario
        normalized.name = scenario.name.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.rules = scenario.rules.map { rule in
            XDialScenarioRule(
                ruleSetID: rule.ruleSetID,
                lineID: rule.lineID,
                enabled: rule.isEnabled ? nil : false,
                invert: rule.invert == true ? true : nil
            )
        }
        return normalized
    }

    var body: some View {
        let catalog = IOSTargetCatalog(library: store.library)
        let ruleSetNames = store.library.ruleSetNameMap()
        return Form {
            statusSection
            basicsSection(catalog: catalog)
            rulesSection(catalog: catalog, ruleSetNames: ruleSetNames)
            addRuleSection(catalog: catalog)

            if store.library.scenarios.count > 1 {
                Section {
                    Button("删除此场景", role: .destructive) {
                        showDeleteConfirm = true
                    }
                }
            }
        }
        .navigationTitle(draft.name.isEmpty ? "编辑场景" : draft.name)
        .navigationBarBackButtonHidden(isDirty)
        .toolbar {
            if isDirty {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        showDiscardConfirm = true
                    }
                }
            }
            ToolbarItemGroup(placement: .confirmationAction) {
                EditButton()
                Button("保存") {
                    save()
                }
                .disabled(!isDirty)
            }
        }
        .onAppear {
            if newRuleSetID.isEmpty {
                newRuleSetID = store.library.ruleSets.first?.id ?? ""
            }
        }
        .onChange(of: store.library.ruleSets) { _, ruleSets in
            if newRuleSetID.isEmpty || !ruleSets.contains(where: { $0.id == newRuleSetID }) {
                newRuleSetID = ruleSets.first?.id ?? ""
            }
        }
        .onChange(of: store.library.scenarios.first(where: { $0.id == scenarioID })) { _, persisted in
            guard let persisted else {
                close()
                return
            }
            // Library changed underneath (subscription refresh, another editor): follow it unless the user has
            // unsaved edits, in which case only the "saved" reference moves.
            if !isDirty {
                draft = persisted
            }
            baseline = persisted
        }
        .sheet(item: $exitPicker) { target in
            IOSExitPickerSheet(
                title: exitPickerTitle(target),
                catalog: IOSTargetCatalog(library: store.library),
                currentID: currentExitID(target),
                purpose: .routeExit
            ) { selected in
                applyExit(selected, to: target)
            }
        }
        .confirmationDialog("放弃未保存的修改？", isPresented: $showDiscardConfirm, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) {
                close()
            }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("这个场景的改动还没有保存，离开后会丢失。")
        }
        .alert("保存失败", isPresented: $showSaveFailure) {
            Button("好", role: .cancel) {}
        } message: {
            Text("\(errorMessage ?? "未知错误")\n\n配置库没有被改动，你的修改仍保留在本页。")
        }
        .alert("删除场景", isPresented: $showDeleteConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                deleteScenario()
            }
        } message: {
            Text(deleteConfirmMessage)
        }
    }

    private var deleteConfirmMessage: String {
        var message = "确定要删除场景「\(baseline.name)」吗？"
        if store.activeScenarioID == scenarioID {
            message += "它是当前选中的场景，删除后会改选列表里的第一个场景"
            message += store.connectionPhase.isConnected ? "；正在运行的连接要点底部「立即应用」才会切换。" : "。"
        }
        message += "此操作无法撤销。"
        return message
    }

    // MARK: Sections

    @ViewBuilder
    private var statusSection: some View {
        if isDirty || errorMessage != nil || noticeMessage != nil {
            Section {
                if isDirty {
                    HStack {
                        Label("有未保存的修改", systemImage: "pencil.circle.fill")
                            .font(.callout)
                            .foregroundStyle(XDialTheme.connecting)
                        Spacer()
                        Button("还原") {
                            revert()
                        }
                        .buttonStyle(.borderless)
                    }
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(XDialTheme.failed)
                } else if let noticeMessage, !isDirty {
                    Text(noticeMessage)
                        .font(.callout)
                        .foregroundStyle(XDialTheme.connected)
                }
            } footer: {
                if isDirty {
                    Text("改动只在本页暂存，点右上角「保存」才写入配置库；点「取消」或「还原」可放弃。")
                }
            }
        }
    }

    private func basicsSection(catalog: IOSTargetCatalog) -> some View {
        Section("基本信息") {
            TextField("名称", text: $draft.name)
                .focused($isNameFieldFocused)

            Picker("图标", selection: Binding(
                get: { ScenarioIconCatalog.pickerSelectionKey(for: draft.icon) },
                set: { nextKey in
                    draft.icon = nextKey.isEmpty ? nil : nextKey
                }
            )) {
                let autoPreset = ScenarioIconCatalog.automaticPreset(name: draft.name)
                Label("自动（\(autoPreset.zhName)）", systemImage: autoPreset.symbol).tag("")
                ForEach(ScenarioIconCatalog.presets) { item in
                    Label(item.zhName, systemImage: item.symbol).tag(item.id)
                }
            }

            IOSExitPickerRow(title: "兜底出口", valueLabel: catalog.exitLabel(draft.finalLineID)) {
                isNameFieldFocused = false
                exitPicker = .fallback
            }
            if let problem = catalog.routeTargetProblem(draft.finalLineID) {
                staleHint("兜底出口已失效：\(problem)。请改选一个可用出口。")
            }
        }
    }

    private func rulesSection(catalog: IOSTargetCatalog, ruleSetNames: [String: String]) -> some View {
        Section("规则列表（自上而下匹配）") {
            if draft.rules.isEmpty {
                Text("当前场景暂无规则，所有流量均走兜底出口。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(draft.rules.enumerated()), id: \.element.id) { index, rule in
                    ruleRow(index: index, rule: rule, catalog: catalog, ruleSetNames: ruleSetNames)
                }
                .onMove { offsets, destination in
                    draft.rules.move(fromOffsets: offsets, toOffset: destination)
                }
                .onDelete { offsets in
                    draft.rules.remove(atOffsets: offsets)
                }
            }
        }
    }

    @ViewBuilder
    private func addRuleSection(catalog: IOSTargetCatalog) -> some View {
        Section("添加规则") {
            if store.library.ruleSets.isEmpty {
                Text("还没有规则集。先到「配置 → 规则集」新建一个，再回来添加规则。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Picker("规则集", selection: $newRuleSetID) {
                    ForEach(store.library.ruleSets) { rs in
                        Text(rs.name).tag(rs.id)
                    }
                }
                IOSExitPickerRow(title: "目标出口", valueLabel: catalog.exitLabel(newTargetID)) {
                    isNameFieldFocused = false
                    exitPicker = .newRule
                }
                Toggle("反选（不匹配该规则集时命中）", isOn: $newRuleInvert)
                Button("添加规则") {
                    addRule()
                }
            }
        }
    }

    @ViewBuilder
    private func ruleRow(
        index: Int,
        rule: XDialScenarioRule,
        catalog: IOSTargetCatalog,
        ruleSetNames: [String: String]
    ) -> some View {
        let knownRuleSetName = ruleSetNames[rule.ruleSetID]
        let rsName = knownRuleSetName ?? rule.ruleSetID
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle("启用", isOn: Binding(
                    get: { currentRule(rule.id)?.isEnabled ?? true },
                    set: { isOn in
                        updateRule(rule.id) { $0.enabled = isOn ? nil : false }
                    }
                ))
                .labelsHidden()

                Text("#\(index + 1)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Text(rule.invert == true ? "非 \(rsName)" : rsName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button {
                    moveRule(rule.id, direction: -1)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)

                Button {
                    moveRule(rule.id, direction: 1)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.borderless)
                .disabled(index >= draft.rules.count - 1)
            }

            HStack(spacing: 12) {
                Toggle("反选", isOn: Binding(
                    get: { currentRule(rule.id)?.invert ?? false },
                    set: { isInvert in
                        updateRule(rule.id) { $0.invert = isInvert ? true : nil }
                    }
                ))
                .font(.caption)
                .fixedSize()

                Spacer(minLength: 8)

                ruleExitButton(ruleID: rule.id, index: index, currentID: rule.lineID, catalog: catalog)
            }

            if knownRuleSetName == nil {
                staleHint("规则集已失效（库里已不存在），请删除这条规则。")
            }
            if let problem = catalog.routeTargetProblem(rule.lineID) {
                staleHint("出口已失效：\(problem)。请改选一个可用出口。")
            }
        }
        .padding(.vertical, 2)
    }

    private func staleHint(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(XDialTheme.failed)
    }

    /// Compact exit button of a rule row (the row holds several controls, so only the button itself is tappable).
    /// Exits are picked in a sheet whose list of lines and groups is only built when it opens: an inline menu per
    /// row meant building that list once for every rule, which made editors with large subscriptions sluggish.
    /// A value that is no longer valid stays visible as "已失效：…".
    private func ruleExitButton(ruleID: String, index: Int, currentID: String, catalog: IOSTargetCatalog) -> some View {
        let label = catalog.exitLabel(currentID)
        return Button {
            isNameFieldFocused = false
            exitPicker = .rule(ruleID)
        } label: {
            HStack(spacing: 4) {
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("第 \(index + 1) 条规则出口：\(label)")
    }

    private func exitPickerTitle(_ target: ExitPickerTarget) -> String {
        switch target {
        case .fallback: return "兜底出口"
        case .newRule: return "新规则的出口"
        case .rule: return "规则出口"
        }
    }

    private func currentExitID(_ target: ExitPickerTarget) -> String {
        switch target {
        case .fallback: return draft.finalLineID
        case .newRule: return newTargetID
        case .rule(let ruleID): return currentRule(ruleID)?.lineID ?? ""
        }
    }

    private func applyExit(_ selected: String, to target: ExitPickerTarget) {
        switch target {
        case .fallback:
            draft.finalLineID = selected
        case .newRule:
            newTargetID = selected
        case .rule(let ruleID):
            updateRule(ruleID) { $0.lineID = selected }
        }
    }

    // MARK: Draft mutations

    private func currentRule(_ ruleID: String) -> XDialScenarioRule? {
        draft.rules.first(where: { $0.id == ruleID })
    }

    private func updateRule(_ ruleID: String, _ transform: (inout XDialScenarioRule) -> Void) {
        guard let index = draft.rules.firstIndex(where: { $0.id == ruleID }) else { return }
        transform(&draft.rules[index])
    }

    private func moveRule(_ ruleID: String, direction: Int) {
        guard let index = draft.rules.firstIndex(where: { $0.id == ruleID }) else { return }
        let destination = index + direction
        guard draft.rules.indices.contains(destination) else { return }
        draft.rules.swapAt(index, destination)
    }

    private func addRule() {
        let rsID = newRuleSetID.isEmpty ? (store.library.ruleSets.first?.id ?? "") : newRuleSetID
        guard !rsID.isEmpty else { return }
        draft.rules.append(
            XDialScenarioRule(
                ruleSetID: rsID,
                lineID: newTargetID,
                enabled: nil,
                invert: newRuleInvert ? true : nil
            )
        )
        newRuleInvert = false
        noticeMessage = nil
    }

    private func revert() {
        isNameFieldFocused = false
        draft = baseline
        errorMessage = nil
        noticeMessage = nil
    }

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }

    private func deleteScenario() {
        do {
            try store.deleteScenario(id: scenarioID)
            close()
        } catch {
            errorMessage = error.localizedDescription
            showSaveFailure = true
        }
    }

    private func save() {
        isNameFieldFocused = false
        noticeMessage = nil
        var candidate = draft
        candidate.name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)

        if let problem = localProblem(in: candidate) {
            errorMessage = problem
            showSaveFailure = true
            return
        }
        do {
            try store.upsertScenario(candidate)
            draft = candidate
            baseline = candidate
            errorMessage = nil
            noticeMessage = store.connectionPhase.isConnected && store.hasPendingRuntimeChanges
                ? "场景已保存。当前连接仍在用旧配置，点底部「立即应用」后生效。"
                : "场景已保存"
        } catch {
            errorMessage = error.localizedDescription
            showSaveFailure = true
        }
    }

    /// Plain-language pre-check for the mistakes the core validator would reject with index-based paths.
    private func localProblem(in candidate: XDialScenario) -> String? {
        guard !candidate.name.isEmpty else {
            return "场景名称不能为空"
        }
        let catalog = IOSTargetCatalog(library: store.library)
        if let problem = catalog.routeTargetProblem(candidate.finalLineID) {
            return "兜底出口已失效（\(problem)），请先改选一个可用出口。"
        }
        let ruleSetNames = store.library.ruleSetNameMap()
        for (index, rule) in candidate.rules.enumerated() {
            if ruleSetNames[rule.ruleSetID] == nil {
                return "第 \(index + 1) 条规则引用的规则集已不存在，请删除这条规则。"
            }
            if catalog.isMissingTarget(rule.lineID) {
                return "第 \(index + 1) 条规则的出口已不存在，请改选一个可用出口。"
            }
            if rule.isEnabled, let problem = catalog.routeTargetProblem(rule.lineID) {
                return "第 \(index + 1) 条规则的出口已失效（\(problem)），请改选出口或先停用这条规则。"
            }
        }
        return nil
    }
}

// MARK: - Source Editor Sheet

private struct IOSSourceEditorSheet: View {
    @Bindable var store: AppStore
    let source: XDialSource
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var url: String
    @State private var intervalText: String
    @State private var errorMessage: String?

    /// Shared scheduler lower bound: sources are only checked while the app is open / returns to foreground.
    private static let minimumAutoUpdateMinutes = 15
    private static let maximumAutoUpdateMinutes = 43_200

    init(store: AppStore, source: XDialSource) {
        self.store = store
        self.source = source
        _name = State(initialValue: source.name)
        _url = State(initialValue: source.url ?? "")
        _intervalText = State(initialValue: source.autoUpdateIntervalMinutes.map(String.init) ?? "")
    }

    private var hasURL: Bool {
        !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("来源 ID", value: source.id)
                    LabeledContent("类型", value: sourceKindLabel(resolvedKind, hasURL: hasURL))
                    TextField("名称", text: $name)
                    TextField("订阅链接（https://…，可留空）", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text("来源信息")
                } footer: {
                    Text(hasURL
                        ? "有链接的来源可以手动刷新，也可以设置自动更新。"
                        : "不填链接就是一次性导入的静态来源：不能刷新，自动更新间隔也会被清空。")
                }

                if hasURL {
                    Section {
                        TextField("留空或 0 = 不自动更新", text: $intervalText)
                            .keyboardType(.numberPad)
                    } header: {
                        Text("自动更新间隔（分钟，App 打开时检查，最小 \(Self.minimumAutoUpdateMinutes)）")
                    } footer: {
                        Text("只在 App 运行或回到前台时检查是否到期，App 没打开期间不会后台更新。")
                    }
                }

                if formattedSourceUpdateTime(source) != nil || store.subscriptionAutoUpdateErrors[source.id] != nil {
                    Section("更新状态") {
                        if let updated = formattedSourceUpdateTime(source) {
                            LabeledContent("上次更新", value: updated)
                        }
                        if let failure = store.subscriptionAutoUpdateErrors[source.id] {
                            Text("上次自动更新失败：\(failure)")
                                .font(.callout)
                                .foregroundStyle(XDialTheme.failed)
                        }
                    }
                }

                if let warnings = source.importWarnings, !warnings.isEmpty {
                    Section("导入提示") {
                        ForEach(warnings, id: \.self) { warning in
                            Text(warning)
                                .font(.caption)
                                .foregroundStyle(XDialTheme.connecting)
                        }
                    }
                }
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .navigationTitle("编辑订阅来源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
    }

    /// `core/subscription` marks a source "subscription" when it has a URL and "imported" when it does not;
    /// keep that pairing when the link is added or removed here. Manual / seed sources keep their kind.
    private var resolvedKind: String {
        switch source.kind {
        case XDialConstants.sourceSubscription, XDialConstants.sourceImported, "":
            return hasURL ? XDialConstants.sourceSubscription : XDialConstants.sourceImported
        default:
            return source.kind
        }
    }

    private func save() {
        errorMessage = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            errorMessage = "来源名称不能为空"
            return
        }

        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanURL.isEmpty, cleanURL != (source.url ?? ""),
           let problem = httpURLProblem(cleanURL, label: "订阅链接") {
            errorMessage = problem
            return
        }

        var parsedInterval: Int?
        if !cleanURL.isEmpty {
            let cleanIntervalText = intervalText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanIntervalText.isEmpty {
                guard let minutes = Int(cleanIntervalText), minutes >= 0 else {
                    errorMessage = "自动更新间隔必须是整数分钟（留空或 0 表示不自动更新）"
                    return
                }
                // An untouched legacy value below the new minimum is left as is; only new input is range-checked.
                let isUnchanged = minutes == (source.autoUpdateIntervalMinutes ?? 0)
                if minutes > 0, !isUnchanged,
                   !(Self.minimumAutoUpdateMinutes...Self.maximumAutoUpdateMinutes).contains(minutes) {
                    errorMessage = "自动更新间隔需在 \(Self.minimumAutoUpdateMinutes)–\(Self.maximumAutoUpdateMinutes) 分钟之间（留空或 0 表示不自动更新）"
                    return
                }
                parsedInterval = minutes > 0 ? minutes : nil
            }
        }

        var updated = source
        updated.name = cleanName
        updated.kind = resolvedKind
        updated.url = cleanURL.nilIfEmpty
        // No link means nothing to fetch: drop the interval instead of leaving a stale value behind.
        updated.autoUpdateIntervalMinutes = parsedInterval

        do {
            try store.upsertSource(updated)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Subscription Import Sheet

private struct IOSSubscriptionImportSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var url = ""
    @State private var rawText = ""
    @State private var useText = false
    @State private var linesOnly = false
    @State private var errorMessage: String?

    private var canImport: Bool {
        guard !store.isBusy else { return false }
        let hasName = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let payload = useText ? rawText : url
        let hasPayload = !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasName && hasPayload
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("来源名称", text: $name)
                    Toggle("粘贴文本而非链接", isOn: $useText)
                    if useText {
                        TextEditor(text: $rawText)
                            .frame(minHeight: 150)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        TextField("https://...", text: $url)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                } footer: {
                    Text((useText
                        ? "粘贴的内容只导入这一次，之后不能刷新。"
                        : "用链接导入的来源以后可以刷新、自动更新。")
                        + "配置库里还只有未改动的默认场景时，导入后会自动选用导入的结果；否则不改当前选中的场景。")
                }

                Section {
                    Toggle("仅导入线路", isOn: $linesOnly)
                } footer: {
                    Text(linesOnly
                        ? "只导入节点，并生成两个默认线路组（手动选择 / 自动选优）；不导入订阅自带的线路组、规则集和场景。"
                        : "除了节点，还会导入订阅自带的线路组和分流规则（规则集），并创建一个可直接使用的同名场景。")
                }
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .navigationTitle("导入订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.isBusy ? "导入中..." : "导入") {
                        Task { await runImport() }
                    }
                    .disabled(!canImport)
                }
            }
            .onChange(of: useText) { _, _ in
                errorMessage = nil
            }
        }
    }

    private func runImport() async {
        errorMessage = nil
        do {
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            // Only the field of the selected mode is used; the other one never leaks into the source.
            if useText {
                _ = try await store.importSubscriptionAsync(
                    content: Data(rawText.utf8),
                    name: cleanName,
                    sourceURL: nil,
                    linesOnly: linesOnly,
                    activateAfterImport: true
                )
            } else {
                let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
                if let problem = httpURLProblem(cleanURL, label: "订阅链接") {
                    errorMessage = problem
                    return
                }
                _ = try await store.importSubscription(
                    fromURL: cleanURL,
                    name: cleanName,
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

private struct IOSLineEditorSheet: View {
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
    /// Proxy / OpenConnect password (the line's `credential_ref`). Tailscale keeps its own field so switching
    /// the protocol never turns a proxy password into an auth key.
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
    @State private var tsAuthKeyInput: String

    // WireGuard
    @State private var wgLocalAddressText: String
    @State private var wgPrivateKeyInput: String
    @State private var wgPeerServer: String
    @State private var wgPeerPortText: String
    @State private var wgPeerPublicKey: String
    @State private var wgAllowedIPsText: String

    // SSH: a password or a private key, both kept in the line's single credential slot.
    @State private var sshUsesPrivateKey: Bool
    /// A newly pasted private key. The stored key is never loaded back into the editor.
    @State private var sshPrivateKeyInput = ""
    @State private var isReplacingSSHKey = false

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

    /// sing-box `option.OpenConnect.Flavor` enum.
    private static let openConnectFlavors: [(id: String, title: String)] = [
        ("anyconnect", "Cisco AnyConnect / ocserv"),
        ("gp", "GlobalProtect"),
        ("fortinet", "Fortinet"),
        ("f5", "F5 BIG-IP"),
        ("pulse", "Pulse Secure"),
        ("nc", "Juniper Network Connect")
    ]

    private static let transportTypes: [(id: String, title: String)] = [
        ("", "直连 TCP"),
        ("ws", "WebSocket (ws)"),
        ("grpc", "gRPC (grpc)"),
        ("http", "HTTP/2 (http)"),
        ("httpupgrade", "HTTPUpgrade"),
        ("quic", "QUIC")
    ]

    private static let defaultWireGuardAllowedIPs = "0.0.0.0/0, ::/0"

    /// How `core/compiler` treats the line's `tls` block for each protocol.
    private enum TLSMode {
        /// hysteria2 / tuic / anytls: always TLS, there is nothing to switch off.
        case forced
        /// trojan / vmess / vless / http: TLS only when `tls.enabled` (or REALITY) is set.
        case optional
        /// shadowsocks / ssh ignore it, socks only produces a warning: no TLS controls at all.
        case unsupported
    }

    private static func tlsMode(for lineType: String) -> TLSMode {
        switch lineType {
        case XDialConstants.lineTypeHysteria2, XDialConstants.lineTypeTUIC, XDialConstants.lineTypeAnyTLS:
            return .forced
        case XDialConstants.lineTypeTrojan, XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS, XDialConstants.lineTypeHTTP:
            return .optional
        default:
            return .unsupported
        }
    }

    /// Only trojan / vmess / vless outbounds read `transport`.
    private static func supportsTransport(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeTrojan
            || lineType == XDialConstants.lineTypeVMess
            || lineType == XDialConstants.lineTypeVLESS
    }

    /// uTLS fingerprints only apply to TCP-based TLS, not to the QUIC protocols.
    private static func supportsUTLS(_ lineType: String) -> Bool {
        lineType != XDialConstants.lineTypeHysteria2 && lineType != XDialConstants.lineTypeTUIC
    }

    private static func usesUUID(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeVMess
            || lineType == XDialConstants.lineTypeVLESS
            || lineType == XDialConstants.lineTypeTUIC
    }

    private static func usesUsername(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeSOCKS
            || lineType == XDialConstants.lineTypeHTTP
            || lineType == XDialConstants.lineTypeSSH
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

    /// Mirrors `buildTLS`: an absent / false `enabled` means off unless REALITY switches it on.
    private static func effectiveTLSEnabled(_ tls: XDialTLSOptions?) -> Bool {
        (tls?.enabled ?? false) || (tls?.reality?.enabled ?? false)
    }

    private static func initialTLSEnabled(existingLine: XDialLine?, type: String) -> Bool {
        if tlsMode(for: type) == .forced {
            return true
        }
        if let existingLine, existingLine.type == type {
            return effectiveTLSEnabled(existingLine.tls)
        }
        return defaultTLSEnabled(for: type)
    }

    init(store: AppStore, existingLine: XDialLine?) {
        self.store = store
        self.existingLine = existingLine
        let line = existingLine
        let initialType = line?.type ?? XDialConstants.lineTypeVLESS

        _id = State(initialValue: line?.id ?? "")
        _name = State(initialValue: line?.name ?? "")
        _type = State(initialValue: initialType)
        _enabled = State(initialValue: line?.enabled ?? true)
        _server = State(initialValue: line?.server ?? "")
        _serverPortText = State(initialValue: line?.serverPort.map(String.init) ?? (line == nil ? "443" : ""))
        _username = State(initialValue: line?.username ?? "")
        _method = State(initialValue: line?.method ?? (line == nil ? "aes-256-gcm" : ""))
        _flow = State(initialValue: line?.flow ?? "")

        let storedCred = line?.credentialRef.flatMap { store.credentials[$0] } ?? ""
        // `core/compiler` treats an SSH credential containing "-----BEGIN" as a private key, anything else as a password.
        let storedIsSSHKey = initialType == XDialConstants.lineTypeSSH && storedCred.contains("-----BEGIN")
        _sshUsesPrivateKey = State(initialValue: storedIsSSHKey)
        if initialType == XDialConstants.lineTypeVMess || initialType == XDialConstants.lineTypeVLESS {
            // The compiler prefers the inline `uuid` and falls back to the credential.
            _uuid = State(initialValue: line?.uuid?.nilIfEmpty ?? storedCred)
            _secretInput = State(initialValue: "")
        } else if initialType == XDialConstants.lineTypeTUIC {
            if let explicitUUID = line?.uuid?.nilIfEmpty {
                _uuid = State(initialValue: explicitUUID)
                _secretInput = State(initialValue: storedCred)
            } else {
                _uuid = State(initialValue: storedCred)
                _secretInput = State(initialValue: "")
            }
        } else if initialType == XDialConstants.lineTypeTailscale || initialType == XDialConstants.lineTypeWireGuard {
            _uuid = State(initialValue: "")
            _secretInput = State(initialValue: "")
        } else {
            _uuid = State(initialValue: "")
            // A stored private key is multi-line and must not be shown: it never goes into the password field.
            _secretInput = State(initialValue: storedIsSSHKey ? "" : storedCred)
        }

        _tlsEnabled = State(initialValue: Self.initialTLSEnabled(existingLine: line, type: initialType))
        _tlsServerName = State(initialValue: line?.tls?.serverName ?? "")
        _tlsInsecure = State(initialValue: line?.tls?.insecure ?? false)
        _utlsFingerprint = State(initialValue: line?.tls?.utlsFingerprint ?? "")
        _transportType = State(initialValue: line?.transport?.type ?? "")
        _transportPath = State(initialValue: line?.transport?.path ?? "")
        _transportServiceName = State(initialValue: line?.transport?.serviceName ?? "")

        _ocFlavor = State(initialValue: line?.openconnect?.flavor?.nilIfEmpty ?? "anyconnect")
        _ocAuthGroup = State(initialValue: line?.openconnect?.authGroup ?? "")
        _ocTokenMode = State(initialValue: line?.openconnect?.tokenMode ?? "")
        _ocNoUDP = State(initialValue: line?.openconnect?.noUDP ?? false)
        _ocDomainsText = State(initialValue: (line?.openconnect?.domains ?? []).joined(separator: ", "))
        _totpSecretInput = State(initialValue: line?.openconnect?.totpCredentialRef.flatMap { store.credentials[$0] } ?? "")
        _ocCookieInput = State(initialValue: line?.openconnect?.cookieRef.flatMap { store.credentials[$0] } ?? "")

        // Absent flags mean "off" to the compiler; only a brand-new Tailscale line starts with the friendlier defaults.
        let isNewLine = line == nil
        _tsControlURL = State(initialValue: line?.tailscale?.controlURL ?? "")
        _tsHostname = State(initialValue: line?.tailscale?.hostname ?? "")
        _tsAcceptRoutes = State(initialValue: line?.tailscale?.acceptRoutes ?? isNewLine)
        _tsExitNode = State(initialValue: line?.tailscale?.exitNode ?? "")
        _tsExitNodeAllowLAN = State(initialValue: line?.tailscale?.exitNodeAllowLAN ?? isNewLine)
        _tsEphemeral = State(initialValue: line?.tailscale?.ephemeral ?? false)
        _tsDomainsText = State(initialValue: (line?.tailscale?.domains ?? []).joined(separator: ", "))
        _tsAuthKeyInput = State(initialValue: line?.tailscale?.authKeyRef.flatMap { store.credentials[$0] } ?? "")

        let firstPeer = line?.wireguard?.peers.first
        _wgLocalAddressText = State(initialValue: line?.wireguard.map { $0.localAddress.joined(separator: ", ") } ?? "10.0.0.2/32")
        _wgPrivateKeyInput = State(initialValue: line?.wireguard.flatMap { store.credentials[$0.privateKeyRef] } ?? "")
        _wgPeerServer = State(initialValue: firstPeer?.server ?? "")
        _wgPeerPortText = State(initialValue: firstPeer.map { String($0.serverPort) } ?? "51820")
        _wgPeerPublicKey = State(initialValue: firstPeer?.publicKey ?? "")
        _wgAllowedIPsText = State(
            initialValue: firstPeer.map { ($0.allowedIPs ?? []).joined(separator: ", ") } ?? Self.defaultWireGuardAllowedIPs
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField(existingLine == nil ? "线路 ID（留空自动生成）" : "线路 ID", text: $id)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(existingLine != nil)
                    TextField("显示名称", text: $name)
                    Picker("协议类型", selection: $type) {
                        ForEach(Self.supportedLineTypes, id: \.id) { item in
                            Text(item.title).tag(item.id)
                        }
                    }
                    .onChange(of: type) { _, nextType in
                        tlsEnabled = Self.initialTLSEnabled(existingLine: existingLine, type: nextType)
                        errorMessage = nil
                    }
                    Toggle("启用该线路", isOn: $enabled)
                }

                if type == XDialConstants.lineTypeOpenConnect {
                    openConnectSection
                    openConnectTLSSection
                } else if type == XDialConstants.lineTypeTailscale {
                    tailscaleSection
                } else if type == XDialConstants.lineTypeWireGuard {
                    wireGuardSection
                } else {
                    proxySection
                    tlsSection
                    transportSection
                }
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .navigationTitle(existingLine == nil ? "新建线路" : "编辑线路")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
    }

    private var secretFieldTitle: String {
        switch type {
        case XDialConstants.lineTypeTUIC, XDialConstants.lineTypeSOCKS, XDialConstants.lineTypeHTTP:
            return "密码（可选，存于钥匙串）"
        default:
            return "密码（存于钥匙串）"
        }
    }

    @ViewBuilder
    private var proxySection: some View {
        Section("服务器与凭据") {
            TextField("服务器地址", text: $server)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("端口", text: $serverPortText)
                .keyboardType(.numberPad)

            if Self.usesUUID(type) {
                TextField("UUID（存于钥匙串）", text: $uuid)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if type == XDialConstants.lineTypeVLESS {
                TextField("Flow（可选，如 xtls-rprx-vision）", text: $flow)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if type == XDialConstants.lineTypeShadowsocks {
                TextField("加密方式 (method)", text: $method)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if Self.usesUsername(type) {
                TextField("用户名（可选）", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if type == XDialConstants.lineTypeSSH {
                sshCredentialFields
            } else if type != XDialConstants.lineTypeVMess && type != XDialConstants.lineTypeVLESS {
                SecureField(secretFieldTitle, text: $secretInput)
            }
        }
    }

    /// The line being edited already has an SSH private key in the keychain.
    private var hasStoredSSHPrivateKey: Bool {
        guard let existingLine, existingLine.type == XDialConstants.lineTypeSSH,
              let ref = existingLine.credentialRef, let stored = store.credentials[ref] else {
            return false
        }
        return stored.contains("-----BEGIN")
    }

    @ViewBuilder
    private var sshCredentialFields: some View {
        Picker("认证方式", selection: $sshUsesPrivateKey) {
            Text("密码").tag(false)
            Text("私钥").tag(true)
        }
        .pickerStyle(.segmented)

        if !sshUsesPrivateKey {
            SecureField("密码（存于钥匙串）", text: $secretInput)
        } else if hasStoredSSHPrivateKey && !isReplacingSSHKey {
            // A saved key is never echoed back; the user can only replace it.
            Button {
                isReplacingSSHKey = true
            } label: {
                Label("私钥已保存，点此替换", systemImage: "key.fill")
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("私钥（可多行粘贴，存于钥匙串）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $sshPrivateKeyInput)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    // ASCII keyboard: keeps smart punctuation from turning "-----" into dashes.
                    .keyboardType(.asciiCapable)
                    .frame(minHeight: 140)
                    .accessibilityLabel("SSH 私钥")
                Text("粘贴完整内容，要包含 -----BEGIN … 和 -----END … 两行。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if hasStoredSSHPrivateKey {
                Button("不替换，继续用已保存的私钥") {
                    isReplacingSSHKey = false
                    sshPrivateKeyInput = ""
                }
            }
        }
    }

    @ViewBuilder
    private var tlsSection: some View {
        switch Self.tlsMode(for: type) {
        case .forced:
            Section {
                tlsDetailFields
            } header: {
                Text("TLS")
            } footer: {
                Text("这个协议始终走 TLS，无需开关。")
            }
        case .optional:
            Section("TLS") {
                Toggle("启用 TLS", isOn: $tlsEnabled)
                if tlsEnabled {
                    tlsDetailFields
                }
            }
        case .unsupported:
            if type == XDialConstants.lineTypeSOCKS,
               existingLine?.type == type,
               Self.effectiveTLSEnabled(existingLine?.tls) {
                Section {
                    Text("这条线路带着 TLS 设置，但 SOCKS 出站不支持 TLS，实际按明文连接。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var tlsDetailFields: some View {
        TextField("SNI (server_name，可选)", text: $tlsServerName)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        if Self.supportsUTLS(type) {
            TextField("uTLS 指纹（可选，如 chrome）", text: $utlsFingerprint)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        Toggle("跳过证书校验 (insecure)", isOn: $tlsInsecure)
    }

    @ViewBuilder
    private var transportSection: some View {
        if Self.supportsTransport(type) {
            Section("传输层") {
                Picker("传输协议", selection: $transportType) {
                    if !Self.transportTypes.contains(where: { $0.id == transportType }) {
                        Text("\(transportType)（原值）").tag(transportType)
                    }
                    ForEach(Self.transportTypes, id: \.id) { item in
                        Text(item.title).tag(item.id)
                    }
                }
                if transportType == "ws" || transportType == "http" || transportType == "httpupgrade" {
                    TextField("路径 (path)", text: $transportPath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } else if transportType == "grpc" {
                    TextField("Service Name", text: $transportServiceName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
        }
    }

    @ViewBuilder
    private var openConnectSection: some View {
        Section("OpenConnect / AnyConnect") {
            TextField("网关地址 (server)", text: $server)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("端口（默认 443）", text: $serverPortText)
                .keyboardType(.numberPad)
            TextField("用户名（可选）", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("密码（可选，存于钥匙串）", text: $secretInput)
            SecureField("TOTP 密钥（可选，存于钥匙串）", text: $totpSecretInput)
            SecureField("Cookie（SSO 可选）", text: $ocCookieInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Picker("网关类型 (flavor)", selection: $ocFlavor) {
                if !Self.openConnectFlavors.contains(where: { $0.id == ocFlavor }) {
                    Text("\(ocFlavor)（原值）").tag(ocFlavor)
                }
                ForEach(Self.openConnectFlavors, id: \.id) { item in
                    Text(item.title).tag(item.id)
                }
            }
            TextField("认证组 (auth_group)", text: $ocAuthGroup)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Token 模式（totp / oidc 等）", text: $ocTokenMode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Toggle("禁用 UDP (no_udp)", isOn: $ocNoUDP)
            TextField("内网域名后缀（逗号分隔）", text: $ocDomainsText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    @ViewBuilder
    private var openConnectTLSSection: some View {
        Section {
            Toggle("跳过证书校验", isOn: $tlsInsecure)
            TextField("SNI（可选，默认用网关地址）", text: $tlsServerName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if existingLine?.type == type, existingLine?.tls?.certificatePEM?.isEmpty == false {
                Text("已配置自定义 CA 证书，保存时原样保留。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("网关证书")
        } footer: {
            Text("跳过校验只适合自签证书的内部网关，会失去对中间人的防护。")
        }
    }

    @ViewBuilder
    private var tailscaleSection: some View {
        Section("Tailscale 端点") {
            TextField("设备主机名（可选）", text: $tsHostname)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Control URL（留空使用官方）", text: $tsControlURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField("Auth Key（留空则走浏览器扫码登录）", text: $tsAuthKeyInput)
            TextField("Exit Node（可选，出口节点的 Tailscale IP 或主机名）", text: $tsExitNode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Toggle("接受子网路由 (accept_routes)", isOn: $tsAcceptRoutes)
            Toggle("Exit Node 允许访问局域网", isOn: $tsExitNodeAllowLAN)
            Toggle("临时节点 (ephemeral)", isOn: $tsEphemeral)
            TextField("附加内网后缀（逗号分隔）", text: $tsDomainsText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    @ViewBuilder
    private var wireGuardSection: some View {
        Section {
            TextField("本机地址 CIDR（逗号分隔）", text: $wgLocalAddressText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("私钥（必填，存于钥匙串）", text: $wgPrivateKeyInput)
            TextField("Peer 服务器地址（必填）", text: $wgPeerServer)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Peer 端口", text: $wgPeerPortText)
                .keyboardType(.numberPad)
            TextField("Peer 公钥（必填）", text: $wgPeerPublicKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Allowed IPs（逗号分隔）", text: $wgAllowedIPsText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("WireGuard 端点")
        } footer: {
            let extraPeers = max(0, (existingLine?.wireguard?.peers.count ?? 0) - 1)
            Text(extraPeers > 0
                ? "私钥、Peer 地址 / 公钥和 Allowed IPs 缺一不可。另有 \(extraPeers) 个 Peer 不在此显示，保存时原样保留。"
                : "私钥、Peer 地址 / 公钥和 Allowed IPs 缺一不可；全部流量走隧道时 Allowed IPs 填 \(Self.defaultWireGuardAllowedIPs)。")
        }
    }

    // MARK: Save

    private func save() {
        errorMessage = nil
        var nextLib = store.library
        var nextCreds = store.credentials
        do {
            let line = try makeLine(credentials: &nextCreds)
            if let index = nextLib.lines.firstIndex(where: { $0.id == line.id }) {
                nextLib.lines[index] = line
            } else {
                nextLib.lines.append(line)
            }

            // Library and keychain are written in one `saveLibrary` call so a line never exists without its secrets.
            // (`store.createLine` cannot be used here: its secret parameters do not cover the Tailscale auth key
            // and the WireGuard private key. The new-line ID check in `makeLine` uses the same shared helper.)
            // Prune old credential keys from `existingLine` that are no longer referenced anywhere in `nextLib`.
            if let oldLine = existingLine {
                let stillReferenced = nextLib.lines.reduce(into: Set<String>()) { acc, item in
                    acc.formUnion(item.credentialRefs)
                }
                for ref in oldLine.credentialRefs where !stillReferenced.contains(ref) {
                    nextCreds.removeValue(forKey: ref)
                }
            }

            try store.saveLibrary(nextLib, credentials: nextCreds)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Builds the line to store. When the protocol is unchanged the existing line is edited in place, so every field
    /// this editor does not show (multiplex, ALPN, REALITY, obfs, extra, additional peers, …) survives untouched and
    /// flags are only rewritten when their effective value changed. Changing the protocol starts from a clean line.
    private func makeLine(credentials nextCreds: inout [String: String]) throws -> XDialLine {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw IOSEditorValidationError("请填写线路名称")
        }

        let lineID: String
        if let existingLine {
            lineID = existingLine.id
        } else {
            // New line: an ID typed by the user is used as is and a clash is reported (never renamed behind their
            // back, never overwriting the object that owns it); left empty, a free ID is derived from the name.
            let typedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            lineID = typedID.isEmpty ? store.suggestedObjectID(basedOn: cleanName, kind: .line) : typedID
            if let owner = store.library.conflictDescription(forID: lineID, kind: .line) {
                throw AppStoreError.objectIDConflict(kind: .line, id: lineID, existing: owner)
            }
        }

        var line: XDialLine
        if let existingLine, existingLine.type == type {
            line = existingLine
        } else {
            line = XDialLine(id: lineID, name: cleanName, sourceID: existingLine?.sourceID, type: type)
            if let detour = existingLine?.extra?["detour"] {
                line.extra = ["detour": detour]
            }
        }
        line.name = cleanName
        if line.isEnabled != enabled {
            line.enabled = enabled ? nil : false
        }

        switch type {
        case XDialConstants.lineTypeOpenConnect:
            try applyOpenConnectFields(to: &line, credentials: &nextCreds)
        case XDialConstants.lineTypeTailscale:
            try applyTailscaleFields(to: &line, credentials: &nextCreds)
        case XDialConstants.lineTypeWireGuard:
            try applyWireGuardFields(to: &line, credentials: &nextCreds)
        default:
            try applyProxyFields(to: &line, credentials: &nextCreds)
        }
        return line
    }

    private func parsedPort(_ text: String, label: String) throws -> UInt16 {
        guard let port = UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            throw IOSEditorValidationError("请输入有效的\(label)（1-65535）")
        }
        return port
    }

    private func applyProxyFields(to line: inout XDialLine, credentials nextCreds: inout [String: String]) throws {
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServer.isEmpty else {
            throw IOSEditorValidationError("请填写服务器地址")
        }
        line.server = cleanServer
        line.serverPort = try parsedPort(serverPortText, label: "端口号")

        if Self.usesUsername(type) {
            updateText(&line.username, to: username.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if type == XDialConstants.lineTypeShadowsocks {
            let cleanMethod = method.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanMethod.isEmpty else {
                throw IOSEditorValidationError("请填写 Shadowsocks 加密方式")
            }
            line.method = cleanMethod
        }
        if type == XDialConstants.lineTypeVLESS {
            updateText(&line.flow, to: flow.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        // Secrets live in the keychain (`credential_ref`), the same shape `core/subscription` produces.
        let cleanUUID = uuid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = secretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let secretRef = line.credentialRef?.nilIfEmpty ?? "line:\(line.id):secret"

        switch type {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            guard !cleanUUID.isEmpty else {
                throw IOSEditorValidationError("请填写 UUID")
            }
            line.uuid = nil
            line.credentialRef = secretRef
            nextCreds[secretRef] = cleanUUID
        case XDialConstants.lineTypeTUIC:
            guard !cleanUUID.isEmpty else {
                throw IOSEditorValidationError("请填写 UUID")
            }
            // One credential slot per line: with a password the UUID has to stay inline (as the importer does);
            // without one the UUID itself goes to the keychain.
            line.credentialRef = secretRef
            if cleanSecret.isEmpty {
                line.uuid = nil
                nextCreds[secretRef] = cleanUUID
            } else {
                line.uuid = cleanUUID
                nextCreds[secretRef] = cleanSecret
            }
        case XDialConstants.lineTypeSSH where sshUsesPrivateKey:
            if !(hasStoredSSHPrivateKey && !isReplacingSSHKey) {
                // A newly pasted key; an untouched stored key is left exactly as it is in the keychain.
                line.credentialRef = secretRef
                nextCreds[secretRef] = try normalizedSSHPrivateKey(sshPrivateKeyInput)
            }
        default:
            if cleanSecret.isEmpty {
                if type == XDialConstants.lineTypeTrojan
                    || (type == XDialConstants.lineTypeShadowsocks && line.method?.lowercased() != "none") {
                    throw IOSEditorValidationError("请填写密码")
                }
                line.credentialRef = nil
            } else {
                line.credentialRef = secretRef
                nextCreds[secretRef] = cleanSecret
            }
        }

        let cleanSNI = tlsServerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFingerprint = utlsFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Self.tlsMode(for: type) {
        case .forced:
            var tls = line.tls ?? XDialTLSOptions()
            applyTLSDetails(to: &tls, serverName: cleanSNI, fingerprint: cleanFingerprint)
            if line.tls != nil {
                line.tls = tls
            } else if tls != XDialTLSOptions() {
                tls.enabled = true
                line.tls = tls
            }
        case .optional:
            let wasEnabled = Self.effectiveTLSEnabled(line.tls)
            if tlsEnabled {
                var tls = line.tls ?? XDialTLSOptions()
                if !wasEnabled {
                    tls.enabled = true
                }
                applyTLSDetails(to: &tls, serverName: cleanSNI, fingerprint: cleanFingerprint)
                line.tls = tls
            } else if wasEnabled, var tls = line.tls {
                // Switched off by the user: keep SNI / ALPN / certificate for later, but make sure nothing
                // (including REALITY) turns TLS back on in the compiler.
                tls.enabled = false
                if tls.reality?.enabled == true {
                    tls.reality?.enabled = false
                }
                line.tls = tls
            }
        case .unsupported:
            break
        }

        if Self.supportsTransport(type) {
            if transportType.isEmpty {
                line.transport = nil
            } else {
                var transport = line.transport ?? XDialTransportOptions(type: transportType)
                if transport.type != transportType {
                    transport = XDialTransportOptions(type: transportType, host: transport.host, headers: transport.headers)
                }
                switch transportType {
                case "ws", "http", "httpupgrade":
                    updateText(&transport.path, to: transportPath.trimmingCharacters(in: .whitespacesAndNewlines))
                case "grpc":
                    updateText(&transport.serviceName, to: transportServiceName.trimmingCharacters(in: .whitespacesAndNewlines))
                default:
                    break
                }
                line.transport = transport
            }
        }
    }

    private func applyTLSDetails(to tls: inout XDialTLSOptions, serverName: String, fingerprint: String) {
        updateText(&tls.serverName, to: serverName)
        updateFlag(&tls.insecure, to: tlsInsecure)
        if Self.supportsUTLS(type) {
            updateText(&tls.utlsFingerprint, to: fingerprint)
        }
    }

    private func applyOpenConnectFields(to line: inout XDialLine, credentials nextCreds: inout [String: String]) throws {
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServer.isEmpty else {
            throw IOSEditorValidationError("请填写 OpenConnect 网关地址")
        }
        line.server = cleanServer
        let cleanPortText = serverPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanPortText.isEmpty {
            line.serverPort = nil
        } else {
            line.serverPort = try parsedPort(cleanPortText, label: "端口号")
        }
        updateText(&line.username, to: username.trimmingCharacters(in: .whitespacesAndNewlines))

        let cleanSecret = secretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanSecret.isEmpty {
            line.credentialRef = nil
        } else {
            let ref = line.credentialRef?.nilIfEmpty ?? "line:\(line.id):secret"
            line.credentialRef = ref
            nextCreds[ref] = cleanSecret
        }

        var oc = line.openconnect ?? XDialOpenConnectOptions()
        let cleanFlavor = ocFlavor.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "anyconnect"
        if (oc.flavor?.nilIfEmpty ?? "anyconnect") != cleanFlavor {
            oc.flavor = cleanFlavor
        }
        updateText(&oc.authGroup, to: ocAuthGroup.trimmingCharacters(in: .whitespacesAndNewlines))
        updateFlag(&oc.noUDP, to: ocNoUDP)
        updateText(&oc.tokenMode, to: ocTokenMode.trimmingCharacters(in: .whitespacesAndNewlines))
        updateList(&oc.domains, to: parseCommaList(ocDomainsText))
        if let totp = totpSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let ref = oc.totpCredentialRef?.nilIfEmpty ?? "line:\(line.id):totp"
            oc.totpCredentialRef = ref
            nextCreds[ref] = totp
        } else {
            oc.totpCredentialRef = nil
        }
        if let cookie = ocCookieInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let ref = oc.cookieRef?.nilIfEmpty ?? "line:\(line.id):cookie"
            oc.cookieRef = ref
            nextCreds[ref] = cookie
        } else {
            oc.cookieRef = nil
        }
        line.openconnect = oc

        // The compiler reads `tls.insecure` / `tls.server_name` / `tls.certificate_pem` for OpenConnect:
        // edit the first two here and leave the rest of the block (custom CA included) alone.
        var tls = line.tls ?? XDialTLSOptions()
        updateFlag(&tls.insecure, to: tlsInsecure)
        updateText(&tls.serverName, to: tlsServerName.trimmingCharacters(in: .whitespacesAndNewlines))
        if line.tls != nil || tls != XDialTLSOptions() {
            line.tls = tls
        }
    }

    private func applyTailscaleFields(to line: inout XDialLine, credentials nextCreds: inout [String: String]) throws {
        let cleanControlURL = tsControlURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanControlURL.isEmpty, cleanControlURL != (line.tailscale?.controlURL ?? ""),
           let problem = httpURLProblem(cleanControlURL, label: "Control URL") {
            throw IOSEditorValidationError(problem)
        }

        var ts = line.tailscale ?? XDialTailscaleOptions()
        updateText(&ts.controlURL, to: cleanControlURL)
        updateText(&ts.hostname, to: tsHostname.trimmingCharacters(in: .whitespacesAndNewlines))
        updateFlag(&ts.acceptRoutes, to: tsAcceptRoutes)
        updateText(&ts.exitNode, to: tsExitNode.trimmingCharacters(in: .whitespacesAndNewlines))
        updateFlag(&ts.exitNodeAllowLAN, to: tsExitNodeAllowLAN)
        updateFlag(&ts.ephemeral, to: tsEphemeral)
        updateList(&ts.domains, to: parseCommaList(tsDomainsText))

        if let authKey = tsAuthKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let ref = ts.authKeyRef?.nilIfEmpty ?? "line:\(line.id):ts-auth"
            ts.authKeyRef = ref
            nextCreds[ref] = authKey
        } else {
            ts.authKeyRef = nil
        }
        line.tailscale = ts
    }

    private func applyWireGuardFields(to line: inout XDialLine, credentials nextCreds: inout [String: String]) throws {
        guard let addresses = parseCommaList(wgLocalAddressText) else {
            throw IOSEditorValidationError("请填写本机地址（如 10.0.0.2/32）")
        }
        let privateKey = wgPrivateKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !privateKey.isEmpty else {
            throw IOSEditorValidationError("请填写 WireGuard 私钥，没有私钥无法建立连接")
        }
        guard isWireGuardKey(privateKey) else {
            throw IOSEditorValidationError("私钥格式不对：应为 Base64 编码的 32 字节密钥（44 个字符）")
        }
        let peerServer = wgPeerServer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peerServer.isEmpty else {
            throw IOSEditorValidationError("请填写 Peer 服务器地址")
        }
        let peerPort = try parsedPort(wgPeerPortText, label: " Peer 端口号")
        let peerPublicKey = wgPeerPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peerPublicKey.isEmpty else {
            throw IOSEditorValidationError("请填写 Peer 公钥")
        }
        guard isWireGuardKey(peerPublicKey) else {
            throw IOSEditorValidationError("Peer 公钥格式不对：应为 Base64 编码的 32 字节密钥（44 个字符）")
        }
        guard let allowedIPs = parseCommaList(wgAllowedIPsText) else {
            throw IOSEditorValidationError("请填写 Allowed IPs（全部流量走隧道填 \(Self.defaultWireGuardAllowedIPs)）")
        }

        var wg = line.wireguard ?? XDialWireGuardOptions(localAddress: addresses, privateKeyRef: "", peers: [])
        if wg.localAddress != addresses {
            wg.localAddress = addresses
        }
        let privateKeyRef = wg.privateKeyRef.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "line:\(line.id):wg-priv"
        wg.privateKeyRef = privateKeyRef
        nextCreds[privateKeyRef] = privateKey

        var firstPeer = wg.peers.first ?? XDialWireGuardPeer(server: peerServer, serverPort: peerPort, publicKey: peerPublicKey)
        firstPeer.server = peerServer
        firstPeer.serverPort = peerPort
        firstPeer.publicKey = peerPublicKey
        updateList(&firstPeer.allowedIPs, to: allowedIPs)
        if wg.peers.isEmpty {
            wg.peers = [firstPeer]
        } else {
            wg.peers[0] = firstPeer
        }
        line.wireguard = wg
    }
}

// MARK: - Group Editor Sheet

/// Members are an ordered list that can hold lines, other groups and "direct". Saving writes the list back exactly
/// as shown: no re-sorting, nested groups kept, and entries that no longer exist stay visible as "已失效" until removed.
private struct IOSGroupEditorSheet: View {
    @Bindable var store: AppStore
    let existingGroup: XDialLineGroup?
    @Environment(\.dismiss) private var dismiss

    @State private var id: String
    @State private var name: String
    @State private var mode: String
    @State private var members: [String]
    @State private var followSourceID: String
    @State private var selectedDefault: String
    @State private var testURL: String
    @State private var interval: String
    @State private var toleranceText: String
    @State private var candidateSearchText = ""
    @State private var errorMessage: String?

    private struct MemberInfo {
        let title: String
        let subtitle: String
        /// Non-nil when the member cannot stay in the group as configured.
        let problem: String?
    }

    init(store: AppStore, existingGroup: XDialLineGroup?) {
        self.store = store
        self.existingGroup = existingGroup
        let isNew = existingGroup == nil
        _id = State(initialValue: existingGroup?.id ?? "")
        _name = State(initialValue: existingGroup?.name ?? "")
        _mode = State(initialValue: existingGroup?.mode ?? XDialConstants.groupModeSelector)
        var orderedMembers: [String] = []
        var seen = Set<String>()
        for member in existingGroup?.members ?? [] where seen.insert(member).inserted {
            orderedMembers.append(member)
        }
        _members = State(initialValue: orderedMembers)
        _followSourceID = State(initialValue: existingGroup?.followSourceID ?? "")
        _selectedDefault = State(initialValue: existingGroup?.selected ?? "")
        _testURL = State(initialValue: existingGroup?.testURL ?? (isNew ? "https://www.gstatic.com/generate_204" : ""))
        _interval = State(initialValue: existingGroup?.interval ?? (isNew ? "5m" : ""))
        _toleranceText = State(initialValue: existingGroup?.toleranceMS.map(String.init) ?? (isNew ? "50" : ""))
    }

    private var isURLTest: Bool {
        mode == XDialConstants.groupModeURLTest
    }

    private static func isInteractiveEndpoint(_ line: XDialLine) -> Bool {
        line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale
    }

    private func memberInfo(_ memberID: String, catalog: IOSTargetCatalog) -> MemberInfo {
        if memberID == XDialConstants.lineDirect {
            return MemberInfo(
                title: "直连",
                subtitle: "内置出口",
                problem: isURLTest ? "自动测速组不能包含直连" : nil
            )
        }
        if memberID == XDialConstants.lineBlock {
            return MemberInfo(title: "阻断", subtitle: "内置出口", problem: "线路组不能包含阻断")
        }
        if let line = catalog.lineByID[memberID] {
            let subtitle = "线路 · \(line.type)\(line.isEnabled ? "" : " · 已停用")"
            let problem = isURLTest && Self.isInteractiveEndpoint(line)
                ? "自动测速组不能包含 OpenConnect / Tailscale 线路"
                : nil
            return MemberInfo(title: line.name, subtitle: subtitle, problem: problem)
        }
        if let group = catalog.groupByID[memberID] {
            var problem: String?
            if let ownID = existingGroup?.id {
                if memberID == ownID {
                    problem = "线路组不能包含自己"
                } else if catalog.canReach(from: memberID, target: ownID) {
                    problem = "会形成循环引用"
                }
            }
            return MemberInfo(title: group.name, subtitle: "线路组 · \(group.mode)", problem: problem)
        }
        return MemberInfo(title: memberID, subtitle: "", problem: "已失效（库里已不存在）")
    }

    /// Explicit members followed by the lines auto-collected from the followed source (same rule as the compiler).
    private func effectiveMembers(catalog: IOSTargetCatalog) -> [String] {
        var out = members
        var seen = Set(out)
        if !followSourceID.isEmpty {
            for line in store.library.lines where line.sourceID == followSourceID && line.isEnabled {
                if isURLTest && Self.isInteractiveEndpoint(line) {
                    continue
                }
                if seen.insert(line.id).inserted {
                    out.append(line.id)
                }
            }
        }
        return out
    }

    var body: some View {
        let catalog = IOSTargetCatalog(library: store.library)
        return NavigationStack {
            Form {
                infoSection
                if isURLTest {
                    urlTestSection
                } else {
                    defaultSelectionSection(catalog: catalog)
                }
                membersSection(catalog: catalog)
                candidatesSection(catalog: catalog)
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .navigationTitle(existingGroup == nil ? "新建线路组" : "编辑线路组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
    }

    private var infoSection: some View {
        Section("线路组信息") {
            TextField(existingGroup == nil ? "组 ID（留空自动生成）" : "组 ID", text: $id)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(existingGroup != nil)
            TextField("名称", text: $name)
            Picker("模式", selection: $mode) {
                Text("手动选择 (selector)").tag(XDialConstants.groupModeSelector)
                Text("自动测速 (urltest)").tag(XDialConstants.groupModeURLTest)
            }
            Picker("自动收录来源", selection: $followSourceID) {
                if !followSourceID.isEmpty, !store.library.sources.contains(where: { $0.id == followSourceID }) {
                    Text("已失效：\(followSourceID)").tag(followSourceID)
                }
                Text("不自动收录").tag("")
                ForEach(store.library.sources) { source in
                    Text(source.name).tag(source.id)
                }
            }
        }
    }

    private var urlTestSection: some View {
        Section {
            TextField("Test URL（留空用默认）", text: $testURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            TextField("间隔（例如 5m，留空用默认）", text: $interval)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("容差 ms（留空用默认）", text: $toleranceText)
                .keyboardType(.numberPad)
        } header: {
            Text("测速参数")
        }
    }

    private func defaultSelectionSection(catalog: IOSTargetCatalog) -> some View {
        let candidates = effectiveMembers(catalog: catalog).filter { memberInfo($0, catalog: catalog).problem == nil }
        return Section("默认选中") {
            Picker("默认选中项", selection: $selectedDefault) {
                if !selectedDefault.isEmpty, !candidates.contains(selectedDefault) {
                    Text("已失效：\(catalog.displayName(selectedDefault))").tag(selectedDefault)
                }
                Text("自动（首个成员）").tag("")
                ForEach(candidates, id: \.self) { memberID in
                    Text(catalog.displayName(memberID)).tag(memberID)
                }
            }
            if !selectedDefault.isEmpty, !candidates.contains(selectedDefault) {
                Label("默认选中项已不在成员里，请重新选择。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
            }
        }
    }

    private func membersSection(catalog: IOSTargetCatalog) -> some View {
        let autoCollected = effectiveMembers(catalog: catalog).count - members.count
        let hasProblem = members.contains { memberInfo($0, catalog: catalog).problem != nil }
        return Section {
            if members.isEmpty {
                Text(followSourceID.isEmpty ? "还没有成员，从下面的「可添加」里点选。" : "没有手动添加的成员。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(members.enumerated()), id: \.element) { index, memberID in
                    memberRow(memberID, index: index, info: memberInfo(memberID, catalog: catalog))
                }
                .onDelete { offsets in
                    members.remove(atOffsets: offsets)
                }
            }
            if hasProblem {
                Button("移除全部不可用成员", role: .destructive) {
                    members.removeAll { memberInfo($0, catalog: catalog).problem != nil }
                }
            }
        } header: {
            Text("成员（按顺序，共 \(members.count) 个）")
        } footer: {
            if autoCollected > 0 {
                Text("另有 \(autoCollected) 条来自「自动收录来源」的线路排在这些成员之后，随订阅变化。")
            } else {
                Text("顺序就是引擎里的顺序：手动选择组默认用第一个成员。")
            }
        }
    }

    private func memberRow(_ memberID: String, index: Int, info: MemberInfo) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.title)
                    .lineLimit(1)
                if let problem = info.problem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(XDialTheme.failed)
                } else if !info.subtitle.isEmpty {
                    Text(info.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            Button {
                moveMember(memberID, direction: -1)
            } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)

            Button {
                moveMember(memberID, direction: 1)
            } label: {
                Image(systemName: "arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(index >= members.count - 1)

            Button(role: .destructive) {
                members.removeAll { $0 == memberID }
            } label: {
                Image(systemName: "minus.circle.fill")
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private func candidatesSection(catalog: IOSTargetCatalog) -> some View {
        let memberSet = Set(members)
        let ownID = existingGroup?.id
        let query = candidateSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Nested groups are offered too, except the group itself and any group that already leads back to it.
        let groupCandidates = store.library.groups.filter { group in
            guard !memberSet.contains(group.id), group.id != ownID else { return false }
            if let ownID, catalog.canReach(from: group.id, target: ownID) {
                return false
            }
            return query.isEmpty || group.name.localizedCaseInsensitiveContains(query)
        }
        let lineCandidates = store.library.lines.filter { line in
            guard !memberSet.contains(line.id) else { return false }
            if isURLTest && Self.isInteractiveEndpoint(line) {
                return false
            }
            if let ownID, line.detourTargetID != nil, catalog.canReach(from: line.id, target: ownID) {
                return false
            }
            return query.isEmpty
                || line.name.localizedCaseInsensitiveContains(query)
                || line.type.localizedCaseInsensitiveContains(query)
        }
        let showsDirect = !isURLTest && !memberSet.contains(XDialConstants.lineDirect)
            && (query.isEmpty || "直连 direct".localizedCaseInsensitiveContains(query))

        Section {
            if store.library.lines.count + store.library.groups.count > 10 {
                TextField("搜索线路或线路组", text: $candidateSearchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if showsDirect {
                candidateRow(id: XDialConstants.lineDirect, title: "直连", subtitle: "内置出口")
            }
            ForEach(groupCandidates) { group in
                candidateRow(id: group.id, title: group.name, subtitle: "线路组 · \(group.mode)")
            }
            ForEach(lineCandidates) { line in
                candidateRow(
                    id: line.id,
                    title: line.name,
                    subtitle: "线路 · \(line.type)\(line.isEnabled ? "" : " · 已停用")\(line.sourceID == followSourceID && !followSourceID.isEmpty ? " · 已自动收录" : "")"
                )
            }
            if !showsDirect && groupCandidates.isEmpty && lineCandidates.isEmpty {
                Text(query.isEmpty ? "没有更多可添加的线路或线路组。" : "没有匹配的线路或线路组。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("可添加")
        } footer: {
            Text("点一下加到成员末尾。线路组可以嵌套别的线路组（不能包含自己，也不能绕回自己）。")
        }
    }

    private func candidateRow(id: String, title: String, subtitle: String) -> some View {
        Button {
            if !members.contains(id) {
                members.append(id)
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "plus.circle")
                    .foregroundStyle(XDialTheme.accent)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func moveMember(_ memberID: String, direction: Int) {
        guard let index = members.firstIndex(of: memberID) else { return }
        let destination = index + direction
        guard members.indices.contains(destination) else { return }
        members.swapAt(index, destination)
    }

    private func save() {
        errorMessage = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            errorMessage = "请填写线路组名称"
            return
        }

        let catalog = IOSTargetCatalog(library: store.library)
        for memberID in members {
            let info = memberInfo(memberID, catalog: catalog)
            if let problem = info.problem {
                errorMessage = "成员「\(info.title)」不可用：\(problem)。请先把它移除。"
                return
            }
        }
        if !followSourceID.isEmpty, !store.library.sources.contains(where: { $0.id == followSourceID }) {
            errorMessage = "自动收录的来源已不存在，请重新选择或改为「不自动收录」。"
            return
        }

        let resolvedMembers = effectiveMembers(catalog: catalog)
        if !isURLTest, !selectedDefault.isEmpty, !resolvedMembers.contains(selectedDefault) {
            errorMessage = "默认选中项「\(catalog.displayName(selectedDefault))」已不在成员里，请重新选择。"
            return
        }

        var parsedTolerance: UInt16?
        let cleanTestURL = testURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if isURLTest {
            let cleanTolerance = toleranceText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTolerance.isEmpty {
                guard let value = UInt16(cleanTolerance), value > 0 else {
                    errorMessage = "容差必须为大于 0 的整数 (1-65535 ms)"
                    return
                }
                parsedTolerance = value
            }
            if !cleanTestURL.isEmpty, cleanTestURL != (existingGroup?.testURL ?? ""),
               let problem = httpURLProblem(cleanTestURL, label: "Test URL") {
                errorMessage = problem
                return
            }
        }

        var group: XDialLineGroup
        if let existingGroup {
            group = existingGroup
        } else {
            // New group: a typed ID is used as is (`createGroup` rejects a clash); empty derives a free one.
            let typedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            group = XDialLineGroup(
                id: typedID.isEmpty ? store.suggestedObjectID(basedOn: cleanName, kind: .group) : typedID,
                name: cleanName
            )
        }
        let modeChanged = group.mode != mode
        group.name = cleanName
        group.mode = mode
        if (group.members ?? []) != members {
            group.members = members.isEmpty ? nil : members
        }
        updateText(&group.followSourceID, to: followSourceID)

        if isURLTest {
            // `selected` only means something for selector groups; drop it when it would dangle.
            if let selected = group.selected, modeChanged || !resolvedMembers.contains(selected) {
                group.selected = nil
            }
            updateText(&group.testURL, to: cleanTestURL)
            updateText(&group.interval, to: interval.trimmingCharacters(in: .whitespacesAndNewlines))
            if group.toleranceMS != parsedTolerance {
                group.toleranceMS = parsedTolerance
            }
        } else {
            // Test parameters are ignored for selector groups and left as they were.
            updateText(&group.selected, to: selectedDefault)
        }

        do {
            if existingGroup == nil {
                try store.createGroup(group)
            } else {
                try store.upsertGroup(group)
            }
            dismiss()
        } catch {
            errorMessage = editorSaveFailureMessage(error, store: store)
        }
    }
}

// MARK: - RuleSet Editor Sheet

private struct IOSRuleSetEditorSheet: View {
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
    /// "" = let the engine decide from the URL extension (`core/compiler` falls back to binary when it cannot tell).
    @State private var remoteFormat: String
    @State private var downloadDetour: String
    @State private var updateInterval: String
    @State private var showDetourPicker = false
    @State private var errorMessage: String?

    init(store: AppStore, existingRuleSet: XDialRuleSet?) {
        self.store = store
        self.existingRuleSet = existingRuleSet
        _id = State(initialValue: existingRuleSet?.id ?? "")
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
        _remoteFormat = State(initialValue: existingRuleSet?.format ?? "")
        _downloadDetour = State(initialValue: existingRuleSet?.downloadDetour ?? "")
        _updateInterval = State(initialValue: existingRuleSet?.updateInterval ?? "")
    }

    var body: some View {
        let catalog = IOSTargetCatalog(library: store.library)
        return NavigationStack {
            Form {
                Section("规则集基本信息") {
                    TextField(existingRuleSet == nil ? "规则集 ID（留空自动生成）" : "规则集 ID", text: $id)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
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
                    remoteSection(catalog: catalog)
                }
            }
            .sheet(isPresented: $showDetourPicker) {
                IOSExitPickerSheet(
                    title: "下载出口",
                    catalog: IOSTargetCatalog(library: store.library),
                    currentID: downloadDetour,
                    purpose: .downloadDetour
                ) { selected in
                    downloadDetour = selected
                }
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .navigationTitle(existingRuleSet == nil ? "新建规则集" : "编辑规则集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
    }

    private var inlineSection: some View {
        Section {
            multilineField("精确域名 (domains)", text: $domainsText)
            multilineField("域名后缀 (domain_suffixes)", text: $suffixesText)
            multilineField("域名关键词 (domain_keywords)", text: $keywordsText)
            multilineField("域名正则 (domain_regexes)，每行一条", text: $regexesText)
            multilineField("IP / CIDR (ip_cidrs)", text: $ipCIDRsText)
            TextField("端口（逗号分隔，例如 80, 443）", text: $portsText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("端口范围（逗号分隔，例如 1000:2000）", text: $portRangesText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("匹配条件")
        } footer: {
            Text("每行一条，也可以用逗号分隔。正则只按行拆分，表达式里的逗号（如 {1,3}）会原样保留。")
        }
    }

    private func remoteSection(catalog: IOSTargetCatalog) -> some View {
        Section {
            TextField("规则集 URL（.srs / .json）", text: $remoteURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Picker("格式", selection: $remoteFormat) {
                if !["", "binary", "source"].contains(remoteFormat) {
                    Text("\(remoteFormat)（原值）").tag(remoteFormat)
                }
                Text("自动（按扩展名）").tag("")
                Text("二进制 (.srs)").tag("binary")
                Text("源码 (.json)").tag("source")
            }
            IOSExitPickerRow(title: "下载出口", valueLabel: catalog.downloadDetourLabel(downloadDetour)) {
                showDetourPicker = true
            }
            if catalog.staleDownloadDetourLabel(downloadDetour) != nil {
                Label("下载出口已失效，请改选一个可用出口。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
            }
            TextField("更新周期（例如 1d，留空用默认）", text: $updateInterval)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("远程规则集")
        } footer: {
            Text("格式选「自动」时按网址扩展名判断（.srs 为二进制、.json 为源码），看不出来就按二进制处理。")
        }
    }

    private func multilineField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: text)
                .font(.system(.caption, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 54)
        }
    }

    private func save() {
        errorMessage = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            errorMessage = "请填写规则集名称"
            return
        }

        var rs: XDialRuleSet
        if let existingRuleSet {
            rs = existingRuleSet
        } else {
            // New rule set: a typed ID is used as is (`createRuleSet` rejects a clash); empty derives a free one.
            let typedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            rs = XDialRuleSet(
                id: typedID.isEmpty ? store.suggestedObjectID(basedOn: cleanName, kind: .ruleSet) : typedID,
                name: cleanName
            )
        }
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
            updateList(&rs.domains, to: parseMultiList(domainsText))
            updateList(&rs.domainSuffixes, to: parseMultiList(suffixesText))
            updateList(&rs.domainKeywords, to: parseMultiList(keywordsText))
            // Regexes may contain commas: one expression per line, never split on ",".
            updateList(&rs.domainRegexes, to: parseLineList(regexesText))
            updateList(&rs.ipCIDRs, to: parseMultiList(ipCIDRsText))
            if (rs.ports ?? []) != parsedPorts {
                rs.ports = parsedPorts.isEmpty ? nil : parsedPorts
            }
            updateList(&rs.portRanges, to: parseMultiList(portRangesText))
            rs.url = nil
            rs.format = nil
            rs.downloadDetour = nil
            rs.updateInterval = nil
        } else {
            let cleanURL = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if let problem = httpURLProblem(cleanURL, label: "规则集 URL") {
                errorMessage = problem
                return
            }
            let catalog = IOSTargetCatalog(library: store.library)
            if catalog.staleDownloadDetourLabel(downloadDetour) != nil {
                errorMessage = "下载出口已失效，请改选一个可用出口。"
                return
            }
            rs.url = cleanURL
            updateText(&rs.format, to: remoteFormat)
            updateText(&rs.downloadDetour, to: downloadDetour)
            updateText(&rs.updateInterval, to: updateInterval.trimmingCharacters(in: .whitespacesAndNewlines))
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
                try store.createRuleSet(rs)
            } else {
                try store.upsertRuleSet(rs)
            }
            dismiss()
        } catch {
            errorMessage = editorSaveFailureMessage(error, store: store)
        }
    }
}

// MARK: - Exit Picker

/// Form row that shows the chosen exit and opens the exit picker when tapped anywhere on the row.
private struct IOSExitPickerRow: View {
    let title: String
    let valueLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                Text(valueLabel)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)：\(valueLabel)")
    }
}


/// What an exit picker chooses for; decides which built-in entries are offered.
private enum IOSExitPickerPurpose {
    /// A scenario's fallback exit or a rule's exit: direct and block.
    case routeExit
    /// A rule set's download exit: "默认" (empty) and direct, never block.
    case downloadDetour
}

/// Searchable list of exits, opened on demand: built-ins, usable groups and enabled lines. A current value that
/// can no longer be used is listed on top as "已失效" so the user sees it and picks a replacement.
private struct IOSExitPickerSheet: View {
    let title: String
    let catalog: IOSTargetCatalog
    let currentID: String
    let purpose: IOSExitPickerPurpose
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private struct BuiltIn: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let keywords: String
    }

    private var builtIns: [BuiltIn] {
        switch purpose {
        case .routeExit:
            return [
                BuiltIn(id: XDialConstants.lineDirect, title: "直连", subtitle: "不经过任何线路", keywords: "direct"),
                BuiltIn(id: XDialConstants.lineBlock, title: "阻断", subtitle: "直接拒绝连接", keywords: "block reject")
            ]
        case .downloadDetour:
            return [
                BuiltIn(id: "", title: "默认", subtitle: "跟随引擎的默认下载方式", keywords: "default"),
                BuiltIn(id: XDialConstants.lineDirect, title: "直连", subtitle: "不经过任何线路", keywords: "direct")
            ]
        }
    }

    private var staleLabel: String? {
        switch purpose {
        case .routeExit: return catalog.staleRouteTargetLabel(currentID)
        case .downloadDetour: return catalog.staleDownloadDetourLabel(currentID)
        }
    }

    private static func matches(_ query: String, _ fields: String...) -> Bool {
        query.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let shownBuiltIns = builtIns.filter { Self.matches(query, $0.title, $0.keywords) }
        let shownGroups = catalog.usableGroups.filter { Self.matches(query, $0.name, $0.mode) }
        let shownLines = catalog.enabledLines.filter { Self.matches(query, $0.name, $0.type, $0.server ?? "") }
        return NavigationStack {
            List {
                if query.isEmpty, let staleLabel {
                    Section("当前选择") {
                        optionRow(id: currentID, title: staleLabel, subtitle: "请在下面改选一个可用的出口", isStale: true)
                    }
                }
                if !shownBuiltIns.isEmpty {
                    Section("内置") {
                        ForEach(shownBuiltIns) { item in
                            optionRow(id: item.id, title: item.title, subtitle: item.subtitle)
                        }
                    }
                }
                if !shownGroups.isEmpty {
                    Section("线路组 (\(shownGroups.count))") {
                        ForEach(shownGroups) { group in
                            optionRow(id: group.id, title: group.name, subtitle: group.mode)
                        }
                    }
                }
                if !shownLines.isEmpty {
                    Section("线路 (\(shownLines.count))") {
                        ForEach(shownLines) { line in
                            optionRow(
                                id: line.id,
                                title: line.name,
                                subtitle: line.server.map { "\(line.type) · \($0)" } ?? line.type
                            )
                        }
                    }
                }
                if shownBuiltIns.isEmpty && shownGroups.isEmpty && shownLines.isEmpty {
                    Text("没有匹配的出口。停用的线路和没有可用成员的线路组不会出现在这里。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索线路或线路组")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func optionRow(id: String, title: String, subtitle: String, isStale: Bool = false) -> some View {
        Button {
            if !isStale {
                onSelect(id)
            }
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(isStale ? XDialTheme.failed : Color.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if id == currentID {
                    Image(systemName: "checkmark")
                        .foregroundStyle(XDialTheme.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Routing Target Catalog

/// Which lines and groups can currently be used as an exit, mirroring `core/model` validation: enabled lines, and
/// groups that resolve to at least one enabled member without running into a reference cycle.
private struct IOSTargetCatalog {
    let lineByID: [String: XDialLine]
    let groupByID: [String: XDialLineGroup]
    let enabledLines: [XDialLine]
    let usableGroups: [XDialLineGroup]

    private let membersByGroup: [String: [String]]
    private let cyclicIDs: Set<String>
    private let usableGroupIDs: Set<String>

    init(library: XDialLibrary) {
        var lines: [String: XDialLine] = [:]
        var enabledBySource: [String: [XDialLine]] = [:]
        for line in library.lines {
            lines[line.id] = line
            if line.isEnabled, let sourceID = line.sourceID, !sourceID.isEmpty {
                enabledBySource[sourceID, default: []].append(line)
            }
        }
        var groups: [String: XDialLineGroup] = [:]
        var members: [String: [String]] = [:]
        for group in library.groups {
            groups[group.id] = group
            var resolved: [String] = []
            var seen = Set<String>()
            for member in group.members ?? [] where seen.insert(member).inserted {
                resolved.append(member)
            }
            if let followSourceID = group.followSourceID, !followSourceID.isEmpty {
                for line in enabledBySource[followSourceID] ?? [] where !seen.contains(line.id) {
                    if group.mode == XDialConstants.groupModeURLTest,
                       line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale {
                        continue
                    }
                    seen.insert(line.id)
                    resolved.append(line.id)
                }
            }
            members[group.id] = resolved
        }

        // Cycle detection across group membership and line detour chains (0 = new, 1 = on stack, 2 = clean, 3 = cyclic).
        var visitState: [String: Int] = [:]
        func reachesCycle(_ targetID: String) -> Bool {
            if targetID.isEmpty || targetID == XDialConstants.lineDirect || targetID == XDialConstants.lineBlock {
                return false
            }
            switch visitState[targetID] ?? 0 {
            case 1, 3: return true
            case 2: return false
            default: break
            }
            visitState[targetID] = 1
            var cyclic = false
            if let groupMembers = members[targetID] {
                for member in groupMembers where reachesCycle(member) {
                    cyclic = true
                }
            } else if let detour = lines[targetID]?.detourTargetID {
                cyclic = reachesCycle(detour)
            }
            visitState[targetID] = cyclic ? 3 : 2
            return cyclic
        }
        var cyclic = Set<String>()
        for group in library.groups where reachesCycle(group.id) {
            cyclic.insert(group.id)
        }

        var usableCache: [String: Bool] = [:]
        var usableStack = Set<String>()
        func hasEnabledMember(_ groupID: String) -> Bool {
            if let cached = usableCache[groupID] {
                return cached
            }
            guard let groupMembers = members[groupID], usableStack.insert(groupID).inserted else {
                return false
            }
            var result = false
            for member in groupMembers {
                if member == XDialConstants.lineDirect {
                    result = true
                } else if let line = lines[member] {
                    result = line.isEnabled
                } else if members[member] != nil {
                    result = hasEnabledMember(member)
                }
                if result {
                    break
                }
            }
            usableStack.remove(groupID)
            usableCache[groupID] = result
            return result
        }
        var usable = Set<String>()
        for group in library.groups where !cyclic.contains(group.id) && hasEnabledMember(group.id) {
            usable.insert(group.id)
        }

        self.lineByID = lines
        self.groupByID = groups
        self.membersByGroup = members
        self.cyclicIDs = cyclic
        self.usableGroupIDs = usable
        self.enabledLines = library.lines.filter(\.isEnabled)
        self.usableGroups = library.groups.filter { usable.contains($0.id) }
    }

    func displayName(_ targetID: String) -> String {
        switch targetID {
        case XDialConstants.lineDirect: return "直连"
        case XDialConstants.lineBlock: return "阻断"
        default: return lineByID[targetID]?.name ?? groupByID[targetID]?.name ?? targetID
        }
    }

    func isMissingTarget(_ targetID: String) -> Bool {
        if targetID.isEmpty || targetID == XDialConstants.lineDirect || targetID == XDialConstants.lineBlock {
            return false
        }
        return lineByID[targetID] == nil && groupByID[targetID] == nil
    }

    /// Why `targetID` cannot be used as a rule / fallback exit right now; nil when it is fine.
    func routeTargetProblem(_ targetID: String) -> String? {
        if targetID == XDialConstants.lineDirect || targetID == XDialConstants.lineBlock {
            return nil
        }
        if targetID.isEmpty {
            return "尚未选择"
        }
        if let line = lineByID[targetID] {
            return line.isEnabled ? nil : "线路已停用"
        }
        if groupByID[targetID] != nil {
            if cyclicIDs.contains(targetID) {
                return "线路组存在循环引用"
            }
            return usableGroupIDs.contains(targetID) ? nil : "线路组里没有可用成员"
        }
        return "已不存在"
    }

    func staleRouteTargetLabel(_ targetID: String) -> String? {
        guard let problem = routeTargetProblem(targetID) else { return nil }
        return targetID.isEmpty ? "未选择" : "已失效：\(displayName(targetID))（\(problem)）"
    }

    /// Text for the button that opens the exit picker: the chosen exit, or "已失效：…" when it can no longer be used.
    func exitLabel(_ targetID: String) -> String {
        if let stale = staleRouteTargetLabel(targetID) {
            return stale
        }
        switch targetID {
        case XDialConstants.lineDirect:
            return "直连"
        case XDialConstants.lineBlock:
            return "阻断"
        default:
            if let group = groupByID[targetID] {
                return "组：\(group.name)"
            }
            return "线：\(displayName(targetID))"
        }
    }

    /// Like `exitLabel` for a rule set's download exit, where "" means "默认".
    func downloadDetourLabel(_ targetID: String) -> String {
        if targetID.isEmpty {
            return "默认"
        }
        return staleDownloadDetourLabel(targetID) ?? exitLabel(targetID)
    }

    /// Same as `staleRouteTargetLabel` for a rule set's download exit, where "" means default and block is not allowed.
    func staleDownloadDetourLabel(_ targetID: String) -> String? {
        if targetID.isEmpty {
            return nil
        }
        if targetID == XDialConstants.lineBlock {
            return "已失效：阻断（不能用作下载出口）"
        }
        return staleRouteTargetLabel(targetID)
    }

    /// Whether following group members / line detours from `start` leads to `target`.
    func canReach(from start: String, target: String) -> Bool {
        var visited = Set<String>()
        var stack = [start]
        while let current = stack.popLast() {
            if current == target {
                return true
            }
            guard visited.insert(current).inserted else { continue }
            if let groupMembers = membersByGroup[current] {
                stack.append(contentsOf: groupMembers)
            } else if let detour = lineByID[current]?.detourTargetID {
                stack.append(detour)
            }
        }
        return false
    }
}

// MARK: - Editor Error Banner

/// Pins an editor sheet's validation / save error right under the navigation bar. A message placed at the end of a
/// long form ends up below the fold or behind the keyboard, which makes "保存" look like it did nothing.
private struct IOSEditorErrorBanner: ViewModifier {
    @Binding var message: String?

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            if let message {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.callout)
                    Text(message)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        self.message = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("关闭提示")
                }
                .foregroundStyle(XDialTheme.failed)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
                .overlay(alignment: .bottom) {
                    Divider()
                }
            }
        }
    }
}

// MARK: - Helpers

private struct IOSEditorValidationError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

/// Editors show a failed save in their own banner. For an ID clash the store also records the message in
/// `lastError`; drop that copy so the status bar does not repeat it once the sheet is closed.
@MainActor
private func editorSaveFailureMessage(_ error: Error, store: AppStore) -> String {
    if let storeError = error as? AppStoreError, case .objectIDConflict = storeError {
        store.clearError()
    }
    return error.localizedDescription
}

private func formattedSourceUpdateTime(_ source: XDialSource) -> String? {
    guard let updatedAt = source.updatedAt, updatedAt > 0 else {
        return nil
    }
    return Date(timeIntervalSince1970: TimeInterval(updatedAt)).formatted(date: .abbreviated, time: .shortened)
}

/// A pasted SSH private key ready for the keychain: line endings unified and surrounding blank space dropped,
/// while the line breaks inside stay (the PEM body has to remain multi-line). Throws when the armor lines are missing.
private func normalizedSSHPrivateKey(_ raw: String) throws -> String {
    let unified = raw
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !unified.isEmpty else {
        throw IOSEditorValidationError("请粘贴 SSH 私钥")
    }
    guard let begin = unified.range(of: "-----BEGIN"),
          let end = unified.range(of: "-----END"),
          begin.lowerBound < end.lowerBound else {
        throw IOSEditorValidationError("私钥格式不对：要包含 -----BEGIN … 和 -----END … 两行，请粘贴完整的私钥内容")
    }
    return unified + "\n"
}

/// The editors below only rewrite a stored optional when its effective value changed, so opening and saving an
/// object without touching a field leaves that field exactly as it was (absent stays absent).
private func updateFlag(_ stored: inout Bool?, to value: Bool) {
    if (stored ?? false) != value {
        stored = value ? true : nil
    }
}

private func updateText(_ stored: inout String?, to value: String) {
    if (stored ?? "") != value {
        stored = value.nilIfEmpty
    }
}

private func updateList(_ stored: inout [String]?, to value: [String]?) {
    if (stored ?? []) != (value ?? []) {
        stored = value
    }
}

private func sourceKindLabel(_ kind: String, hasURL: Bool) -> String {
    switch kind {
    case XDialConstants.sourceSubscription:
        return hasURL ? "订阅链接" : "订阅（未填链接）"
    case XDialConstants.sourceImported:
        return "文本 / 文件导入"
    case XDialConstants.sourceManual:
        return "手动添加"
    case XDialConstants.sourceSeed:
        return "内置"
    default:
        return kind.isEmpty ? "未指定" : kind
    }
}

/// Describes what is wrong with `raw` as an http(s) URL (empty, wrong scheme, no host); nil when it is usable.
private func httpURLProblem(_ raw: String, label: String) -> String? {
    guard !raw.isEmpty else {
        return "请填写\(label)"
    }
    if raw.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
        return "\(label)不能包含空格或换行"
    }
    guard let components = URLComponents(string: raw), let scheme = components.scheme?.lowercased() else {
        return "\(label)不是有效的网址，应以 http:// 或 https:// 开头"
    }
    guard scheme == "http" || scheme == "https" else {
        return "\(label)必须以 http:// 或 https:// 开头"
    }
    guard let host = components.host, !host.isEmpty else {
        return "\(label)缺少主机名"
    }
    return nil
}

/// WireGuard keys are 32 raw bytes in standard Base64.
private func isWireGuardKey(_ raw: String) -> Bool {
    Data(base64Encoded: raw)?.count == 32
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

/// One entry per line; commas are part of the entry (used for regular expressions).
private func parseLineList(_ raw: String) -> [String]? {
    let items = raw
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return items.isEmpty ? nil : items
}
