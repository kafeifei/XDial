import SwiftUI
import UniformTypeIdentifiers

struct IOSConfigView: View {
    @Bindable var store: AppStore
    /// Errors raised from the list itself go to the root-level status bar so they stay visible on every tab.
    @Binding var actionError: String?
    /// Bumped by the home tab's "去填写": show just the lines whose password / key has to be entered again.
    var missingCredentialsFocusRequest = 0

    @State private var showImportSheet = false
    @State private var showFileImporter = false
    /// A picked file waiting in the import form for its name / options and the final "导入".
    @State private var pendingFileImport: IOSImportedFile?
    @State private var editingSource: XDialSource?
    @State private var editingLine: LineSheetTarget?
    @State private var editingGroup: GroupSheetTarget?
    @State private var editingRuleSet: RuleSetSheetTarget?
    @State private var showNewScenarioAlert = false
    @State private var newScenarioName = ""

    @State private var lineSearchText = ""
    @State private var lineTypeFilter = ""
    @State private var lineSourceFilter = ""
    /// Show only the lines whose password / key has to be entered again (after the credentials were reset).
    @State private var linesMissingCredentialsOnly = false
    @State private var handledMissingCredentialsFocusRequest = 0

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

    private static let missingCredentialsRowID = "lines-missing-credentials"

    private func focusLinesMissingCredentialsIfRequested(_ proxy: ScrollViewProxy) {
        guard missingCredentialsFocusRequest != handledMissingCredentialsFocusRequest else { return }
        handledMissingCredentialsFocusRequest = missingCredentialsFocusRequest
        linesMissingCredentialsOnly = true
        Task { @MainActor in
            // After the filtered rows are laid out.
            await Task.yield()
            withAnimation {
                proxy.scrollTo(Self.missingCredentialsRowID, anchor: .top)
            }
        }
    }

    private var showsLineFilterBar: Bool {
        store.library.lines.count > 10
    }

