import SwiftUI
import UniformTypeIdentifiers

struct IOSConfigView: View {
    @Bindable var store: AppStore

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

    @State private var pendingCascadeDeleteSource: XDialSource?
    @State private var cascadeDeleteMessage = ""
    @State private var pendingDeleteRuleSet: XDialRuleSet?
    @State private var ruleSetDeleteMessage = ""

    @State private var errorMessage: String?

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
        let sourceNamesByID = query.isEmpty
            ? [:]
            : Dictionary(uniqueKeysWithValues: store.library.sources.map { ($0.id, $0.name) })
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
                if let errorMessage {
                    Section {
                        HStack {
                            Text(errorMessage)
                                .foregroundStyle(XDialTheme.failed)
                                .font(.callout)
                            Spacer()
                            Button("清除") {
                                self.errorMessage = nil
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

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
            .alert(
                "确认级联删除来源",
                isPresented: Binding(
                    get: { pendingCascadeDeleteSource != nil },
                    set: { isPresented in
                        if !isPresented {
                            pendingCascadeDeleteSource = nil
                            cascadeDeleteMessage = ""
                        }
                    }
                ),
                presenting: pendingCascadeDeleteSource
            ) { source in
                Button("取消", role: .cancel) {
                    pendingCascadeDeleteSource = nil
                    cascadeDeleteMessage = ""
                }
                Button("强制级联删除", role: .destructive) {
                    confirmCascadeDeleteSource(source)
                }
            } message: { source in
                Text("\(cascadeDeleteMessage)\n\n强制删除将移除来源「\(source.name)」及其关联线路、规则集与引用清理。")
            }
            .alert(
                "规则集正在被引用",
                isPresented: Binding(
                    get: { pendingDeleteRuleSet != nil },
                    set: { isPresented in
                        if !isPresented {
                            pendingDeleteRuleSet = nil
                            ruleSetDeleteMessage = ""
                        }
                    }
                ),
                presenting: pendingDeleteRuleSet
            ) { ruleSet in
                Button("取消", role: .cancel) {
                    pendingDeleteRuleSet = nil
                    ruleSetDeleteMessage = ""
                }
                Button("移除引用并删除", role: .destructive) {
                    confirmDeleteRuleSet(ruleSet)
                }
            } message: { _ in
                Text(ruleSetDeleteMessage)
            }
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
                                Text(source.kind)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let interval = source.autoUpdateIntervalMinutes, interval > 0 {
                                Text("自动刷新：每 \(interval) 分钟")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if source.url?.isEmpty == false {
                        Button("刷新") {
                            Task {
                                errorMessage = nil
                                do {
                                    _ = try await store.refreshSubscription(sourceID: source.id)
                                } catch {
                                    errorMessage = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isBusy)
                    }
                }
            }
            .onDelete(perform: deleteSources)
        } header: {
            Text("订阅来源 (\(store.library.sources.count))")
        }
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
            }
            .onDelete { offsets in
                deleteLines(offsets, in: linesToShow)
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
            }
            .onDelete(perform: deleteGroups)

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
            }
            .onDelete(perform: deleteRuleSets)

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
            id: "sc-\(UUID().uuidString.prefix(6).lowercased())",
            name: clean,
            icon: nil,
            finalLineID: XDialConstants.lineDirect
        )
        do {
            try store.upsertScenario(sc)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func handleImportedFile(_ result: Result<[URL], Error>) {
        errorMessage = nil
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
                        name: cleanName
                    )
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    private func deleteSources(_ offsets: IndexSet) {
        errorMessage = nil
        let targets = offsets.compactMap { index in
            store.library.sources.indices.contains(index) ? store.library.sources[index] : nil
        }
        for source in targets {
            do {
                try store.deleteSource(id: source.id, forceCascade: false)
                if lineSourceFilter == source.id {
                    lineSourceFilter = ""
                }
            } catch {
                store.clearError()
                pendingCascadeDeleteSource = source
                cascadeDeleteMessage = error.localizedDescription
                break
            }
        }
    }

    private func confirmCascadeDeleteSource(_ source: XDialSource) {
        errorMessage = nil
        do {
            try store.deleteSource(id: source.id, forceCascade: true)
            if lineSourceFilter == source.id {
                lineSourceFilter = ""
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        pendingCascadeDeleteSource = nil
        cascadeDeleteMessage = ""
    }

    private func deleteLines(_ offsets: IndexSet, in lines: [XDialLine]) {
        errorMessage = nil
        let ids = offsets.compactMap { index in
            lines.indices.contains(index) ? lines[index].id : nil
        }
        for id in ids {
            do {
                try store.deleteLine(id: id)
            } catch {
                errorMessage = error.localizedDescription
                break
            }
        }
    }

    private func deleteGroups(_ offsets: IndexSet) {
        errorMessage = nil
        let ids = offsets.compactMap { index in
            store.library.groups.indices.contains(index) ? store.library.groups[index].id : nil
        }
        for id in ids {
            do {
                try store.deleteGroup(id: id)
            } catch {
                errorMessage = error.localizedDescription
                break
            }
        }
    }

    private func deleteRuleSets(_ offsets: IndexSet) {
        errorMessage = nil
        let targets = offsets.compactMap { index in
            store.library.ruleSets.indices.contains(index) ? store.library.ruleSets[index] : nil
        }
        for rs in targets {
            let refs = store.library.referencesToRuleSet(rs.id)
            if !refs.isEmpty {
                pendingDeleteRuleSet = rs
                ruleSetDeleteMessage = "规则集「\(rs.name)」仍被 \(refs.joined(separator: "、")) 引用，是否移除引用规则并删除？"
                break
            }
            do {
                try store.deleteRuleSet(id: rs.id, removeReferencingRules: false)
            } catch {
                errorMessage = error.localizedDescription
                break
            }
        }
    }

    private func confirmDeleteRuleSet(_ ruleSet: XDialRuleSet) {
        errorMessage = nil
        do {
            try store.deleteRuleSet(id: ruleSet.id, removeReferencingRules: true)
        } catch {
            errorMessage = error.localizedDescription
        }
        pendingDeleteRuleSet = nil
        ruleSetDeleteMessage = ""
    }
}

// MARK: - Scenario Editor

private struct IOSScenarioEditorView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State var scenario: XDialScenario
    @State private var newRuleSetID = ""
    @State private var newTargetID = XDialConstants.lineDirect
    @State private var newRuleInvert = false
    @State private var showDeleteConfirm = false
    @State private var errorMessage: String?
    @State private var noticeMessage: String?
    @FocusState private var isNameFieldFocused: Bool

    var body: some View {
        let ruleSetNames = store.library.ruleSetNameMap()
        let ruleIndexByID = Dictionary(uniqueKeysWithValues: scenario.rules.enumerated().map { ($0.element.id, $0.offset) })
        return Form {
            Section("基本信息") {
                TextField("名称", text: $scenario.name)
                    .focused($isNameFieldFocused)

                Picker("图标", selection: Binding(
                    get: { ScenarioIconCatalog.pickerSelectionKey(for: scenario.icon) },
                    set: { nextKey in
                        scenario.icon = nextKey.isEmpty ? nil : nextKey
                    }
                )) {
                    let autoPreset = ScenarioIconCatalog.automaticPreset(name: scenario.name)
                    Label("自动（\(autoPreset.zhName)）", systemImage: autoPreset.symbol).tag("")
                    ForEach(ScenarioIconCatalog.presets) { item in
                        Label(item.zhName, systemImage: item.symbol).tag(item.id)
                    }
                }

                Picker("兜底出口", selection: $scenario.finalLineID) {
                    targetOptions()
                }
            }

            Section("规则列表（自上而下匹配）") {
                if scenario.rules.isEmpty {
                    Text("当前场景暂无规则，所有流量均走兜底出口。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(scenario.rules) { rule in
                        if let index = ruleIndexByID[rule.id] {
                            ruleRow(index: index, rule: rule, ruleSetNames: ruleSetNames)
                        }
                    }
                    .onMove { offsets, destination in
                        scenario.rules.move(fromOffsets: offsets, toOffset: destination)
                        save()
                    }
                    .onDelete { offsets in
                        scenario.rules.remove(atOffsets: offsets)
                        save()
                    }
                }

                if !store.library.ruleSets.isEmpty {
                    Picker("规则集", selection: $newRuleSetID) {
                        ForEach(store.library.ruleSets) { rs in
                            Text(rs.name).tag(rs.id)
                        }
                    }
                    Picker("目标出口", selection: $newTargetID) {
                        targetOptions()
                    }
                    Toggle("反选（不匹配该规则集时命中）", isOn: $newRuleInvert)
                    Button("添加规则") {
                        let rsID = newRuleSetID.isEmpty ? (store.library.ruleSets.first?.id ?? "") : newRuleSetID
                        guard !rsID.isEmpty else { return }
                        scenario.rules.append(
                            XDialScenarioRule(
                                ruleSetID: rsID,
                                lineID: newTargetID,
                                enabled: true,
                                invert: newRuleInvert ? true : nil
                            )
                        )
                        newRuleInvert = false
                        save()
                    }
                }
            }

            if store.library.scenarios.count > 1 {
                Section {
                    Button("删除此场景", role: .destructive) {
                        showDeleteConfirm = true
                    }
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(XDialTheme.failed)
                }
            } else if let noticeMessage {
                Section {
                    Text(noticeMessage).foregroundStyle(XDialTheme.connected)
                }
            }
        }
        .navigationTitle(scenario.name.isEmpty ? "编辑场景" : scenario.name)
        .toolbar {
            ToolbarItemGroup(placement: .confirmationAction) {
                EditButton()
                Button("保存") {
                    save(showFeedback: true, dismissKeyboard: true)
                }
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
        .alert("删除场景", isPresented: $showDeleteConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                do {
                    try store.deleteScenario(id: scenario.id)
                    dismiss()
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } message: {
            Text("确定要删除场景「\(scenario.name)」吗？此操作无法撤销。")
        }
    }

    @ViewBuilder
    private func ruleRow(index: Int, rule: XDialScenarioRule, ruleSetNames: [String: String]) -> some View {
        let rsName = ruleSetNames[rule.ruleSetID] ?? rule.ruleSetID
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle("启用", isOn: Binding(
                    get: { scenario.rules[index].isEnabled },
                    set: { isOn in
                        scenario.rules[index].enabled = isOn
                        save()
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
                    moveRule(from: index, direction: -1)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)

                Button {
                    moveRule(from: index, direction: 1)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.borderless)
                .disabled(index >= scenario.rules.count - 1)
            }

            HStack(spacing: 12) {
                Toggle("反选", isOn: Binding(
                    get: { scenario.rules[index].invert ?? false },
                    set: { isInvert in
                        scenario.rules[index].invert = isInvert ? true : nil
                        save()
                    }
                ))
                .font(.caption)
                .fixedSize()

                Spacer(minLength: 8)

                Picker("出口", selection: Binding(
                    get: { scenario.rules[index].lineID },
                    set: { nextTarget in
                        scenario.rules[index].lineID = nextTarget
                        save()
                    }
                )) {
                    targetOptions()
                }
                .labelsHidden()
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func targetOptions() -> some View {
        Text("直连").tag(XDialConstants.lineDirect)
        Text("阻断").tag(XDialConstants.lineBlock)
        ForEach(store.library.groups) { grp in
            Text("组：\(grp.name)").tag(grp.id)
        }
        ForEach(store.library.lines) { line in
            Text("线：\(line.name)").tag(line.id)
        }
    }

    private func moveRule(from index: Int, direction: Int) {
        let destination = index + direction
        guard scenario.rules.indices.contains(index), scenario.rules.indices.contains(destination) else { return }
        scenario.rules.swapAt(index, destination)
        save()
    }

    private func save(showFeedback: Bool = false, dismissKeyboard: Bool = false) {
        if dismissKeyboard {
            isNameFieldFocused = false
        }
        noticeMessage = nil
        var candidate = scenario
        candidate.name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.name.isEmpty else {
            errorMessage = "场景名称不能为空"
            if let persisted = store.library.scenarios.first(where: { $0.id == scenario.id }) {
                scenario = persisted
            }
            return
        }
        do {
            try store.upsertScenario(candidate)
            scenario = candidate
            errorMessage = nil
            if showFeedback {
                noticeMessage = "场景已保存"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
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

    init(store: AppStore, source: XDialSource) {
        self.store = store
        self.source = source
        _name = State(initialValue: source.name)
        _url = State(initialValue: source.url ?? "")
        _intervalText = State(initialValue: source.autoUpdateIntervalMinutes.map(String.init) ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("来源信息") {
                    LabeledContent("来源 ID", value: source.id)
                    LabeledContent("类型", value: source.kind)
                    TextField("名称", text: $name)
                    TextField("订阅 URL（可选）", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("自动刷新间隔（分钟，留空或 0 为关闭）", text: $intervalText)
                        .keyboardType(.numberPad)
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

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .navigationTitle("编辑订阅来源")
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

    private func save() {
        errorMessage = nil
        let cleanIntervalText = intervalText.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsedInterval: Int?
        if !cleanIntervalText.isEmpty {
            guard let minutes = Int(cleanIntervalText), minutes >= 0 else {
                errorMessage = "自动刷新间隔必须为非负整数"
                return
            }
            parsedInterval = minutes > 0 ? minutes : nil
        }

        var updated = source
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.url = url.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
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
                Toggle("仅导入线路（不自动生成分组与规则集）", isOn: $linesOnly)

                if let errorMessage {
                    Text(errorMessage).foregroundStyle(XDialTheme.failed)
                }
            }
            .navigationTitle("导入订阅")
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
        }
    }

    private func runImport() async {
        errorMessage = nil
        do {
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if useText {
                _ = try await store.importSubscriptionAsync(
                    content: Data(rawText.utf8),
                    name: cleanName,
                    sourceURL: nil,
                    linesOnly: linesOnly
                )
            } else {
                _ = try await store.importSubscription(
                    fromURL: url.trimmingCharacters(in: .whitespacesAndNewlines),
                    name: cleanName,
                    linesOnly: linesOnly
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
        let initialType = line?.type ?? XDialConstants.lineTypeVLESS

        _id = State(initialValue: line?.id ?? "line-\(UUID().uuidString.prefix(6).lowercased())")
        _name = State(initialValue: line?.name ?? "")
        _type = State(initialValue: initialType)
        _enabled = State(initialValue: line?.enabled ?? true)
        _server = State(initialValue: line?.server ?? "")
        _serverPortText = State(initialValue: line?.serverPort.map(String.init) ?? "443")
        _username = State(initialValue: line?.username ?? "")
        _method = State(initialValue: line?.method ?? "aes-256-gcm")
        _flow = State(initialValue: line?.flow ?? "")

        let storedCred = line?.credentialRef.flatMap { store.credentials[$0] } ?? ""
        if initialType == XDialConstants.lineTypeVMess || initialType == XDialConstants.lineTypeVLESS {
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
        } else if initialType == XDialConstants.lineTypeTailscale {
            _uuid = State(initialValue: "")
            _secretInput = State(initialValue: line?.tailscale?.authKeyRef.flatMap { store.credentials[$0] } ?? "")
        } else {
            _uuid = State(initialValue: line?.uuid ?? "")
            _secretInput = State(initialValue: storedCred)
        }

        let defaultTLS: Bool
        if let line {
            defaultTLS = line.tls?.enabled ?? (line.tls != nil)
        } else {
            defaultTLS = Self.defaultTLSEnabled(for: initialType)
        }
        _tlsEnabled = State(initialValue: defaultTLS)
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
        _ocCookieInput = State(initialValue: line?.openconnect?.cookieRef.flatMap { store.credentials[$0] } ?? "")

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

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
            }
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
    }

    @ViewBuilder
    private var proxySection: some View {
        Section("服务器与凭据") {
            TextField("服务器地址", text: $server)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("端口", text: $serverPortText)
                .keyboardType(.numberPad)

            if type == XDialConstants.lineTypeVMess || type == XDialConstants.lineTypeVLESS || type == XDialConstants.lineTypeTUIC {
                TextField("UUID", text: $uuid)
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
            if type == XDialConstants.lineTypeSOCKS || type == XDialConstants.lineTypeHTTP || type == XDialConstants.lineTypeSSH {
                TextField("用户名（可选）", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if type != XDialConstants.lineTypeVMess && type != XDialConstants.lineTypeVLESS {
                SecureField(type == XDialConstants.lineTypeTUIC ? "密码（可选，存于钥匙串）" : "密码 / 密钥（存于钥匙串）", text: $secretInput)
            }
        }

        Section("TLS 与传输层") {
            Toggle("启用 TLS", isOn: $tlsEnabled)
            if tlsEnabled {
                TextField("SNI (server_name)", text: $tlsServerName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("uTLS 指纹（可选，如 chrome）", text: $utlsFingerprint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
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
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } else if transportType == "grpc" {
                TextField("Service Name", text: $transportServiceName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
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
            TextField("Flavor（默认 anyconnect）", text: $ocFlavor)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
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
    private var tailscaleSection: some View {
        Section("Tailscale 端点") {
            TextField("设备主机名（可选）", text: $tsHostname)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Control URL（留空使用官方）", text: $tsControlURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField("Auth Key（留空则走浏览器扫码登录）", text: $secretInput)
            TextField("Exit Node（可选）", text: $tsExitNode)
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
        Section("WireGuard 端点") {
            TextField("本机地址 CIDR（逗号分隔）", text: $wgLocalAddressText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("私钥（存于钥匙串）", text: $wgPrivateKeyInput)
            TextField("Peer 服务器地址", text: $wgPeerServer)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Peer 端口", text: $wgPeerPortText)
                .keyboardType(.numberPad)
            TextField("Peer 公钥", text: $wgPeerPublicKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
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
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPortText = serverPortText.trimmingCharacters(in: .whitespacesAndNewlines)

        let parsedServerPort: UInt16?
        if type == XDialConstants.lineTypeTailscale || type == XDialConstants.lineTypeWireGuard {
            parsedServerPort = nil
        } else if type == XDialConstants.lineTypeOpenConnect {
            if cleanPortText.isEmpty {
                parsedServerPort = nil
            } else if let p = UInt16(cleanPortText), p > 0 {
                parsedServerPort = p
            } else {
                errorMessage = "请输入有效的端口号 (1-65535)"
                return
            }
        } else {
            guard let p = UInt16(cleanPortText), p > 0 else {
                errorMessage = "请输入有效的端口号 (1-65535)"
                return
            }
            parsedServerPort = p
        }

        var nextLib = store.library
        var nextCreds = store.credentials

        var line = existingLine ?? XDialLine(id: cleanID, name: cleanName, type: type)
        line.id = cleanID
        line.name = cleanName
        line.type = type
        line.enabled = enabled
        line.server = (type == XDialConstants.lineTypeTailscale || type == XDialConstants.lineTypeWireGuard)
            ? nil
            : cleanServer.nilIfEmpty
        line.serverPort = parsedServerPort
        let usesUsername = type == XDialConstants.lineTypeSOCKS
            || type == XDialConstants.lineTypeHTTP
            || type == XDialConstants.lineTypeSSH
            || type == XDialConstants.lineTypeOpenConnect
        line.username = usesUsername ? username.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil
        line.method = type == XDialConstants.lineTypeShadowsocks
            ? method.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            : nil
        line.flow = type == XDialConstants.lineTypeVLESS
            ? flow.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            : nil
        if type != XDialConstants.lineTypeHysteria2 {
            line.obfsType = nil
            line.obfsPasswordRef = nil
            line.upMbps = nil
            line.downMbps = nil
        }

        // Preserve non-edited TLS (`reality`, `alpn`, `certificatePEM`) and Transport (`host`, `headers`, `maxEarlyData`, `earlyDataHeaderName`),
        // as well as `line.multiplex` and `line.extra` inherited from `existingLine`.
        if line.isEndpoint {
            line.tls = nil
            line.transport = nil
        } else {
            if tlsEnabled {
                var nextTLS = existingLine?.tls ?? XDialTLSOptions()
                nextTLS.enabled = true
                nextTLS.serverName = tlsServerName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                nextTLS.insecure = tlsInsecure ? true : nil
                nextTLS.utlsFingerprint = utlsFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                line.tls = nextTLS
            } else {
                line.tls = nil
            }

            if transportType.isEmpty {
                line.transport = nil
            } else {
                var nextTransport = existingLine?.transport ?? XDialTransportOptions(type: transportType)
                nextTransport.type = transportType
                if transportType == "ws" || transportType == "http" || transportType == "httpupgrade" {
                    nextTransport.path = transportPath.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    nextTransport.serviceName = nil
                } else if transportType == "grpc" {
                    nextTransport.serviceName = transportServiceName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    nextTransport.path = nil
                } else {
                    nextTransport.path = nil
                    nextTransport.serviceName = nil
                }
                line.transport = nextTransport
            }
        }

        // Unify UUID vs credentialRef for VMess / VLESS / TUIC / proxy / OpenConnect.
        let cleanUUID = uuid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = secretInput.trimmingCharacters(in: .whitespacesAndNewlines)

        if type == XDialConstants.lineTypeVMess || type == XDialConstants.lineTypeVLESS {
            if cleanUUID.isEmpty {
                line.uuid = nil
                line.credentialRef = nil
            } else if let existingRef = existingLine?.credentialRef?.nilIfEmpty,
                      existingLine?.uuid?.nilIfEmpty == nil {
                line.uuid = nil
                line.credentialRef = existingRef
                nextCreds[existingRef] = cleanUUID
            } else {
                line.uuid = cleanUUID
                line.credentialRef = nil
            }
        } else if type == XDialConstants.lineTypeTUIC {
            if !cleanSecret.isEmpty {
                line.uuid = cleanUUID.nilIfEmpty
                let ref = existingLine?.credentialRef?.nilIfEmpty ?? "line:\(cleanID):secret"
                line.credentialRef = ref
                nextCreds[ref] = cleanSecret
            } else if cleanUUID.isEmpty {
                line.uuid = nil
                line.credentialRef = nil
            } else if let existingRef = existingLine?.credentialRef?.nilIfEmpty,
                      existingLine?.uuid?.nilIfEmpty == nil {
                line.uuid = nil
                line.credentialRef = existingRef
                nextCreds[existingRef] = cleanUUID
            } else {
                line.uuid = cleanUUID
                line.credentialRef = nil
            }
        } else if type == XDialConstants.lineTypeTailscale || type == XDialConstants.lineTypeWireGuard {
            line.uuid = nil
            line.credentialRef = nil
        } else {
            line.uuid = nil
            if !cleanSecret.isEmpty {
                let ref = existingLine?.credentialRef?.nilIfEmpty ?? "line:\(cleanID):secret"
                line.credentialRef = ref
                nextCreds[ref] = cleanSecret
            } else {
                line.credentialRef = nil
            }
        }

        if type == XDialConstants.lineTypeOpenConnect {
            var oc = existingLine?.openconnect ?? XDialOpenConnectOptions()
            oc.flavor = ocFlavor.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "anyconnect"
            oc.authGroup = ocAuthGroup.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            oc.noUDP = ocNoUDP ? true : nil
            oc.tokenMode = ocTokenMode.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            oc.domains = parseCommaList(ocDomainsText)
            if let totp = totpSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let ref = oc.totpCredentialRef?.nilIfEmpty ?? "line:\(cleanID):totp"
                oc.totpCredentialRef = ref
                nextCreds[ref] = totp
            } else {
                oc.totpCredentialRef = nil
            }
            if let cookie = ocCookieInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let ref = oc.cookieRef?.nilIfEmpty ?? "line:\(cleanID):cookie"
                oc.cookieRef = ref
                nextCreds[ref] = cookie
            } else {
                oc.cookieRef = nil
            }
            line.openconnect = oc
        } else {
            line.openconnect = nil
        }

        if type == XDialConstants.lineTypeTailscale {
            line.wireguard = nil
            var ts = existingLine?.tailscale ?? XDialTailscaleOptions()
            ts.controlURL = tsControlURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ts.hostname = tsHostname.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ts.acceptRoutes = tsAcceptRoutes
            ts.exitNode = tsExitNode.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ts.exitNodeAllowLAN = tsExitNodeAllowLAN
            ts.ephemeral = tsEphemeral
            ts.domains = parseCommaList(tsDomainsText)

            if !cleanSecret.isEmpty {
                let ref = ts.authKeyRef?.nilIfEmpty ?? "line:\(cleanID):ts-auth"
                ts.authKeyRef = ref
                nextCreds[ref] = cleanSecret
            } else {
                ts.authKeyRef = nil
            }
            line.tailscale = ts
        } else if type == XDialConstants.lineTypeWireGuard {
            line.tailscale = nil
            let cleanWGPort = wgPeerPortText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let peerPort = UInt16(cleanWGPort), peerPort > 0 else {
                errorMessage = "请输入有效的 Peer 端口号 (1-65535)"
                return
            }

            var wg = existingLine?.wireguard ?? XDialWireGuardOptions(
                localAddress: ["10.0.0.2/32"],
                privateKeyRef: "line:\(cleanID):wg-priv",
                peers: []
            )
            wg.localAddress = parseCommaList(wgLocalAddressText) ?? ["10.0.0.2/32"]

            if let priv = wgPrivateKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let privRef = wg.privateKeyRef.isEmpty ? "line:\(cleanID):wg-priv" : wg.privateKeyRef
                wg.privateKeyRef = privRef
                nextCreds[privRef] = priv
            } else {
                wg.privateKeyRef = ""
            }

            var firstPeer = wg.peers.first ?? XDialWireGuardPeer(
                server: "",
                serverPort: 51820,
                publicKey: "",
                allowedIPs: ["0.0.0.0/0", "::/0"]
            )
            firstPeer.server = wgPeerServer.trimmingCharacters(in: .whitespacesAndNewlines)
            firstPeer.serverPort = peerPort
            firstPeer.publicKey = wgPeerPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if firstPeer.allowedIPs == nil || firstPeer.allowedIPs?.isEmpty == true {
                firstPeer.allowedIPs = ["0.0.0.0/0", "::/0"]
            }
            if wg.peers.isEmpty {
                wg.peers = [firstPeer]
            } else {
                wg.peers[0] = firstPeer
            }
            line.wireguard = wg
        } else {
            line.tailscale = nil
            line.wireguard = nil
        }

        if let index = nextLib.lines.firstIndex(where: { $0.id == line.id }) {
            nextLib.lines[index] = line
        } else {
            nextLib.lines.append(line)
        }

        // Prune old credential keys from `existingLine` that are no longer referenced anywhere in `nextLib`.
        if let oldLine = existingLine {
            let stillReferenced = nextLib.lines.reduce(into: Set<String>()) { acc, item in
                acc.formUnion(item.credentialRefs)
            }
            for ref in oldLine.credentialRefs where !stillReferenced.contains(ref) {
                nextCreds.removeValue(forKey: ref)
            }
        }

        do {
            try store.saveLibrary(nextLib, credentials: nextCreds)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Group Editor Sheet

private struct IOSGroupEditorSheet: View {
    @Bindable var store: AppStore
    let existingGroup: XDialLineGroup?
    @Environment(\.dismiss) private var dismiss

    @State private var id: String
    @State private var name: String
    @State private var mode: String
    @State private var selectedMembers: Set<String>
    @State private var followSourceID: String
    @State private var selectedDefault: String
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
        _selectedDefault = State(initialValue: existingGroup?.selected ?? "")
        _testURL = State(initialValue: existingGroup?.testURL ?? "https://www.gstatic.com/generate_204")
        _interval = State(initialValue: existingGroup?.interval ?? "5m")
        _toleranceText = State(initialValue: existingGroup?.toleranceMS.map(String.init) ?? "50")
    }

    private var orderedExplicitMembers: [String] {
        let disallowedTypes: Set<String> = mode == XDialConstants.groupModeURLTest
            ? [XDialConstants.lineTypeOpenConnect, XDialConstants.lineTypeTailscale]
            : []
        let lineByID = Dictionary(uniqueKeysWithValues: store.library.lines.map { ($0.id, $0) })

        return ([XDialConstants.lineDirect] + store.library.lines.map(\.id))
            .filter { memberID in
                guard selectedMembers.contains(memberID) else { return false }
                if mode == XDialConstants.groupModeURLTest && memberID == XDialConstants.lineDirect {
                    return false
                }
                if let line = lineByID[memberID], disallowedTypes.contains(line.type) {
                    return false
                }
                return true
            }
    }

    private var effectiveCandidateMembers: [String] {
        var out = orderedExplicitMembers
        var seen = Set(out)
        if !followSourceID.isEmpty {
            for line in store.library.lines where line.sourceID == followSourceID && line.isEnabled {
                if mode == XDialConstants.groupModeURLTest &&
                    (line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale) {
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
        NavigationStack {
            Form {
                Section("线路组信息") {
                    TextField("组 ID", text: $id)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(existingGroup != nil)
                    TextField("名称", text: $name)
                    Picker("模式", selection: $mode) {
                        Text("手动选择 (selector)").tag(XDialConstants.groupModeSelector)
                        Text("自动测速 (urltest)").tag(XDialConstants.groupModeURLTest)
                    }
                    .onChange(of: mode) { _, _ in
                        reconcileMembersAndSelection()
                    }
                    Picker("自动收录来源", selection: $followSourceID) {
                        Text("不自动收录").tag("")
                        ForEach(store.library.sources) { source in
                            Text(source.name).tag(source.id)
                        }
                    }
                    .onChange(of: followSourceID) { _, _ in
                        reconcileMembersAndSelection()
                    }
                }

                if mode == XDialConstants.groupModeSelector {
                    let candidates = effectiveCandidateMembers
                    Section("默认选中") {
                        Picker("默认出口", selection: $selectedDefault) {
                            Text("自动（首个成员）").tag("")
                            ForEach(candidates, id: \.self) { memberID in
                                Text(store.library.displayName(forTargetID: memberID)).tag(memberID)
                            }
                        }
                    }
                } else {
                    Section("测速参数") {
                        TextField("Test URL", text: $testURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("间隔（例如 5m）", text: $interval)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("容差 (ms)", text: $toleranceText)
                            .keyboardType(.numberPad)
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
                        Text(errorMessage).foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .navigationTitle(existingGroup == nil ? "新建线路组" : "编辑线路组")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .onAppear {
                reconcileMembersAndSelection()
            }
        }
    }

    private func memberToggleRow(id: String, title: String) -> some View {
        Toggle(title, isOn: Binding(
            get: { selectedMembers.contains(id) },
            set: { isOn in
                if isOn {
                    selectedMembers.insert(id)
                } else {
                    selectedMembers.remove(id)
                }
                reconcileMembersAndSelection()
            }
        ))
    }

    private func reconcileMembersAndSelection() {
        if mode == XDialConstants.groupModeURLTest {
            selectedMembers.remove(XDialConstants.lineDirect)
            for line in store.library.lines where
                line.type == XDialConstants.lineTypeOpenConnect || line.type == XDialConstants.lineTypeTailscale {
                selectedMembers.remove(line.id)
            }
            selectedDefault = ""
            return
        }
        if !selectedDefault.isEmpty && !effectiveCandidateMembers.contains(selectedDefault) {
            selectedDefault = ""
        }
    }

    private func save() {
        errorMessage = nil
        reconcileMembersAndSelection()
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let orderedMembers = orderedExplicitMembers
        let resolvedSelected: String? = (mode == XDialConstants.groupModeSelector && effectiveCandidateMembers.contains(selectedDefault))
            ? selectedDefault.nilIfEmpty
            : nil

        var parsedTolerance: UInt16?
        if mode == XDialConstants.groupModeURLTest {
            let cleanTolerance = toleranceText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTolerance.isEmpty {
                guard let value = UInt16(cleanTolerance), value > 0 else {
                    errorMessage = "容差必须为大于 0 的整数 (1-65535 ms)"
                    return
                }
                parsedTolerance = value
            }
        }

        let group = XDialLineGroup(
            id: cleanID,
            name: cleanName,
            mode: mode,
            members: orderedMembers.isEmpty ? nil : orderedMembers,
            followSourceID: followSourceID.nilIfEmpty,
            selected: resolvedSelected,
            testURL: mode == XDialConstants.groupModeURLTest ? testURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            interval: mode == XDialConstants.groupModeURLTest ? interval.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            toleranceMS: parsedTolerance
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
        _portRangesText = State(initialValue: (existingRuleSet?.portRanges ?? []).joined(separator: ", "))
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
                    Section("匹配条件（每行或逗号分隔）") {
                        multilineField("精确域名 (domains)", text: $domainsText)
                        multilineField("域名后缀 (domain_suffixes)", text: $suffixesText)
                        multilineField("域名关键词 (domain_keywords)", text: $keywordsText)
                        multilineField("域名正则 (domain_regexes)", text: $regexesText)
                        multilineField("IP / CIDR (ip_cidrs)", text: $ipCIDRsText)
                        TextField("端口（逗号分隔，例如 80, 443）", text: $portsText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("端口范围（逗号分隔，例如 1000:2000）", text: $portRangesText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } else {
                    Section("远程规则集") {
                        TextField("规则集 URL（.srs / .json）", text: $remoteURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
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
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(XDialTheme.failed)
                    }
                }
            }
            .navigationTitle(existingRuleSet == nil ? "新建规则集" : "编辑规则集")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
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

        var parsedPorts: [UInt16] = []
        if kind == XDialConstants.ruleSetInline, let tokens = parseMultiList(portsText) {
            for token in tokens {
                guard let port = UInt16(token), port > 0 else {
                    errorMessage = "无效端口号：\(token)"
                    return
                }
                parsedPorts.append(port)
            }
        }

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
            ports: kind == XDialConstants.ruleSetInline ? (parsedPorts.isEmpty ? nil : parsedPorts) : nil,
            portRanges: kind == XDialConstants.ruleSetInline ? parseMultiList(portRangesText) : nil,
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
