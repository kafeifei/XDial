import SwiftUI
import UniformTypeIdentifiers

struct IOSConfigView: View {
    @Bindable var store: AppStore
    /// Errors raised from the list itself go to the root-level status bar so they stay visible on every tab.
    @Binding var actionError: String?
    /// Bumped by the prompt slot's "查看": show just the lines whose password / key has to be entered again.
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

    /// A source row: name and marks (⚠ N warnings, "更新失败"), the subscription link under it; a subscription also has
    /// when it was last updated and "刷新". A text or file source is just its name. Details are in its editor.
    private var sourcesSection: some View {
        Section {
            ForEach(store.library.sources) { source in
                let link = (source.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                HStack(spacing: 8) {
                    Button {
                        editingSource = source
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(source.name)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if let count = source.importWarnings?.count, count > 0 {
                                    IOSBadge(text: "\(count)", tint: XDialTheme.connecting, systemImage: "exclamationmark.triangle.fill")
                                        .accessibilityLabel("\(count) 条警告")
                                }
                                if store.subscriptionAutoUpdateErrors[source.id] != nil {
                                    IOSBadge(text: "更新失败", tint: XDialTheme.connecting)
                                }
                            }
                            if !link.isEmpty {
                                Text(link)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if !link.isEmpty {
                        if let updatedAt = source.updatedAt, updatedAt > 0 {
                            RelativeTimeText(date: Date(timeIntervalSince1970: TimeInterval(updatedAt)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        Button("刷新") {
                            Task {
                                actionError = nil
                                do {
                                    _ = try await store.refreshSubscription(sourceID: source.id)
                                } catch {
                                    actionError = SystemErrorText.describe(error)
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

            // Picking a file only fills in the import form; nothing is imported before "导入" there.
            Menu {
                Button("订阅链接或文本…") {
                    showImportSheet = true
                }
                Button("从文件…") {
                    showFileImporter = true
                }
            } label: {
                // The whole row opens the menu, like the "新建…" rows (a bare label only reacts on its text).
                Label("导入…", systemImage: "plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
        } header: {
            Text("来源 (\(store.library.sources.count))")
        }
    }

    /// "兜底出口：X · 7 条规则"; an exit that can no longer carry traffic gets ⚠ (why: on the scenario page). One that
    /// left the library has no name; its internal ID is never shown.
    private static func scenarioSummary(_ scenario: XDialScenario, in library: XDialLibrary) -> Text {
        let targetID = scenario.finalLineID.isEmpty ? XDialConstants.lineDirect : scenario.finalLineID
        let name = library.knownTargetName(targetID) ?? IOSTargetCatalog.deletedExitName
        let summary = scenario.ruleCountSummary
        guard library.exitAvailability(forTargetID: targetID).reason != nil || library.knownTargetName(targetID) == nil else {
            return Text("兜底出口：\(name) · \(summary)")
        }
        let warning = Text(Image(systemName: "exclamationmark.triangle.fill")).foregroundStyle(XDialTheme.connecting)
        return Text("兜底出口：\(warning) \(name) · \(summary)")
    }

    private var scenariosSection: some View {
        Section {
            ForEach(store.library.scenarios) { scenario in
                NavigationLink {
                    IOSScenarioEditorView(store: store, scenarioID: scenario.id, actionError: $actionError)
                } label: {
                    HStack {
                        Image(systemName: ScenarioIconCatalog.symbolName(for: scenario))
                            .foregroundStyle(XDialTheme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scenario.name)
                            Self.scenarioSummary(scenario, in: store.library)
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

    /// Where a line comes from, to tell lines of one name apart: "来自订阅「X」" / "来自来源「X」" (a text or file
    /// import) / "手动添加".
    private func lineOrigin(_ line: XDialLine) -> String {
        guard let sourceID = line.sourceID, let source = store.library.sources.first(where: { $0.id == sourceID }) else {
            return "手动添加"
        }
        let isSubscription = !(source.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return "来自\(isSubscription ? "订阅" : "来源")「\(source.name)」"
    }

    private var linesSection: some View {
        // Lines that reference a password / key that is no longer stored (after "清除已保存的密码").
        let missingCredentialIDs = Set(store.linesMissingCredentials.map(\.id))
        let showsOnlyMissing = linesMissingCredentialsOnly && !missingCredentialIDs.isEmpty
        let linesToShow = visibleLines(missingCredentialIDs: missingCredentialIDs)
        // Names more than one line has (two sources with the same node, or a manual copy): those rows also say where
        // the line comes from, or they look the same.
        var nameCounts: [String: Int] = [:]
        for line in store.library.lines {
            nameCounts[line.name, default: 0] += 1
        }
        return Section {
            if !missingCredentialIDs.isEmpty {
                HStack(spacing: 8) {
                    Label(XDialCopy.missingCredentialsTitle(count: missingCredentialIDs.count), systemImage: "key.slash")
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
                        TextField("搜索线路", text: $lineSearchText)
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
                            .accessibilityLabel("清除搜索")
                        }
                    }

                    HStack(spacing: 10) {
                        Menu {
                            Button("全部") { lineTypeFilter = "" }
                            ForEach(availableLineTypesInLibrary, id: \.self) { lineType in
                                Button(XDialConstants.lineTypeDisplayName(lineType)) { lineTypeFilter = lineType }
                            }
                        } label: {
                            Label(lineTypeFilter.isEmpty ? "协议：全部" : "协议：\(XDialConstants.lineTypeDisplayName(lineTypeFilter))", systemImage: "line.3.horizontal.decrease.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)

                        if !store.library.sources.isEmpty {
                            Menu {
                                Button("全部") { lineSourceFilter = "" }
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
                                    IOSBadge(text: "已停用", tint: .secondary)
                                }
                                if missingCredentialIDs.contains(line.id) {
                                    IOSBadge(text: "需重填密码", tint: XDialTheme.connecting)
                                }
                            }
                            // A Hysteria2 line with port hopping only dials the hopping ports: its own port is left out.
                            Text("\(line.typeDisplayName)\(line.server.map { server in line.hysteria2PortHopping.map { " · \(server) · 跳跃端口 \($0.portsText)" } ?? " · \(server)\(line.serverPort.map { ":\($0)" } ?? "")" } ?? "")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if nameCounts[line.name, default: 0] > 1 {
                                Text(lineOrigin(line))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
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
                            Text("\(group.modeDisplayName) · \(store.library.effectiveGroupMembers(group).count) 条")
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

    /// "内联 · 后缀 1 · IP 段 1" (the editor's field names, short) / "远程 · <链接>".
    private func ruleSetSummary(_ rs: XDialRuleSet) -> String {
        if rs.kind == XDialConstants.ruleSetRemote {
            return "\(rs.kindDisplayName) · \(rs.url ?? "未填链接")"
        }
        let parts = [
            rs.domains.map { "域名 \($0.count)" },
            rs.domainSuffixes.map { "后缀 \($0.count)" },
            rs.domainKeywords.map { "关键词 \($0.count)" },
            rs.domainRegexes.map { "正则 \($0.count)" },
            rs.ipCIDRs.map { "IP 段 \($0.count)" },
            rs.ports.map { "端口 \($0.count)" },
            rs.portRanges.map { "端口范围 \($0.count)" }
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
            actionError = SystemErrorText.describe(error)
        }
    }

    /// Reads the picked file (the picker's access to it does not outlive this call) and opens the import form
    /// with it. The import itself only happens when the user confirms there.
    ///
    /// The name is the file's own, as on the Mac: importing "朋友分享.txt" again updates the text / file source
    /// "朋友分享" (the form's bar says so before "导入"; another name makes a new source). Only a subscription of that
    /// name gets "朋友分享 2": two sources of one name could not be told apart.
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
                    let fileName = baseName.isEmpty ? "本地导入" : baseName
                    let existing = XDialImportCopy.existingSource(forImportNamed: fileName, url: nil, in: store.library)
                    pendingFileImport = IOSImportedFile(
                        fileName: url.lastPathComponent,
                        suggestedName: existing.map { !$0.updatesSource } ?? false
                            ? XDialImportCopy.unusedSourceName(base: fileName, in: store.library)
                            : fileName,
                        data: data
                    )
                } catch {
                    actionError = "读取文件失败：\(SystemErrorText.describe(error))"
                }
            }
        case .failure(let error):
            actionError = SystemErrorText.describe(error)
        }
    }

    // MARK: - Deletion (always confirmed; what goes with the object is the shared preview's)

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

    /// The question for the store's own preview of a delete (`DeletionImpact`): its title and body say what goes
    /// with the object and what gets rewritten; a refused delete only says why ("好").
    private func requestDeletion(
        impact: DeletionImpact,
        plainAction: IOSPendingDeletion.Action,
        forcedAction: IOSPendingDeletion.Action?,
        into slot: Binding<IOSPendingDeletion?>
    ) {
        guard impact.exists else { return }
        let needsForce = impact.requiresForce && forcedAction != nil
        let isRefused = impact.isBlocked && !needsForce
        slot.wrappedValue = IOSPendingDeletion(
            title: impact.confirmationTitle,
            message: isRefused ? impact.blockedReason : impact.confirmationMessage,
            confirmLabel: needsForce ? "强制删除" : "删除",
            action: isRefused ? nil : (needsForce ? forcedAction : plainAction)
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
                actionError = SystemErrorText.describe(error)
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
}

// MARK: - Row Helpers

/// A mark on a row ("已停用", "需重填密码", "更新失败", ⚠ 2): a small capsule in its colour.
private struct IOSBadge: View {
    let text: String
    let tint: Color
    var systemImage: String?

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage)
            }
            Text(text)
        }
        .font(.caption2)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(tint.opacity(0.15), in: Capsule())
        .foregroundStyle(tint)
        .fixedSize()
    }
}

/// A file picked for import, already read into memory.
private struct IOSImportedFile: Identifiable {
    let id = UUID()
    let fileName: String
    let suggestedName: String
    let data: Data
}

// MARK: - Deletion Confirmation

/// A delete the user asked for, waiting for confirmation. `action == nil` means the delete is refused (the object
/// is still referenced and there is no forced variant) and the alert only says why. `message` nil: the title says it
/// all (spec 1.5).
private struct IOSPendingDeletion: Identifiable {
    enum Action {
        case source(id: String, forceCascade: Bool)
        case line(id: String)
        case group(id: String)
        case ruleSet(id: String, removeReferencingRules: Bool)
    }

    let id = UUID()
    let title: String
    let message: String?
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
            if let message = deletion.message {
                Text(message)
            }
        }
    }
}

// MARK: - Scenario Editor

/// A scenario, edited in place (spec 3.C.4, as on the Mac and the TV): every change is saved the moment it is made,
/// on the scenario as the library holds it then, so nothing changed elsewhere meanwhile is overwritten and there is
/// no draft to keep, compare, discard or merge. A change that would add a problem the scenario did not have is not
/// saved; the shared reason goes to the prompt slot (`actionError`). Problems it already had (an exit stopped since)
/// do not block other changes, so it can be repaired one step at a time. The name is saved on return and on leaving
/// the field or the page; an invalid one is not, and says why under the field. Leaves when the scenario is gone.
private struct IOSScenarioEditorView: View {
    @Bindable var store: AppStore
    let scenarioID: String
    @Binding var actionError: String?
    @Environment(\.dismiss) private var dismiss

    @State private var nameText = ""
    @State private var nameProblems: [XDialEditorProblem] = []
    @State private var exitPicker: ExitPickerTarget?
    @State private var showsAddRule = false
    @State private var showDeleteConfirm = false
    @FocusState private var isNameFieldFocused: Bool

    /// Which exit the picker sheet is choosing.
    private enum ExitPickerTarget: Identifiable {
        case fallback
        case rule(XDialScenarioRule, index: Int)

        var id: String {
            switch self {
            case .fallback: return "fallback"
            case .rule(let rule, _): return "rule:\(rule.id)"
            }
        }
    }

    private var scenario: XDialScenario? {
        store.library.scenarios.first { $0.id == scenarioID }
    }

    var body: some View {
        Group {
            if let scenario {
                form(scenario)
            } else {
                Color.clear
            }
        }
        .navigationTitle(scenario?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            nameText = scenario?.name ?? ""
        }
        .onChange(of: scenario == nil) { _, isGone in
            if isGone {
                dismiss()
            }
        }
        .onChange(of: scenario?.name) { _, name in
            if !isNameFieldFocused {
                nameText = name ?? ""
                nameProblems = []
            }
        }
        .onChange(of: isNameFieldFocused) { _, isFocused in
            if !isFocused {
                commitName()
            }
        }
        .onDisappear {
            commitName()
        }
        .sheet(item: $exitPicker) { target in
            IOSExitPickerSheet(
                title: target.id == "fallback" ? "兜底出口" : "出口",
                catalog: IOSTargetCatalog(library: store.library),
                currentID: currentExitID(target),
                purpose: .routeExit
            ) { selected in
                applyExit(selected, to: target)
            }
        }
        .sheet(isPresented: $showsAddRule) {
            IOSAddRuleSheet(store: store) { ruleSetID, exitID in
                let rule = XDialScenarioRule(ruleSetID: ruleSetID, lineID: exitID)
                edit { $0.rules.append(rule) }
            }
        }
        .alert(
            deletionImpact?.confirmationTitle ?? "",
            isPresented: $showDeleteConfirm,
            presenting: deletionImpact
        ) { _ in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                deleteScenario()
            }
        } message: { impact in
            if let message = impact.confirmationMessage {
                Text(message)
            }
        }
    }

    private var deletionImpact: DeletionImpact? {
        showDeleteConfirm ? store.scenarioDeletionImpact(scenarioID: scenarioID) : nil
    }

    private func form(_ scenario: XDialScenario) -> some View {
        let catalog = IOSTargetCatalog(library: store.library)
        let ruleSetNames = store.library.ruleSetNameMap()
        // An empty fallback is "direct" to the compiler and to the shared rules.
        let fallbackID = scenario.finalLineID.isEmpty ? XDialConstants.lineDirect : scenario.finalLineID
        return Form {
            Section {
                // Labelled like every editor's inputs (`IOSTextFieldRow`), with the focus this page saves on.
                LabeledContent("名称") {
                    TextField("名称", text: $nameText, prompt: Text(""))
                        .multilineTextAlignment(.trailing)
                        .focused($isNameFieldFocused)
                        .submitLabel(.done)
                        .onSubmit { commitName() }
                }
                IOSFieldProblemRows(problems: nameProblems, fields: [.objectID, .name])

                Picker("图标", selection: Binding(
                    get: { ScenarioIconCatalog.pickerSelectionKey(for: scenario.icon) },
                    set: { nextKey in
                        edit { $0.icon = nextKey.isEmpty ? nil : nextKey }
                    }
                )) {
                    let autoPreset = ScenarioIconCatalog.automaticPreset(name: scenario.name)
                    Label("自动（\(autoPreset.zhName)）", systemImage: autoPreset.symbol).tag("")
                    ForEach(ScenarioIconCatalog.presets) { item in
                        Label(item.zhName, systemImage: item.symbol).tag(item.id)
                    }
                }

                IOSExitPickerRow(title: "兜底出口", valueLabel: catalog.exitLabel(fallbackID), isStale: catalog.unavailableReason(fallbackID) != nil) {
                    isNameFieldFocused = false
                    exitPicker = .fallback
                }
            }

            Section("规则（按顺序匹配）") {
                if scenario.rules.isEmpty {
                    Text("没有规则，全部走兜底出口")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(scenario.rules.enumerated()), id: \.element.id) { index, rule in
                        ruleRow(index: index, rule: rule, count: scenario.rules.count, catalog: catalog, ruleSetNames: ruleSetNames)
                    }
                    .onDelete { offsets in
                        // Only removes rules: nothing to check.
                        let rules = offsets.map { (scenario.rules[$0], $0) }
                        edit(isGated: false) { current in
                            let indices = rules.compactMap { Self.index(of: $0.0, renderedAt: $0.1, in: current.rules) }
                            guard indices.count == rules.count else { return false }
                            current.rules.remove(atOffsets: IndexSet(indices))
                            return true
                        }
                    }
                }
                Button {
                    isNameFieldFocused = false
                    showsAddRule = true
                } label: {
                    Label("添加规则", systemImage: "plus")
                }
            }

            if store.library.scenarios.count > 1 {
                Section {
                    Button("删除场景", role: .destructive) {
                        isNameFieldFocused = false
                        showDeleteConfirm = true
                    }
                }
            }
        }
    }

    /// `1  流媒体网站  ⚠ 美西 SS（备用）⌄  ⋯`: number, rule set (with "反选" / "已停用" marks), exit, and the menu for
    /// everything else. A stopped rule is dimmed.
    private func ruleRow(
        index: Int,
        rule: XDialScenarioRule,
        count: Int,
        catalog: IOSTargetCatalog,
        ruleSetNames: [String: String]
    ) -> some View {
        let ruleSetName = ruleSetNames[rule.ruleSetID]
        let exitIsStale = catalog.unavailableReason(rule.lineID) != nil
        return HStack(spacing: 8) {
            Group {
                Text("\(index + 1)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 16, alignment: .trailing)
                if rule.invert == true {
                    IOSBadge(text: "反选", tint: .secondary)
                }
                if let ruleSetName {
                    // Gives way to the exit first, but keeps a few characters.
                    Text(ruleSetName)
                        .lineLimit(1)
                        .frame(minWidth: 56, alignment: .leading)
                } else {
                    // A rule set that left the library has no name; its internal ID is never shown.
                    Label("已删除的规则集", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(XDialTheme.connecting)
                        .lineLimit(1)
                }
                if !rule.isEnabled {
                    IOSBadge(text: "已停用", tint: .secondary)
                }
                Spacer(minLength: 4)
                Button {
                    isNameFieldFocused = false
                    exitPicker = .rule(rule, index: index)
                } label: {
                    HStack(spacing: 4) {
                        if exitIsStale {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(XDialTheme.connecting)
                        }
                        // The start of a line's name tells which line it is: cut at the end, if at all.
                        Text(catalog.exitLabel(rule.lineID))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .font(.callout)
                }
                .buttonStyle(.borderless)
                // The exit is laid out first: the rule set's name is shortened before it (badges never are).
                .layoutPriority(1)
                .accessibilityLabel("第 \(index + 1) 条规则的出口：\(catalog.exitLabel(rule.lineID))")
            }
            .opacity(rule.isEnabled ? 1 : 0.5)

            Menu {
                Button("上移") {
                    moveRule(rule, renderedAt: index, by: -1)
                }
                .disabled(index == 0)
                Button("下移") {
                    moveRule(rule, renderedAt: index, by: 1)
                }
                .disabled(index >= count - 1)
                Toggle("反选", isOn: Binding(
                    get: { rule.invert == true },
                    set: { isInverted in
                        editRule(rule, renderedAt: index) { $0.invert = isInverted ? true : nil }
                    }
                ))
                Button(rule.isEnabled ? "停用" : "启用") {
                    let enables = !rule.isEnabled
                    editRule(rule, renderedAt: index) { $0.enabled = enables ? nil : false }
                }
                Divider()
                Button("删除", role: .destructive) {
                    edit(isGated: false) { current in
                        guard let at = Self.index(of: rule, renderedAt: index, in: current.rules) else { return false }
                        current.rules.remove(at: at)
                        return true
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多操作")
        }
    }

    // MARK: Changes

    /// Changes the scenario as the library holds it now and saves it. `change` returns `false` when what it was meant
    /// for is gone (then nothing is saved and the user is asked to try again on the redrawn page). `isGated`: refuse a
    /// result with a problem the scenario did not have before; `false` for what can only move or remove problems.
    private func edit(isGated: Bool = true, _ change: (inout XDialScenario) -> Bool) {
        actionError = nil
        let library = store.library
        guard let current = library.scenarios.first(where: { $0.id == scenarioID }) else {
            return
        }
        var scenario = current
        guard change(&scenario) else {
            actionError = "场景已在别处更新，请重试"
            return
        }
        guard scenario != current else { return }
        if isGated {
            let before = Set(XDialEditorValidation.problems(for: current, in: library).map(\.message))
            let added = XDialEditorValidation.problems(for: scenario, in: library).filter { !before.contains($0.message) }
            guard added.isEmpty else {
                actionError = added.summary
                return
            }
        }
        do {
            try store.upsertScenario(scenario)
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }

    private func edit(isGated: Bool = true, _ change: (inout XDialScenario) -> Void) {
        edit(isGated: isGated) { (scenario: inout XDialScenario) -> Bool in
            change(&scenario)
            return true
        }
    }

    /// Edits the one rule a row was drawn for, found again among the rules the scenario holds now.
    private func editRule(_ rule: XDialScenarioRule, renderedAt index: Int, _ change: @escaping (inout XDialScenarioRule) -> Void) {
        edit { current in
            guard let at = Self.index(of: rule, renderedAt: index, in: current.rules) else { return false }
            change(&current.rules[at])
            return true
        }
    }

    /// Swaps the rule with whatever is next to it now; only renumbers what is already wrong.
    private func moveRule(_ rule: XDialScenarioRule, renderedAt index: Int, by direction: Int) {
        edit(isGated: false) { current in
            guard let at = Self.index(of: rule, renderedAt: index, in: current.rules) else { return false }
            let destination = at + direction
            if current.rules.indices.contains(destination) {
                current.rules.swapAt(at, destination)
            }
            return true
        }
    }

    /// The rule's index in `rules`: by its in-memory `id`; after the library was read again (every rule then has a new
    /// one), the only identical rule, or among several identical ones the one still where the row was drawn.
    private static func index(of rule: XDialScenarioRule, renderedAt index: Int, in rules: [XDialScenarioRule]) -> Int? {
        if let same = rules.firstIndex(where: { $0.id == rule.id }) {
            return same
        }
        let identical = rules.indices.filter { rules[$0] == rule }
        if identical.count == 1 {
            return identical[0]
        }
        return identical.contains(index) ? index : nil
    }

    /// The name field, saved unless the shared rules refuse it (empty, taken): then it says why under the field, and
    /// leaving the page keeps the old name.
    private func commitName() {
        guard let current = scenario else { return }
        let clean = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean != current.name else {
            nameProblems = []
            return
        }
        var candidate = current
        candidate.name = clean
        let problems = XDialEditorValidation.problems(for: candidate, in: store.library)
            .filter { $0.field == .name || $0.field == .objectID }
        guard problems.isEmpty else {
            nameProblems = problems
            return
        }
        nameProblems = []
        edit { $0.name = clean }
    }

    private func currentExitID(_ target: ExitPickerTarget) -> String {
        switch target {
        case .fallback:
            return scenario?.finalLineID ?? ""
        case .rule(let rule, let index):
            guard let rules = scenario?.rules, let at = Self.index(of: rule, renderedAt: index, in: rules) else { return "" }
            return rules[at].lineID
        }
    }

    private func applyExit(_ selected: String, to target: ExitPickerTarget) {
        switch target {
        case .fallback:
            edit { $0.finalLineID = selected }
        case .rule(let rule, let index):
            editRule(rule, renderedAt: index) { $0.lineID = selected }
        }
    }

    private func deleteScenario() {
        actionError = nil
        do {
            try store.deleteScenario(id: scenarioID)
            // The page leaves by itself once the scenario is gone from the library.
        } catch {
            actionError = SystemErrorText.describe(error)
        }
    }
}

/// "添加规则": a rule set and an exit; the rule is added at the end, not inverted (the row's menu does that).
private struct IOSAddRuleSheet: View {
    let store: AppStore
    let onAdd: (_ ruleSetID: String, _ exitID: String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var ruleSetID = ""
    @State private var exitID = XDialConstants.lineDirect
    @State private var showsExitPicker = false

    var body: some View {
        let catalog = IOSTargetCatalog(library: store.library)
        let ruleSets = store.library.ruleSets
        NavigationStack {
            Form {
                if ruleSets.isEmpty {
                    Text("还没有规则集")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("规则集", selection: $ruleSetID) {
                        ForEach(ruleSets) { ruleSet in
                            Text(ruleSet.name).tag(ruleSet.id)
                        }
                    }
                    IOSExitPickerRow(title: "出口", valueLabel: catalog.exitLabel(exitID), isStale: catalog.unavailableReason(exitID) != nil) {
                        showsExitPicker = true
                    }
                }
            }
            .navigationTitle("添加规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        onAdd(ruleSetID, exitID)
                        dismiss()
                    }
                    .disabled(!ruleSets.contains { $0.id == ruleSetID })
                }
            }
            .sheet(isPresented: $showsExitPicker) {
                IOSExitPickerSheet(title: "出口", catalog: catalog, currentID: exitID, purpose: .routeExit) { selected in
                    exitID = selected
                }
            }
        }
        .presentationDetents([.medium])
        .onAppear {
            if ruleSetID.isEmpty {
                ruleSetID = ruleSets.first?.id ?? ""
            }
        }
    }
}

// MARK: - Source Editor Sheet

private struct IOSSourceEditorSheet: View {
    @Bindable var store: AppStore
    /// The source the form is built on: the one the sheet opened with, or the library's copy once "载入最新值" moved
    /// the form onto it (`loadLatest`). The `original` of the shared merge when saving.
    @State private var openedSource: XDialSource
    private var source: XDialSource { openedSource }
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var url: String
    @State private var intervalText: String
    @State private var errorMessage: String?
    /// A save was refused by the shared rules: the problems are worked out live and shown next to the inputs.
    @State private var showsProblems = false
    @State private var confirmDiscard = false
    /// The sheet is on its way out (saved, or discarded): a second "保存" during the closing animation must not save
    /// again.
    @State private var isClosing = false

    private static let deletedMessage = "这个来源已被删除，无法保存"

    /// The inputs as a fresh form shows `source`: name, link, interval.
    private static func sourceForm(for source: XDialSource) -> [String] {
        [source.name, source.url ?? "", source.autoUpdateIntervalMinutes.map(String.init) ?? ""]
    }

    /// Name, link or interval differ from what the form was built on.
    private var hasUnsavedChanges: Bool {
        [name, url, intervalText] != Self.sourceForm(for: source)
    }

    init(store: AppStore, source: XDialSource) {
        self.store = store
        _openedSource = State(initialValue: source)
        _name = State(initialValue: source.name)
        _url = State(initialValue: source.url ?? "")
        _intervalText = State(initialValue: source.autoUpdateIntervalMinutes.map(String.init) ?? "")
    }

    /// The library's copy changed the name, link or interval under the form (the command line, another device's
    /// sync…; a refresh only moves the update time and warnings, which the form does not edit). Untouched inputs still
    /// show the old values, although a save takes the library's for them (`XDialEditorMerge.mergingSource`).
    private var hasLibraryUpdate: Bool {
        guard !isClosing, let current = currentSource else { return false }
        return Self.sourceForm(for: current) != Self.sourceForm(for: source)
    }

    /// "载入最新值": every input still showing what the form was built on takes the library's latest value; inputs
    /// changed here keep the change. The form is then built on the library's copy.
    private func loadLatest() {
        guard let current = currentSource else { return }
        if name == source.name { name = current.name }
        if url == (source.url ?? "") { url = current.url ?? "" }
        if intervalText == (source.autoUpdateIntervalMinutes.map(String.init) ?? "") {
            intervalText = current.autoUpdateIntervalMinutes.map(String.init) ?? ""
        }
        openedSource = current
        errorMessage = nil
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
        let autoUpdateFailure = store.subscriptionAutoUpdateErrors[source.id]
        return NavigationStack {
            Form {
                if currentSource == nil {
                    IOSDeletedElsewhereNotice(message: Self.deletedMessage)
                } else if hasLibraryUpdate {
                    IOSUpdatedElsewhereNotice(subject: "这个来源", onLoadLatest: loadLatest)
                }
                Section {
                    IOSTextFieldRow(label: "名称", text: $name, verbatim: false)
                    IOSFieldProblemRows(problems: problems, fields: [.objectID, .kind, .name])
                    IOSTextFieldRow(label: "订阅链接", text: $url, prompt: "可留空", keyboard: .URL)
                    IOSFieldProblemRows(problems: problems, fields: [.url])
                }

                if hasURL {
                    Section {
                        IOSTextFieldRow(label: "自动更新", text: $intervalText, prompt: "分钟，不填则不自动更新", keyboard: .numberPad)
                        IOSFieldProblemRows(problems: problems, fields: [.autoUpdateInterval])
                    } footer: {
                        Text("App 运行时检查，最少 \(XDialEditorValidation.autoUpdateMinimumMinutes) 分钟")
                    }
                }

                if formattedSourceUpdateTime(shown) != nil || autoUpdateFailure != nil {
                    Section("更新状态") {
                        if let updated = formattedSourceUpdateTime(shown) {
                            LabeledContent("上次更新", value: updated)
                        }
                        if let autoUpdateFailure {
                            Text("自动更新失败：\(autoUpdateFailure)")
                                .font(.callout)
                                .foregroundStyle(XDialTheme.failed)
                        }
                    }
                }

                if let warnings = shown.importWarnings, !warnings.isEmpty {
                    // Warnings only (what needs attention); the notes of the import are the section below.
                    Section("警告 (\(warnings.count))") {
                        ForEach(warnings, id: \.self) { warning in
                            Text(warning)
                                .font(.caption)
                                .foregroundStyle(XDialTheme.connecting)
                                .textSelection(.enabled)
                        }
                    }
                }

                // What this source's latest import / refresh did, while the store still has it unread: neutral, never
                // counted with the warnings. Not kept on the source.
                if let notes = store.lastSubscriptionNotes, notes.sourceID == source.id, !notes.notes.isEmpty {
                    Section("导入说明 (\(notes.notes.count))") {
                        ForEach(Array(notes.notes.enumerated()), id: \.offset) { _, note in
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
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
            .navigationTitle("编辑来源")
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
                    .disabled(isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(isClosing)
                }
            }
        }
        .modifier(IOSDiscardChangesGuard(
            hasUnsavedChanges: hasUnsavedChanges,
            isConfirming: $confirmDiscard,
            onDiscard: { close() }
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

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }

    private func save() {
        guard !isClosing else { return }
        errorMessage = nil
        let checked = checkedDraft()
        guard let updated = checked.source else {
            errorMessage = Self.deletedMessage
            return
        }
        guard checked.problems.isEmpty else {
            showsProblems = true
            errorMessage = editorProblemsBannerText(checked.problems)
            return
        }
        do {
            try store.upsertSource(updated)
            close()
        } catch {
            errorMessage = SystemErrorText.describe(error)
        }
    }
}

// MARK: - Subscription Import Sheet

/// "导入": one form for all three ways in: a link, pasted text, or a file picked beforehand (`file`). Nothing is
/// imported until "导入" is pressed here. The name may be left empty (the core then names the source "订阅导入").
private struct IOSSubscriptionImportSheet: View {
    @Bindable var store: AppStore
    let file: IOSImportedFile?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var url = ""
    @State private var rawText = ""
    @State private var useText = false
    @State private var linesOnly = false
    /// This sheet's own import is running (`store.isBusy` alone is also true for someone else's refresh). An import
    /// cannot be called off once started: meanwhile the sheet cannot be cancelled or swiped away.
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var confirmDiscard = false
    /// Imported and closing: "导入" must not run a second import during the closing animation.
    @State private var isClosing = false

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

    /// A link to download, text to read, or the picked file; the name may be empty.
    private var hasRequiredInput: Bool {
        if file != nil {
            return true
        }
        let payload = useText ? rawText : url
        return !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The source name `runImport` hands to the import: what was typed, empty for the core's own ("订阅导入").
    private var typedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The subscription link `runImport` hands to the import, `nil` for content (a file, pasted text).
    private var importLink: String? {
        file == nil && !useText ? url.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// What importing as filled in now does to a source already in the library (the shared rule, which is the
    /// core's), from exactly what `runImport` would hand over: it UPDATES that source, or makes a new one named
    /// like it. By link only once there is one (it alone decides then); pasted text once there is a name or text.
    private var existingSource: XDialImportCopy.ExistingSourceImport? {
        if let link = importLink, link.isEmpty { return nil }
        if file == nil, useText, typedName.isEmpty, rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        return XDialImportCopy.existingSource(forImportNamed: typedName, url: importLink, in: store.library)
    }

    /// The bottom bar: what the import does to a source already there, or why "导入" waits.
    private var notices: [IOSEditorNotice] {
        var notices: [IOSEditorNotice] = []
        if let existing = existingSource {
            notices.append(IOSEditorNotice(
                text: existing.note,
                systemImage: existing.updatesSource ? "arrow.triangle.2.circlepath" : "square.on.square"
            ))
        }
        if store.isBusy, !isImporting, !isClosing {
            notices.append(IOSEditorNotice(text: "另一项导入或刷新完成后才能导入", systemImage: "hourglass"))
        }
        return notices
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if file == nil {
                        Picker("导入方式", selection: $useText) {
                            Text("订阅链接").tag(false)
                            Text("粘贴文本").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    IOSTextFieldRow(label: "来源名称", text: $name, prompt: "留空自动命名", verbatim: false)
                    if let file {
                        LabeledContent("文件", value: file.fileName)
                        LabeledContent("大小", value: file.data.count.formatted(.byteCount(style: .file)))
                    } else if useText {
                        TextEditor(text: $rawText)
                            .frame(minHeight: 150)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("导入内容")
                    } else {
                        IOSTextFieldRow(label: "订阅链接", text: $url, prompt: "https://…", keyboard: .URL)
                    }
                } footer: {
                    if file == nil, useText {
                        Text("支持 Clash、Surge 配置和分享链接")
                    }
                }

                Section {
                    Toggle("仅导入线路", isOn: $linesOnly)
                } footer: {
                    if linesOnly {
                        Text(XDialImportCopy.linesOnlyNote(sourceName: typedName.isEmpty ? "订阅导入" : typedName, in: store.library))
                    }
                }
            }
            .modifier(IOSEditorErrorBanner(message: $errorMessage))
            .modifier(IOSEditorNoticeBar(notices: notices))
            .navigationTitle("导入")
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
                    // The import would go on anyway: nothing to cancel, and nothing would be "lost".
                    .disabled(isImporting || isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isImporting ? "导入中…" : "导入") {
                        // Marked busy before the task starts, so a second tap cannot start a second import.
                        guard !isImporting, !isClosing else { return }
                        isImporting = true
                        Task { await runImport() }
                    }
                    .disabled(!hasRequiredInput || store.isBusy || isImporting || isClosing)
                }
            }
            .onChange(of: useText) { _, _ in
                errorMessage = nil
            }
        }
        .modifier(IOSDiscardChangesGuard(
            // An import under way finishes (or fails) in this sheet: it is not swiped away meanwhile either.
            hasUnsavedChanges: hasUnsavedChanges || isImporting || isClosing,
            isConfirming: $confirmDiscard,
            onDiscard: { dismiss() }
        ))
    }

    /// Runs with `isImporting` already set by the button; clears it when done.
    private func runImport() async {
        defer { isImporting = false }
        errorMessage = nil
        // The very values `existingSource` was worked out from.
        let cleanName = typedName
        // Only the input of the selected way in is used; the others never leak into the source.
        var content: Data?
        var cleanURL = ""
        if let file {
            content = file.data
        } else if useText {
            content = Data(rawText.utf8)
        } else {
            cleanURL = importLink ?? ""
            if let problem = XDialEditorValidation.httpURLProblem(cleanURL, label: "订阅链接") {
                errorMessage = problem
                return
            }
        }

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
            isClosing = true
            dismiss()
        } catch {
            errorMessage = SystemErrorText.describe(error)
        }
    }
}

// MARK: - Line Editor Sheet

private struct IOSLineEditorSheet: View {
    @Bindable var store: AppStore
    /// The line the form is built on: the one the sheet opened with, or the library's copy once "载入最新值" moved the
    /// form onto it (`loadLatest`). The `original` of the shared merge when saving.
    @State private var openedLine: XDialLine?
    private var existingLine: XDialLine? { openedLine }
    /// The line's secrets as they were when the form was built on it (`XDialEditorReload.storedSecrets`, empty values
    /// left out): a secret that was not retyped is not written back, so one a subscription update rotated meanwhile
    /// survives the save.
    @State private var openedSecrets: [String: String]
    /// The WireGuard peers after the first (no inputs here, kept as they are) as they were when the form was built on
    /// the line, with whether the keychain had each pre-shared key then (`XDialEditorReload.otherPeerSignatures`).
    /// Taken at that moment: recomputed later it could not tell that a key went from the keychain meanwhile.
    @State private var loadedPeerSignatures: [XDialEditorReload.PeerSignature]
    @Environment(\.dismiss) private var dismiss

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

    /// Switching protocols emptied a password / UUID / key that had been filled in: what was emptied, for the
    /// bottom bar (`XDialEditorInputs.secretClearedNotice`).
    @State private var secretClearedNotice: String?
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
    @State private var openedForm: FormValues?
    @State private var confirmDiscard = false
    /// The sheet is on its way out (saved, or discarded). From then on nothing is saved again: `close()` empties the
    /// secret inputs before the sheet goes, and a second "保存" during the closing animation would read those empty
    /// inputs as "cleared" and delete the secrets (or, for a new line, create it a second time).
    @State private var isClosing = false
    /// The protocol "载入最新值" just put into the picker: that switch is not the user's, and must not reset the
    /// inputs it loaded along with it (`protocolChanged`).
    @State private var typeLoadedFromLibrary: String?
    /// "载入最新值" changed the protocol (or the SSH login) and replaced credentials the user had typed: the shared
    /// sentence saying so (`XDialEditorReload.ReloadCredentialOutcome.notice`). Until the next load or protocol switch.
    @State private var reloadCredentialNotice: String?
    /// "去掉前置代理" was pressed: the save drops `extra.detour` (this form cannot pick another front proxy, only take
    /// it away). The merge keeps that as the user's change (`XDialEditorMerge.lineUpdate`: a key the edited `extra`
    /// no longer has is removed, also when the library changed its value meanwhile).
    @State private var detourRemoved = false
    /// "刷新订阅" from this form went through: what came of it for this line. At the top, as the rows that had the
    /// button go once the refreshed line has nothing left to fix. Until the next load or refresh.
    @State private var subscriptionRefreshStatus: String?
    /// The subscription "刷新订阅" from this form is refreshing, `nil` when none. Meanwhile "保存" and "载入最新值" wait:
    /// a save during the download would be put back by the refresh's merge right after it (a refresh replaces the
    /// subscription's lines). Only this form's refresh spins its button; `store.isBusy` (any refresh, import or
    /// connection) only disables it.
    @State private var refreshingSourceName: String?
    /// The line as the library held it right after "刷新订阅" from this form, with the subscription's name. While the
    /// library still holds exactly that, what is left to fix is the subscription's own line
    /// (`XDialEditorInputs.messageAfterRefresh`), and refreshing again is not offered.
    @State private var lineAfterFormRefresh: (line: XDialLine, sourceName: String)?
    /// "刷新订阅" from this form removed the line: the subscription's name. Said at the top (`removedByRefreshText`).
    @State private var lineRemovedByRefreshFrom: String?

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
            let isKey = XDialEditorValidation.looksLikeSSHPrivateKey(storedCred)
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

    /// Every input of the form (secrets included), as a fresh form shows a line: what "unsaved" is measured against,
    /// and what tells that the library's copy of the line changed under the form (`libraryUpdate`).
    private struct FormValues: Equatable {
        var name = "", type = "", server = "", serverPortText = "", username = "", secretInput = ""
        var uuid = "", method = "", flow = ""
        var tlsServerName = "", utlsFingerprint = "", transportType = "", transportPath = "", transportServiceName = ""
        var ocFlavor = "", ocAuthGroup = "", ocTokenMode = "", ocDomainsText = "", totpSecretInput = "", ocCookieInput = ""
        var tsControlURL = "", tsHostname = "", tsExitNode = "", tsDomainsText = "", tsAuthKeyInput = ""
        var wgLocalAddressText = "", wgPrivateKeyInput = "", wgPeerServer = "", wgPeerPortText = ""
        var wgPeerPublicKey = "", wgAllowedIPsText = "", sshPrivateKeyInput = ""
        var enabled = true, tlsEnabled = false, tlsInsecure = false, ocNoUDP = false
        var tsAcceptRoutes = false, tsExitNodeAllowLAN = false, tsEphemeral = false
        var sshUsesPrivateKey = false, isReplacingSSHKey = false
    }

    /// Each text input of `FormValues` with its state.
    private static var textInputs: [(WritableKeyPath<FormValues, String>, ReferenceWritableKeyPath<IOSLineEditorSheet, String>)] {
        [
            (\.name, \.name), (\.type, \.type), (\.server, \.server),
            (\.serverPortText, \.serverPortText), (\.username, \.username), (\.secretInput, \.secretInput),
            (\.uuid, \.uuid), (\.method, \.method), (\.flow, \.flow), (\.tlsServerName, \.tlsServerName),
            (\.utlsFingerprint, \.utlsFingerprint), (\.transportType, \.transportType),
            (\.transportPath, \.transportPath), (\.transportServiceName, \.transportServiceName),
            (\.ocFlavor, \.ocFlavor), (\.ocAuthGroup, \.ocAuthGroup), (\.ocTokenMode, \.ocTokenMode),
            (\.ocDomainsText, \.ocDomainsText), (\.totpSecretInput, \.totpSecretInput), (\.ocCookieInput, \.ocCookieInput),
            (\.tsControlURL, \.tsControlURL), (\.tsHostname, \.tsHostname), (\.tsExitNode, \.tsExitNode),
            (\.tsDomainsText, \.tsDomainsText), (\.tsAuthKeyInput, \.tsAuthKeyInput),
            (\.wgLocalAddressText, \.wgLocalAddressText), (\.wgPrivateKeyInput, \.wgPrivateKeyInput),
            (\.wgPeerServer, \.wgPeerServer), (\.wgPeerPortText, \.wgPeerPortText),
            (\.wgPeerPublicKey, \.wgPeerPublicKey), (\.wgAllowedIPsText, \.wgAllowedIPsText),
            (\.sshPrivateKeyInput, \.sshPrivateKeyInput)
        ]
    }

    /// Each switch of `FormValues` with its state.
    private static var flagInputs: [(WritableKeyPath<FormValues, Bool>, ReferenceWritableKeyPath<IOSLineEditorSheet, Bool>)] {
        [
            (\.enabled, \.enabled), (\.tlsEnabled, \.tlsEnabled), (\.tlsInsecure, \.tlsInsecure),
            (\.ocNoUDP, \.ocNoUDP), (\.tsAcceptRoutes, \.tsAcceptRoutes), (\.tsExitNodeAllowLAN, \.tsExitNodeAllowLAN),
            (\.tsEphemeral, \.tsEphemeral), (\.sshUsesPrivateKey, \.sshUsesPrivateKey),
            (\.isReplacingSSHKey, \.isReplacingSSHKey)
        ]
    }

    /// What a fresh form shows for `line` (`nil`: a new line) with the keychain holding `credentials`.
    private static func formValues(for line: XDialLine?, credentials: [String: String]) -> FormValues {
        var form = FormValues()
        let initialType = line?.type ?? XDialConstants.lineTypeVLESS
        form.name = line?.name ?? ""
        form.type = initialType
        form.enabled = line?.enabled ?? true
        form.server = line?.server ?? ""
        // A new line starts with the protocol's usual port where it has one; never filled in at save time.
        form.serverPortText = line?.serverPort.map(String.init)
            ?? (line == nil ? XDialEditorValidation.defaultPortText(forLineType: initialType) : "")
        form.username = line?.username ?? ""
        form.method = line?.method ?? (line == nil ? "aes-256-gcm" : "")
        form.flow = line?.flow ?? ""

        let credentialInputs = Self.credentialInputs(for: line, type: initialType, credentials: credentials)
        form.uuid = credentialInputs.uuid
        form.secretInput = credentialInputs.secret
        form.sshUsesPrivateKey = credentialInputs.sshUsesPrivateKey

        form.tlsEnabled = Self.initialTLSEnabled(existingLine: line, type: initialType)
        form.tlsServerName = line?.tls?.serverName ?? ""
        form.tlsInsecure = line?.tls?.insecure ?? false
        form.utlsFingerprint = line?.tls?.utlsFingerprint ?? ""
        form.transportType = line?.transport?.type ?? ""
        form.transportPath = line?.transport?.path ?? ""
        form.transportServiceName = line?.transport?.serviceName ?? ""

        form.ocFlavor = line?.openconnect?.flavor?.nilIfEmpty ?? "anyconnect"
        form.ocAuthGroup = line?.openconnect?.authGroup ?? ""
        form.ocTokenMode = line?.openconnect?.tokenMode ?? ""
        form.ocNoUDP = line?.openconnect?.noUDP ?? false
        form.ocDomainsText = (line?.openconnect?.domains ?? []).joined(separator: ", ")
        form.totpSecretInput = line?.openconnect?.totpCredentialRef.flatMap { credentials[$0] } ?? ""
        form.ocCookieInput = line?.openconnect?.cookieRef.flatMap { credentials[$0] } ?? ""

        // Absent flags mean "off" to the compiler; only a brand-new Tailscale line starts with the friendlier defaults.
        let isNewLine = line == nil
        form.tsControlURL = line?.tailscale?.controlURL ?? ""
        form.tsHostname = line?.tailscale?.hostname ?? ""
        form.tsAcceptRoutes = line?.tailscale?.acceptRoutes ?? isNewLine
        form.tsExitNode = line?.tailscale?.exitNode ?? ""
        form.tsExitNodeAllowLAN = line?.tailscale?.exitNodeAllowLAN ?? isNewLine
        form.tsEphemeral = line?.tailscale?.ephemeral ?? false
        form.tsDomainsText = (line?.tailscale?.domains ?? []).joined(separator: ", ")
        form.tsAuthKeyInput = line?.tailscale?.authKeyRef.flatMap { credentials[$0] } ?? ""

        let firstPeer = line?.wireguard?.peers.first
        form.wgLocalAddressText = line?.wireguard.map { $0.localAddress.joined(separator: ", ") } ?? "10.0.0.2/32"
        form.wgPrivateKeyInput = line?.wireguard.flatMap { credentials[$0.privateKeyRef] } ?? ""
        form.wgPeerServer = firstPeer?.server ?? ""
        form.wgPeerPortText = firstPeer.map { String($0.serverPort) } ?? "51820"
        form.wgPeerPublicKey = firstPeer?.publicKey ?? ""
        form.wgAllowedIPsText = firstPeer.map { ($0.allowedIPs ?? []).joined(separator: ", ") } ?? Self.defaultWireGuardAllowedIPs
        return form
    }

    init(store: AppStore, existingLine: XDialLine?) {
        self.store = store
        _openedLine = State(initialValue: existingLine)
        _openedSecrets = State(initialValue: XDialEditorReload.storedSecrets(of: existingLine, in: store.credentials))
        _loadedPeerSignatures = State(
            initialValue: XDialEditorReload.otherPeerSignatures(of: existingLine, credentials: store.credentials)
        )
        let form = Self.formValues(for: existingLine, credentials: store.credentials)
        _name = State(initialValue: form.name)
        _type = State(initialValue: form.type)
        _enabled = State(initialValue: form.enabled)
        _server = State(initialValue: form.server)
        _serverPortText = State(initialValue: form.serverPortText)
        _username = State(initialValue: form.username)
        _method = State(initialValue: form.method)
        _flow = State(initialValue: form.flow)
        _uuid = State(initialValue: form.uuid)
        _secretInput = State(initialValue: form.secretInput)
        _sshUsesPrivateKey = State(initialValue: form.sshUsesPrivateKey)
        _tlsInputsFamily = State(initialValue: Self.tlsFamily(form.type))
        _tlsEnabled = State(initialValue: form.tlsEnabled)
        _tlsServerName = State(initialValue: form.tlsServerName)
        _tlsInsecure = State(initialValue: form.tlsInsecure)
        _utlsFingerprint = State(initialValue: form.utlsFingerprint)
        _transportType = State(initialValue: form.transportType)
        _transportPath = State(initialValue: form.transportPath)
        _transportServiceName = State(initialValue: form.transportServiceName)
        _ocFlavor = State(initialValue: form.ocFlavor)
        _ocAuthGroup = State(initialValue: form.ocAuthGroup)
        _ocTokenMode = State(initialValue: form.ocTokenMode)
        _ocNoUDP = State(initialValue: form.ocNoUDP)
        _ocDomainsText = State(initialValue: form.ocDomainsText)
        _totpSecretInput = State(initialValue: form.totpSecretInput)
        _ocCookieInput = State(initialValue: form.ocCookieInput)
        _tsControlURL = State(initialValue: form.tsControlURL)
        _tsHostname = State(initialValue: form.tsHostname)
        _tsAcceptRoutes = State(initialValue: form.tsAcceptRoutes)
        _tsExitNode = State(initialValue: form.tsExitNode)
        _tsExitNodeAllowLAN = State(initialValue: form.tsExitNodeAllowLAN)
        _tsEphemeral = State(initialValue: form.tsEphemeral)
        _tsDomainsText = State(initialValue: form.tsDomainsText)
        _tsAuthKeyInput = State(initialValue: form.tsAuthKeyInput)
        _wgLocalAddressText = State(initialValue: form.wgLocalAddressText)
        _wgPrivateKeyInput = State(initialValue: form.wgPrivateKeyInput)
        _wgPeerServer = State(initialValue: form.wgPeerServer)
        _wgPeerPortText = State(initialValue: form.wgPeerPortText)
        _wgPeerPublicKey = State(initialValue: form.wgPeerPublicKey)
        _wgAllowedIPsText = State(initialValue: form.wgAllowedIPsText)
    }

    var body: some View {
        // Worked out on every change once a save was refused, or while the opened line misses secrets: a lost secret
        // this form has no input for (a pre-shared key, a Hysteria2 obfuscation password) is listed from the start.
        let checkedProblems = showsProblems || openedWithLostSecrets ? checkedDraft().problems : []
        let allProblems = showsProblems ? checkedProblems : []
        // Next to the inputs: what this form can fix (the shared `XDialEditorInputs.iPhoneCanFix`). The rest is
        // listed in `otherProblemsSection` with where to fix it.
        let problems = allProblems.filter { XDialEditorInputs.iPhoneCanFix($0, lineType: type) }
        // "还需要修改": what this page cannot fix (lost secrets without an input are listed from the start).
        let otherProblems = showsProblems ? allProblems : checkedProblems.filter(Self.isLostSecretProblem)
        return NavigationStack {
            Form {
                if existingLine != nil, currentLine == nil {
                    IOSDeletedElsewhereNotice(message: "这条线路已被删除，保存会另建为手动线路")
                } else if hasLibraryUpdate {
                    IOSUpdatedElsewhereNotice(subject: "这条线路", loadDisabled: refreshingSourceName != nil, onLoadLatest: loadLatest)
                }
                if let refreshingSourceName {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在刷新「\(refreshingSourceName)」…")
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else if let status = (currentLine == nil ? lineRemovedByRefreshFrom : nil)
                            .map({ removedByRefreshText(sourceName: $0, otherProblems: otherProblems) })
                            ?? subscriptionRefreshStatus {
                    Section {
                        Label(status, systemImage: "arrow.clockwise")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section("基本信息") {
                    IOSTextFieldRow(label: "名称", text: $name, verbatim: false)
                    // A new line's ID comes from its name: what is wrong with it is fixed by another name.
                    IOSFieldProblemRows(problems: problems, fields: [.objectID, .name])
                    Picker("协议", selection: $type) {
                        ForEach(Self.supportedLineTypes, id: \.self) { lineType in
                            Text(XDialConstants.lineTypeDisplayName(lineType)).tag(lineType)
                        }
                    }
                    .onChange(of: type) { previousType, nextType in
                        if let loaded = typeLoadedFromLibrary {
                            typeLoadedFromLibrary = nil
                            if loaded == nextType { return }
                        }
                        protocolChanged(from: previousType, to: nextType)
                    }
                    IOSFieldProblemRows(problems: problems, fields: [.type])
                    Toggle("启用", isOn: $enabled)
                    detourRows(problems)
                }

                otherProblemsSection(otherProblems)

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
            .modifier(IOSEditorNoticeBar(notices: bottomNotices))
            .onChange(of: allProblems) { _, current in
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
                    .disabled(isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        // Until this form's "刷新订阅" is done (said at the top).
                        .disabled(isClosing || refreshingSourceName != nil)
                }
            }
        }
        .onAppear {
            if openedForm == nil {
                openedForm = formValues
            }
        }
        .modifier(IOSDiscardChangesGuard(
            hasUnsavedChanges: hasUnsavedChanges,
            isConfirming: $confirmDiscard,
            onDiscard: { close() }
        ))
    }

    /// Closes the sheet with every secret input emptied first, so Password AutoFill has nothing to offer to save in
    /// "保存密码？" (see `proxyCredentialInput`). The fields are emptied one run-loop turn before the sheet goes; the
    /// inputs are not read any more by then (a save has already handed its values to the store). A swipe-down is only
    /// possible without unsaved input, and secrets the sheet merely shows were never offered for saving (measured).
    /// `isClosing` keeps `save()` from running on the emptied inputs meanwhile.
    private func close() {
        guard !isClosing else { return }
        isClosing = true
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

    /// Every input of the form as it is now.
    private var formValues: FormValues {
        var form = FormValues()
        for (field, input) in Self.textInputs {
            form[keyPath: field] = self[keyPath: input]
        }
        for (field, input) in Self.flagInputs {
            form[keyPath: field] = self[keyPath: input]
        }
        return form
    }

    private var hasUnsavedChanges: Bool {
        // Emptying the secret inputs on the way out is not an edit.
        guard !isClosing, let openedForm else { return false }
        return openedForm != formValues || !clearedSecretRefs.isEmpty || detourRemoved
    }

    /// The library's copy of the line differs, in something this form shows, from the copy the form was built on (a
    /// subscription refresh or an edit elsewhere while the sheet is open), or a peer after the first changed, or its
    /// pre-shared key went from / came back to the keychain (`XDialEditorReload.otherPeerSignatures`). Untouched
    /// inputs still show the old values, although a save takes the library's for them (`XDialEditorMerge.lineUpdate`):
    /// said in the form, with "载入最新值". Not while the sheet is closing (a save just changed the library).
    private var hasLibraryUpdate: Bool {
        guard !isClosing, let existingLine, let opened = openedForm, let current = currentLine else {
            return false
        }
        return libraryFormValues(for: current, keepingLoginOf: opened) != opened
            || current.detourTargetID != existingLine.detourTargetID
            || XDialEditorReload.otherPeerSignatures(of: current, credentials: store.credentials) != loadedPeerSignatures
    }

    /// What a fresh form shows for the library's `line`, except the SSH login when the line's stored secret cannot be
    /// read (`XDialEditorReload.sshUsesPrivateKeyIfKnown` is nil: the keychain lost it): then `form`'s choice stays.
    /// A key that went from the keychain is a lost secret (said by the lost-secret rows), not a login changed to a
    /// password.
    private func libraryFormValues(for line: XDialLine, keepingLoginOf form: FormValues) -> FormValues {
        var values = Self.formValues(for: line, credentials: store.credentials)
        if line.type == XDialConstants.lineTypeSSH,
           XDialEditorReload.sshUsesPrivateKeyIfKnown(line, secrets: XDialEditorReload.storedSecrets(of: line, in: store.credentials)) == nil {
            values.sshUsesPrivateKey = form.sshUsesPrivateKey
        }
        return values
    }

    /// The text inputs that hold credentials (keychain values, the UUID; the SSH key pasted here).
    private static let credentialTextFields: [WritableKeyPath<FormValues, String>] = [
        \.secretInput, \.uuid, \.totpSecretInput, \.ocCookieInput, \.tsAuthKeyInput, \.wgPrivateKeyInput,
        \.sshPrivateKeyInput
    ]

    /// The switches that decide what the credential inputs mean (SSH password or private key login).
    private static let credentialFlagFields: [WritableKeyPath<FormValues, Bool>] = [\.sshUsesPrivateKey, \.isReplacingSSHKey]

    /// "载入最新值", the shared rules of `XDialEditorReload`:
    /// - every input still showing what the form was built on takes the library's latest value; inputs changed here
    ///   keep the change;
    /// - when the load changes the form's protocol or SSH login (the library's change, not a switch by the user), the
    ///   credential inputs all take the library's values, also typed ones (credentials never move from one protocol to
    ///   another), "不再使用" is dropped, and the shared notice says what was not carried over. A protocol (login)
    ///   the user switched here stays, and so do the credentials typed for it;
    /// - "不再使用" keeps only references still lost on the library's line;
    /// - the form is then built on the library's copy: the merge's `original`, its stored secrets and peers, and what
    ///   "unsaved" is measured against.
    private func loadLatest() {
        guard let current = currentLine, let opened = openedForm else { return }
        let latestSecrets = XDialEditorReload.storedSecrets(of: current, in: store.credentials)
        let now = formValues
        // The SSH login the library's line has, or the form's own choice while its secret cannot be read.
        let latest = libraryFormValues(for: current, keepingLoginOf: now)
        let credentialsWereEdited = Self.credentialTextFields.contains { now[keyPath: $0] != opened[keyPath: $0] }
            || Self.credentialFlagFields.contains { now[keyPath: $0] != opened[keyPath: $0] }
            || !clearedSecretRefs.isEmpty
        let outcome = XDialEditorReload.credentialOutcomeOfReload(
            base: existingLine,
            baseSecrets: openedSecrets,
            latest: current,
            latestSecrets: latestSecrets,
            credentialsWereEdited: credentialsWereEdited
        )
        // Only a change the load makes to the form: a protocol / login the user switched here is theirs (an SSH
        // login changed elsewhere means nothing to a form the user already switched to another protocol).
        let credentialsFollowLibrary = now.type == opened.type
            && (outcome.protocolChanged || (outcome.sshLoginChanged && now.sshUsesPrivateKey == opened.sshUsesPrivateKey))

        var next = now
        for (field, _) in Self.textInputs where now[keyPath: field] == opened[keyPath: field] {
            next[keyPath: field] = latest[keyPath: field]
        }
        for (field, _) in Self.flagInputs where now[keyPath: field] == opened[keyPath: field] {
            next[keyPath: field] = latest[keyPath: field]
        }
        if credentialsFollowLibrary {
            for field in Self.credentialTextFields {
                next[keyPath: field] = latest[keyPath: field]
            }
            for field in Self.credentialFlagFields {
                next[keyPath: field] = latest[keyPath: field]
            }
            clearedSecretRefs = []
            reloadCredentialNotice = outcome.notice
        } else {
            clearedSecretRefs = XDialEditorReload.clearedReferencesAfterReload(
                cleared: clearedSecretRefs,
                line: current,
                secrets: latestSecrets
            )
            reloadCredentialNotice = nil
        }
        if next.type != type {
            typeLoadedFromLibrary = next.type
            secretClearedNotice = nil
            let family = Self.tlsFamily(next.type)
            if family != .none {
                tlsInputsFamily = family
            }
        }
        for (field, input) in Self.textInputs {
            self[keyPath: input] = next[keyPath: field]
        }
        for (field, input) in Self.flagInputs {
            self[keyPath: input] = next[keyPath: field]
        }
        if current.detourTargetID == nil {
            // Nothing left to take away (removed elsewhere as well).
            detourRemoved = false
        }
        subscriptionRefreshStatus = nil
        openedLine = current
        openedSecrets = latestSecrets
        loadedPeerSignatures = XDialEditorReload.otherPeerSignatures(of: current, credentials: store.credentials)
        openedForm = latest
        errorMessage = nil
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
        reloadCredentialNotice = nil
        // The usual port of the old protocol follows the protocol; a port the user typed stays.
        serverPortText = XDialEditorValidation.portTextAfterTypeChange(serverPortText, from: previousType, to: nextType)
        let stored = storedLine
        let returnsToStoredType = stored?.type == nextType

        let hadCredentialInput = !secretInput.isEmpty || !uuid.isEmpty || !sshPrivateKeyInput.isEmpty
        let clearedOnlyUUID = secretInput.isEmpty && sshPrivateKeyInput.isEmpty
        let previousMeaning = XDialEditorReload.secretMeaning(ofType: previousType, sshUsesPrivateKey: sshUsesPrivateKey)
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
        if returnsToStoredType {
            secretClearedNotice = nil
        } else if hadCredentialInput {
            secretClearedNotice = clearedOnlyUUID
                ? "已清空 UUID，请重新填写"
                : XDialEditorInputs.secretClearedNotice(old: previousMeaning, new: XDialEditorReload.secretMeaning(ofType: nextType))
                    ?? "已清空\(previousMeaning.label ?? "密码")，请重新填写"
        }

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

    /// Stored settings the selected protocol does not take over and that saving therefore drops, for the bottom bar:
    /// "TLS、传输层设置会清除", "附加参数会清除". (TLS, transport and multiplex move along between protocols that both
    /// read them.)
    private var droppedSettingsNotes: [String] {
        guard let stored = storedLine, stored.type != type else { return [] }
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
            notes.append("\(dropped.joined(separator: "、"))设置会清除")
        }
        // `extra` is merged verbatim into the engine configuration; only the detour is protocol-agnostic.
        if !stored.extraDisplayNames().isEmpty {
            notes.append("附加参数会清除")
        }
        return notes
    }

    /// The bottom bar (the first two): which changes the next refresh puts back, what a protocol switch emptied,
    /// what it drops, and a stored SSH key a password login deletes.
    private var bottomNotices: [IOSEditorNotice] {
        var notices: [IOSEditorNotice] = []
        if let revertNotice {
            notices.append(IOSEditorNotice(text: revertNotice, systemImage: "arrow.uturn.backward"))
        }
        if let cleared = reloadCredentialNotice ?? secretClearedNotice {
            notices.append(IOSEditorNotice(text: cleared, systemImage: "key.slash"))
        }
        notices += droppedSettingsNotes.map { IOSEditorNotice(text: $0, systemImage: "exclamationmark.circle") }
        if type == XDialConstants.lineTypeSSH, !sshUsesPrivateKey, hasStoredSSHPrivateKey {
            // The line has one credential slot: saving with the password login replaces the key.
            notices.append(IOSEditorNotice(text: "保存后会删除已保存的私钥", systemImage: "exclamationmark.circle"))
        }
        return notices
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

    /// "可选" wherever the shared rules accept the line without a password (the same cases that offer "不再使用").
    private var secretFieldPrompt: String {
        switch type {
        case XDialConstants.lineTypeTUIC, XDialConstants.lineTypeSOCKS, XDialConstants.lineTypeHTTP,
             XDialConstants.lineTypeHysteria2:
            return "可选"
        case XDialConstants.lineTypeShadowsocks where method.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none":
            return "可选"
        default:
            return ""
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
    /// Nothing once the keychain has a value for it again (written back elsewhere meanwhile): it is no longer lost, a
    /// save keeps it (`XDialEditorReload.clearedReferencesForMerge`), and "已在别处更新" offers to show it.
    private func lostSecretRef(_ ref: String?) -> String? {
        guard let existingLine, existingLine.type == type,
              let ref = ref?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              (openedSecrets[ref] ?? "").isEmpty,
              (store.credentials[ref] ?? "").isEmpty else {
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

    /// The shared rules' "请重新填写…" for a secret that is no longer stored (S1: by its mark, not its wording).
    private static func isLostSecretProblem(_ problem: XDialEditorProblem) -> Bool {
        problem.isLostSecret
    }

    /// A WireGuard pre-shared key problem: this form has no input for any pre-shared key, so these are listed with
    /// the problems about settings without an input (`otherProblemsSection`), never in the peer section.
    private static func isPreSharedKeyProblem(_ problem: XDialEditorProblem) -> Bool {
        problem.field == .wireGuardPeer && problem.message.contains("预共享密钥")
    }

    /// Under a secret input whose stored value is gone: "需重新填写" and, for a secret the line can do without
    /// (`optional`), "不再使用" (undoable), which saving turns into dropping the reference. A required one can only be
    /// typed again; `withoutIt` says how to do without the feature that needs it, where there is such a way. Typing a
    /// value supersedes all of this. Nothing while the input holds text or the secret is still stored.
    @ViewBuilder
    private func lostSecretNote(
        _ ref: String?,
        label: String,
        fieldText: String,
        optional: Bool = true,
        withoutIt: String? = nil,
        offersRefresh: Bool = false
    ) -> some View {
        if let ref = lostSecretRef(ref), fieldText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Also when the secret became required after it was given up (a mode switched on since): the shared
            // rules then say what is missing, and this undoes it.
            if clearedSecretRefs.contains(ref) {
                HStack(spacing: 8) {
                    Label("保存后不再使用之前的\(label)", systemImage: "minus.circle")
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
                    Label("需重新填写", systemImage: "key.slash")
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
                if offersRefresh {
                    lostSecretRefreshRows(label: label)
                }
            } else {
                Label("需重新填写" + (withoutIt.map { "；\($0)" } ?? ""), systemImage: "key.slash")
                .font(.caption)
                .foregroundStyle(XDialTheme.connecting)
                .fixedSize(horizontal: false, vertical: true)
                if offersRefresh {
                    lostSecretRefreshRows(label: label)
                }
            }
        }
    }

    /// Under the lost main secret of a subscription line (after a credential reset, typically): "刷新「X」" fetches it
    /// back with the rest of the line, and under it what else that puts back (`LineRemedy.caveat`). Not when "还需要修改"
    /// already offers the same button (another lost secret without an input, say), nor once a refresh from this form
    /// left the line as it is (`subscriptionRefreshOffer`).
    @ViewBuilder
    private func lostSecretRefreshRows(label: String) -> some View {
        if let offer = subscriptionRefreshOffer, !offersRefreshInOtherProblems {
            refreshSubscriptionButton(offer)
            if let caveat = XDialEditorInputs.LineRemedy.updateSubscription(sourceID: offer.sourceID, sourceName: offer.sourceName).caveat {
                Text(caveat)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// "还需要修改" shows (with "刷新订阅" in it, when that is offered): the same list as `body` hands it.
    private var offersRefreshInOtherProblems: Bool {
        guard showsProblems || openedWithLostSecrets else { return false }
        let checked = checkedDraft().problems
        let listed = showsProblems ? checked : checked.filter(Self.isLostSecretProblem)
        return !Self.notOnThisDevice(listed, lineType: type).isEmpty
    }

    /// Problems this form cannot fix (`XDialEditorInputs.iPhoneCanFix`, `place` is `.notOnThisDevice`): settings it
    /// has no input for (they came with a subscription or an import: REALITY, a Hysteria2 / TUIC uTLS fingerprint,
    /// plugin, obfuscation…), and secrets the keychain lost that it has no input for either (a WireGuard pre-shared
    /// key, a Hysteria2 obfuscation password). Every device keeps its own library and nothing syncs them, so the
    /// footer never sends people to another device: it says what can be done here (`problemsRemedyMessage`), with
    /// "刷新订阅" right here while that can still help (`subscriptionRefreshOffer`).
    @ViewBuilder
    private func otherProblemsSection(_ problems: [XDialEditorProblem]) -> some View {
        let others = Self.notOnThisDevice(problems, lineType: type)
        if !others.isEmpty {
            Section {
                IOSFieldProblemRows(problems: others, fields: Set(others.map(\.field)))
                if let offer = subscriptionRefreshOffer {
                    refreshSubscriptionButton(offer)
                }
            } header: {
                Text("还需要修改")
            } footer: {
                Text(problemsRemedyMessage(others))
            }
        }
    }

    private static func notOnThisDevice(_ problems: [XDialEditorProblem], lineType: String) -> [XDialEditorProblem] {
        problems.filter { XDialEditorInputs.place(for: $0, lineType: lineType, on: .iPhone) == .notOnThisDevice }
    }

    /// The subscription "刷新订阅" would refresh, while that can still help: the line is in the library (one a refresh
    /// removed is not brought back by another), its source has a subscription link, and no refresh from this form has
    /// left it as it is now.
    private var subscriptionRefreshOffer: (sourceID: String, sourceName: String)? {
        guard let current = currentLine, lineAfterFormRefresh?.line != current,
              case .subscription(let sourceID, let sourceName) = XDialLineRefresh.overwriter(of: current, in: store.library) else {
            return nil
        }
        return (sourceID, sourceName)
    }

    /// What can be done on this device about what is left in "还需要修改":
    /// - the line is gone (a refresh removed it; nothing else removes a line while this sheet is up): its subscription no
    ///   longer has it (`messageAfterRefresh(lineRemoved: true)`), or, for any other source, what a manual line (the
    ///   copy a save makes) allows;
    /// - "刷新订阅" from this form left the line as it is: the subscription's line is like that
    ///   (`messageAfterRefresh(lineRemoved: false)`);
    /// - otherwise the shared remedy by the line's source as the library has it now; when every problem listed is a
    ///   lost secret, the sentence that says the refresh / re-import brings it back (`credentialMessage`).
    private func problemsRemedyMessage(_ listed: [XDialEditorProblem]) -> String {
        if let opened = existingLine, currentLine == nil {
            if case .subscription(_, let sourceName) = XDialLineRefresh.overwriter(of: opened, in: store.library) {
                return XDialEditorInputs.messageAfterRefresh(lineRemoved: true, sourceName: sourceName)
            }
            return XDialEditorInputs.LineRemedy.deleteAndAddAgain.message
        }
        if let after = lineAfterFormRefresh, after.line == currentLine {
            return XDialEditorInputs.messageAfterRefresh(lineRemoved: false, sourceName: after.sourceName)
        }
        let remedy = XDialEditorInputs.remedy(
            for: currentLine ?? XDialLine(id: existingLine?.id ?? "", name: name, type: type),
            in: store.library,
            on: .iPhone
        )
        return !listed.isEmpty && listed.allSatisfy(Self.isLostSecretProblem) ? remedy.credentialMessage : remedy.message
    }

    /// What "刷新订阅" from this form says once it removed the line, under the "no longer in the library" notice (which
    /// says what a save does now: a new manual line). The subscription no longer has a node by the line's name: maybe it
    /// only renamed it (`XDialEditorInputs.messageAfterRefresh(lineRemoved: true)`). Where "还需要修改" is shown, its
    /// footer is that very sentence, and the status only says the refresh is done.
    private func removedByRefreshText(sourceName: String, otherProblems: [XDialEditorProblem]) -> String {
        if !Self.notOnThisDevice(otherProblems, lineType: type).isEmpty {
            return "已刷新「\(sourceName)」"
        }
        return "已刷新「\(sourceName)」，订阅里已没有这条线路"
    }

    /// "刷新订阅「X」": spins only for this form's own refresh; any other work of the store (a refresh from the source
    /// list, an import, a connection) only keeps it from being pressed.
    private func refreshSubscriptionButton(_ offer: (sourceID: String, sourceName: String)) -> some View {
        Button {
            refreshSubscription(sourceID: offer.sourceID, sourceName: offer.sourceName)
        } label: {
            HStack {
                Label("刷新「\(offer.sourceName)」", systemImage: "arrow.clockwise")
                if refreshingSourceName != nil {
                    Spacer()
                    ProgressView()
                }
            }
        }
        .disabled(store.isBusy || refreshingSourceName != nil || isClosing)
    }

    /// Which of the changes made here the line's next refresh puts back, said by the shared
    /// `XDialLineRefresh.revertNotice`; `nil` for none. Compared: the line the form is built on (`existingLine`: as
    /// opened, or as last loaded or refreshed) and what a save would write over that very line (the save's own
    /// `XDialEditorMerge.lineUpdate`, with `current` that line), with the secrets the save would write. Not the form's
    /// raw line: an untouched empty field of a secret the keychain lost, or a VMess / VLESS UUID kept in plain text on
    /// the line, are no change for a save, and must not be one here either.
    private var revertNotice: String? {
        guard let base = existingLine, currentLine != nil else { return nil }
        var typed: [String: String] = [:]
        var inputProblems: [InputProblem] = []
        let edited = makeLine(credentials: &typed, problems: &inputProblems)
        var edit = XDialEditorMerge.lineUpdate(
            original: base,
            openedSecrets: openedSecrets,
            edited: edited,
            editedSecrets: typed,
            current: base,
            clearedReferences: clearedSecretRefs
        )
        if detourRemoved, edit.line.extra?.isEmpty == true {
            // As `checkedDraft` tidies it.
            edit.line.extra = nil
        }
        return XDialLineRefresh.revertNotice(
            original: base,
            originalSecrets: openedSecrets,
            edited: edit.line,
            editedSecrets: edit.credentials,
            in: store.library
        )
    }

    /// "刷新订阅": the source's refresh, as the source list runs it. A refresh replaces the subscription's lines: of
    /// this line only the name and the enabled state stay, the rest becomes the subscription's again, also what was
    /// changed and saved here before. Meanwhile "保存" and "载入最新值" wait (`refreshingSourceName`). Once done, a line
    /// the refresh changed is loaded into the form ("载入最新值": inputs changed here keep the change), so the form
    /// shows what the refresh brought and is built on it; what came of it is said at the top
    /// (`subscriptionRefreshStatus`). A line it removed gets the "no longer in the library" notice. A failure is the
    /// error banner.
    private func refreshSubscription(sourceID: String, sourceName: String) {
        guard refreshingSourceName == nil, !isClosing else { return }
        let before = currentLine
        let beforeSecrets = before.map { XDialEditorReload.storedSecrets(of: $0, in: store.credentials) }
        subscriptionRefreshStatus = nil
        lineAfterFormRefresh = nil
        lineRemovedByRefreshFrom = nil
        errorMessage = nil
        refreshingSourceName = sourceName
        Task { @MainActor in
            defer { refreshingSourceName = nil }
            do {
                _ = try await store.refreshSubscription(sourceID: sourceID)
                guard !isClosing else { return }
                guard let after = currentLine else {
                    lineRemovedByRefreshFrom = sourceName
                    return
                }
                let changed = after != before
                    || XDialEditorReload.storedSecrets(of: after, in: store.credentials) != beforeSecrets
                if changed {
                    loadLatest()
                    subscriptionRefreshStatus = "已刷新「\(sourceName)」，这条线路已更新"
                } else {
                    subscriptionRefreshStatus = "已刷新「\(sourceName)」，这条线路没有变化"
                }
                lineAfterFormRefresh = (after, sourceName)
            } catch {
                guard !isClosing else { return }
                // The store's error already says "刷新「X」失败：…".
                errorMessage = SystemErrorText.describe(error)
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
            IOSTextFieldRow(label: "服务器", text: $server)
            IOSFieldProblemRows(problems: problems, fields: [.server])
            IOSTextFieldRow(label: "端口", text: $serverPortText, keyboard: .numberPad)
            IOSFieldProblemRows(problems: problems, fields: [.port])
            if let hopping = portHopping {
                // Still editable (it is stored), but the engine only dials the hopping ports.
                Label(hopping.summary, systemImage: "arrow.left.arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let preserved = preservedSettingsNote {
                Text(preserved)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if Self.usesUUID(type) {
                // Where it is stored (the keychain, or on the line next to a TUIC password) is not said: nothing to
                // decide (`XDialEditorMerge.tuicCredentialLayout`, `lineUpdate`).
                IOSTextFieldRow(label: "UUID", text: $uuid)
                // VMess / VLESS keep the UUID in the credential slot and have no password field.
                IOSFieldProblemRows(problems: mainProblems, fields: Self.hasPasswordField(type) ? [.uuid] : [.uuid, .secret])
                if !Self.hasPasswordField(type) {
                    lostSecretNote(existingLine?.credentialRef, label: main.label, fieldText: main.text, optional: false, offersRefresh: true)
                }
            }
            if type == XDialConstants.lineTypeVLESS {
                IOSTextFieldRow(label: "Flow", text: $flow, prompt: "可选")
                IOSFieldProblemRows(problems: problems, fields: [.flow])
            }
            if type == XDialConstants.lineTypeShadowsocks {
                IOSTextFieldRow(label: "加密方式", text: $method)
                IOSFieldProblemRows(problems: problems, fields: [.method])
            }
            if Self.usesUsername(type) {
                IOSTextFieldRow(label: "用户名", text: $username, prompt: "可选")
            }
            if type == XDialConstants.lineTypeSSH {
                sshCredentialFields(showsLiveKeyHint: !showsProblems)
                IOSFieldProblemRows(problems: mainProblems, fields: [.secret])
            } else if Self.hasPasswordField(type) {
                IOSTextFieldRow(label: "密码", text: $secretInput, prompt: secretFieldPrompt, isSecure: true)
                IOSFieldProblemRows(problems: mainProblems, fields: [.secret])
            }
            if Self.hasPasswordField(type) {
                lostSecretNote(
                    existingLine?.credentialRef,
                    label: main.label,
                    fieldText: main.text,
                    optional: mainSecretIsOptional,
                    offersRefresh: true
                )
            }
        }
    }

    /// The port hopping of the Hysteria2 line as a save keeps it (`extra` is not edited here and follows the library),
    /// while the form still shows Hysteria2.
    private var portHopping: XDialPortHopping? {
        guard type == XDialConstants.lineTypeHysteria2, let stored = storedLine, stored.type == type else {
            return nil
        }
        return stored.hysteria2PortHopping
    }

    /// `extra` is merged into the engine configuration as it is and has no inputs here: said, by the names people
    /// know (`extraDisplayNames`), while the form shows the stored protocol. Port hopping is said next to the port
    /// instead, the front proxy in rows of its own (`detourRows`).
    private var preservedSettingsNote: String? {
        guard let stored = storedLine, stored.type == type else { return nil }
        let excluded = portHopping == nil ? ["detour"] : XDialLine.portHoppingExtraKeys.union(["detour"])
        let names = stored.extraDisplayNames(excluding: excluded)
        guard !names.isEmpty else { return nil }
        return "另有\(names.joined(separator: "、"))等设置在本页改不了，保存时原样保留"
    }

    /// The front proxy of the line the form is built on (`existingLine`: as opened, or as last loaded; a change made
    /// elsewhere meanwhile is announced by "已在别处更新", see `hasLibraryUpdate`).
    private var detourTargetID: String? {
        existingLine?.detourTargetID
    }

    /// The line's front proxy (`extra.detour`): by name (a target gone from the library says so, never its ID), and
    /// "去掉前置代理", the one thing this form can do about it (no picker: it cannot be swapped for another). Taking
    /// it away also fixes every front proxy problem (`XDialEditorInputs.iPhoneLineFields` has `.detour`), whose rows
    /// sit here. A save keeps a front proxy left alone, also across a protocol switch.
    @ViewBuilder
    private func detourRows(_ problems: [XDialEditorProblem]) -> some View {
        if let targetID = detourTargetID {
            let targetName = store.library.knownTargetName(targetID)
            if detourRemoved {
                LabeledContent("前置代理") {
                    Text("保存后去掉")
                        .foregroundStyle(XDialTheme.connecting)
                }
                Button("撤销去掉") {
                    detourRemoved = false
                }
            } else {
                LabeledContent("前置代理") {
                    if let targetName {
                        Text("「\(targetName)」")
                    } else {
                        Text("已删除")
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
                Button("去掉前置代理", role: .destructive) {
                    detourRemoved = true
                }
            }
            IOSFieldProblemRows(problems: problems, fields: [.detour])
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
        return XDialEditorValidation.looksLikeSSHPrivateKey(secret)
    }

    @ViewBuilder
    private func sshCredentialFields(showsLiveKeyHint: Bool) -> some View {
        Picker("认证方式", selection: $sshUsesPrivateKey) {
            Text("密码").tag(false)
            Text("私钥").tag(true)
        }
        .pickerStyle(.segmented)

        if !sshUsesPrivateKey {
            // Optional: an SSH line may log in without a password or key (the shared rules allow it). Saving over a
            // stored key is said in the bottom bar (`bottomNotices`).
            IOSTextFieldRow(label: "密码", text: $secretInput, prompt: "可选", isSecure: true)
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
            IOSTextEditorRow(label: "私钥", text: $sshPrivateKeyInput, minHeight: 140)
            Text("粘贴私钥文件全文")
                .font(.caption)
                .foregroundStyle(.secondary)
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
            Section("TLS") {
                tlsDetailFields
                IOSFieldProblemRows(problems: problems, fields: [.tls])
            }
        case .optional:
            Section("TLS") {
                Toggle("启用 TLS", isOn: $tlsEnabled)
                if tlsEnabled {
                    tlsDetailFields
                }
                IOSFieldProblemRows(problems: problems, fields: [.tls])
            }
        case .unsupported:
            if type == XDialConstants.lineTypeSOCKS,
               existingLine?.type == type,
               Self.effectiveTLSEnabled(existingLine?.tls) {
                Section {
                    Text("SOCKS 不支持 TLS，会按不加密连接")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var tlsDetailFields: some View {
        IOSTextFieldRow(label: "SNI", text: $tlsServerName, prompt: "可选")
        if Self.supportsUTLS(type) {
            IOSTextFieldRow(label: "uTLS 指纹", text: $utlsFingerprint, prompt: "可选")
        }
        Toggle("跳过证书校验", isOn: $tlsInsecure)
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
                    IOSTextFieldRow(label: "路径", text: $transportPath)
                } else if transportType == "grpc" {
                    IOSTextFieldRow(label: "Service Name", text: $transportServiceName)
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
        Section("OpenConnect") {
            IOSTextFieldRow(label: "网关地址", text: $server)
            IOSFieldProblemRows(problems: problems, fields: [.server])
            IOSTextFieldRow(label: "端口", text: $serverPortText, prompt: "默认 443", keyboard: .numberPad)
            IOSFieldProblemRows(problems: problems, fields: [.port])
            IOSTextFieldRow(label: "用户名", text: $username, prompt: "可选")
            IOSTextFieldRow(label: "密码", text: $secretInput, prompt: "可选", isSecure: true)
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(problems, when: showsLostSecretNote(passwordRef, fieldText: secretInput)),
                fields: [.secret]
            )
            lostSecretNote(passwordRef, label: "密码", fieldText: secretInput)
            IOSTextFieldRow(label: "令牌密钥", text: $totpSecretInput, prompt: "可选", isSecure: true)
            lostSecretNote(
                tokenRef,
                label: "令牌密钥",
                fieldText: totpSecretInput,
                optional: tokenIsOptional,
                withoutIt: "不用令牌时请清空令牌模式"
            )
            IOSTextFieldRow(label: "Cookie", text: $ocCookieInput, prompt: "可选", isSecure: true)
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(problems, when: showsLostSecretNote(cookieRef, fieldText: ocCookieInput)),
                fields: [.openConnectCookie]
            )
            lostSecretNote(cookieRef, label: "Cookie", fieldText: ocCookieInput)
            Picker("网关类型", selection: $ocFlavor) {
                if !Self.openConnectFlavors.contains(where: { $0.id == ocFlavor }) {
                    Text("\(ocFlavor)（原值）").tag(ocFlavor)
                }
                ForEach(Self.openConnectFlavors, id: \.id) { item in
                    Text(item.title).tag(item.id)
                }
            }
            IOSFieldProblemRows(problems: problems, fields: [.openConnectFlavor])
            IOSTextFieldRow(label: "认证组", text: $ocAuthGroup, prompt: "可选")
            IOSTextFieldRow(label: "令牌模式", text: $ocTokenMode, prompt: "可选，如 totp")
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(problems, when: showsLostSecretNote(tokenRef, fieldText: totpSecretInput)),
                fields: [.openConnectToken]
            )
            Toggle("禁用 UDP", isOn: $ocNoUDP)
            IOSTextFieldRow(label: "内网域名后缀", text: $ocDomainsText, prompt: "逗号分隔")
        }
    }

    @ViewBuilder
    private var openConnectTLSSection: some View {
        Section("网关证书") {
            Toggle("跳过证书校验", isOn: $tlsInsecure)
            if tlsInsecure {
                Text("会失去对中间人的防护")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.connecting)
            }
            IOSTextFieldRow(label: "SNI", text: $tlsServerName, prompt: "可选")
            if existingLine?.type == type, existingLine?.tls?.certificatePEM?.isEmpty == false {
                // Kept as it is on save; there is no input for it here.
                LabeledContent("CA 证书", value: "已配置")
            }
        }
    }

    @ViewBuilder
    private func tailscaleSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("Tailscale") {
            IOSTextFieldRow(label: "设备主机名", text: $tsHostname, prompt: "可选")
            IOSTextFieldRow(label: "Control URL", text: $tsControlURL, prompt: "可选", keyboard: .URL)
            IOSFieldProblemRows(problems: problems, fields: [.tailscaleControlURL])
            IOSTextFieldRow(label: "Auth Key", text: $tsAuthKeyInput, prompt: "可选", isSecure: true)
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(
                    problems,
                    when: showsLostSecretNote(existingLine?.tailscale?.authKeyRef, fieldText: tsAuthKeyInput)
                ),
                fields: [.tailscaleAuthKey]
            )
            lostSecretNote(existingLine?.tailscale?.authKeyRef, label: "Auth Key", fieldText: tsAuthKeyInput)
            IOSTextFieldRow(label: "出口节点", text: $tsExitNode, prompt: "可选")
            Toggle("接受子网路由", isOn: $tsAcceptRoutes)
            Toggle("出口节点下允许访问局域网", isOn: $tsExitNodeAllowLAN)
            Toggle("临时节点", isOn: $tsEphemeral)
            IOSTextFieldRow(label: "附加内网后缀", text: $tsDomainsText, prompt: "逗号分隔")
        }
    }

    @ViewBuilder
    private func wireGuardSection(_ problems: [XDialEditorProblem]) -> some View {
        Section {
            IOSTextFieldRow(label: "本机地址", text: $wgLocalAddressText, prompt: "10.0.0.2/32")
            IOSFieldProblemRows(problems: problems, fields: [.wireGuardLocalAddress])
            IOSTextFieldRow(label: "私钥", text: $wgPrivateKeyInput, isSecure: true)
            IOSFieldProblemRows(
                problems: Self.withoutLostSecretMessage(
                    problems,
                    when: showsLostSecretNote(existingLine?.wireguard?.privateKeyRef, fieldText: wgPrivateKeyInput)
                ),
                fields: [.wireGuardPrivateKey]
            )
            lostSecretNote(existingLine?.wireguard?.privateKeyRef, label: "私钥", fieldText: wgPrivateKeyInput, optional: false, offersRefresh: true)
            IOSTextFieldRow(label: "Peer 服务器", text: $wgPeerServer)
            IOSTextFieldRow(label: "Peer 端口", text: $wgPeerPortText, keyboard: .numberPad)
            IOSTextFieldRow(label: "Peer 公钥", text: $wgPeerPublicKey)
            IOSTextFieldRow(label: "Allowed IPs", text: $wgAllowedIPsText, prompt: "10.0.0.2/32, fd00::2/128")
            // Pre-shared keys have no input here: their problems are listed with `otherProblemsSection`.
            IOSFieldProblemRows(problems: problems.filter { !Self.isPreSharedKeyProblem($0) }, fields: [.wireGuardPeer])
            if let replacedPeerNote {
                Label(replacedPeerNote, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.connecting)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("WireGuard")
        } footer: {
            if (existingLine?.wireguard?.peers.count ?? 0) > 1 {
                Text("只能编辑第一个 Peer，其余原样保存")
            }
        }
    }

    /// The first peer as typed is not the peer the line had but one that replaced it: neither its public key nor its
    /// server + port in common, which is how saving tells peers apart (`XDialEditorMerge.peerCounterparts`). Editing
    /// only one of the two keeps it the same peer.
    private static func isReplacement(of opened: XDialWireGuardPeer, server: String, port: UInt16, publicKey: String) -> Bool {
        let typed = XDialWireGuardPeer(server: server, serverPort: port, publicKey: publicKey)
        return XDialEditorMerge.peerCounterparts(of: [typed], in: [opened])[0] == nil
    }

    /// Said under the peer inputs while the first peer is being replaced and the old one had settings that have no
    /// input here (`applyWireGuardFields` leaves them behind).
    private var replacedPeerNote: String? {
        guard type == XDialConstants.lineTypeWireGuard, let opened = existingLine, opened.type == type,
              let openedPeer = opened.wireguard?.peers.first else {
            return nil
        }
        let server = wgPeerServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(wgPeerPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let publicKey = wgPeerPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isReplacement(of: openedPeer, server: server, port: port, publicKey: publicKey) else { return nil }
        let hadPreSharedKey = openedPeer.preSharedKeyRef?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hadReserved = openedPeer.reserved?.isEmpty == false
        let left: String
        switch (hadPreSharedKey, hadReserved) {
        case (true, true): left = "预共享密钥和 Reserved"
        case (true, false): left = "预共享密钥"
        case (false, true): left = " Reserved"
        case (false, false): return nil
        }
        // Clash configurations carry both (`pre-shared-key`, `reserved`), and this device imports them.
        return "新 Peer 不带原来的\(left)，需要的话请重新导入"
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

        var edit: XDialLineEdit
        var isCopyOfDeletedLine = false
        var typeProblem: XDialEditorProblem?
        if let opened = existingLine {
            if let current = currentLine {
                // The library changed the protocol (or the SSH login) since the form was filled and the user kept it:
                // their edits merged onto it would make a line whose type and contents disagree. Not saved;
                // "载入最新值" first (the shared rule). Shown next to the protocol picker.
                typeProblem = XDialEditorReload.typeChangedElsewhere(
                    original: opened,
                    openedSecrets: openedSecrets,
                    current: current,
                    currentSecrets: XDialEditorReload.storedSecrets(of: current, in: store.credentials),
                    edited: edited,
                    editedUsesSSHPrivateKey: sshUsesPrivateKey
                )
                edit = XDialEditorMerge.lineUpdate(
                    original: opened,
                    // Without secrets the keychain lost while the sheet was open: the value still in their field is
                    // written back (what the form shows is what is saved).
                    openedSecrets: XDialEditorReload.storedSecretsForMerge(
                        opened: openedSecrets,
                        currentLine: current,
                        credentials: store.credentials
                    ),
                    edited: edited,
                    editedSecrets: typed,
                    current: current,
                    // Lost secrets given up with "不再使用", matched by name; a value typed again wins over it, and
                    // one written back to the keychain meanwhile is no longer lost and stays.
                    clearedReferences: mergeClearedReferences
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

        if detourRemoved, edit.line.extra?.isEmpty == true {
            // The front proxy was all `extra` held.
            edit.line.extra = nil
        }
        let shared = XDialEditorValidation.problems(
            for: edit.line,
            credentials: edit.effectiveCredentials(over: store.credentials),
            in: store.library,
            isNew: edit.isNew
        )
        // A field whose text could not even be read says so itself; what the shared rules make of the stand-in value
        // ("请填写端口") would only contradict it.
        let problems = (typeProblem.map { [$0] } ?? []) + inputProblems.map(\.problem) + shared.filter { problem in
            !inputProblems.contains { $0.replaces(problem) }
        }
        return CheckedDraft(edit: edit, problems: problems, isCopyOfDeletedLine: isCopyOfDeletedLine)
    }

    /// The "不再使用" list as a save applies it: without references whose secret is back in the keychain meanwhile
    /// (`XDialEditorReload.clearedReferencesForMerge`; the list as it is for a line deleted meanwhile).
    private var mergeClearedReferences: Set<String> {
        XDialEditorReload.clearedReferencesForMerge(cleared: clearedSecretRefs, currentLine: currentLine, credentials: store.credentials)
    }

    private func save() {
        // Already saved (or discarded) and closing: the inputs may be emptied by now (`close()`). Not while this
        // form's "刷新订阅" runs: its merge would put the saved changes back right after.
        guard !isClosing, refreshingSourceName == nil else { return }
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
                store.postNotice("已另存为「\(checked.edit.line.name)」")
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
                if !detourRemoved, let detour = opened.extra?["detour"] {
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
            // New line: its ID derives from the final name, before anything else (the secret references are made
            // from it, and the shared rules check the draft with it).
            line = XDialLine(id: newLineID(name: cleanName), name: cleanName, type: type)
        }
        line.name = cleanName
        if detourRemoved, line.extra?["detour"] != nil {
            // An empty `extra`, not none: the merge then removes only the front proxy and keeps what the library
            // added to `extra` meanwhile (no `extra` at all would drop that too). `checkedDraft` tidies an empty one.
            line.extra?["detour"] = nil
        }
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

    /// The ID a new line is saved under, derived from its name (the same name gives the same ID in the same library,
    /// so the checked draft and the saved line agree). Never shown or typed on the iPhone.
    private func newLineID(name cleanName: String) -> String {
        store.suggestedObjectID(basedOn: cleanName, kind: .line)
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
                clearedReferences: mergeClearedReferences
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

        var firstPeer: XDialWireGuardPeer
        if let openedPeer = wg.peers.first,
           !Self.isReplacement(of: openedPeer, server: peerServer, port: peerPort, publicKey: peerPublicKey) {
            firstPeer = openedPeer
        } else {
            // A new peer (or one that replaced the first: `replacedPeerNote`) inherits nothing that is the old peer's
            // own: not its pre-shared key reference, not its Reserved. Only the keepalive, which is no part of who a
            // peer is and has no input here either, stays.
            firstPeer = XDialWireGuardPeer(
                server: peerServer,
                serverPort: peerPort,
                publicKey: peerPublicKey,
                persistentKeepalive: wg.peers.first?.persistentKeepalive
            )
        }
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
    /// The group the form is built on: the one the sheet opened with, or the library's copy once "载入最新值" moved the
    /// form onto it (`loadLatest`). The `original` of the shared merge when saving.
    @State private var openedGroup: XDialLineGroup?
    private var existingGroup: XDialLineGroup? { openedGroup }
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var mode: String
    @State private var members: [String]
    @State private var followSourceID: String
    @State private var selectedDefault: String
    @State private var testURL: String
    @State private var interval: String
    @State private var toleranceText: String
    @State private var candidateSearchText = ""
    /// The mode "载入最新值" just put into the picker: not the user's switch, so it keeps `reloadNotice`.
    @State private var modeLoadedFromLibrary: String?
    /// "载入最新值" brought the library's new mode and replaced settings the user had changed for the old one: the
    /// shared sentence saying so (`XDialEditorReload.ReloadKindOutcome.notice`). Until the next load or a mode switch
    /// by the user.
    @State private var reloadNotice: String?
    @State private var errorMessage: String?
    /// A save was refused by the shared rules: from then on the problems are worked out live and shown next to the
    /// inputs, until there are none left.
    @State private var showsProblems = false
    /// The form as it was when the sheet appeared (members / default selection follow the library while they are
    /// untouched, see `libraryCopyChanged`); any difference is unsaved input.
    @State private var openedForm: GroupForm?
    @State private var confirmDiscard = false
    /// The sheet is on its way out (saved, or discarded): a second "保存" during the closing animation must not save
    /// again (a new object would be created twice).
    @State private var isClosing = false

    private struct GroupForm: Equatable {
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
            name: name, mode: mode, members: members, followSourceID: followSourceID,
            selectedDefault: selectedDefault, testURL: testURL, interval: interval, toleranceText: toleranceText
        )
    }

    private var hasUnsavedChanges: Bool {
        guard let openedForm else { return false }
        return openedForm != currentForm
    }

    /// What a fresh form shows for `group` (`nil`: a new group).
    private static func groupForm(for group: XDialLineGroup?) -> GroupForm {
        let isNew = group == nil
        return GroupForm(
            name: group?.name ?? "",
            mode: group?.mode ?? XDialConstants.groupModeSelector,
            members: uniqued(group?.members ?? []),
            followSourceID: group?.followSourceID ?? "",
            selectedDefault: group?.selected ?? "",
            testURL: group?.testURL ?? (isNew ? "https://www.gstatic.com/generate_204" : ""),
            interval: group?.interval ?? (isNew ? "5m" : ""),
            // Empty is the engine's default (50 ms); nothing is pre-filled.
            toleranceText: group?.toleranceMS.map(String.init) ?? ""
        )
    }

    init(store: AppStore, existingGroup: XDialLineGroup?) {
        self.store = store
        _openedGroup = State(initialValue: existingGroup)
        let form = Self.groupForm(for: existingGroup)
        _name = State(initialValue: form.name)
        _mode = State(initialValue: form.mode)
        _members = State(initialValue: form.members)
        _followSourceID = State(initialValue: form.followSourceID)
        _selectedDefault = State(initialValue: form.selectedDefault)
        _testURL = State(initialValue: form.testURL)
        _interval = State(initialValue: form.interval)
        _toleranceText = State(initialValue: form.toleranceText)
    }

    /// The library's copy of the group differs, in something this form shows, from the copy the form was built on
    /// (members and the default selection already follow while untouched, see `libraryCopyChanged`). Untouched inputs
    /// still show the old values, although a save takes the library's for them (`XDialEditorMerge.mergingGroup`).
    private var hasLibraryUpdate: Bool {
        guard !isClosing, existingGroup != nil, let opened = openedForm, let current = currentGroup else {
            return false
        }
        return Self.groupForm(for: current) != opened
    }

    /// "载入最新值": every input still showing what the form was built on takes the library's latest value; inputs
    /// changed here keep the change. Except when the load brings a new mode (changed elsewhere; the user had not
    /// switched it here): the settings of the mode (default selection; test URL, interval, tolerance) all take the
    /// library's values, also changed ones, and the shared notice says what was not carried over
    /// (`XDialEditorReload.groupOutcomeOfReload`, asked before any input changes). The form is then built on the
    /// library's copy (the merge's `original`, and what "unsaved" is measured against).
    private func loadLatest() {
        guard let current = currentGroup, let opened = openedForm else { return }
        let latest = Self.groupForm(for: current)
        let outcome = XDialEditorReload.groupOutcomeOfReload(
            base: existingGroup,
            latest: current,
            formMode: mode,
            settingsWereEdited: selectedDefault != opened.selectedDefault || testURL != opened.testURL
                || interval != opened.interval || toleranceText != opened.toleranceText
        )
        let follows = outcome.contentsFollowLibrary
        if name == opened.name { name = latest.name }
        if mode == opened.mode, mode != latest.mode {
            modeLoadedFromLibrary = latest.mode
            mode = latest.mode
        }
        if members == opened.members { members = latest.members }
        if followSourceID == opened.followSourceID { followSourceID = latest.followSourceID }
        if follows || selectedDefault == opened.selectedDefault { selectedDefault = latest.selectedDefault }
        if follows || testURL == opened.testURL { testURL = latest.testURL }
        if follows || interval == opened.interval { interval = latest.interval }
        if follows || toleranceText == opened.toleranceText { toleranceText = latest.toleranceText }
        reloadNotice = outcome.notice
        openedGroup = current
        openedForm = latest
        errorMessage = nil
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

    /// The ID this group has (or, new, will get: derived from its name, never shown or typed on the iPhone).
    private var groupID: String {
        if let existingGroup {
            return existingGroup.id
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.suggestedObjectID(basedOn: cleanName, kind: .group)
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
                    IOSDeletedElsewhereNotice(message: "这个线路组已被删除，保存会另建")
                } else if hasLibraryUpdate {
                    IOSUpdatedElsewhereNotice(subject: "这个线路组", onLoadLatest: loadLatest)
                }
                if let reloadNotice {
                    IOSReloadNotice(text: reloadNotice)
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
                            close()
                        }
                    }
                    .disabled(isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(isClosing)
                }
            }
            .onChange(of: currentGroup) { previous, current in
                libraryCopyChanged(from: previous, to: current)
            }
            .onChange(of: mode) { _, next in
                if let loaded = modeLoadedFromLibrary {
                    modeLoadedFromLibrary = nil
                    if loaded == next { return }
                }
                // The user's own switch: what the load said no longer applies.
                reloadNotice = nil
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
            onDiscard: { close() }
        ))
    }

    private func infoSection(_ problems: [XDialEditorProblem]) -> some View {
        Section("线路组") {
            IOSTextFieldRow(label: "名称", text: $name, verbatim: false)
            // A new group's ID comes from its name: what is wrong with it is fixed by another name.
            IOSFieldProblemRows(problems: problems, fields: [.objectID, .name])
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
                    Text("已删除的来源").tag(followSourceID)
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
        // The prompts show the units ("3m", "50 ms"); a wrong one is said by the shared check of what was typed.
        Section("测速") {
            IOSTextFieldRow(label: "测速地址", text: $testURL, prompt: "可选", keyboard: .URL)
            IOSFieldProblemRows(problems: problems, fields: [.testURL])
            IOSTextFieldRow(label: "间隔", text: $interval, prompt: "默认 3m")
            IOSFieldProblemRows(problems: problems, fields: [.interval])
            IOSTextFieldRow(label: "容差", text: $toleranceText, prompt: "默认 50 ms", keyboard: .numberPad)
            IOSFieldProblemRows(problems: problems, fields: [.tolerance])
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
                    Text("\(catalog.displayName(selectedDefault))（\(staleReason)）").tag(selectedDefault)
                }
                Text("自动（首个成员）").tag("")
                ForEach(resolvedMembers, id: \.self) { memberID in
                    if let reason = defaultSelectionProblem(memberID) {
                        Text("\(catalog.displayName(memberID))（\(reason)）")
                            .tag(memberID)
                            .selectionDisabled(true)
                    } else {
                        Text(catalog.displayName(memberID)).tag(memberID)
                    }
                }
            }
            if let staleReason {
                Label("默认选中项已失效：\(staleReason)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(XDialTheme.failed)
            }
            IOSFieldProblemRows(problems: problems, fields: [.selected])
        } header: {
            Text("默认选中")
        }
    }

    private func membersSection(
        catalog: IOSTargetCatalog,
        problems: [XDialEditorProblem],
        hasMemberProblem: Bool
    ) -> some View {
        let autoCollected = effectiveMembers.count - members.count
        let followedName = store.library.sources.first { $0.id == followSourceID }?.name
        return Section {
            IOSFieldProblemRows(problems: problems, fields: [.members])
            if members.isEmpty {
                Text(followSourceID.isEmpty ? "还没有成员" : "只用自动收录的线路")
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
            Text("成员 (\(members.count))")
        } footer: {
            if autoCollected > 0, let followedName {
                Text("另有「\(followedName)」的 \(autoCollected) 条线路排在后面")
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

    /// The short word for why `memberID` cannot be (or carry traffic as) a member: "已停用", "测速组不支持", "会形成循环",
    /// "不能包含直连"… (the shared `memberShortReason`, the Mac's words). The full sentence comes with a refused save.
    private func memberShortReason(_ memberID: String, problem: String?) -> String? {
        XDialEditorValidation.memberShortReason(
            memberID,
            ruleProblem: problem,
            unavailableReason: store.library.exitAvailability(forTargetID: memberID).reason,
            in: store.library
        )
    }

    private func memberRow(_ memberID: String, index: Int, catalog: IOSTargetCatalog, problem: String?) -> some View {
        let info = Self.describe(memberID, catalog: catalog)
        let shortReason = memberShortReason(memberID, problem: problem)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.title)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if !info.subtitle.isEmpty {
                        Text(info.subtitle)
                            .foregroundStyle(.secondary)
                    }
                    if let shortReason {
                        Text(shortReason)
                            .foregroundStyle(problem == nil ? Color.secondary : XDialTheme.failed)
                    }
                }
                .font(.caption)
                .lineLimit(1)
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
                TextField("搜索", text: $candidateSearchText)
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
                Text(query.isEmpty ? "没有可添加的" : "没有匹配的")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("可添加")
        }
    }

    /// One addable entry. Whether it can be added is the shared verdict: the group rules for this member, then the
    /// exit judgement (`exitAvailability`); an entry that cannot is greyed out with the short reason at its end.
    private func candidateRow(id: String, catalog: IOSTargetCatalog, note: String? = nil) -> some View {
        let info = Self.describe(id, catalog: catalog)
        let reason = memberShortReason(id, problem: memberProblem(id))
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
                    Text([info.subtitle, note ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if let reason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                } else {
                    Image(systemName: "plus.circle")
                        .foregroundStyle(XDialTheme.accent)
                }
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
            // The library changed the mode since the form was filled and the user kept it: not saved, "载入最新值"
            // first (the shared rule). Shown next to the mode picker.
            if let typeProblem = XDialEditorReload.typeChangedElsewhere(original: opened, current: current, edited: group) {
                problems.insert(typeProblem, at: 0)
            }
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

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }

    private func save() {
        guard !isClosing else { return }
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
                store.postNotice("已另存为「\(group.name)」")
            }
            close()
        } catch {
            errorMessage = editorSaveFailureMessage(error, store: store)
        }
    }
}

// MARK: - RuleSet Editor Sheet

private struct IOSRuleSetEditorSheet: View {
    @Bindable var store: AppStore
    /// The rule set the form is built on: the one the sheet opened with, or the library's copy once "载入最新值" moved
    /// the form onto it (`loadLatest`). The `original` of the shared merge when saving.
    @State private var openedRuleSet: XDialRuleSet?
    private var existingRuleSet: XDialRuleSet? { openedRuleSet }
    @Environment(\.dismiss) private var dismiss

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
    /// The type "载入最新值" just put into the picker: not the user's switch, so it keeps `reloadNotice`.
    @State private var kindLoadedFromLibrary: String?
    /// "载入最新值" brought the library's new type and replaced contents the user had changed for the old one: the
    /// shared sentence saying so (`XDialEditorReload.ReloadKindOutcome.notice`). Until the next load or a type switch
    /// by the user.
    @State private var reloadNotice: String?
    @State private var errorMessage: String?
    /// A save was refused by the shared rules: from then on the problems are worked out live and shown next to the
    /// inputs, until there are none left.
    @State private var showsProblems = false
    /// The form as it was when the sheet appeared; any difference is unsaved input.
    @State private var openedForm: RuleSetForm?
    @State private var confirmDiscard = false
    /// The sheet is on its way out (saved, or discarded): a second "保存" during the closing animation must not save
    /// again (a new object would be created twice).
    @State private var isClosing = false

    /// Every input of the form, as a fresh form shows a rule set: what "unsaved" is measured against, and what tells
    /// that the library's copy changed under the form (`hasLibraryUpdate`).
    private struct RuleSetForm: Equatable {
        var name = "", kind = "", domainsText = "", suffixesText = "", keywordsText = "", regexesText = ""
        var ipCIDRsText = "", portsText = "", portRangesText = "", remoteURL = "", remoteFormat = ""
        var downloadDetour = "", updateInterval = ""
    }

    /// Each input of `RuleSetForm` with its state.
    private static var inputs: [(WritableKeyPath<RuleSetForm, String>, ReferenceWritableKeyPath<IOSRuleSetEditorSheet, String>)] {
        [
            (\.name, \.name), (\.kind, \.kind), (\.domainsText, \.domainsText),
            (\.suffixesText, \.suffixesText), (\.keywordsText, \.keywordsText), (\.regexesText, \.regexesText),
            (\.ipCIDRsText, \.ipCIDRsText), (\.portsText, \.portsText), (\.portRangesText, \.portRangesText),
            (\.remoteURL, \.remoteURL), (\.remoteFormat, \.remoteFormat), (\.downloadDetour, \.downloadDetour),
            (\.updateInterval, \.updateInterval)
        ]
    }

    /// What a fresh form shows for `ruleSet` (`nil`: a new rule set).
    private static func ruleSetForm(for ruleSet: XDialRuleSet?) -> RuleSetForm {
        RuleSetForm(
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
            remoteFormat: ruleSet?.format ?? "",
            downloadDetour: ruleSet?.downloadDetour ?? "",
            updateInterval: ruleSet?.updateInterval ?? ""
        )
    }

    /// Every input of the form as it is now.
    private var formFingerprint: RuleSetForm {
        var form = RuleSetForm()
        for (field, input) in Self.inputs {
            form[keyPath: field] = self[keyPath: input]
        }
        return form
    }

    /// The library's copy of the rule set differs, in something this form shows, from the copy the form was built on
    /// (a subscription refresh or an edit elsewhere while the sheet is open). Untouched inputs still show the old
    /// values, although a save takes the library's for them (`XDialEditorMerge.mergingRuleSet`).
    private var hasLibraryUpdate: Bool {
        guard !isClosing, existingRuleSet != nil, let opened = openedForm, let current = currentRuleSet else {
            return false
        }
        return Self.ruleSetForm(for: current) != opened
    }

    /// The inputs that belong to the type: the inline conditions and the remote download settings (not ID, name, type).
    private static let contentFields: [WritableKeyPath<RuleSetForm, String>] = [
        \.domainsText, \.suffixesText, \.keywordsText, \.regexesText, \.ipCIDRsText, \.portsText, \.portRangesText,
        \.remoteURL, \.remoteFormat, \.downloadDetour, \.updateInterval
    ]

    /// "载入最新值": every input still showing what the form was built on takes the library's latest value; inputs
    /// changed here keep the change. Except when the load brings a new type (changed elsewhere; the user had not
    /// switched it here): the contents (inline conditions, remote settings) all take the library's values, also
    /// changed ones, and the shared notice says what was not carried over (`XDialEditorReload.ruleSetOutcomeOfReload`,
    /// asked before any input changes). The form is then built on the library's copy (the merge's `original`, and what
    /// "unsaved" is measured against).
    private func loadLatest() {
        guard let current = currentRuleSet, let opened = openedForm else { return }
        let latest = Self.ruleSetForm(for: current)
        let now = formFingerprint
        let outcome = XDialEditorReload.ruleSetOutcomeOfReload(
            base: existingRuleSet,
            latest: current,
            formKind: kind,
            contentsWereEdited: Self.contentFields.contains { now[keyPath: $0] != opened[keyPath: $0] }
        )
        if now.kind == opened.kind, now.kind != latest.kind {
            kindLoadedFromLibrary = latest.kind
        }
        for (field, input) in Self.inputs
        where self[keyPath: input] == opened[keyPath: field]
            || (outcome.contentsFollowLibrary && Self.contentFields.contains(field)) {
            self[keyPath: input] = latest[keyPath: field]
        }
        reloadNotice = outcome.notice
        openedRuleSet = current
        openedForm = latest
        errorMessage = nil
    }

    private var hasUnsavedChanges: Bool {
        guard let openedForm else { return false }
        return openedForm != formFingerprint
    }

    init(store: AppStore, existingRuleSet: XDialRuleSet?) {
        self.store = store
        _openedRuleSet = State(initialValue: existingRuleSet)
        let form = Self.ruleSetForm(for: existingRuleSet)
        _name = State(initialValue: form.name)
        _kind = State(initialValue: form.kind)
        _domainsText = State(initialValue: form.domainsText)
        _suffixesText = State(initialValue: form.suffixesText)
        _keywordsText = State(initialValue: form.keywordsText)
        _regexesText = State(initialValue: form.regexesText)
        _ipCIDRsText = State(initialValue: form.ipCIDRsText)
        _portsText = State(initialValue: form.portsText)
        _portRangesText = State(initialValue: form.portRangesText)
        _remoteURL = State(initialValue: form.remoteURL)
        _remoteFormat = State(initialValue: form.remoteFormat)
        _downloadDetour = State(initialValue: form.downloadDetour)
        _updateInterval = State(initialValue: form.updateInterval)
    }

    var body: some View {
        let catalog = IOSTargetCatalog(library: store.library)
        let problems = showsProblems ? checkedDraft().problems : []
        return NavigationStack {
            Form {
                if existingRuleSet != nil, currentRuleSet == nil {
                    IOSDeletedElsewhereNotice(message: "这个规则集已被删除，无法保存")
                } else if hasLibraryUpdate {
                    IOSUpdatedElsewhereNotice(subject: "这个规则集", onLoadLatest: loadLatest)
                }
                if let reloadNotice {
                    IOSReloadNotice(text: reloadNotice)
                }
                Section("规则集") {
                    IOSTextFieldRow(label: "名称", text: $name, verbatim: false)
                    // A new rule set's ID comes from its name: what is wrong with it is fixed by another name.
                    IOSFieldProblemRows(problems: problems, fields: [.objectID, .name])
                    Picker("类型", selection: $kind) {
                        Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetInline)).tag(XDialConstants.ruleSetInline)
                        Text(XDialConstants.ruleSetKindDisplayName(XDialConstants.ruleSetRemote)).tag(XDialConstants.ruleSetRemote)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: kind) { _, next in
                        if let loaded = kindLoadedFromLibrary {
                            kindLoadedFromLibrary = nil
                            if loaded == next { return }
                        }
                        // The user's own switch: what the load said no longer applies.
                        reloadNotice = nil
                    }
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
                            close()
                        }
                    }
                    .disabled(isClosing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(isClosing)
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
            onDiscard: { close() }
        ))
    }

    /// The rule set as the library holds it right now. `existingRuleSet` is only what the sheet was opened with.
    private var currentRuleSet: XDialRuleSet? {
        guard let existingRuleSet else { return nil }
        return store.library.ruleSets.first { $0.id == existingRuleSet.id }
    }

    private func inlineSection(_ problems: [XDialEditorProblem]) -> some View {
        Section {
            // One entry per line; commas also split the lists, except regular expressions (`parseLineList`).
            IOSTextEditorRow(label: "完整域名", text: $domainsText, minHeight: 54)
            IOSTextEditorRow(label: "域名后缀", text: $suffixesText, minHeight: 54)
            IOSTextEditorRow(label: "域名关键词", text: $keywordsText, minHeight: 54)
            IOSTextEditorRow(label: "域名正则", text: $regexesText, minHeight: 54)
            IOSTextEditorRow(label: "IP 段", text: $ipCIDRsText, minHeight: 54)
            IOSTextFieldRow(label: "端口", text: $portsText, prompt: "80, 443")
            IOSTextFieldRow(label: "端口范围", text: $portRangesText, prompt: "1000:2000")
            IOSFieldProblemRows(problems: problems, fields: [.conditions])
        } header: {
            Text("匹配条件")
        } footer: {
            Text("每行一条")
        }
    }

    private func remoteSection(catalog: IOSTargetCatalog, problems: [XDialEditorProblem]) -> some View {
        Section {
            IOSTextFieldRow(label: "规则集链接", text: $remoteURL, keyboard: .URL)
            IOSFieldProblemRows(problems: problems, fields: [.url])
            Picker("格式", selection: $remoteFormat) {
                if !["", "binary", "source"].contains(remoteFormat) {
                    Text("\(remoteFormat)（原值）").tag(remoteFormat)
                }
                Text("自动").tag("")
                Text("二进制 (.srs)").tag("binary")
                Text("源码 (.json)").tag("source")
            }
            IOSFieldProblemRows(problems: problems, fields: [.format])
            // A download exit that can no longer be used shows ⚠; why is said on the picker.
            IOSExitPickerRow(
                title: "下载出口",
                valueLabel: catalog.downloadDetourLabel(downloadDetour),
                isStale: catalog.downloadDetourProblem(downloadDetour) != nil
            ) {
                showDetourPicker = true
            }
            IOSFieldProblemRows(problems: problems, fields: [.downloadDetour])
            IOSTextFieldRow(label: "更新周期", text: $updateInterval, prompt: "默认 1d")
            IOSFieldProblemRows(problems: problems, fields: [.updateInterval])
        } header: {
            Text("远程规则集")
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
            // New rule set: its ID derives from the final name (never shown or typed on the iPhone), before the
            // shared rules check the draft.
            rs = XDialRuleSet(id: store.suggestedObjectID(basedOn: cleanName, kind: .ruleSet), name: cleanName)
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
            // The library changed inline ↔ remote since the form was filled and the user kept it: not saved,
            // "载入最新值" first (the shared rule). Shown next to the type picker.
            if let typeProblem = XDialEditorReload.typeChangedElsewhere(original: opened, current: current, edited: rs) {
                problems.insert(typeProblem, at: 0)
            }
            rs = XDialEditorMerge.mergingRuleSet(original: opened, edited: rs, current: current)
        }
        problems += XDialEditorValidation.problems(for: rs, in: store.library, isNew: existingRuleSet == nil)
        return (rs, problems)
    }

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }

    private func save() {
        guard !isClosing else { return }
        errorMessage = nil
        let checked = checkedDraft()
        guard let rs = checked.ruleSet else {
            errorMessage = "这个规则集已被删除，无法保存"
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
            close()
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
    /// The exit can no longer be used: ⚠ before its name (why: on the picker's "当前选择").
    var isStale = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                if isStale {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(XDialTheme.connecting)
                }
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
        .accessibilityLabel("\(title)：\(isStale ? "已失效 " : "")\(valueLabel)")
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
                BuiltIn(id: "", title: "默认", subtitle: "", keywords: "default"),
                BuiltIn(id: XDialConstants.lineDirect, title: "直连", subtitle: "不经过任何线路", keywords: "direct")
            ]
        }
    }

    /// The current value when it can no longer be used, with why: the one place the reason is said.
    private var staleCurrent: (name: String, reason: String)? {
        let reason: String?
        switch purpose {
        case .routeExit:
            reason = catalog.unavailableReason(currentID)
        case .downloadDetour:
            reason = catalog.downloadDetourProblem(currentID)
        }
        return reason.map { (catalog.displayName(currentID), $0) }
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
                if query.isEmpty, let staleCurrent {
                    Section("当前选择") {
                        optionRow(id: currentID, title: staleCurrent.name, subtitle: staleCurrent.reason, isStale: true)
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
                    Text("没有匹配的出口")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索")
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
                    HStack(spacing: 4) {
                        if isStale {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(XDialTheme.connecting)
                        }
                        Text(title)
                            .foregroundStyle(isUnavailable ? Color.secondary : Color.primary)
                            .lineLimit(1)
                    }
                    let detail = [subtitle, unavailableReason ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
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


    /// Why `targetID` cannot be picked as an exit right now ("已停用", "没有可用成员", "已不存在"); nil when it can.
    func unavailableReason(_ targetID: String) -> String? {
        if targetID.isEmpty {
            return "尚未选择"
        }
        return library.exitAvailability(forTargetID: targetID).reason
    }

    /// Text for the button that opens the exit picker: the chosen exit's name only (no "组：/线：", 1.6); one that can
    /// no longer be used gets ⚠ next to it from the row (`IOSExitPickerRow.isStale`).
    func exitLabel(_ targetID: String) -> String {
        targetID.isEmpty ? "未选择" : displayName(targetID)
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
        targetID.isEmpty ? "默认" : displayName(targetID)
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

/// The banner text for a save the shared rules refused: the one problem, or "有 3 处需要修改：<the first>" (each is
/// also marked where it is fixed).
private func editorProblemsBannerText(_ problems: [XDialEditorProblem]) -> String? {
    guard let first = problems.first else { return nil }
    return problems.count == 1 ? first.message : "有 \(problems.count) 处需要修改：\(first.message)"
}

// MARK: - Field Rows

/// A text input in the style of the system Settings (7D #13): the field's name on the left, the input on the right,
/// `prompt` an example value or "可选". The input's accessibility label is the field's name.
private struct IOSTextFieldRow: View {
    let label: String
    @Binding var text: String
    var prompt = ""
    var keyboard: UIKeyboardType = .default
    /// Typed as is: no automatic capitals or corrections (addresses, keys, IDs). Off for names.
    var verbatim = true
    /// A secret (`SecureField`, kept from Password AutoFill: `proxyCredentialInput`).
    var isSecure = false

    var body: some View {
        LabeledContent(label) {
            Group {
                if isSecure {
                    SecureField(label, text: $text, prompt: Text(prompt))
                        .proxyCredentialInput()
                } else {
                    TextField(label, text: $text, prompt: Text(prompt))
                }
            }
            .multilineTextAlignment(.trailing)
            .keyboardType(keyboard)
            .textInputAutocapitalization(verbatim ? .never : .sentences)
            .autocorrectionDisabled(verbatim)
        }
    }
}

/// A multi-line input (a private key, a rule set's list): its name above, the text below.
private struct IOSTextEditorRow: View {
    let label: String
    @Binding var text: String
    var minHeight: CGFloat = 88
    var monospaced = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(monospaced ? .system(.caption, design: .monospaced) : .body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                // ASCII keyboard: keeps smart punctuation from turning "-----" or quotes into typographic ones.
                .keyboardType(.asciiCapable)
                .frame(minHeight: minHeight)
                .accessibilityLabel(label)
        }
    }
}

// MARK: - Notice Bar

/// One consequence of the edit, for the editor's bottom bar.
private struct IOSEditorNotice: Hashable {
    let text: String
    let systemImage: String
}

/// The editor's bottom bar (as on the Mac): what saving the form as it is now will do, only while there is something
/// to say, at most two lines. Above the keyboard while typing, so it is seen and pushes no input down.
private struct IOSEditorNoticeBar: ViewModifier {
    let notices: [IOSEditorNotice]

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            let shown = Array(notices.prefix(2))
            if !shown.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(shown, id: \.self) { notice in
                        Label(notice.text, systemImage: notice.systemImage)
                            .font(.footnote)
                            .foregroundStyle(XDialTheme.connecting)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
                .overlay(alignment: .top) {
                    Divider()
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("editor-notice-bar")
            }
        }
    }
}

// MARK: - Reload Notice

/// Second row of an editor after "载入最新值" brought a type / mode changed elsewhere and dropped what the user had
/// changed for the old one (`XDialEditorReload.ReloadKindOutcome.notice`). A row of its own, which nothing typed into
/// a field takes away.
private struct IOSReloadNotice: View {
    let text: String

    var body: some View {
        Section {
            Label(text, systemImage: "arrow.triangle.2.circlepath")
                .font(.callout)
                .foregroundStyle(XDialTheme.connecting)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Deleted Elsewhere Notice

/// First row of an editor sheet whose object is no longer in the library (removed by a subscription refresh or
/// deleted somewhere else while the sheet was open). What was typed stays readable.
private struct IOSDeletedElsewhereNotice: View {
    /// "这个来源已被删除，无法保存", "这条线路已被删除，保存会另建为手动线路"…
    let message: String

    var body: some View {
        Section {
            Label(message, systemImage: "trash.slash")
                .font(.callout)
                .foregroundStyle(XDialTheme.failed)
        }
    }
}

// MARK: - Updated Elsewhere Notice

/// First row of an editor sheet whose object the library changed elsewhere while the sheet is open (a subscription
/// refresh, the command line…), in something the form shows: inputs left alone still show the old values, which
/// "载入最新值" replaces (inputs changed here keep the change).
private struct IOSUpdatedElsewhereNotice: View {
    /// "这条线路", "这个线路组"…
    let subject: String
    /// "载入最新值" waits (the line editor's own refresh is running).
    var loadDisabled = false
    let onLoadLatest: () -> Void

    var body: some View {
        Section {
            HStack(spacing: 8) {
                Label("\(subject)已在别处更新", systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout)
                    .foregroundStyle(XDialTheme.connecting)
                Spacer(minLength: 8)
                Button("载入最新值", action: onLoadLatest)
                    .font(.callout.weight(.semibold))
                    .buttonStyle(.borderless)
                    .disabled(loadDisabled)
            }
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
    let onDiscard: () -> Void

    func body(content: Content) -> some View {
        content
            .interactiveDismissDisabled(hasUnsavedChanges)
            .alert("放弃修改？", isPresented: $isConfirming) {
                Button("放弃修改", role: .destructive, action: onDiscard)
                Button("继续编辑", role: .cancel) {}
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
    return SystemErrorText.describe(error)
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
