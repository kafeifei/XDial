import SwiftUI

struct IOSConfigView: View {
    @Bindable var store: AppStore

    @State private var showImportSheet = false
    @State private var showNewLineSheet = false
    @State private var showNewGroupSheet = false
    @State private var showNewRuleSetSheet = false
    @State private var showNewScenarioAlert = false
    @State private var newScenarioName = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }

                Section {
                    Button {
                        showImportSheet = true
                    } label: {
                        Label("导入订阅（URL 或文本）", systemImage: "square.and.arrow.down")
                    }

                    ForEach(store.library.sources) { source in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name)
                                    .font(.body.weight(.medium))
                                if let url = source.url, !url.isEmpty {
                                    Text(url)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if source.url?.isEmpty == false {
                                Button("刷新") {
                                    Task {
                                        do {
                                            _ = try await store.refreshSubscription(sourceID: source.id)
                                        } catch {
                                            errorMessage = error.localizedDescription
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                } header: {
                    Text("订阅来源 (\(store.library.sources.count))")
                }

                Section {
                    ForEach(store.library.scenarios) { scenario in
                        NavigationLink {
                            IOSScenarioEditorView(store: store, scenario: scenario)
                        } label: {
                            HStack {
                                Image(systemName: scenario.icon?.isEmpty == false ? scenario.icon! : "globe")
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

                Section {
                    ForEach(store.library.lines) { line in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(line.name)
                                    .font(.body.weight(.medium))
                                Text("\(line.type)\(line.server.map { " · \($0)" } ?? "")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            try? store.deleteLine(id: store.library.lines[index].id)
                        }
                    }

                    Button {
                        showNewLineSheet = true
                    } label: {
                        Label("新建线路", systemImage: "plus")
                    }
                } header: {
                    Text("线路 (\(store.library.lines.count))")
                }

                Section {
                    ForEach(store.library.groups) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.name)
                                .font(.body.weight(.medium))
                            Text("\(group.mode) · 成员 \(group.members?.count ?? 0)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            try? store.deleteGroup(id: store.library.groups[index].id)
                        }
                    }

                    Button {
                        showNewGroupSheet = true
                    } label: {
                        Label("新建线路组", systemImage: "plus")
                    }
                } header: {
                    Text("线路组 (\(store.library.groups.count))")
                }

                Section {
                    ForEach(store.library.ruleSets) { rs in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rs.name)
                                .font(.body.weight(.medium))
                            Text(rs.kind == XDialConstants.ruleSetRemote ? (rs.url ?? "remote") : "内联规则")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            try? store.deleteRuleSet(id: store.library.ruleSets[index].id)
                        }
                    }

                    Button {
                        showNewRuleSetSheet = true
                    } label: {
                        Label("新建规则集", systemImage: "plus")
                    }
                } header: {
                    Text("规则集 (\(store.library.ruleSets.count))")
                }
            }
            .navigationTitle("配置")
            .sheet(isPresented: $showImportSheet) {
                IOSSubscriptionImportSheet(store: store)
            }
            .sheet(isPresented: $showNewLineSheet) {
                IOSNewLineSheet(store: store)
            }
            .sheet(isPresented: $showNewGroupSheet) {
                IOSNewGroupSheet(store: store)
            }
            .sheet(isPresented: $showNewRuleSetSheet) {
                IOSNewRuleSetSheet(store: store)
            }
            .alert("新建场景", isPresented: $showNewScenarioAlert) {
                TextField("场景名称", text: $newScenarioName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    let clean = newScenarioName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { return }
                    let sc = XDialScenario(
                        id: "sc-\(UUID().uuidString.prefix(6).lowercased())",
                        name: clean,
                        icon: "globe",
                        finalLineID: XDialConstants.lineDirect
                    )
                    do {
                        try store.upsertScenario(sc)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
}

private struct IOSScenarioEditorView: View {
    @Bindable var store: AppStore
    @State var scenario: XDialScenario
    @State private var newRuleSetID = ""
    @State private var newTargetID = XDialConstants.lineDirect
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section("基本信息") {
                TextField("名称", text: $scenario.name)
                Picker("兜底出口", selection: $scenario.finalLineID) {
                    Text("直连").tag(XDialConstants.lineDirect)
                    Text("阻断").tag(XDialConstants.lineBlock)
                    ForEach(store.library.groups) { grp in
                        Text("组：\(grp.name)").tag(grp.id)
                    }
                    ForEach(store.library.lines) { line in
                        Text("线：\(line.name)").tag(line.id)
                    }
                }
            }

            Section("规则列表") {
                ForEach(Array(scenario.rules.enumerated()), id: \.offset) { index, rule in
                    HStack {
                        let rsName = store.library.ruleSets.first(where: { $0.id == rule.ruleSetID })?.name ?? rule.ruleSetID
                        Text(rsName)
                        Spacer()
                        Text(store.library.displayName(forTargetID: rule.lineID))
                            .foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            scenario.rules.remove(at: index)
                            save()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }

                if !store.library.ruleSets.isEmpty {
                    Picker("规则集", selection: $newRuleSetID) {
                        ForEach(store.library.ruleSets) { rs in
                            Text(rs.name).tag(rs.id)
                        }
                    }
                    Picker("目标出口", selection: $newTargetID) {
                        Text("直连").tag(XDialConstants.lineDirect)
                        Text("阻断").tag(XDialConstants.lineBlock)
                        ForEach(store.library.groups) { grp in
                            Text("组：\(grp.name)").tag(grp.id)
                        }
                        ForEach(store.library.lines) { line in
                            Text("线：\(line.name)").tag(line.id)
                        }
                    }
                    Button("添加规则") {
                        let rsID = newRuleSetID.isEmpty ? (store.library.ruleSets.first?.id ?? "") : newRuleSetID
                        guard !rsID.isEmpty else { return }
                        scenario.rules.append(XDialScenarioRule(ruleSetID: rsID, lineID: newTargetID, enabled: true))
                        save()
                    }
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(XDialTheme.failed)
                }
            }
        }
        .navigationTitle(scenario.name)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
            }
        }
        .onAppear {
            if newRuleSetID.isEmpty {
                newRuleSetID = store.library.ruleSets.first?.id ?? ""
            }
        }
    }

    private func save() {
        do {
            try store.upsertScenario(scenario)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct IOSSubscriptionImportSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var url = ""
    @State private var rawText = ""
    @State private var useText = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("来源名称", text: $name)
                Toggle("粘贴文本而非链接", isOn: $useText)
                if useText {
                    TextEditor(text: $rawText)
                        .frame(minHeight: 150)
                        .font(.caption.monospaced())
                } else {
                    TextField("https://...", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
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
                    .disabled(store.isBusy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func runImport() async {
        errorMessage = nil
        do {
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if useText {
                _ = try store.importSubscription(content: Data(rawText.utf8), sourceName: cleanName)
            } else {
                _ = try await store.importSubscription(
                    fromURL: url.trimmingCharacters(in: .whitespacesAndNewlines),
                    name: cleanName
                )
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct IOSNewLineSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var type = XDialConstants.lineTypeVLESS
    @State private var server = ""
    @State private var port = "443"
    @State private var uuidOrSecret = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称", text: $name)
                Picker("类型", selection: $type) {
                    Text("VLESS").tag(XDialConstants.lineTypeVLESS)
                    Text("Trojan").tag(XDialConstants.lineTypeTrojan)
                    Text("Shadowsocks").tag(XDialConstants.lineTypeShadowsocks)
                    Text("Hysteria2").tag(XDialConstants.lineTypeHysteria2)
                    Text("OpenConnect").tag(XDialConstants.lineTypeOpenConnect)
                    Text("Tailscale").tag(XDialConstants.lineTypeTailscale)
                }
                if type != XDialConstants.lineTypeTailscale {
                    TextField("服务器地址", text: $server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", text: $port)
                        .keyboardType(.numberPad)
                }
                SecureField(type == XDialConstants.lineTypeVLESS ? "UUID" : "密码 / AuthKey（可选）", text: $uuidOrSecret)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(XDialTheme.failed)
                }
            }
            .navigationTitle("新建线路")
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
        let id = "line-\(UUID().uuidString.prefix(6).lowercased())"
        let trimmedSecret = uuidOrSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        var line = XDialLine(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            type: type,
            server: server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : server.trimmingCharacters(in: .whitespacesAndNewlines),
            serverPort: UInt16(port)
        )
        var secretToSave: String?
        if type == XDialConstants.lineTypeVLESS {
            line.uuid = trimmedSecret
            line.tls = XDialTLSOptions(enabled: true)
        } else if type == XDialConstants.lineTypeTailscale {
            if !trimmedSecret.isEmpty {
                let ref = "line:\(id):ts-auth"
                try? store.setCredential(trimmedSecret, forRef: ref)
                line.tailscale = XDialTailscaleOptions(acceptRoutes: true, authKeyRef: ref)
            } else {
                line.tailscale = XDialTailscaleOptions(acceptRoutes: true)
            }
        } else if type == XDialConstants.lineTypeOpenConnect {
            line.openconnect = XDialOpenConnectOptions(flavor: "anyconnect")
            if !trimmedSecret.isEmpty { secretToSave = trimmedSecret }
        } else {
            if !trimmedSecret.isEmpty { secretToSave = trimmedSecret }
        }

        do {
            try store.upsertLine(line, secret: secretToSave)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct IOSNewGroupSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var mode = XDialConstants.groupModeSelector
    @State private var selectedMembers: Set<String> = []
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称", text: $name)
                Picker("模式", selection: $mode) {
                    Text("手动选择").tag(XDialConstants.groupModeSelector)
                    Text("自动测速").tag(XDialConstants.groupModeURLTest)
                }
                Section("成员") {
                    ForEach(store.library.lines) { line in
                        Toggle(line.name, isOn: Binding(
                            get: { selectedMembers.contains(line.id) },
                            set: { if $0 { selectedMembers.insert(line.id) } else { selectedMembers.remove(line.id) } }
                        ))
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(XDialTheme.failed)
                }
            }
            .navigationTitle("新建线路组")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let grp = XDialLineGroup(
                            id: "grp-\(UUID().uuidString.prefix(6).lowercased())",
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            mode: mode,
                            members: Array(selectedMembers)
                        )
                        do {
                            try store.upsertGroup(grp)
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
            }
        }
    }
}

private struct IOSNewRuleSetSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var suffixesText = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("规则集名称", text: $name)
                TextField("域名后缀（逗号分隔，如 google.com, github.com）", text: $suffixesText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(XDialTheme.failed)
                }
            }
            .navigationTitle("新建规则集")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let suffixes = suffixesText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                        let rs = XDialRuleSet(
                            id: "rs-\(UUID().uuidString.prefix(6).lowercased())",
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            kind: XDialConstants.ruleSetInline,
                            domainSuffixes: suffixes.isEmpty ? nil : suffixes
                        )
                        do {
                            try store.upsertRuleSet(rs)
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
            }
        }
    }
}