    private func visibleLines(missingCredentialIDs: Set<String>) -> [XDialLine] {
        if linesMissingCredentialsOnly, !missingCredentialIDs.isEmpty {
            return store.library.lines.filter { missingCredentialIDs.contains($0.id) }
        }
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
                || line.typeDisplayName.localizedCaseInsensitiveContains(query)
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
            ScrollViewReader { proxy in
                List {
                    sourcesSection
                    scenariosSection
                    linesSection
                    groupsSection
                    ruleSetsSection
                }
                // On appear too: the tab may be built only now, already holding the request.
                .onAppear { focusLinesMissingCredentialsIfRequested(proxy) }
                .onChange(of: missingCredentialsFocusRequest) { _, _ in
                    focusLinesMissingCredentialsIfRequested(proxy)
                }
            }
            .navigationTitle("配置")
            .sheet(isPresented: $showImportSheet) {
                IOSSubscriptionImportSheet(store: store)
            }
            .sheet(item: $pendingFileImport) { file in
                IOSSubscriptionImportSheet(store: store, file: file)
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

            // Same form as the URL / text import: picking a file only fills it in, nothing is imported before
            // "导入" is pressed there (which is also where a busy store is explained).
            Button {
                showFileImporter = true
            } label: {
                Label("从本地文件导入订阅 / 配置", systemImage: "doc.badge.plus")
            }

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
                                Text(source.kindDisplayName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if (source.autoUpdateIntervalMinutes ?? 0) > 0 {
                                IOSSourceAutoUpdateLine(store: store, source: source)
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
        }
    }

    /// The fallback exit by name ("" is direct), with what is wrong with it when it can no longer be used.
    private static func fallbackExitName(_ scenario: XDialScenario, in library: XDialLibrary) -> String {
        let targetID = scenario.finalLineID.isEmpty ? XDialConstants.lineDirect : scenario.finalLineID
        // A target that left the library has no name; its internal ID is never shown.
        guard let name = library.knownTargetName(targetID) else {
            return IOSTargetCatalog.deletedExitName
        }
        guard let reason = library.exitAvailability(forTargetID: targetID).reason else {
            return name
        }
        return "已失效：\(name)（\(reason)）"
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
                            Text("兜底出口：\(Self.fallbackExitName(scenario, in: store.library)) · \(scenario.ruleCountSummary)")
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
        // Lines that reference a password / key the keychain no longer holds (after "清除已保存的密码并继续").
        let missingCredentialIDs = Set(store.linesMissingCredentials.map(\.id))
        let showsOnlyMissing = linesMissingCredentialsOnly && !missingCredentialIDs.isEmpty
        let linesToShow = visibleLines(missingCredentialIDs: missingCredentialIDs)
        return Section {
            if !missingCredentialIDs.isEmpty {
                HStack(spacing: 8) {
                    Label("\(missingCredentialIDs.count) 条线路需重新填写密码或密钥", systemImage: "key.slash")
                        .font(.callout)
                        .foregroundStyle(XDialTheme.connecting)
                    Spacer(minLength: 8)
                    Button(showsOnlyMissing ? "显示全部" : "只看这些") {
                        linesMissingCredentialsOnly = !showsOnlyMissing
                    }
                    .font(.callout.weight(.semibold))
                    .buttonStyle(.borderless)
                }
                .id(Self.missingCredentialsRowID)
            }

            if showsLineFilterBar && !showsOnlyMissing {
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
                                Button(XDialConstants.lineTypeDisplayName(lineType)) { lineTypeFilter = lineType }
                            }
                        } label: {
                            Label(lineTypeFilter.isEmpty ? "类型：全部" : "类型：\(XDialConstants.lineTypeDisplayName(lineTypeFilter))", systemImage: "line.3.horizontal.decrease.circle")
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
                                if missingCredentialIDs.contains(line.id) {
                                    Text("需重新填写密码")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(XDialTheme.connecting.opacity(0.15), in: Capsule())
                                        .foregroundStyle(XDialTheme.connecting)
                                }
                            }
                            Text("\(line.typeDisplayName)\(line.server.map { " · \($0)\(line.serverPort.map { ":\($0)" } ?? "")" } ?? "")")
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
            if (showsLineFilterBar || showsOnlyMissing) && linesToShow.count != store.library.lines.count {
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
                            Text("\(group.modeDisplayName) · 成员 \(effectiveCount)\(group.followSourceID != nil ? "（自动收录）" : "")")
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
            return "\(rs.kindDisplayName) · \(rs.url ?? "未填地址")"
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
        return parts.isEmpty ? "\(rs.kindDisplayName) · 没有条件" : "\(rs.kindDisplayName) · " + parts.joined(separator: " · ")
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
        if let problem = XDialEditorValidation.problems(for: sc, in: store.library, isNew: true).firstMessage {
            actionError = problem
            return
        }
        do {
            try store.createScenario(sc)
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Reads the picked file (the picker's access to it does not outlive this call) and opens the import form
    /// with it. The import itself only happens when the user confirms there.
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
                    let baseName = url.deletingPathExtension().lastPathComponent
                    pendingFileImport = IOSImportedFile(
                        fileName: url.lastPathComponent,
                        suggestedName: baseName.isEmpty ? "本地导入" : baseName,
                        data: data
                    )
                } catch {
                    actionError = "读取文件失败：\(error.localizedDescription)"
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

// MARK: - Source Row Helpers

/// A file picked for import, already read into memory.
private struct IOSImportedFile: Identifiable {
    let id = UUID()
    let fileName: String
    let suggestedName: String
    let data: Data
}

/// One line about a source's automatic update: how often, and when this source is next due. The time is the
/// store's own (`nextSubscriptionAutoUpdateDate(forSourceID:)`, which includes the 15-minute floor); while the store
/// backs off after a failed attempt (`subscriptionAutoUpdateRetryDate(forSourceID:)`) it is called "下次重试".
/// Re-evaluated every half minute so "即将更新" shows up without a tap.
private struct IOSSourceAutoUpdateLine: View {
    let store: AppStore
    let source: XDialSource

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let schedule = describe(now: context.date)
            Text(schedule.text)
                .font(.caption2)
                .foregroundStyle(schedule.isProblem ? XDialTheme.failed : Color.secondary)
        }
    }

    private func describe(now: Date) -> (text: String, isProblem: Bool) {
        // A library written by an older build or by hand may hold less than the floor; the store then runs at
        // the floor, so that is what gets described.
        let floorMinutes = Int(AppStore.subscriptionAutoUpdateMinimumInterval / 60)
        let minutes = max(source.autoUpdateIntervalMinutes ?? 0, floorMinutes)
        guard let next = store.nextSubscriptionAutoUpdateDate(forSourceID: source.id) else {
            // With an interval set, the store has no due date only when there is no http(s) link to download.
            return ("设了每 \(minutes) 分钟自动更新，但没有可下载的订阅链接，不会执行", true)
        }
        let prefix = "每 \(minutes) 分钟自动更新（App 打开时）"
        // Backing off after a failed attempt: the next run is that retry unless the regular schedule comes later.
        let isRetry = store.subscriptionAutoUpdateRetryDate(forSourceID: source.id).map { next <= $0 } ?? false
        if next <= now {
            return ("\(prefix) · \(isRetry ? "即将重试" : "即将更新")", false)
        }
        let label = isRetry ? "下次重试" : "下次"
        return ("\(prefix) · \(label) \(next.formatted(date: .abbreviated, time: .shortened))", false)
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
///
/// A save writes the whole scenario. So when the library's copy changes while there are unsaved edits (a
/// subscription update rewrote its rules, a forced delete rewrote an exit), the user is told and decides which
/// side wins; when it is deleted, the draft stays and can be saved as a new scenario.
private struct IOSScenarioEditorView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    /// Changes when a draft whose scenario was deleted is saved as a new one.
    @State private var scenarioID: String
    @State private var draft: XDialScenario
    /// The scenario as currently stored in the library (what "还原" goes back to).
    @State private var baseline: XDialScenario
    /// The library's copy the draft's edits were made on: the `original` of the shared three-way merge
    /// (`XDialEditorMerge.mergingScenario`). It moves with the library while nothing is unsaved, and when the draft is
    /// rebased onto a newer copy.
    @State private var editBase: XDialScenario
    /// The library's copy changed under unsaved edits and the user has not said yet which side wins.
    @State private var hasUnresolvedExternalUpdate = false
    /// The scenario was deleted from the library while this editor held unsaved edits.
    @State private var isDeletedElsewhere = false
    @State private var showExternalUpdateDialog = false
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
    /// A save was refused by the shared rules: from then on the problems are worked out live and shown next to the
    /// inputs, until there are none left.
    @State private var showsProblems = false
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
        _scenarioID = State(initialValue: scenario.id)
        _draft = State(initialValue: scenario)
        _baseline = State(initialValue: scenario)
        _editBase = State(initialValue: scenario)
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

    /// What the shared scenario rules say about the draft as it would be saved.
    private func draftProblems() -> [XDialEditorProblem] {
        var candidate = draft
        candidate.name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return XDialEditorValidation.problems(for: candidate, in: store.library)
    }

    var body: some View {
        let catalog = IOSTargetCatalog(library: store.library)
        let ruleSetNames = store.library.ruleSetNameMap()
        let problems = showsProblems ? draftProblems() : []
        return Form {
            statusSection
            basicsSection(catalog: catalog, problems: problems)
            rulesSection(catalog: catalog, ruleSetNames: ruleSetNames, problems: problems)
            addRuleSection(catalog: catalog)

            if store.library.scenarios.count > 1, !isDeletedElsewhere {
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
                Button(isDeletedElsewhere ? "另存" : "保存") {
                    save()
                }
                .disabled(!isDirty && !isDeletedElsewhere)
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
            libraryCopyChanged(to: persisted)
        }
        .onChange(of: problems.isEmpty) { _, isEmpty in
            if isEmpty, showsProblems {
                // Everything the refused save complained about has been fixed.
                showsProblems = false
                errorMessage = nil
            }
        }
        .confirmationDialog("此场景已在别处更新", isPresented: $showExternalUpdateDialog, titleVisibility: .visible) {
            Button("保留我的修改并保存") {
                hasUnresolvedExternalUpdate = false
                save()
            }
            Button("用最新的（放弃我的修改）", role: .destructive) {
                revert()
            }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("这一页已换成最新的内容，只保留了你改过的部分。保存时你改过的以你的为准（规则列表算一处：改过就整体用你的），其余用刚更新的。")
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
        .confirmationDialog("放弃修改？", isPresented: $showDiscardConfirm, titleVisibility: .visible) {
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

    /// The library's copy of this scenario changed or went away (subscription update, forced delete, …). Our own
    /// save lands here as well, by then with nothing unsaved.
    private func libraryCopyChanged(to persisted: XDialScenario?) {
        // On the way out (the scenario was deleted from this very page, or the edits were discarded).
        guard !isClosing else { return }
        guard let persisted else {
            if isDirty {
                // Unsaved work must not vanish with the scenario: keep the draft and say what happened.
                isDeletedElsewhere = true
                hasUnresolvedExternalUpdate = false
            } else if !isDeletedElsewhere {
                close()
            }
            return
        }
        let hadUnsavedEdits = isDirty || isDeletedElsewhere
        isDeletedElsewhere = false
        baseline = persisted
        guard hadUnsavedEdits else {
            // Nothing of the user's at stake: just follow the library.
            draft = persisted
            editBase = persisted
            return
        }
        // Unsaved edits stay, rebased onto the new copy: what was changed here is laid over it, everything else
        // shows the library's latest (shared three-way merge). Where both sides changed the same thing, the edits
        // here win on save, so that still needs a decision (unless nothing of the user's is left to save).
        draft = XDialEditorMerge.mergingScenario(original: editBase, edited: draft, current: persisted)
        editBase = persisted
        hasUnresolvedExternalUpdate = Self.comparable(draft) != Self.comparable(persisted)
    }

    /// Unsaved edits sit on top of a copy the library has replaced since, and nobody has decided yet which wins.
    private var needsExternalUpdateDecision: Bool {
        hasUnresolvedExternalUpdate && isDirty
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
        if isDeletedElsewhere {
            deletedElsewhereSection
        } else if needsExternalUpdateDecision {
            externalUpdateSection
        }
        if isDirty || errorMessage != nil || noticeMessage != nil {
            Section {
                if isDirty, !isDeletedElsewhere {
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
                if let errorMessage, !showsProblems {
                    // Problems found by the shared rules are shown next to the inputs instead.
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(XDialTheme.failed)
                } else if let noticeMessage, !isDirty {
                    Text(noticeMessage)
                        .font(.callout)
                        .foregroundStyle(XDialTheme.connected)
                }
            } footer: {
                if isDirty, !isDeletedElsewhere {
                    Text("改动只在本页暂存，点右上角「保存」才写入配置库；点「取消」或「还原」可放弃。")
                }
            }
        }
    }

    /// The library's copy changed under unsaved edits: one of the two has to give way.
    private var externalUpdateSection: some View {
        Section {
            Label("此场景已在别处更新", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(XDialTheme.connecting)
            Button("用最新的（放弃我的修改）", role: .destructive) {
                revert()
            }
            Button("保留我的修改") {
                hasUnresolvedExternalUpdate = false
            }
        } footer: {
            Text("你编辑期间，配置库里的这个场景被改过了（比如订阅自动更新）。这一页已换成最新的内容，只保留了你改过的部分；保存时你改过的以你的为准（规则列表算一处：改过就整体用你的）。请先选一个。")
        }
    }

    /// The scenario is gone from the library but the draft is still here.
    private var deletedElsewhereSection: some View {
        Section {
            Label("此场景已在别处被删除", systemImage: "trash.slash.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(XDialTheme.failed)
            Button("另存为新场景") {
                saveAsNewScenario()
            }
            Button("放弃修改", role: .destructive) {
                close()
            }
        } footer: {
            Text("配置库里已经没有这个场景了，你的修改还留在这一页。可以把它另存为一个新场景，或者放弃。")
        }
    }

    private func basicsSection(catalog: IOSTargetCatalog, problems: [XDialEditorProblem]) -> some View {
        // An empty fallback is "direct" to the compiler and to the shared rules.
        let fallbackID = draft.finalLineID.isEmpty ? XDialConstants.lineDirect : draft.finalLineID
        return Section("基本信息") {
            TextField("名称", text: $draft.name)
                .focused($isNameFieldFocused)
            IOSFieldProblemRows(problems: problems, fields: [.objectID, .name])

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

            IOSExitPickerRow(title: "兜底出口", valueLabel: catalog.exitLabel(fallbackID)) {
                isNameFieldFocused = false
                exitPicker = .fallback
            }
            // Live hint until a refused save shows the shared rules' own words for it.
            if !problems.contains(where: { $0.field == .finalTarget }), let reason = catalog.unavailableReason(fallbackID) {
                staleHint("兜底出口已失效：\(reason)。请改选一个可用出口。")
            }
            IOSFieldProblemRows(problems: problems, fields: [.finalTarget])
        }
    }

    private func rulesSection(
        catalog: IOSTargetCatalog,
        ruleSetNames: [String: String],
        problems: [XDialEditorProblem]
    ) -> some View {
        Section("规则列表（自上而下匹配）") {
            IOSFieldProblemRows(problems: problems, fields: [.rules])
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
        // A rule set that left the library has no name; its internal ID is never shown.
        let rsName = knownRuleSetName ?? "已删除的规则集"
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
            if let reason = catalog.unavailableReason(rule.lineID) {
                // A stopped rule does not route anything; only an exit that is gone altogether blocks the save.
                staleHint(rule.isEnabled || catalog.isMissingTarget(rule.lineID)
                    ? "出口已失效：\(reason)。请改选一个可用出口。"
                    : "出口已失效：\(reason)。这条规则停用着，暂不影响保存；启用前请改选出口。")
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

    /// Drops the draft for what the library holds now ("还原", and "用最新的" after a change made elsewhere).
    private func revert() {
        isNameFieldFocused = false
        draft = baseline
        editBase = baseline
        hasUnresolvedExternalUpdate = false
        showsProblems = false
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
        if isDeletedElsewhere {
            saveAsNewScenario()
            return
        }
        if needsExternalUpdateDecision {
            // Saving overwrites what changed elsewhere: ask first.
            showExternalUpdateDialog = true
            return
        }
        guard let current = store.library.scenarios.first(where: { $0.id == scenarioID }) else {
            // Gone this very moment (the change notification is still on its way).
            saveAsNewScenario()
            return
        }
        var edited = draft
        edited.name = edited.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only what was changed on this page goes over the scenario as the library holds it now.
        let candidate = XDialEditorMerge.mergingScenario(original: editBase, edited: edited, current: current)

        let problems = XDialEditorValidation.problems(for: candidate, in: store.library)
        guard problems.isEmpty else {
            refuse(problems)
            return
        }
        do {
            try store.upsertScenario(candidate)
            draft = candidate
            baseline = candidate
            editBase = candidate
            showsProblems = false
            errorMessage = nil
            noticeMessage = store.connectionPhase.isConnected && store.hasPendingRuntimeChanges
                ? "场景已保存。当前连接仍在用旧配置，点底部「立即应用」后生效。"
                : "场景已保存"
        } catch {
            errorMessage = error.localizedDescription
            showSaveFailure = true
        }
    }

    /// The scenario this draft belonged to was deleted: store the draft under a new ID and keep editing that one.
    private func saveAsNewScenario() {
        isNameFieldFocused = false
        noticeMessage = nil
        var candidate = draft
        candidate.name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.id = store.suggestedObjectID(basedOn: candidate.name, kind: .scenario)
        let problems = XDialEditorValidation.problems(for: candidate, in: store.library, isNew: true)
        guard problems.isEmpty else {
            refuse(problems)
            return
        }
        do {
            try store.createScenario(candidate)
            scenarioID = candidate.id
            draft = candidate
            baseline = candidate
            editBase = candidate
            isDeletedElsewhere = false
            hasUnresolvedExternalUpdate = false
            showsProblems = false
            errorMessage = nil
            noticeMessage = "已另存为新场景「\(candidate.name)」。要用它，到「连接」页的网络场景里切换。"
        } catch {
            errorMessage = editorSaveFailureMessage(error, store: store)
            showSaveFailure = true
        }
    }

    /// A save the shared scenario rules (`XDialEditorValidation.problems(for:)`) refused: every problem goes next to
    /// its input, and the alert says what to fix first.
    private func refuse(_ problems: [XDialEditorProblem]) {
        showsProblems = true
        errorMessage = problems.summary
        showSaveFailure = true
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
    /// A save was refused by the shared rules: the problems are worked out live and shown next to the inputs.
    @State private var showsProblems = false
    @State private var confirmDiscard = false

    /// Name, link or interval differ from what the sheet opened with.
    private var hasUnsavedChanges: Bool {
        name != source.name
            || url != (source.url ?? "")
            || intervalText != (source.autoUpdateIntervalMinutes.map(String.init) ?? "")
    }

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

    /// The source as the library holds it right now. `source` is only what the sheet was opened with: a refresh
    /// that finishes while the sheet is open moves `updatedAt` and the warnings on.
    private var currentSource: XDialSource? {
        store.library.sources.first { $0.id == source.id }
    }

    var body: some View {
        let shown = currentSource ?? source
        let problems = showsProblems ? checkedDraft().problems : []
        return NavigationStack {
            Form {
                if currentSource == nil {
                    IOSDeletedElsewhereNotice(kindName: "来源")
                }
                Section {
                    LabeledContent("来源 ID", value: source.id)
                    LabeledContent(
                        "类型",
                        value: XDialConstants.sourceKindDisplayName(Self.resolvedKind(shown.kind, hasURL: hasURL), hasURL: hasURL)
                    )
                    IOSFieldProblemRows(problems: problems, fields: [.objectID, .kind])
                    TextField("名称", text: $name)
                    IOSFieldProblemRows(problems: problems, fields: [.name])
                    TextField("订阅链接（https://…，可留空）", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    IOSFieldProblemRows(problems: problems, fields: [.url])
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
                        IOSFieldProblemRows(problems: problems, fields: [.autoUpdateInterval])
                    } header: {
                        Text("自动更新间隔（分钟，App 打开时检查，\(XDialEditorValidation.autoUpdateMinimumMinutes)–\(XDialEditorValidation.autoUpdateMaximumMinutes)）")
                    } footer: {
                        Text("只在 App 运行或回到前台时检查是否到期，App 没打开期间不会后台更新。")
                    }
                }

                if formattedSourceUpdateTime(shown) != nil
                    || (shown.autoUpdateIntervalMinutes ?? 0) > 0
                    || store.subscriptionAutoUpdateErrors[source.id] != nil {
                    Section("更新状态") {
                        if let updated = formattedSourceUpdateTime(shown) {
                            LabeledContent("上次更新", value: updated)
                        }
                        if currentSource != nil, (shown.autoUpdateIntervalMinutes ?? 0) > 0 {
                            IOSSourceAutoUpdateLine(store: store, source: shown)
                        }
                        if let failure = store.subscriptionAutoUpdateErrors[source.id] {
                            Text("上次自动更新失败：\(failure)")
                                .font(.callout)
                                .foregroundStyle(XDialTheme.failed)
                        }
                    }
                }

                if let warnings = shown.importWarnings, !warnings.isEmpty {
                    // Warnings only (what needs attention); the notes of the import are the section below.
                    Section("导入警告（\(warnings.count) 条）") {
                        ForEach(warnings, id: \.self) { warning in
                            Text(warning)
                                .font(.caption)
                                .foregroundStyle(XDialTheme.connecting)
                        }
                    }
                }

                // What this source's latest import / refresh did, while the store still has it unread: neutral, never
                // counted with the warnings. Not kept on the source.
                if let notes = store.lastSubscriptionNotes, notes.sourceID == source.id, !notes.notes.isEmpty {
                    Section {
                        ForEach(Array(notes.notes.enumerated()), id: \.offset) { _, note in
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("提示（\(notes.notes.count) 条）")
                    } footer: {
                        Text("只是说明这次导入或刷新做了什么，不需要处理。")
                    }
                }
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .onChange(of: problems) { _, current in
                guard showsProblems else { return }
                if current.isEmpty {
                    // Everything the refused save complained about has been fixed.
                    showsProblems = false
                    errorMessage = nil
                } else {
                    // The banner follows what is still wrong.
                    errorMessage = editorProblemsBannerText(current)
                }
            }
            .navigationTitle("编辑订阅来源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if hasUnsavedChanges {
                            confirmDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
        .modifier(IOSDiscardChangesGuard(
            hasUnsavedChanges: hasUnsavedChanges,
            isConfirming: $confirmDiscard,
            message: "这个来源的改动还没有保存，离开后会丢失。",
            onDiscard: { dismiss() }
        ))
    }

    /// `core/subscription` marks a source "subscription" when it has a URL and "imported" when it does not;
    /// keep that pairing when the link is added or removed here. Manual / seed sources keep their kind.
    private static func resolvedKind(_ kind: String, hasURL: Bool) -> String {
        switch kind {
        case XDialConstants.sourceSubscription, XDialConstants.sourceImported, "":
            return hasURL ? XDialConstants.sourceSubscription : XDialConstants.sourceImported
        default:
            return kind
        }
    }

    /// The source as a save would write it, and what the shared source rules say about it. Written on top of the
    /// source as the library holds it NOW, and only where something was changed here: writing back the copy this
    /// sheet was opened with would undo a refresh that finished meanwhile (its `updatedAt` and warnings would be
    /// the old ones again, and the source would at once be "due"). `nil` when the source is gone.
    private func checkedDraft() -> (source: XDialSource?, problems: [XDialEditorProblem]) {
        guard let current = currentSource else {
            return (nil, [])
        }
        // The form over the copy the sheet opened with; the shared three-way merge then lays only what was changed
        // here over the library's source (its refresh bookkeeping always follows the library).
        var edited = source
        var problems: [XDialEditorProblem] = []
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)

        // Only read while there is a link (the field is hidden otherwise and a link-less source keeps no interval).
        var parsedInterval: Int?
        if !cleanURL.isEmpty {
            switch XDialEditorValidation.normalizedAutoUpdateMinutes(intervalText) {
            case .success(let minutes):
                parsedInterval = minutes
            case .failure(let problem):
                problems.append(problem)
                parsedInterval = source.autoUpdateIntervalMinutes
            }
        }

        if cleanName != source.name {
            edited.name = cleanName
        }
        if cleanURL != (source.url ?? "") {
            edited.url = cleanURL.nilIfEmpty
        }
        let openedInterval = source.autoUpdateIntervalMinutes.flatMap { $0 > 0 ? $0 : nil }
        if parsedInterval != openedInterval {
            edited.autoUpdateIntervalMinutes = parsedInterval
        }
        var updated = XDialEditorMerge.mergingSource(original: source, edited: edited, current: current)
        let resultHasURL = !(updated.url ?? "").isEmpty
        if !resultHasURL {
            // No link means nothing to fetch: drop the interval instead of leaving a stale value behind.
            updated.autoUpdateIntervalMinutes = nil
        }
        updated.kind = Self.resolvedKind(updated.kind, hasURL: resultHasURL)

        let typedFields = Set(problems.map(\.field))
        problems += XDialEditorValidation.problems(for: updated, in: store.library)
            .filter { !typedFields.contains($0.field) }
        return (updated, problems)
    }

    private func save() {
        errorMessage = nil
        let checked = checkedDraft()
        guard let updated = checked.source else {
            errorMessage = "这个来源已经不在配置库里了（在别处被删除），无法保存。"
            return
        }
        guard checked.problems.isEmpty else {
            showsProblems = true
            errorMessage = editorProblemsBannerText(checked.problems)
            return
        }
        do {
            try store.upsertSource(updated)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Subscription Import Sheet

/// One form for all three ways in: a link, pasted text, or a file picked beforehand (`file`). Nothing is
/// imported until "导入" is pressed here.
private struct IOSSubscriptionImportSheet: View {
    @Bindable var store: AppStore
    let file: IOSImportedFile?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var url = ""
    @State private var rawText = ""
    @State private var useText = false
    @State private var linesOnly = false
    /// This sheet's own import is running (`store.isBusy` alone is also true for someone else's refresh).
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var confirmDiscard = false

    /// Something was typed or switched beyond what the form opened with (a picked file alone is not input: it
    /// can be picked again).
    private var hasUnsavedChanges: Bool {
        name != (file?.suggestedName ?? "")
            || !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || linesOnly
    }

    init(store: AppStore, file: IOSImportedFile? = nil) {
        self.store = store
        self.file = file
        _name = State(initialValue: file?.suggestedName ?? "")
    }

    private var hasRequiredInput: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if file != nil {
            return true
        }
        let payload = useText ? rawText : url
        return !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static let activationNote = "配置库里还只有未改动的默认场景时，导入后会自动选用导入的结果；否则不改当前选中的场景。"

    var body: some View {
        NavigationStack {
            Form {
                if let file {
                    fileSection(file)
                } else {
                    linkOrTextSection
                }

                Section {
                    Toggle("仅导入线路", isOn: $linesOnly)
                } footer: {
                    Text(linesOnly
                        ? "只导入线路，并生成两个默认线路组（手动选择 / 自动选优）；不导入订阅自带的线路组、规则集和场景。"
                        : "除了线路，还会导入订阅自带的线路组和分流规则（规则集），并创建一个可直接使用的同名场景。")
                }

                if store.isBusy && !isImporting {
                    Section {
                        Label("正在进行另一项导入或刷新，等它完成后才能导入。", systemImage: "hourglass")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .navigationTitle(file == nil ? "导入订阅" : "导入文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if hasUnsavedChanges {
                            confirmDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isImporting ? "导入中..." : "导入") {
                        Task { await runImport() }
                    }
                    .disabled(!hasRequiredInput || store.isBusy)
                }
            }
            .onChange(of: useText) { _, _ in
                errorMessage = nil
            }
        }
        // An import under way finishes (or fails) in this sheet: it is not swiped away meanwhile either.
        .interactiveDismissDisabled(isImporting)
        .modifier(IOSDiscardChangesGuard(
            hasUnsavedChanges: hasUnsavedChanges,
            isConfirming: $confirmDiscard,
            message: "填写的导入内容还没有导入，离开后会丢失。",
            onDiscard: { dismiss() }
        ))
    }

    private func fileSection(_ file: IOSImportedFile) -> some View {
        Section {
            TextField("来源名称", text: $name)
            LabeledContent("文件", value: file.fileName)
            LabeledContent("大小", value: file.data.count.formatted(.byteCount(style: .file)))
        } footer: {
            Text("文件内容只导入这一次，之后不能刷新。" + Self.activationNote)
        }
    }

    private var linkOrTextSection: some View {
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
                + Self.activationNote)
        }
    }

    private func runImport() async {
        errorMessage = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only the input of the selected way in is used; the others never leak into the source.
        var content: Data?
        var cleanURL = ""
        if let file {
            content = file.data
        } else if useText {
            content = Data(rawText.utf8)
        } else {
            cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
            if let problem = XDialEditorValidation.httpURLProblem(cleanURL, label: "订阅链接") {
                errorMessage = problem
                return
            }
        }

        isImporting = true
        defer { isImporting = false }
        do {
            if let content {
                _ = try await store.importSubscriptionAsync(
                    content: content,
                    name: cleanName,
                    sourceURL: nil,
                    linesOnly: linesOnly,
                    activateAfterImport: true
                )
            } else {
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
    /// The line's secrets as they were when the sheet opened: a secret that was not retyped is not written back,
    /// so one a subscription update rotated meanwhile survives the save.
    private let openedSecrets: [String: String]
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

    /// Switching protocols emptied a password / UUID / key that had been filled in; said out loud in the form.
    @State private var clearedCredentialsOnTypeChange = false
    /// References of optional secrets the keychain had lost when the sheet opened that the user gave up with
    /// "不再使用" (`lostSecretNote`): saving drops them (`clearedReferences` of the shared merge, matched by name; a
    /// value typed into the field again wins). Emptied when the protocol changes: it was said about that protocol.
    @State private var clearedSecretRefs: Set<String> = []
    /// The kind of TLS block the SNI / insecure / fingerprint inputs currently describe. It stays put while a
    /// protocol without TLS is selected, so going there and back does not lose what was typed.
    @State private var tlsInputsFamily: TLSFamily

    @State private var errorMessage: String?
    /// A save was refused by the shared rules: from then on the problems are worked out live and shown next to the
    /// inputs, until there are none left.
    @State private var showsProblems = false
    /// The form as it was when the sheet appeared; any difference is unsaved input.
    @State private var openedForm: [String]?
    @State private var confirmDiscard = false

    /// In the order of the protocol picker; shown by their shared display names.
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

    /// Shadowsocks and the transport-capable protocols read `multiplex`.
    private static func readsMultiplex(_ lineType: String) -> Bool {
        lineType == XDialConstants.lineTypeShadowsocks || supportsTransport(lineType)
    }

    /// Which `tls` block a protocol reads. The proxy protocols share one (SNI, fingerprint, …); OpenConnect uses
    /// the block for its gateway certificate; the rest read none. Settings never cross from one kind to another.
    private enum TLSFamily {
        case proxy
        case openConnect
        case none
    }

    private static func tlsFamily(_ lineType: String) -> TLSFamily {
        if lineType == XDialConstants.lineTypeOpenConnect {
            return .openConnect
        }
        return tlsMode(for: lineType) == .unsupported ? .none : .proxy
    }

    /// What the UUID / password inputs start with for `type`: the stored secret of `line` (a line of that very
    /// protocol), or nothing. A stored SSH private key is never loaded into an input.
    private static func credentialInputs(
        for line: XDialLine?,
        type: String,
        credentials: [String: String]
    ) -> (uuid: String, secret: String, sshUsesPrivateKey: Bool) {
        let storedCred = line?.credentialRef.flatMap { credentials[$0] } ?? ""
        switch type {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            // The compiler prefers the inline `uuid` and falls back to the credential.
            return (line?.uuid?.nilIfEmpty ?? storedCred, "", false)
        case XDialConstants.lineTypeTUIC:
            if let explicitUUID = line?.uuid?.nilIfEmpty {
                return (explicitUUID, storedCred, false)
            }
            return (storedCred, "", false)
        case XDialConstants.lineTypeTailscale, XDialConstants.lineTypeWireGuard:
            return ("", "", false)
        case XDialConstants.lineTypeSSH:
            // `core/compiler` treats an SSH credential containing "-----BEGIN" as a private key, anything else
            // as a password. A key is multi-line and must not be shown: it never goes into the password field.
            let isKey = storedCred.contains("-----BEGIN")
            return ("", isKey ? "" : storedCred, isKey)
        default:
            return ("", storedCred, false)
        }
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

    /// Whether the TLS switch starts on. A line that already is a TLS-capable proxy keeps its state when the
    /// protocol changes to another one of them (its `tls` block is carried over on save).
    private static func initialTLSEnabled(existingLine: XDialLine?, type: String) -> Bool {
        if tlsMode(for: type) == .forced {
            return true
        }
        if let existingLine {
            switch tlsMode(for: existingLine.type) {
            case .forced:
                return true
            case .optional:
                return effectiveTLSEnabled(existingLine.tls)
            case .unsupported:
                break
            }
        }
        return defaultTLSEnabled(for: type)
    }

    init(store: AppStore, existingLine: XDialLine?) {
        self.store = store
        self.existingLine = existingLine
        let line = existingLine
        let initialType = line?.type ?? XDialConstants.lineTypeVLESS

        var opened: [String: String] = [:]
        for ref in line?.credentialRefs ?? [] {
            if let value = store.credentials[ref] {
                opened[ref] = value
            }
        }
        self.openedSecrets = opened

        _id = State(initialValue: line?.id ?? "")
        _name = State(initialValue: line?.name ?? "")
        _type = State(initialValue: initialType)
        _enabled = State(initialValue: line?.enabled ?? true)
        _server = State(initialValue: line?.server ?? "")
        // A new line starts with the protocol's usual port where it has one; never filled in at save time.
        _serverPortText = State(
            initialValue: line?.serverPort.map(String.init)
                ?? (line == nil ? XDialEditorValidation.defaultPortText(forLineType: initialType) : "")
        )
        _username = State(initialValue: line?.username ?? "")
        _method = State(initialValue: line?.method ?? (line == nil ? "aes-256-gcm" : ""))
        _flow = State(initialValue: line?.flow ?? "")

        let credentialInputs = Self.credentialInputs(for: line, type: initialType, credentials: store.credentials)
        _uuid = State(initialValue: credentialInputs.uuid)
        _secretInput = State(initialValue: credentialInputs.secret)
        _sshUsesPrivateKey = State(initialValue: credentialInputs.sshUsesPrivateKey)

        _tlsInputsFamily = State(initialValue: Self.tlsFamily(initialType))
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
        // Worked out on every change once a save was refused, or while the opened line misses secrets: a lost secret
        // this form has no input for (a pre-shared key, a Hysteria2 obfuscation password) is listed from the start.
        let checkedProblems = showsProblems || openedWithLostSecrets ? checkedDraft().problems : []
        let problems = showsProblems ? checkedProblems : []
        return NavigationStack {
            Form {
                if existingLine != nil, currentLine == nil {
                    IOSDeletedElsewhereNotice(
                        kindName: "线路",
                        message: "这条线路已经不在配置库里了（被订阅刷新移除，或在别处删掉了）。保存时将另存为一条新的手动线路：换一个新的 ID，不再属于原来的订阅，填写的内容和密码都会带过去。"
                            + (openedWithLostSecrets ? "钥匙串里已经丢失的密码或密钥带不过去，仍要重新填写（可选的也可以点「不再使用」）。" : "")
                    )
                }
                Section("基本信息") {
                    TextField(existingLine == nil ? "线路 ID（留空自动生成）" : "线路 ID", text: $id)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(existingLine != nil)
                    IOSFieldProblemRows(problems: problems, fields: [.objectID])
                    TextField("显示名称", text: $name)
                    IOSFieldProblemRows(problems: problems, fields: [.name])
                    Picker("协议类型", selection: $type) {
                        ForEach(Self.supportedLineTypes, id: \.self) { lineType in
                            Text(XDialConstants.lineTypeDisplayName(lineType)).tag(lineType)
                        }
                    }
                    .onChange(of: type) { previousType, nextType in
                        protocolChanged(from: previousType, to: nextType)
                    }
                    IOSFieldProblemRows(problems: problems, fields: [.type])
                    Toggle("启用该线路", isOn: $enabled)
                }

                otherProblemsSection(showsProblems ? problems : checkedProblems.filter(Self.isLostSecretProblem))
                protocolChangeNotes

                if type == XDialConstants.lineTypeOpenConnect {
                    openConnectSection(problems)
                    openConnectTLSSection
                } else if type == XDialConstants.lineTypeTailscale {
                    tailscaleSection(problems)
                } else if type == XDialConstants.lineTypeWireGuard {
                    wireGuardSection(problems)
                } else {
                    proxySection(problems)
                    tlsSection(problems)
                    transportSection(problems)
                }
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .onChange(of: problems) { _, current in
                guard showsProblems else { return }
                if current.isEmpty {
                    // Everything the refused save complained about has been fixed.
                    showsProblems = false
                    errorMessage = nil
                } else {
                    // The banner follows what is still wrong.
                    errorMessage = editorProblemsBannerText(current)
                }
            }
            .navigationTitle(existingLine == nil ? "新建线路" : "编辑线路")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if hasUnsavedChanges {
                            confirmDiscard = true
                        } else {
                            close()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
        .onAppear {
            if openedForm == nil {
                openedForm = formFingerprint
            }
        }
        .modifier(IOSDiscardChangesGuard(
            hasUnsavedChanges: hasUnsavedChanges,
            isConfirming: $confirmDiscard,
            message: existingLine == nil ? "这条新线路还没有保存，离开后填写的内容会丢失。" : "这条线路的改动还没有保存，离开后会丢失。",
            onDiscard: { close() }
        ))
    }

    /// Closes the sheet with every secret input emptied first, so Password AutoFill has nothing to offer to save in
    /// "保存密码？" (see `proxyCredentialInput`). The fields are emptied one run-loop turn before the sheet goes; the
    /// inputs are not read any more by then (a save has already handed its values to the store). A swipe-down is only
    /// possible without unsaved input, and secrets the sheet merely shows were never offered for saving (measured).
    private func close() {
        secretInput = ""
        totpSecretInput = ""
        ocCookieInput = ""
        tsAuthKeyInput = ""
        wgPrivateKeyInput = ""
        Task { @MainActor in
            await Task.yield()
            dismiss()
        }
    }

    /// Every input of the form, secrets included; compared with how the sheet opened.
    private var formFingerprint: [String] {
        let flags = [
            enabled, tlsEnabled, tlsInsecure, ocNoUDP, tsAcceptRoutes, tsExitNodeAllowLAN, tsEphemeral,
            sshUsesPrivateKey, isReplacingSSHKey
        ].map { $0 ? "1" : "0" }.joined()
        return [
            id, name, type, flags, server, serverPortText, username, secretInput, uuid, method, flow,
            tlsServerName, utlsFingerprint, transportType, transportPath, transportServiceName,
            ocFlavor, ocAuthGroup, ocTokenMode, ocDomainsText, totpSecretInput, ocCookieInput,
            tsControlURL, tsHostname, tsExitNode, tsDomainsText, tsAuthKeyInput,
            wgLocalAddressText, wgPrivateKeyInput, wgPeerServer, wgPeerPortText, wgPeerPublicKey, wgAllowedIPsText,
            sshPrivateKeyInput, clearedSecretRefs.sorted().joined(separator: "\n")
        ]
    }

    private var hasUnsavedChanges: Bool {
        guard let openedForm else { return false }
        return openedForm != formFingerprint
    }

    /// The line as the library holds it right now. `existingLine` is only what the sheet was opened with.
    private var currentLine: XDialLine? {
        guard let existingLine else { return nil }
        return store.library.lines.first { $0.id == existingLine.id }
    }

    /// What a save builds on (`currentLine`); the opened copy only stands in once the line is gone.
    private var storedLine: XDialLine? {
        currentLine ?? existingLine
    }

    /// A different protocol never inherits secrets: the password / UUID / key inputs are emptied (a Trojan
    /// password must not quietly become an SSH password), and so are TLS inputs that belong to another kind of
    /// TLS block. Going back to the protocol the line is stored with reloads what is stored.
    private func protocolChanged(from previousType: String, to nextType: String) {
        errorMessage = nil
        // The usual port of the old protocol follows the protocol; a port the user typed stays.
        serverPortText = XDialEditorValidation.portTextAfterTypeChange(serverPortText, from: previousType, to: nextType)
        let stored = storedLine
        let returnsToStoredType = stored?.type == nextType

        let hadCredentialInput = !secretInput.isEmpty || !uuid.isEmpty || !sshPrivateKeyInput.isEmpty
        let inputs = Self.credentialInputs(
            for: returnsToStoredType ? stored : nil,
            type: nextType,
            credentials: store.credentials
        )
        uuid = inputs.uuid
        secretInput = inputs.secret
        sshUsesPrivateKey = inputs.sshUsesPrivateKey
        sshPrivateKeyInput = ""
        isReplacingSSHKey = false
        // "不再使用" was said about the old protocol's secrets; it must not drop a value typed for the new one.
        clearedSecretRefs.removeAll()
        // Stays up across further switches: until the stored protocol is selected again, nothing typed or
        // stored before is in the inputs.
        clearedCredentialsOnTypeChange = !returnsToStoredType && (hadCredentialInput || clearedCredentialsOnTypeChange)

        let nextFamily = Self.tlsFamily(nextType)
        if nextFamily != .none, nextFamily != tlsInputsFamily {
            // Another kind of TLS block (a proxy's TLS vs. an OpenConnect gateway certificate): show what the
            // stored line has of that kind, or start clean.
            let storedTLS = stored.flatMap { Self.tlsFamily($0.type) == nextFamily ? $0.tls : nil }
            tlsServerName = storedTLS?.serverName ?? ""
            tlsInsecure = storedTLS?.insecure ?? false
            utlsFingerprint = storedTLS?.utlsFingerprint ?? ""
            tlsEnabled = Self.initialTLSEnabled(existingLine: stored, type: nextType)
            tlsInputsFamily = nextFamily
        } else if stored == nil || Self.tlsMode(for: nextType) == .forced {
            tlsEnabled = Self.initialTLSEnabled(existingLine: stored, type: nextType)
        }
    }

    /// Stored settings the selected protocol does not take over and that saving therefore drops; surfaced so the
    /// cleanup is not silent. (TLS, transport and multiplex move along between protocols that both read them.)
    private var droppedSettingsNote: String? {
        guard let stored = storedLine, stored.type != type else { return nil }
        var notes: [String] = []
        var dropped: [String] = []
        if stored.tls != nil, !Self.carriesTLS(from: stored.type, to: type) {
            dropped.append("TLS")
        }
        if stored.transport != nil, !Self.carriesTransport(from: stored.type, to: type) {
            dropped.append("传输层")
        }
        if stored.multiplex != nil, !Self.carriesMultiplex(from: stored.type, to: type) {
            dropped.append("多路复用")
        }
        if !dropped.isEmpty {
            notes.append("换到这个协议后，此线路原有的 \(dropped.joined(separator: "、")) 设置不再适用，保存后会清除。")
        }
        // `extra` is merged verbatim into the engine configuration; only the detour is protocol-agnostic.
        let extraKeys = (stored.extra ?? [:]).keys.filter { $0 != "detour" }.sorted()
        if !extraKeys.isEmpty {
            notes.append("原协议的附加参数（\(extraKeys.joined(separator: "、"))）不适用于新协议，保存后会清除。")
        }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }

    private static func carriesTLS(from storedType: String, to nextType: String) -> Bool {
        tlsFamily(storedType) == .proxy && tlsFamily(nextType) == .proxy
    }

    private static func carriesTransport(from storedType: String, to nextType: String) -> Bool {
        supportsTransport(storedType) && supportsTransport(nextType)
    }

    private static func carriesMultiplex(from storedType: String, to nextType: String) -> Bool {
        readsMultiplex(storedType) && readsMultiplex(nextType)
    }

    @ViewBuilder
    private var protocolChangeNotes: some View {
        let dropped = droppedSettingsNote
        if clearedCredentialsOnTypeChange || dropped != nil {
            Section {
                if clearedCredentialsOnTypeChange {
                    Label("换了协议：之前填的密码 / UUID / 私钥不会带到新协议，请重新填写。", systemImage: "key.slash")
                        .font(.callout)
                        .foregroundStyle(XDialTheme.connecting)
                }
                if let dropped {
                    Label(dropped, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(XDialTheme.connecting)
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

    // MARK: Lost secrets

    /// The line this sheet opened misses a secret its protocol reads (the keychain no longer had it).
    private var openedWithLostSecrets: Bool {
        guard let existingLine else { return false }
        return existingLine.credentialRefsInUse.contains { (openedSecrets[$0] ?? "").isEmpty }
    }

    /// A reference of the opened line, while the form still shows that protocol, whose secret the keychain no
    /// longer had when the sheet opened (a credential reset, a lost keychain item): its field showed empty. Left
    /// empty, the saved line keeps the reference and the shared rules ask to type it again.
    private func lostSecretRef(_ ref: String?) -> String? {
        guard let existingLine, existingLine.type == type,
              let ref = ref?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              (openedSecrets[ref] ?? "").isEmpty else {
            return nil
        }
        return ref
    }

    /// The main reference of a TUIC line laid out as UUID + password whose password the keychain lost (the shared
    /// `XDialEditorMerge.tuicLostPasswordReference`), while the form shows TUIC.
    private var tuicLostPasswordReference: String? {
        guard type == XDialConstants.lineTypeTUIC else {
            return nil
        }
        return XDialEditorMerge.tuicLostPasswordReference(original: existingLine, openedSecrets: openedSecrets)
    }

    /// What the input of the main secret (`credential_ref`) holds and calls it, under the current protocol.
    private var mainSecretField: (text: String, label: String) {
        switch type {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            return (uuid, "UUID")
        case XDialConstants.lineTypeTUIC:
            return tuicLostPasswordReference == nil ? (uuid, "UUID") : (secretInput, "密码")
        case XDialConstants.lineTypeSSH:
            return (sshUsesPrivateKey ? sshPrivateKeyInput : secretInput, "密码或私钥")
        default:
            return (secretInput, "密码")
        }
    }

    /// Whether the line can do without its main secret under the current protocol (the shared rules ask for it
    /// otherwise): only then is "不再使用" offered for it.
    private var mainSecretIsOptional: Bool {
        switch type {
        case XDialConstants.lineTypeShadowsocks:
            return method.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none"
        case XDialConstants.lineTypeTrojan, XDialConstants.lineTypeAnyTLS,
             XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            return false
        case XDialConstants.lineTypeTUIC:
            // The password next to a UUID on the line; a UUID-only line's secret IS its UUID.
            return tuicLostPasswordReference != nil
        default:
            // Hysteria2, SOCKS, HTTP, SSH, OpenConnect.
            return true
        }
    }

    /// The opened VMess / VLESS line keeps its UUID in plain text on the line (no keychain reference).
    private var hasPlainUUIDOnLine: Bool {
        guard let existingLine, existingLine.type == type,
              type == XDialConstants.lineTypeVMess || type == XDialConstants.lineTypeVLESS else {
            return false
        }
        return existingLine.uuid?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty != nil
            && existingLine.credentialRef?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty == nil
    }

    /// Whether `lostSecretNote` shows for this secret (then the shared "请重新填写…：之前保存的值已经不在钥匙串里" is
    /// left out of the problem rows next to it: the note says the same and offers the way out).
    private func showsLostSecretNote(_ ref: String?, fieldText: String) -> Bool {
        lostSecretRef(ref) != nil && fieldText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `problems` for an input whose lost secret `lostSecretNote` already speaks about, without the shared message
    /// that says it again.
    private static func withoutLostSecretMessage(_ problems: [XDialEditorProblem], when noteShown: Bool) -> [XDialEditorProblem] {
        noteShown ? problems.filter { !isLostSecretProblem($0) } : problems
    }

    /// The shared rules' "请重新填写…：之前保存的值已经不在钥匙串里".
    private static func isLostSecretProblem(_ problem: XDialEditorProblem) -> Bool {
        problem.message.hasSuffix("之前保存的值已经不在钥匙串里")
    }

    /// A WireGuard pre-shared key problem: this form has no input for any pre-shared key, so these are listed with
    /// the problems about settings without an input (`otherProblemsSection`), never in the peer section.
    private static func isPreSharedKeyProblem(_ problem: XDialEditorProblem) -> Bool {
        problem.field == .wireGuardPeer && problem.message.contains("预共享密钥")
    }

    /// Under a secret input whose stored value is gone: says so and, for a secret the line can do without
    /// (`optional`), offers to give it up ("不再使用", undoable), which saving turns into dropping the reference. A
    /// required one can only be typed again; `withoutIt` says how to do without the feature that needs it, where
    /// there is such a way; `afterGivingUp` what happens instead once it is given up. Typing a value supersedes all
    /// of this. Nothing while the input holds text or the secret is still stored.
    @ViewBuilder
    private func lostSecretNote(
        _ ref: String?,
        label: String,
        fieldText: String,
        optional: Bool = true,
        withoutIt: String? = nil,
        afterGivingUp: String? = nil
    ) -> some View {
        if let ref = lostSecretRef(ref), fieldText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Also when the secret became required after it was given up (a mode switched on since): the shared
            // rules then say what is missing, and this undoes it.
            if clearedSecretRefs.contains(ref) {
                HStack(spacing: 8) {
                    Label(
                        "保存后不再使用之前的\(label)" + (afterGivingUp.map { "，\($0)" } ?? ""),
                        systemImage: "minus.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("撤销") {
                        clearedSecretRefs.remove(ref)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .accessibilityLabel("撤销，继续使用之前的\(label)")
                }
            } else if optional {
                HStack(spacing: 8) {
                    Label("钥匙串里已没有之前保存的\(label)，请重新填写", systemImage: "key.slash")
                        .font(.caption)
                        .foregroundStyle(XDialTheme.connecting)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("不再使用") {
                        clearedSecretRefs.insert(ref)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .accessibilityLabel("不再使用之前的\(label)")
                }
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

    /// Fields the form has an input for with the current protocol; problems about any other field are listed in
    /// `otherProblemsSection`.
    private var inlineProblemFields: Set<XDialEditorProblem.Field> {
        var fields: Set<XDialEditorProblem.Field> = [.objectID, .name, .type]
        switch type {
        case XDialConstants.lineTypeOpenConnect:
            fields.formUnion([.server, .port, .secret, .openConnectToken, .openConnectCookie, .openConnectFlavor])
        case XDialConstants.lineTypeTailscale:
            fields.formUnion([.tailscaleControlURL, .tailscaleAuthKey])
        case XDialConstants.lineTypeWireGuard:
            fields.formUnion([.wireGuardLocalAddress, .wireGuardPrivateKey, .wireGuardPeer])
        default:
            fields.formUnion([.server, .port, .secret])
            if Self.usesUUID(type) {
                fields.insert(.uuid)
            }
            if type == XDialConstants.lineTypeVLESS {
                fields.insert(.flow)
            }
            if type == XDialConstants.lineTypeShadowsocks {
                fields.insert(.method)
            }
            if Self.tlsMode(for: type) != .unsupported {
                fields.formUnion([.tls, .reality])
            }
            if Self.supportsTransport(type) {
                fields.insert(.transport)
            }
        }
        return fields
    }

    /// Problems about settings this form has no input for (they came with a subscription or from the CLI), and
    /// secrets the keychain lost that it has no input for either (a WireGuard pre-shared key, a Hysteria2
    /// obfuscation password): those can only be typed again, or their peer deleted, on the Mac.
    @ViewBuilder
    private func otherProblemsSection(_ problems: [XDialEditorProblem]) -> some View {
        let inline = inlineProblemFields
        let others = problems.filter { !inline.contains($0.field) || Self.isPreSharedKeyProblem($0) }
        if !others.isEmpty {
            let lost = others.filter(Self.isLostSecretProblem)
            let hasPreSharedKey = lost.contains(where: Self.isPreSharedKeyProblem)
            let hasOther = others.count > lost.count
            Section {
                IOSFieldProblemRows(problems: others, fields: Set(others.map(\.field)))
            } header: {
                Text("还需要修改")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if !lost.isEmpty {
                        Text(hasPreSharedKey
                            ? "本页没有输入框，请在 Mac 上编辑这条线路：重新填写预共享密钥，或删除该 Peer。订阅来的线路刷新来源即可取回。"
                            : "本页没有输入框，请在 Mac 上编辑这条线路重新填写。订阅来的线路刷新来源即可取回。")
                    }
                    if hasOther {
                        Text(lost.isEmpty
                            ? "这几项在本页没有对应的输入框（来自订阅或命令行）：请在 Mac 版或命令行里改，或者更新订阅。"
                            : "其余几项在本页没有对应的输入框（来自订阅或命令行）：请在 Mac 版或命令行里改，或者更新订阅。")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func proxySection(_ problems: [XDialEditorProblem]) -> some View {
        let main = mainSecretField
        // The main secret's lost note (under the password input, or under the UUID where that is the secret) and the
        // problem rows next to it without the shared message saying the same.
        let mainNoteShown = showsLostSecretNote(existingLine?.credentialRef, fieldText: main.text)
        let mainProblems = Self.withoutLostSecretMessage(problems, when: mainNoteShown)
        Section("服务器与凭据") {
            TextField("服务器地址", text: $server)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            IOSFieldProblemRows(problems: problems, fields: [.server])
            TextField("端口", text: $serverPortText)
                .keyboardType(.numberPad)
            IOSFieldProblemRows(problems: problems, fields: [.port])

            if Self.usesUUID(type) {
                TextField("UUID（存于钥匙串）", text: $uuid)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                // VMess / VLESS keep the UUID in the credential slot and have no password field.
                IOSFieldProblemRows(problems: mainProblems, fields: Self.hasPasswordField(type) ? [.uuid] : [.uuid, .secret])
                if hasPlainUUIDOnLine {
                    // `XDialEditorMerge.lineUpdate` leaves a plain UUID where it is unless it is changed.
                    Text("这条线路的 UUID 原本明文记在配置库里：不改动就原样保留；改了之后存到钥匙串。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !Self.hasPasswordField(type) {
                    lostSecretNote(existingLine?.credentialRef, label: main.label, fieldText: main.text, optional: false)
                }
            }
            if type == XDialConstants.lineTypeVLESS {
                TextField("Flow（可选，如 xtls-rprx-vision）", text: $flow)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                IOSFieldProblemRows(problems: problems, fields: [.flow])
            }
            if type == XDialConstants.lineTypeShadowsocks {
                TextField("加密方式 (method)", text: $method)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                IOSFieldProblemRows(problems: problems, fields: [.method])
            }
            if Self.usesUsername(type) {
                TextField("用户名（可选）", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if type == XDialConstants.lineTypeSSH {
                sshCredentialFields(showsLiveKeyHint: !showsProblems)
                IOSFieldProblemRows(problems: mainProblems, fields: [.secret])
            } else if Self.hasPasswordField(type) {
                SecureField(secretFieldTitle, text: $secretInput)
                    .proxyCredentialInput()
                IOSFieldProblemRows(problems: mainProblems, fields: [.secret])
            }
            if Self.hasPasswordField(type) {
                lostSecretNote(
                    existingLine?.credentialRef,
                    label: main.label,
                    fieldText: main.text,
                    optional: mainSecretIsOptional
                )
            }
        }
    }

    /// VMess / VLESS have only the UUID; SSH has its own password / key inputs.
    private static func hasPasswordField(_ lineType: String) -> Bool {
        lineType != XDialConstants.lineTypeVMess && lineType != XDialConstants.lineTypeVLESS
    }

    /// The line being edited had an SSH private key in the keychain when the sheet opened. Judged by what the sheet
    /// opened with, as the save's merge (`XDialEditorMerge.lineUpdate`) is: a key left alone stays whatever the
    /// library holds for it by then.
    private var hasStoredSSHPrivateKey: Bool {
        guard let opened = existingLine, opened.type == XDialConstants.lineTypeSSH,
              let ref = opened.credentialRef, let secret = openedSecrets[ref] else {
            return false
        }
        return secret.contains("-----BEGIN")
    }

    @ViewBuilder
    private func sshCredentialFields(showsLiveKeyHint: Bool) -> some View {
        Picker("认证方式", selection: $sshUsesPrivateKey) {
            Text("密码").tag(false)
            Text("私钥").tag(true)
        }
        .pickerStyle(.segmented)

        if !sshUsesPrivateKey {
            SecureField("密码（存于钥匙串）", text: $secretInput)
                .proxyCredentialInput()
            if hasStoredSSHPrivateKey {
                // The line has one credential slot: saving with the password option replaces the key.
                Label("这条线路已保存了私钥：用密码方式保存后，私钥会被删除。要继续用私钥请切回“私钥”。", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.connecting)
            }
            // The compiler takes a secret with "-----BEGIN" for a private key, but a single-line field has already
            // lost the line breaks. Said while typing, in the shared rules' words (after a refused save the same
            // message is among the problems below).
            if showsLiveKeyHint, XDialEditorValidation.looksLikeSSHPrivateKey(secretInput),
               let problem = XDialEditorValidation.normalizedSSHPrivateKey(secretInput).problem {
                Label("SSH 私钥格式不正确：\(problem)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
            }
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
    private func tlsSection(_ problems: [XDialEditorProblem]) -> some View {
        switch Self.tlsMode(for: type) {
        case .forced:
            Section {
                tlsDetailFields
                IOSFieldProblemRows(problems: problems, fields: [.tls, .reality])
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
                IOSFieldProblemRows(problems: problems, fields: [.tls, .reality])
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
    private func transportSection(_ problems: [XDialEditorProblem]) -> some View {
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
                IOSFieldProblemRows(problems: problems, fields: [.transport])
            }
        }
    }

    @ViewBuilder
    private func openConnectSection(_ problems: [XDialEditorProblem]) -> some View {
        let passwordRef = existingLine?.credentialRef
        let tokenRef = existingLine?.openconnect?.totpCredentialRef
        let cookieRef = existingLine?.openconnect?.cookieRef
        // A software token needs its secret (the shared rules say so): "不再使用" only without a token mode.
        let tokenIsOptional = ocTokenMode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        Section("OpenConnect / AnyConnect") {
            TextField("网关地址 (server)", text: $server)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            IOSFieldProblemRows(problems: problems, fields: [.server])
            TextField("端口（默认 443）", text: $serverPortText)
                .keyboardType(.numberPad)
            IOSFieldProblemRows(problems: problems, fields: [.port])
            TextField("用户名（可选）", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("密码（可选，存于钥匙串）", text: $secretInput)
                .proxyCredentialInput()
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(problems, when: showsLostSecretNote(passwordRef, fieldText: secretInput)),
                fields: [.secret]
            )
            lostSecretNote(passwordRef, label: "密码", fieldText: secretInput)
            SecureField("TOTP 密钥（可选，存于钥匙串）", text: $totpSecretInput)
                .proxyCredentialInput()
            lostSecretNote(
                tokenRef,
                label: "TOTP 密钥",
                fieldText: totpSecretInput,
                optional: tokenIsOptional,
                withoutIt: "不用软件令牌就把下面的 Token 模式清空"
            )
            SecureField("Cookie（SSO 可选）", text: $ocCookieInput)
                .proxyCredentialInput()
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(problems, when: showsLostSecretNote(cookieRef, fieldText: ocCookieInput)),
                fields: [.openConnectCookie]
            )
            lostSecretNote(cookieRef, label: "Cookie", fieldText: ocCookieInput)
            Picker("网关类型 (flavor)", selection: $ocFlavor) {
                if !Self.openConnectFlavors.contains(where: { $0.id == ocFlavor }) {
                    Text("\(ocFlavor)（原值）").tag(ocFlavor)
                }
                ForEach(Self.openConnectFlavors, id: \.id) { item in
                    Text(item.title).tag(item.id)
                }
            }
            IOSFieldProblemRows(problems: problems, fields: [.openConnectFlavor])
            TextField("认证组 (auth_group)", text: $ocAuthGroup)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Token 模式（totp / oidc 等）", text: $ocTokenMode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(problems, when: showsLostSecretNote(tokenRef, fieldText: totpSecretInput)),
                fields: [.openConnectToken]
            )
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
    private func tailscaleSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("Tailscale 端点") {
            TextField("设备主机名（可选）", text: $tsHostname)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Control URL（留空使用官方）", text: $tsControlURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            IOSFieldProblemRows(problems: problems, fields: [.tailscaleControlURL])
            SecureField("Auth Key（留空则走浏览器扫码登录）", text: $tsAuthKeyInput)
                .proxyCredentialInput()
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(
                    problems,
                    when: showsLostSecretNote(existingLine?.tailscale?.authKeyRef, fieldText: tsAuthKeyInput)
                ),
                fields: [.tailscaleAuthKey]
            )
            lostSecretNote(
                existingLine?.tailscale?.authKeyRef,
                label: "Auth Key",
                fieldText: tsAuthKeyInput,
                afterGivingUp: "连接时走浏览器扫码登录"
            )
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
    private func wireGuardSection(_ problems: [XDialEditorProblem]) -> some View {
        Section {
            TextField("本机地址 CIDR（逗号分隔）", text: $wgLocalAddressText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            IOSFieldProblemRows(problems: problems, fields: [.wireGuardLocalAddress])
            SecureField("私钥（必填，存于钥匙串）", text: $wgPrivateKeyInput)
                .proxyCredentialInput()
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(
                    problems,
                    when: showsLostSecretNote(existingLine?.wireguard?.privateKeyRef, fieldText: wgPrivateKeyInput)
                ),
                fields: [.wireGuardPrivateKey]
            )
            lostSecretNote(existingLine?.wireguard?.privateKeyRef, label: "私钥", fieldText: wgPrivateKeyInput, optional: false)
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
            // Pre-shared keys have no input here: their problems are listed with `otherProblemsSection`.
            IOSFieldProblemRows(problems: problems.filter { !Self.isPreSharedKeyProblem($0) }, fields: [.wireGuardPeer])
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

    /// What a save would write, and what is wrong with it.
    private struct CheckedDraft {
        /// The line and secrets as `upsertLine` / `createLine` receive them (`edit.isNew` tells which).
        let edit: XDialLineEdit
        let problems: [XDialEditorProblem]
        /// The line was deleted while the sheet was open: the save makes a new manual line of it.
        let isCopyOfDeletedLine: Bool
    }

    /// Builds the line from the form exactly as a save would and asks the shared rules
    /// (`XDialEditorValidation.problems(for:credentials:in:isNew:)`) about it, with the keychain as it will be after
    /// the save. Saving over the library's line is the shared three-way merge (`XDialEditorMerge.lineUpdate`): only
    /// what was changed here, secrets included, goes over the line as the library holds it now. The only checks made
    /// here are about turning text into values (a port that is not a number, a key pasted into the key field that is
    /// not a key, a key-mode SSH line without any key); everything else is the shared rules' verdict.
    private func checkedDraft() -> CheckedDraft {
        // What the secret fields hold, keyed by the `*_ref` of the form's line. An untouched field hands back exactly
        // the secret it opened with (`secretValue`), and a stored SSH key that was not replaced is not in here at all:
        // both count as "not retyped" for the merge.
        var typed: [String: String] = [:]
        var inputProblems: [InputProblem] = []
        let edited = makeLine(credentials: &typed, problems: &inputProblems)

        let edit: XDialLineEdit
        var isCopyOfDeletedLine = false
        if let opened = existingLine {
            if let current = currentLine {
                edit = XDialEditorMerge.lineUpdate(
                    original: opened,
                    openedSecrets: openedSecrets,
                    edited: edited,
                    editedSecrets: typed,
                    current: current,
                    // Lost secrets given up with "不再使用", matched by name; a value typed again wins over it.
                    clearedReferences: clearedSecretRefs
                )
            } else {
                // Gone meanwhile (a refresh removed it, or it was deleted elsewhere): saved as a new manual line with
                // its own ID and its own copies of the secrets, under reference names no line of the library holds.
                // Re-creating it under the old ID and references could write old secrets over a line that shares
                // them, and the next refresh of its source would remove it again. With the opened line, a secret
                // lost when the sheet opened and left alone stays "missing" on the copy (asked for again) instead of
                // quietly disappearing, unless it was given up with "不再使用".
                isCopyOfDeletedLine = true
                edit = XDialEditorMerge.lineCopy(
                    edited,
                    editedSecrets: typed,
                    fallbackSecrets: openedSecrets,
                    newID: store.suggestedObjectID(basedOn: edited.name, kind: .line),
                    in: store.library,
                    original: opened,
                    clearedReferences: clearedSecretRefs
                )
            }
        } else {
            edit = XDialLineEdit(line: edited, credentials: typed, isNew: true)
        }

        let shared = XDialEditorValidation.problems(
            for: edit.line,
            credentials: edit.effectiveCredentials(over: store.credentials),
            in: store.library,
            isNew: edit.isNew
        )
        // A field whose text could not even be read says so itself; what the shared rules make of the stand-in value
        // ("请填写端口") would only contradict it.
        let problems = inputProblems.map(\.problem) + shared.filter { problem in
            !inputProblems.contains { $0.replaces(problem) }
        }
        return CheckedDraft(edit: edit, problems: problems, isCopyOfDeletedLine: isCopyOfDeletedLine)
    }

    private func save() {
        errorMessage = nil
        let checked = checkedDraft()
        guard checked.problems.isEmpty else {
            showsProblems = true
            errorMessage = editorProblemsBannerText(checked.problems)
            return
        }
        do {
            if checked.edit.isNew {
                // Refuses an ID that a line, a group or the engine already uses instead of replacing it.
                try store.createLine(checked.edit.line, credentials: checked.edit.credentials)
            } else {
                try store.upsertLine(checked.edit.line, credentials: checked.edit.credentials)
            }
            if checked.isCopyOfDeletedLine {
                store.postNotice("原线路已不在配置库里，已另存为一条新的手动线路「\(checked.edit.line.name)」。")
            }
            close()
        } catch {
            errorMessage = editorSaveFailureMessage(error, store: store)
        }
    }

    /// A form value that could not be turned into what the line stores. `replaces` names what the shared rules say
    /// about the stand-in value that is stored instead (nothing, or 0).
    private struct InputProblem {
        let problem: XDialEditorProblem
        let replaces: @Sendable (XDialEditorProblem) -> Bool

        init(_ field: XDialEditorProblem.Field, _ message: String, replaces: @escaping @Sendable (XDialEditorProblem) -> Bool) {
            self.problem = XDialEditorProblem(field, message)
            self.replaces = replaces
        }
    }

    /// Builds the line from the form on top of the copy this sheet was opened with; `save` then carries only the
    /// differences over to the line as the library holds it now. With the protocol unchanged every field this
    /// editor does not show (multiplex, ALPN, REALITY, obfs, extra, additional peers, …) survives untouched and
    /// flags are only rewritten when their effective value changed. A changed protocol starts from a clean line and
    /// takes over only what the new protocol reads as well. Nothing is refused here: empty inputs stay empty and
    /// the shared rules say what is missing.
    private func makeLine(credentials lineCredentials: inout [String: String], problems: inout [InputProblem]) -> XDialLine {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        var line: XDialLine
        if let opened = existingLine {
            if opened.type == type {
                line = opened
            } else {
                // Leftovers of the old protocol must not travel (`extra` is merged verbatim into the sing-box
                // outbound and would be rejected there): only the protocol-agnostic parts carry over.
                line = XDialLine(id: opened.id, name: cleanName, sourceID: opened.sourceID, type: type)
                if let detour = opened.extra?["detour"] {
                    line.extra = ["detour": detour]
                }
                if Self.carriesMultiplex(from: opened.type, to: type) {
                    line.multiplex = opened.multiplex
                }
                if Self.carriesTLS(from: opened.type, to: type) {
                    var tls = opened.tls
                    if !Self.supportsUTLS(type) {
                        // QUIC: neither a uTLS fingerprint nor REALITY applies.
                        tls?.utlsFingerprint = nil
                        tls?.reality = nil
                    }
                    line.tls = tls
                }
                if Self.carriesTransport(from: opened.type, to: type) {
                    line.transport = opened.transport
                }
            }
        } else {
            // New line: an ID typed by the user is used as is (the shared rules check its form and that it is free);
            // left empty, a free ID is derived from the name.
            line = XDialLine(id: newLineID(name: cleanName), name: cleanName, type: type)
        }
        line.name = cleanName
        if line.isEnabled != enabled {
            line.enabled = enabled ? nil : false
        }

        switch type {
        case XDialConstants.lineTypeOpenConnect:
            applyOpenConnectFields(to: &line, credentials: &lineCredentials, problems: &problems)
        case XDialConstants.lineTypeTailscale:
            applyTailscaleFields(to: &line, credentials: &lineCredentials)
        case XDialConstants.lineTypeWireGuard:
            applyWireGuardFields(to: &line, credentials: &lineCredentials, problems: &problems)
        default:
            applyProxyFields(to: &line, credentials: &lineCredentials, problems: &problems)
        }
        return line
    }

    /// The ID a new line is saved under: what was typed, or one derived from the name.
    private func newLineID(name cleanName: String) -> String {
        let typedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return typedID.isEmpty ? store.suggestedObjectID(basedOn: cleanName, kind: .line) : typedID
    }

    /// What goes to the keychain for a secret input: the trimmed text, except that an input still holding exactly
    /// the secret the sheet opened with hands that secret back unchanged. An untouched secret is never rewritten,
    /// not even to drop surrounding blanks it came with (an import may have stored them).
    private func secretValue(_ raw: String, ref: String) -> String {
        if let opened = openedSecrets[ref], raw == opened {
            return opened
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The name a secret is stored under: the line's existing reference, or a new one derived from its ID.
    /// Trimmed, because the store matches secrets to the line by the trimmed name.
    private static func credentialRef(_ stored: String?, lineID: String, suffix: String) -> String {
        stored?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "line:\(lineID):\(suffix)"
    }

    /// The port field: an empty field stores no port (the shared rules then say whether one is needed); text that
    /// is not a port is reported and stores none either.
    private static func parsePortField(
        _ text: String,
        label: String,
        field: XDialEditorProblem.Field,
        problems: inout [InputProblem],
        replaces: @escaping @Sendable (XDialEditorProblem) -> Bool
    ) -> UInt16? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if let port = XDialEditorValidation.parsePort(clean) {
            return port
        }
        if let message = XDialEditorValidation.portProblem(clean, label: label) {
            problems.append(InputProblem(field, message, replaces: replaces))
        }
        return nil
    }

    private func applyProxyFields(
        to line: inout XDialLine,
        credentials nextCreds: inout [String: String],
        problems: inout [InputProblem]
    ) {
        line.server = server.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        line.serverPort = Self.parsePortField(serverPortText, label: "端口", field: .port, problems: &problems) {
            $0.field == .port
        }

        if Self.usesUsername(type) {
            updateText(&line.username, to: username.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if type == XDialConstants.lineTypeShadowsocks {
            updateText(&line.method, to: method.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if type == XDialConstants.lineTypeVLESS {
            updateText(&line.flow, to: flow.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        // Secrets live in the keychain (`credential_ref`), the same shape `core/subscription` produces.
        let cleanUUID = uuid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = secretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let secretRef = Self.credentialRef(line.credentialRef, lineID: line.id, suffix: "secret")

        switch type {
        case XDialConstants.lineTypeVMess, XDialConstants.lineTypeVLESS:
            line.uuid = nil
            if cleanUUID.isEmpty {
                line.credentialRef = nil
            } else {
                line.credentialRef = secretRef
                nextCreds[secretRef] = secretValue(uuid, ref: secretRef)
            }
        case XDialConstants.lineTypeTUIC:
            // The shared mapping of the two inputs (one credential slot per line): UUID + password (the UUID stays
            // on the line, as the importer does), UUID only (the UUID itself goes to the keychain), or, when the
            // opened line's password was lost and not given up with "不再使用", UUID + the lost password's
            // reference with nothing written, so the rules ask for the password again instead of the UUID moving
            // into the password's place. Without a UUID there is nothing to store.
            let layout = XDialEditorMerge.tuicCredentialLayout(
                uuid: uuid,
                password: secretInput,
                original: existingLine,
                openedSecrets: openedSecrets,
                clearedReferences: clearedSecretRefs
            )
            line.uuid = layout.uuid
            if layout.mainSecret != nil {
                line.credentialRef = secretRef
                // Exactly what the input holds when it still shows the stored secret (`secretValue`).
                nextCreds[secretRef] = secretValue(layout.uuid == nil ? uuid : secretInput, ref: secretRef)
            } else if layout.keepsLostPassword {
                line.credentialRef = existingLine?.credentialRef
            } else {
                line.credentialRef = nil
            }
        case XDialConstants.lineTypeSSH where sshUsesPrivateKey:
            let pasted = sshPrivateKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if pasted.isEmpty {
                if hasStoredSSHPrivateKey {
                    // Nothing pasted (also after "点此替换"): the stored key stays exactly as it is in the
                    // keychain. Pressing "替换" alone must not delete it.
                    break
                }
                // The form says "private key" but holds none. Leaving this box empty must not quietly drop
                // what is stored (a password); a line without any credential is made with the password
                // option left empty (same rule as the macOS editor).
                problems.append(InputProblem(.secret, "请粘贴 SSH 私钥；不用私钥或密码登录请把认证方式切回“密码”并留空") {
                    $0.field == .secret
                })
                break
            }
            let checked = XDialEditorValidation.normalizedSSHPrivateKey(sshPrivateKeyInput)
            line.credentialRef = secretRef
            nextCreds[secretRef] = checked.pem ?? pasted
            if let problem = checked.problem {
                // Text in the key field that does not even start like a key would pass as a password.
                problems.append(InputProblem(.secret, "SSH 私钥格式不正确：\(problem)") { $0.field == .secret })
            }
        default:
            if cleanSecret.isEmpty {
                line.credentialRef = nil
            } else {
                line.credentialRef = secretRef
                nextCreds[secretRef] = secretValue(secretInput, ref: secretRef)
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

    private func applyOpenConnectFields(
        to line: inout XDialLine,
        credentials nextCreds: inout [String: String],
        problems: inout [InputProblem]
    ) {
        line.server = server.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        // Optional for OpenConnect: empty means 443 or the port in the gateway address.
        line.serverPort = Self.parsePortField(serverPortText, label: "端口", field: .port, problems: &problems) {
            $0.field == .port
        }
        updateText(&line.username, to: username.trimmingCharacters(in: .whitespacesAndNewlines))

        let cleanSecret = secretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanSecret.isEmpty {
            line.credentialRef = nil
        } else {
            let ref = Self.credentialRef(line.credentialRef, lineID: line.id, suffix: "secret")
            line.credentialRef = ref
            nextCreds[ref] = secretValue(secretInput, ref: ref)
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
        if !totpSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ref = Self.credentialRef(oc.totpCredentialRef, lineID: line.id, suffix: "totp")
            oc.totpCredentialRef = ref
            nextCreds[ref] = secretValue(totpSecretInput, ref: ref)
        } else {
            oc.totpCredentialRef = nil
        }
        if !ocCookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ref = Self.credentialRef(oc.cookieRef, lineID: line.id, suffix: "cookie")
            oc.cookieRef = ref
            nextCreds[ref] = secretValue(ocCookieInput, ref: ref)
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

    private func applyTailscaleFields(to line: inout XDialLine, credentials nextCreds: inout [String: String]) {
        var ts = line.tailscale ?? XDialTailscaleOptions()
        updateText(&ts.controlURL, to: tsControlURL.trimmingCharacters(in: .whitespacesAndNewlines))
        updateText(&ts.hostname, to: tsHostname.trimmingCharacters(in: .whitespacesAndNewlines))
        updateFlag(&ts.acceptRoutes, to: tsAcceptRoutes)
        updateText(&ts.exitNode, to: tsExitNode.trimmingCharacters(in: .whitespacesAndNewlines))
        updateFlag(&ts.exitNodeAllowLAN, to: tsExitNodeAllowLAN)
        updateFlag(&ts.ephemeral, to: tsEphemeral)
        updateList(&ts.domains, to: parseCommaList(tsDomainsText))

        if !tsAuthKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ref = Self.credentialRef(ts.authKeyRef, lineID: line.id, suffix: "ts-auth")
            ts.authKeyRef = ref
            nextCreds[ref] = secretValue(tsAuthKeyInput, ref: ref)
        } else {
            ts.authKeyRef = nil
        }
        line.tailscale = ts
    }

    private func applyWireGuardFields(
        to line: inout XDialLine,
        credentials nextCreds: inout [String: String],
        problems: inout [InputProblem]
    ) {
        let addresses = parseCommaList(wgLocalAddressText) ?? []
        let privateKey = wgPrivateKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let peerServer = wgPeerServer.trimmingCharacters(in: .whitespacesAndNewlines)
        // An unreadable peer port is stored as 0, which the shared rules report as a missing port ("请填写…端口
        // （1–65535）"): that message gives way to the one saying what is wrong with the text.
        let peerPort = Self.parsePortField(wgPeerPortText, label: "Peer 端口", field: .wireGuardPeer, problems: &problems) {
            $0.field == .wireGuardPeer && $0.message.hasPrefix("请填写") && $0.message.contains("端口（1–65535）")
        } ?? 0
        let peerPublicKey = wgPeerPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedIPs = parseCommaList(wgAllowedIPsText)

        var wg = line.wireguard ?? XDialWireGuardOptions(localAddress: addresses, privateKeyRef: "", peers: [])
        if wg.localAddress != addresses {
            wg.localAddress = addresses
        }
        if privateKey.isEmpty {
            wg.privateKeyRef = ""
        } else {
            let privateKeyRef = Self.credentialRef(wg.privateKeyRef, lineID: line.id, suffix: "wg-priv")
            wg.privateKeyRef = privateKeyRef
            nextCreds[privateKeyRef] = secretValue(wgPrivateKeyInput, ref: privateKeyRef)
        }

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
    /// A save was refused by the shared rules: from then on the problems are worked out live and shown next to the
    /// inputs, until there are none left.
    @State private var showsProblems = false
    /// The form as it was when the sheet appeared (members / default selection follow the library while they are
    /// untouched, see `libraryCopyChanged`); any difference is unsaved input.
    @State private var openedForm: GroupForm?
    @State private var confirmDiscard = false

    private struct GroupForm: Equatable {
        var id: String
        var name: String
        var mode: String
        var members: [String]
        var followSourceID: String
        var selectedDefault: String
        var testURL: String
        var interval: String
        var toleranceText: String
    }

    private var currentForm: GroupForm {
        GroupForm(
            id: id, name: name, mode: mode, members: members, followSourceID: followSourceID,
            selectedDefault: selectedDefault, testURL: testURL, interval: interval, toleranceText: toleranceText
        )
    }

    private var hasUnsavedChanges: Bool {
        guard let openedForm else { return false }
        return openedForm != currentForm
    }

    init(store: AppStore, existingGroup: XDialLineGroup?) {
        self.store = store
        self.existingGroup = existingGroup
        let isNew = existingGroup == nil
        _id = State(initialValue: existingGroup?.id ?? "")
        _name = State(initialValue: existingGroup?.name ?? "")
        _mode = State(initialValue: existingGroup?.mode ?? XDialConstants.groupModeSelector)
        _members = State(initialValue: Self.uniqued(existingGroup?.members ?? []))
        _followSourceID = State(initialValue: existingGroup?.followSourceID ?? "")
        _selectedDefault = State(initialValue: existingGroup?.selected ?? "")
        _testURL = State(initialValue: existingGroup?.testURL ?? (isNew ? "https://www.gstatic.com/generate_204" : ""))
        _interval = State(initialValue: existingGroup?.interval ?? (isNew ? "5m" : ""))
        // Empty is the engine's default (50 ms); nothing is pre-filled.
        _toleranceText = State(initialValue: existingGroup?.toleranceMS.map(String.init) ?? "")
    }

    private var isURLTest: Bool {
        mode == XDialConstants.groupModeURLTest
    }

    /// The group as the library holds it right now. `existingGroup` is only what the sheet was opened with.
    private var currentGroup: XDialLineGroup? {
        guard let existingGroup else { return nil }
        return store.library.groups.first { $0.id == existingGroup.id }
    }

    private static func uniqued(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// The group changed in the library while this sheet is open (a subscription update added or dropped lines,
    /// or moved the selection off a line it removed). The member list and the default selection follow, unless
    /// they were edited here: then what is on screen is what "保存" writes.
    private func libraryCopyChanged(from previous: XDialLineGroup?, to current: XDialLineGroup?) {
        guard let previous, let current else { return }
        if members == Self.uniqued(previous.members ?? []) {
            members = Self.uniqued(current.members ?? [])
            // Followed, not typed: not an unsaved change.
            openedForm?.members = members
        }
        if selectedDefault == (previous.selected ?? "") {
            selectedDefault = current.selected ?? ""
            openedForm?.selectedDefault = selectedDefault
        }
    }

    /// The ID this group has (or, new, will get).
    private var groupID: String {
        if let existingGroup {
            return existingGroup.id
        }
        let typedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return typedID.isEmpty ? store.suggestedObjectID(basedOn: cleanName, kind: .group) : typedID
    }

    /// What the shared group rules say about `memberID` as a member of this group, on its own: a url-test group
    /// takes no direct / OpenConnect / Tailscale, no group takes block, itself or a group leading back to it, and
    /// the member has to exist. One rule set for the member list, the candidates and the default selection.
    private func memberProblem(_ memberID: String) -> String? {
        let probe = XDialLineGroup(id: groupID, name: "-", mode: mode, members: [memberID])
        return XDialEditorValidation.problems(for: probe, in: store.library)
            .first { $0.field == .members }?
            .message
    }

    /// Why `memberID` cannot be the group's default selection: not fit for the group at all, or (the shared exit
    /// judgement) a stopped line or a group without a usable member.
    private func defaultSelectionProblem(_ memberID: String) -> String? {
        memberProblem(memberID) ?? store.library.exitAvailability(forTargetID: memberID).reason
    }

    /// Explicit members followed by the lines auto-collected from the followed source (the shared rule).
    private var effectiveMembers: [String] {
        store.library.effectiveGroupMembers(XDialLineGroup(
            id: groupID,
            name: name,
            mode: mode,
            members: members,
            followSourceID: followSourceID.nilIfEmpty
        ))
    }

    var body: some View {
        let catalog = IOSTargetCatalog(library: store.library)
        // Worked out on every change (one shared check of the whole group); shown next to the inputs only once a
        // save was refused.
        let allProblems = checkedDraft().problems
        let problems = showsProblems ? allProblems : []
        return NavigationStack {
            Form {
                if existingGroup != nil, currentGroup == nil {
                    IOSDeletedElsewhereNotice(
                        kindName: "线路组",
                        message: "这个线路组已经不在配置库里了（被订阅刷新移除，或在别处删掉了）。保存时将另存为一个新的线路组：按名称换一个未被占用的 ID，成员和设置都按现在填写的内容。"
                    )
                }
                infoSection(problems)
                if isURLTest {
                    urlTestSection(problems)
                } else {
                    defaultSelectionSection(catalog: catalog, problems: problems)
                }
                membersSection(
                    catalog: catalog,
                    problems: problems,
                    hasMemberProblem: allProblems.contains { $0.field == .members }
                )
                candidatesSection(catalog: catalog)
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .navigationTitle(existingGroup == nil ? "新建线路组" : "编辑线路组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if hasUnsavedChanges {
                            confirmDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .onChange(of: currentGroup) { previous, current in
                libraryCopyChanged(from: previous, to: current)
            }
            .onChange(of: problems) { _, current in
                guard showsProblems else { return }
                if current.isEmpty {
                    // Everything the refused save complained about has been fixed.
                    showsProblems = false
                    errorMessage = nil
                } else {
                    // The banner follows what is still wrong.
                    errorMessage = editorProblemsBannerText(current)
                }
            }
        }
        .onAppear {
            if openedForm == nil {
                openedForm = currentForm
            }
        }
        .modifier(IOSDiscardChangesGuard(
            hasUnsavedChanges: hasUnsavedChanges,
            isConfirming: $confirmDiscard,
            message: existingGroup == nil ? "这个新线路组还没有保存，离开后填写的内容会丢失。" : "这个线路组的改动还没有保存，离开后会丢失。",
            onDiscard: { dismiss() }
        ))
    }

    private func infoSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("线路组信息") {
            TextField(existingGroup == nil ? "组 ID（留空自动生成）" : "组 ID", text: $id)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(existingGroup != nil)
            IOSFieldProblemRows(problems: problems, fields: [.objectID])
            TextField("名称", text: $name)
            IOSFieldProblemRows(problems: problems, fields: [.name])
            Picker("模式", selection: $mode) {
                if mode != XDialConstants.groupModeSelector && mode != XDialConstants.groupModeURLTest {
                    Text("\(XDialConstants.groupModeDisplayName(mode))（原值）").tag(mode)
                }
                Text(XDialConstants.groupModeDisplayName(XDialConstants.groupModeSelector)).tag(XDialConstants.groupModeSelector)
                Text(XDialConstants.groupModeDisplayName(XDialConstants.groupModeURLTest)).tag(XDialConstants.groupModeURLTest)
            }
            IOSFieldProblemRows(problems: problems, fields: [.mode])
            Picker("自动收录来源", selection: $followSourceID) {
                if !followSourceID.isEmpty, !store.library.sources.contains(where: { $0.id == followSourceID }) {
                    Text("已失效：来源已删除").tag(followSourceID)
                }
                Text("不自动收录").tag("")
                ForEach(store.library.sources) { source in
                    Text(source.name).tag(source.id)
                }
            }
            IOSFieldProblemRows(problems: problems, fields: [.followSource])
        }
    }

    private func urlTestSection(_ problems: [XDialEditorProblem]) -> some View {
        Section {
            TextField("测速地址（留空用默认）", text: $testURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            IOSFieldProblemRows(problems: problems, fields: [.testURL])
            TextField("测速间隔（如 5m，留空用默认）", text: $interval)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            IOSFieldProblemRows(problems: problems, fields: [.interval])
            TextField("容差 ms（留空使用默认 50 毫秒）", text: $toleranceText)
                .keyboardType(.numberPad)
            IOSFieldProblemRows(problems: problems, fields: [.tolerance])
        } header: {
            Text("测速参数")
        } footer: {
            Text("间隔要带单位：30s、5m、1h30m。")
        }
    }

    private func defaultSelectionSection(catalog: IOSTargetCatalog, problems: [XDialEditorProblem]) -> some View {
        let resolvedMembers = effectiveMembers
        // Every member is listed; one that cannot carry traffic (a stopped line, a group without a usable member)
        // is shown with the reason and cannot be picked. The current value stays visible as "已失效".
        let staleReason: String? = {
            guard !selectedDefault.isEmpty else { return nil }
            if !resolvedMembers.contains(selectedDefault) {
                return "已不在成员里"
            }
            return defaultSelectionProblem(selectedDefault)
        }()
        return Section {
            Picker("默认选中项", selection: $selectedDefault) {
                if let staleReason, !resolvedMembers.contains(selectedDefault) {
                    Text(catalog.staleLabel(selectedDefault, reason: staleReason)).tag(selectedDefault)
                }
                Text("自动（首个成员）").tag("")
                ForEach(resolvedMembers, id: \.self) { memberID in
                    if let reason = defaultSelectionProblem(memberID) {
                        Text(memberID == selectedDefault
                            ? catalog.staleLabel(memberID, reason: reason)
                            : "\(catalog.displayName(memberID))（\(reason)）")
                            .tag(memberID)
                            .selectionDisabled(true)
                    } else {
                        Text(catalog.displayName(memberID)).tag(memberID)
                    }
                }
            }
            if let staleReason {
                Label("默认选中项已失效（\(staleReason)），请重新选择。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
            }
            IOSFieldProblemRows(problems: problems, fields: [.selected])
        } header: {
            Text("默认选中")
        } footer: {
            Text("已停用的线路和没有可用成员的线路组会标出原因，不能选。")
        }
    }

    private func membersSection(
        catalog: IOSTargetCatalog,
        problems: [XDialEditorProblem],
        hasMemberProblem: Bool
    ) -> some View {
        let autoCollected = effectiveMembers.count - members.count
        return Section {
            IOSFieldProblemRows(problems: problems, fields: [.members])
            if members.isEmpty {
                Text(followSourceID.isEmpty ? "还没有成员，从下面的「可添加」里点选。" : "没有手动添加的成员。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(members.enumerated()), id: \.element) { index, memberID in
                    // Rows are built as they scroll in, so the shared check only runs for those.
                    memberRow(memberID, index: index, catalog: catalog, problem: memberProblem(memberID))
                }
                .onDelete { offsets in
                    members.remove(atOffsets: offsets)
                }
            }
            if hasMemberProblem && !members.isEmpty {
                Button("移除全部不可用成员", role: .destructive) {
                    members.removeAll { memberProblem($0) != nil }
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

    /// Title and kind of a member or candidate, in words.
    private static func describe(_ targetID: String, catalog: IOSTargetCatalog) -> (title: String, subtitle: String) {
        if targetID == XDialConstants.lineDirect || targetID == XDialConstants.lineBlock {
            return (catalog.displayName(targetID), "内置出口")
        }
        if let line = catalog.lineByID[targetID] {
            return (line.name, "线路 · \(line.typeDisplayName)")
        }
        if let group = catalog.groupByID[targetID] {
            return (group.name, "线路组 · \(group.modeDisplayName)")
        }
        return (IOSTargetCatalog.deletedExitName, "")
    }

    private func memberRow(_ memberID: String, index: Int, catalog: IOSTargetCatalog, problem: String?) -> some View {
        let info = Self.describe(memberID, catalog: catalog)
        let unavailableReason = store.library.exitAvailability(forTargetID: memberID).reason
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.title)
                    .lineLimit(1)
                if let problem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(XDialTheme.failed)
                } else {
                    Text([info.subtitle, unavailableReason ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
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
        let groupCandidates = store.library.groups.filter { group in
            guard !memberSet.contains(group.id), group.id != ownID else { return false }
            return query.isEmpty
                || group.name.localizedCaseInsensitiveContains(query)
                || group.modeDisplayName.localizedCaseInsensitiveContains(query)
        }
        let lineCandidates = store.library.lines.filter { line in
            guard !memberSet.contains(line.id) else { return false }
            return query.isEmpty
                || line.name.localizedCaseInsensitiveContains(query)
                || line.typeDisplayName.localizedCaseInsensitiveContains(query)
        }
        let showsDirect = !memberSet.contains(XDialConstants.lineDirect)
            && (query.isEmpty || "直连 direct".localizedCaseInsensitiveContains(query))

        Section {
            if store.library.lines.count + store.library.groups.count > 10 {
                TextField("搜索线路或线路组", text: $candidateSearchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if showsDirect {
                candidateRow(id: XDialConstants.lineDirect, catalog: catalog)
            }
            ForEach(groupCandidates) { group in
                candidateRow(id: group.id, catalog: catalog)
            }
            ForEach(lineCandidates) { line in
                candidateRow(
                    id: line.id,
                    catalog: catalog,
                    note: line.sourceID == followSourceID && !followSourceID.isEmpty ? "已自动收录" : nil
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
            Text("点一下加到成员末尾。不能加入的会标出原因（比如已停用，或会让线路组绕回自己）。")
        }
    }

    /// One addable entry. Whether it can be added is the shared verdict: the group rules for this member, then the
    /// exit judgement (`exitAvailability`); an entry that cannot is greyed out with the reason.
    private func candidateRow(id: String, catalog: IOSTargetCatalog, note: String? = nil) -> some View {
        let info = Self.describe(id, catalog: catalog)
        let reason = memberProblem(id) ?? store.library.exitAvailability(forTargetID: id).reason
        return Button {
            if !members.contains(id) {
                members.append(id)
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.title)
                        .foregroundStyle(reason == nil ? Color.primary : Color.secondary)
                        .lineLimit(1)
                    Text([info.subtitle, note ?? "", reason.map { "不可加入：\($0)" } ?? ""]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Image(systemName: reason == nil ? "plus.circle" : "nosign")
                    .foregroundStyle(reason == nil ? XDialTheme.accent : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reason != nil)
    }

    private func moveMember(_ memberID: String, direction: Int) {
        guard let index = members.firstIndex(of: memberID) else { return }
        let destination = index + direction
        guard members.indices.contains(destination) else { return }
        members.swapAt(index, destination)
    }

    /// The group as a save would write it, and what is wrong with it: the tolerance field's text has to be a
    /// number of milliseconds; everything else is the shared group rules' verdict
    /// (`XDialEditorValidation.problems(for:in:isNew:)`). A group gone from the library while the sheet was open is
    /// saved as a NEW group (`isCopyOfDeletedGroup`): the form's content under an ID derived from its name, clear of
    /// every taken one.
    private func checkedDraft() -> (group: XDialLineGroup, problems: [XDialEditorProblem], isCopyOfDeletedGroup: Bool) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var problems: [XDialEditorProblem] = []

        // The tolerance text as the shared rule reads it (empty or 0 = the default, stored as nil); text it cannot
        // read is reported by the shared group check below (`toleranceText:`) and leaves the stored value alone.
        var parsedTolerance: UInt16?
        var toleranceIsReadable = false
        if isURLTest, case .success(let value) = XDialEditorValidation.normalizedTolerance(toleranceText) {
            parsedTolerance = value
            toleranceIsReadable = true
        }
        let openedToleranceText = existingGroup?.toleranceMS.map(String.init) ?? ""

        // Built on the copy this sheet was opened with; only the differences go over the group as the library
        // holds it NOW (`XDialEditorMerge.mergingGroup`): a line picked on the home screen moves `selected`, a
        // refresh or a delete changes members, and none of that is undone by a save that did not touch it.
        var group: XDialLineGroup
        var isCopyOfDeletedGroup = false
        if let opened = existingGroup {
            group = opened
            if currentGroup == nil {
                // Deleted elsewhere meanwhile: a new group of what is in the form, under an ID derived from its name
                // (clear of every ID in use), checked as new. Nothing of the library's version is left to merge with.
                isCopyOfDeletedGroup = true
                group.id = store.suggestedObjectID(basedOn: cleanName, kind: .group)
            }
        } else {
            group = XDialLineGroup(id: groupID, name: cleanName)
        }
        let modeChanged = group.mode != mode
        let resolvedMembers = effectiveMembers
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
            updateText(&group.testURL, to: testURL.trimmingCharacters(in: .whitespacesAndNewlines))
            updateText(&group.interval, to: interval.trimmingCharacters(in: .whitespacesAndNewlines))
            // Rewritten only when the text was changed here: an untouched field keeps the stored value as it is.
            if toleranceIsReadable,
               toleranceText.trimmingCharacters(in: .whitespacesAndNewlines) != openedToleranceText,
               group.toleranceMS != parsedTolerance {
                group.toleranceMS = parsedTolerance
            }
        } else {
            // Test parameters are ignored for selector groups and left as they were.
            // The picker follows the library until something is picked here (`libraryCopyChanged`), so this is
            // the user's choice or what the library holds anyway.
            updateText(&group.selected, to: selectedDefault)
        }

        if let opened = existingGroup, let current = currentGroup {
            group = XDialEditorMerge.mergingGroup(original: opened, edited: group, current: current)
            // A `selected` the library set meanwhile would dangle on a group that is (now) url-test.
            if isURLTest, let selected = group.selected, modeChanged || !resolvedMembers.contains(selected) {
                group.selected = nil
            }
        }
        problems += XDialEditorValidation.problems(
            for: group,
            in: store.library,
            isNew: existingGroup == nil || isCopyOfDeletedGroup,
            toleranceText: isURLTest ? toleranceText : nil
        )
        return (group, problems, isCopyOfDeletedGroup)
    }

    private func save() {
        errorMessage = nil
        let checked = checkedDraft()
        let group = checked.group
        guard checked.problems.isEmpty else {
            showsProblems = true
            errorMessage = editorProblemsBannerText(checked.problems)
            return
        }
        do {
            if existingGroup != nil, !checked.isCopyOfDeletedGroup {
                try store.upsertGroup(group)
            } else {
                // Refuses an ID that a line, a group or the engine already uses instead of replacing it.
                try store.createGroup(group)
            }
            if checked.isCopyOfDeletedGroup {
                store.postNotice("原线路组已不在配置库里，已另存为新线路组「\(group.name)」。")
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
    /// A save was refused by the shared rules: from then on the problems are worked out live and shown next to the
    /// inputs, until there are none left.
    @State private var showsProblems = false
    /// The form as it was when the sheet appeared; any difference is unsaved input.
    @State private var openedForm: [String]?
    @State private var confirmDiscard = false

    private var formFingerprint: [String] {
        [
            id, name, kind, domainsText, suffixesText, keywordsText, regexesText, ipCIDRsText, portsText,
            portRangesText, remoteURL, remoteFormat, downloadDetour, updateInterval
        ]
    }

    private var hasUnsavedChanges: Bool {
        guard let openedForm else { return false }
        return openedForm != formFingerprint
    }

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
        let problems = showsProblems ? checkedDraft().problems : []
        return NavigationStack {
            Form {
                if existingRuleSet != nil, currentRuleSet == nil {
                    IOSDeletedElsewhereNotice(kindName: "规则集")
                }
                Section("规则集基本信息") {
                    TextField(existingRuleSet == nil ? "规则集 ID（留空自动生成）" : "规则集 ID", text: $id)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(existingRuleSet != nil)
                    IOSFieldProblemRows(problems: problems, fields: [.objectID])
                    TextField("名称", text: $name)
                    IOSFieldProblemRows(problems: problems, fields: [.name])
                    Picker("类型", selection: $kind) {
                        Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetInline)).tag(XDialConstants.ruleSetInline)
                        Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetRemote)).tag(XDialConstants.ruleSetRemote)
                    }
                    .pickerStyle(.segmented)
                    IOSFieldProblemRows(problems: problems, fields: [.kind])
                }

                if kind == XDialConstants.ruleSetInline {
                    inlineSection(problems)
                } else {
                    remoteSection(catalog: catalog, problems: problems)
                }
            }
            .onChange(of: problems) { _, current in
                guard showsProblems else { return }
                if current.isEmpty {
                    // Everything the refused save complained about has been fixed.
                    showsProblems = false
                    errorMessage = nil
                } else {
                    // The banner follows what is still wrong.
                    errorMessage = editorProblemsBannerText(current)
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
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if hasUnsavedChanges {
                            confirmDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
        .onAppear {
            if openedForm == nil {
                openedForm = formFingerprint
            }
        }
        .modifier(IOSDiscardChangesGuard(
            hasUnsavedChanges: hasUnsavedChanges,
            isConfirming: $confirmDiscard,
            message: existingRuleSet == nil ? "这个新规则集还没有保存，离开后填写的内容会丢失。" : "这个规则集的改动还没有保存，离开后会丢失。",
            onDiscard: { dismiss() }
        ))
    }

    /// The rule set as the library holds it right now. `existingRuleSet` is only what the sheet was opened with.
    private var currentRuleSet: XDialRuleSet? {
        guard let existingRuleSet else { return nil }
        return store.library.ruleSets.first { $0.id == existingRuleSet.id }
    }

    private func inlineSection(_ problems: [XDialEditorProblem]) -> some View {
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
            IOSFieldProblemRows(problems: problems, fields: [.conditions])
        } header: {
            Text("匹配条件")
        } footer: {
            Text("每行一条，也可以用逗号分隔。正则只按行拆分，表达式里的逗号（如 {1,3}）会原样保留。")
        }
    }

    private func remoteSection(catalog: IOSTargetCatalog, problems: [XDialEditorProblem]) -> some View {
        Section {
            TextField("规则集 URL（.srs / .json）", text: $remoteURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            IOSFieldProblemRows(problems: problems, fields: [.url])
            Picker("格式", selection: $remoteFormat) {
                if !["", "binary", "source"].contains(remoteFormat) {
                    Text("\(remoteFormat)（原值）").tag(remoteFormat)
                }
                Text("自动（按扩展名）").tag("")
                Text("二进制 (.srs)").tag("binary")
                Text("源码 (.json)").tag("source")
            }
            IOSFieldProblemRows(problems: problems, fields: [.format])
            IOSExitPickerRow(title: "下载出口", valueLabel: catalog.downloadDetourLabel(downloadDetour)) {
                showDetourPicker = true
            }
            // Live hint until a refused save shows the shared rules' own words for it.
            if !problems.contains(where: { $0.field == .downloadDetour }),
               let reason = catalog.downloadDetourProblem(downloadDetour) {
                Label("下载出口已失效（\(reason)），请改选一个可用出口。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
            }
            IOSFieldProblemRows(problems: problems, fields: [.downloadDetour])
            TextField("更新周期（例如 1d，留空用默认）", text: $updateInterval)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            IOSFieldProblemRows(problems: problems, fields: [.updateInterval])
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

    /// The rule set as a save would write it, and what is wrong with it: port numbers typed into the ports field
    /// have to be numbers; everything else is the shared rule-set rules' verdict
    /// (`XDialEditorValidation.problems(for:in:isNew:)`). `nil` rule set when it is gone from the library.
    private func checkedDraft() -> (ruleSet: XDialRuleSet?, problems: [XDialEditorProblem]) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var problems: [XDialEditorProblem] = []

        // Built on the copy this sheet was opened with; only the differences go over the rule set as the library
        // holds it NOW (`XDialEditorMerge.mergingRuleSet`), so a refresh that changed its content meanwhile is not
        // undone.
        var rs: XDialRuleSet
        if let opened = existingRuleSet {
            guard currentRuleSet != nil else {
                return (nil, [])
            }
            rs = opened
        } else {
            // New rule set: a typed ID is used as is (the shared rules check it); empty derives a free one.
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
                if let port = XDialEditorValidation.parsePort(token) {
                    parsedPorts.append(port)
                } else if let message = XDialEditorValidation.portProblem(token, label: "端口「\(token)」") {
                    problems.append(XDialEditorProblem(.conditions, message))
                }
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
            rs.url = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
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

        if let opened = existingRuleSet, let current = currentRuleSet {
            rs = XDialEditorMerge.mergingRuleSet(original: opened, edited: rs, current: current)
        }
        problems += XDialEditorValidation.problems(for: rs, in: store.library, isNew: existingRuleSet == nil)
        return (rs, problems)
    }

    private func save() {
        errorMessage = nil
        let checked = checkedDraft()
        guard let rs = checked.ruleSet else {
            errorMessage = "这个规则集已经不在配置库里了（被订阅刷新移除，或在别处删掉了），无法保存。"
            return
        }
        guard checked.problems.isEmpty else {
            showsProblems = true
            errorMessage = editorProblemsBannerText(checked.problems)
            return
        }
        do {
            if existingRuleSet != nil {
                try store.upsertRuleSet(rs)
            } else {
                try store.createRuleSet(rs)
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

/// Searchable list of exits, opened on demand: built-ins, then every group and every line. Whether an entry can be
/// picked is the shared judgement (`XDialLibrary.exitAvailability`): one that cannot is listed greyed out with the
/// reason. A current value that can no longer be used is listed on top as "已失效" so the user sees it and picks a
/// replacement.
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
        case .routeExit:
            return catalog.unavailableReason(currentID) == nil ? nil : catalog.exitLabel(currentID)
        case .downloadDetour:
            return catalog.downloadDetourProblem(currentID) == nil ? nil : catalog.downloadDetourLabel(currentID)
        }
    }

    private static func matches(_ query: String, _ fields: String...) -> Bool {
        query.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let shownBuiltIns = builtIns.filter { Self.matches(query, $0.title, $0.keywords) }
        let shownGroups = catalog.library.groups.filter { Self.matches(query, $0.name, $0.modeDisplayName) }
        let shownLines = catalog.library.lines.filter {
            Self.matches(query, $0.name, $0.typeDisplayName, $0.server ?? "")
        }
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
                            // Rows are built as they scroll in, so the availability is only worked out for those.
                            optionRow(
                                id: group.id,
                                title: group.name,
                                subtitle: group.modeDisplayName,
                                unavailableReason: catalog.unavailableReason(group.id)
                            )
                        }
                    }
                }
                if !shownLines.isEmpty {
                    Section("线路 (\(shownLines.count))") {
                        ForEach(shownLines) { line in
                            optionRow(
                                id: line.id,
                                title: line.name,
                                subtitle: line.server.map { "\(line.typeDisplayName) · \($0)" } ?? line.typeDisplayName,
                                unavailableReason: catalog.unavailableReason(line.id)
                            )
                        }
                    }
                }
                if shownBuiltIns.isEmpty && shownGroups.isEmpty && shownLines.isEmpty {
                    Text("没有匹配的出口。")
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

    private func optionRow(
        id: String,
        title: String,
        subtitle: String,
        unavailableReason: String? = nil,
        isStale: Bool = false
    ) -> some View {
        let isUnavailable = unavailableReason != nil
        return Button {
            if !isStale && !isUnavailable {
                onSelect(id)
            }
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(isStale ? XDialTheme.failed : (isUnavailable ? Color.secondary : Color.primary))
                        .lineLimit(1)
                    Text(unavailableReason.map { "\(subtitle) · 不可选：\($0)" } ?? subtitle)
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
        .disabled(isUnavailable)
    }
}

// MARK: - Routing Target Catalog

/// Exit names and availability for the editors. Whether a target can be used as an exit is never decided here: it
/// is `XDialLibrary.exitAvailability(forTargetID:)`, the one judgement all three apps' pickers share.
private struct IOSTargetCatalog {
    let library: XDialLibrary
    let lineByID: [String: XDialLine]
    let groupByID: [String: XDialLineGroup]

    init(library: XDialLibrary) {
        self.library = library
        self.lineByID = Dictionary(library.lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.groupByID = Dictionary(library.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// What an exit that left the library is called: it has no name any more, and its internal ID is never shown.
    static let deletedExitName = "已删除的出口"

    func displayName(_ targetID: String) -> String {
        switch targetID {
        case XDialConstants.lineDirect: return "直连"
        case XDialConstants.lineBlock: return "阻断"
        default: return lineByID[targetID]?.name ?? groupByID[targetID]?.name ?? Self.deletedExitName
        }
    }

    /// A chosen value that can no longer be used: "已删除的出口" when it left the library, "已失效：名称（原因）" otherwise.
    func staleLabel(_ targetID: String, reason: String) -> String {
        isMissingTarget(targetID) ? Self.deletedExitName : "已失效：\(displayName(targetID))（\(reason)）"
    }

    func isMissingTarget(_ targetID: String) -> Bool {
        if targetID == XDialConstants.lineDirect || targetID == XDialConstants.lineBlock {
            return false
        }
        return lineByID[targetID] == nil && groupByID[targetID] == nil
    }

    /// Why `targetID` cannot be picked as an exit right now ("已停用", "没有可用成员", "已不存在"); nil when it can.
    func unavailableReason(_ targetID: String) -> String? {
        if targetID.isEmpty {
            return "尚未选择"
        }
        return library.exitAvailability(forTargetID: targetID).reason
    }

    /// Text for the button that opens the exit picker: the chosen exit, or "已失效：…" when it can no longer be used.
    func exitLabel(_ targetID: String) -> String {
        if targetID.isEmpty {
            return "未选择"
        }
        if let reason = unavailableReason(targetID) {
            return staleLabel(targetID, reason: reason)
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

    /// Why `targetID` cannot be a rule set's download exit; "" means the engine's default and is always fine.
    func downloadDetourProblem(_ targetID: String) -> String? {
        if targetID.isEmpty {
            return nil
        }
        if targetID == XDialConstants.lineBlock {
            return "不能用作下载出口"
        }
        return unavailableReason(targetID)
    }

    /// Like `exitLabel` for a rule set's download exit, where "" means "默认".
    func downloadDetourLabel(_ targetID: String) -> String {
        if targetID.isEmpty {
            return "默认"
        }
        if let problem = downloadDetourProblem(targetID) {
            return staleLabel(targetID, reason: problem)
        }
        return exitLabel(targetID)
    }
}

// MARK: - Editor Problems

/// Problems the shared editor rules (`XDialEditorValidation`) found in what is about to be saved, shown right under
/// the inputs they are about.
private struct IOSFieldProblemRows: View {
    let problems: [XDialEditorProblem]
    let fields: Set<XDialEditorProblem.Field>

    var body: some View {
        let shown = problems.filter { fields.contains($0.field) }
        ForEach(Array(shown.enumerated()), id: \.offset) { _, problem in
            Label(problem.message, systemImage: "exclamationmark.circle.fill")
                .font(.caption)
                .foregroundStyle(XDialTheme.failed)
        }
    }
}

/// The banner text for a save the shared rules refused.
private func editorProblemsBannerText(_ problems: [XDialEditorProblem]) -> String? {
    guard let first = problems.first else { return nil }
    if problems.count == 1 {
        return first.message
    }
    return "有 \(problems.count) 处需要修改，说明标在对应的输入框下面。第一处：\(first.message)"
}

// MARK: - Deleted Elsewhere Notice

/// First row of an editor sheet whose object is no longer in the library (removed by a subscription refresh or
/// deleted somewhere else while the sheet was open). What was typed stays readable; saving is refused.
private struct IOSDeletedElsewhereNotice: View {
    let kindName: String
    /// What happens to the edits instead of the default "cannot be saved".
    var message: String?

    var body: some View {
        Section {
            Label(
                message ?? "这个\(kindName)已经不在配置库里了（被订阅刷新移除，或在别处删掉了），这里的修改无法保存。需要的话先记下内容，取消后重新新建。",
                systemImage: "trash.slash"
            )
            .font(.callout)
            .foregroundStyle(XDialTheme.failed)
        }
    }
}

// MARK: - Credential Inputs

private extension View {
    /// For the secret inputs of a line (proxy / gateway passwords, keys, tokens, cookies). These are not a website
    /// login, but an untagged `SecureField` next to a text field is taken by Password AutoFill's heuristics for one.
    /// Apple documents only the lever, not an off switch: without an explicit content type the system "uses heuristics
    /// to identify the view's type", and setting `textContentType` explicitly steers them ("Enabling Password AutoFill
    /// on a text input view", "About the Password AutoFill workflow"). Measured on the iOS 26.5 and 27.0 simulators
    /// (temporary UI test, untagged baseline vs. this):
    /// - untagged: in the OpenConnect form (user name right above the password) the field is treated as a new
    ///   password: no keyboard comes up and every typed character replaces the field (only 1 character arrived); and
    ///   saving lines asked "保存密码？" (4 of 7 saves), which would copy the secret into the Passwords app.
    /// - `.oneTimeCode`: the keyboard comes up and every character arrives in all forms, paste from the edit menu
    ///   still works, but the save prompt still came (3 of 7 saves): saving is decided by secure entry alone, whatever
    ///   the content type (developer forum reports say the same of `.none` on iOS 17.4).
    /// - `.oneTimeCode` plus emptying the secret inputs before the sheet closes (`IOSLineEditorSheet.close()`): no
    ///   prompt in any save, cancel, discard or swipe-down; typing and paste unaffected.
    /// The user name fields stay untagged on purpose: `.username` would only invite AutoFill. The one side effect of
    /// `.oneTimeCode` is that a security code just received by SMS may be offered above the keyboard.
    func proxyCredentialInput() -> some View {
        textContentType(.oneTimeCode)
    }
}

// MARK: - Unsaved Changes

/// An editor sheet holding unsaved input cannot be swiped away, and "取消" asks before throwing the input away
/// (same "放弃修改？" question as on tvOS). Without unsaved input both close it straight away.
private struct IOSDiscardChangesGuard: ViewModifier {
    let hasUnsavedChanges: Bool
    @Binding var isConfirming: Bool
    let message: String
    let onDiscard: () -> Void

    func body(content: Content) -> some View {
        content
            .interactiveDismissDisabled(hasUnsavedChanges)
            .alert("放弃修改？", isPresented: $isConfirming) {
                Button("放弃修改", role: .destructive, action: onDiscard)
                Button("继续编辑", role: .cancel) {}
            } message: {
                Text(message)
            }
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

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

/// Editors show a failed save in their own banner. For an ID clash or a secret no field points at, the store
/// also records the message in `lastError`; drop that copy so the status bar does not repeat it once the sheet
/// is closed.
@MainActor
private func editorSaveFailureMessage(_ error: Error, store: AppStore) -> String {
    if let storeError = error as? AppStoreError {
        switch storeError {
        case .objectIDConflict, .lineCredentialNotReferenced:
            store.clearError()
        default:
            break
        }
    }
    return error.localizedDescription
}

private func formattedSourceUpdateTime(_ source: XDialSource) -> String? {
    guard let updatedAt = source.updatedAt, updatedAt > 0 else {
        return nil
    }
    return Date(timeIntervalSince1970: TimeInterval(updatedAt)).formatted(date: .abbreviated, time: .shortened)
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
