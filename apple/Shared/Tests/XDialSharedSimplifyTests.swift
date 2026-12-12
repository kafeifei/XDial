import Foundation
import XCTest

/// UI simplification, shared layer: short sentences, lost secrets told apart by a flag (S1), the
/// banner prompts assembled in one place (S2) with the missing-password prompt raised by the data
/// (S3), delete confirmations written once, the recovery screen's wording (S6).
@MainActor
final class XDialSharedSimplifyTests: XCTestCase {
    private typealias List = XDialPromptList

    // MARK: S1 — lost secrets carry a flag, not a wording

    func testLostSecretsAreFlagged() {
        let library = XDialLibrary.defaultLibrary()
        var lost = XDialLine(id: "t", name: "T", type: XDialConstants.lineTypeTrojan, server: "a.example.com", serverPort: 443)
        lost.credentialRef = "gone"
        let problems = XDialEditorValidation.problems(for: lost, credentials: [:], in: library)
        XCTAssertEqual(problems.map(\.message), ["请重新填写密码"])
        XCTAssertEqual(problems.map(\.isLostSecret), [true])

        lost.credentialRef = nil
        let empty = XDialEditorValidation.problems(for: lost, credentials: [:], in: library)
        XCTAssertEqual(empty.map(\.message), ["请填写 Trojan 密码"])
        XCTAssertEqual(empty.map(\.isLostSecret), [false])
        XCTAssertFalse(XDialEditorProblem(.secret, "请重新填写密码").isLostSecret, "看标记，不看文案")
    }

    // MARK: S5 — a protocol switch that empties a typed secret

    func testSecretClearedNotice() {
        typealias Meaning = XDialEditorReload.SecretMeaning
        XCTAssertEqual(XDialEditorInputs.secretClearedNotice(old: .proxyPassword, new: .accountPassword), "已清空代理密码，请按新协议填写")
        XCTAssertEqual(XDialEditorInputs.secretClearedNotice(old: .accountPassword, new: Meaning.none), "已清空账号密码")
        XCTAssertNil(XDialEditorInputs.secretClearedNotice(old: .proxyPassword, new: .proxyPassword))
    }

    // MARK: S8 and friends — one wording for titles

    func testTitles() {
        XCTAssertEqual(XDialCopy.missingCredentialsTitle(count: 5), "5 条线路需要重新填写密码")
        XCTAssertEqual(XDialCopy.warningsTitle(sourceName: "备用机场", count: 3), "「备用机场」有 3 条警告")
        XCTAssertEqual(XDialCopy.warningsListTitle(sourceName: "备用机场"), "「备用机场」的警告")
        XCTAssertEqual(XDialCopy.notesTitle(sourceName: "速云机场"), "「速云机场」的导入说明")
        XCTAssertEqual(LibraryRecoveryCopy.Action.skipLegacyMigration.confirmationTitle, "跳过旧版配置迁移？")
        XCTAssertEqual(LibraryRecoveryCopy.Action.backupAndReset.confirmationMessage, "会另存一份备份，再新建空配置库")
        XCTAssertEqual(LibraryRecoveryCopy.Action.resetCredentials.confirmationMessage, "所有线路需要重新填写密码，损坏的数据会另存备份")
    }

    // MARK: S9 — one judgement for the scenario marks

    func testScenarioMarks() {
        func mark(_ id: String, selected: String, applied: String?, _ phase: TunnelConnectionPhase) -> ScenarioMark? {
            ScenarioMark(scenarioID: id, isSelected: id == selected, appliedScenarioID: applied, phase: phase)
        }
        // Not connected (connecting included): only the picked one, ✓.
        XCTAssertEqual(mark("a", selected: "a", applied: nil, .disconnected), .current)
        XCTAssertEqual(mark("a", selected: "a", applied: "b", .connecting), .current)
        XCTAssertNil(mark("b", selected: "a", applied: "b", .disconnected))
        // Connected: what runs, and what is picked but not applied.
        XCTAssertEqual(mark("a", selected: "a", applied: "a", .connected), .running)
        XCTAssertEqual(mark("b", selected: "a", applied: "b", .connected), .running)
        XCTAssertEqual(mark("a", selected: "a", applied: "b", .connected), .pending)
        XCTAssertNil(mark("c", selected: "a", applied: "b", .connected))
        // Not known what runs: the picked one is taken as running.
        XCTAssertEqual(mark("a", selected: "a", applied: nil, .connected), .running)
        XCTAssertEqual(mark("a", selected: "a", applied: "", .connected), .running)
        XCTAssertNil(mark("b", selected: "a", applied: nil, .connected))
        XCTAssertEqual([ScenarioMark.current, .running, .pending].map(\.title), ["当前", "运行中", "待应用"])
    }

    // MARK: S10 — short reasons for group members

    func testMemberShortReasons() {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [
            XDialLine(id: "hk", name: "香港", type: XDialConstants.lineTypeTrojan, server: "a", serverPort: 443),
            XDialLine(id: "off", name: "停用", type: XDialConstants.lineTypeTrojan, enabled: false, server: "b", serverPort: 443),
            XDialLine(id: "oc", name: "公司 VPN", type: XDialConstants.lineTypeOpenConnect, server: "c", serverPort: 443)
        ]
        library.groups = [
            XDialLineGroup(id: "g", name: "本组", members: ["hk"]),
            XDialLineGroup(id: "back", name: "回环", members: ["g"])
        ]
        func short(_ memberID: String, _ mode: String) -> String? {
            let probe = XDialLineGroup(id: "g", name: "本组", mode: mode, members: [memberID])
            let ruleProblem = XDialEditorValidation.problems(for: probe, in: library).first { $0.field == .members }?.message
            return XDialEditorValidation.memberShortReason(
                memberID, ruleProblem: ruleProblem,
                unavailableReason: library.exitAvailability(forTargetID: memberID).reason, in: library
            )
        }
        let urlTest = XDialConstants.groupModeURLTest, selector = XDialConstants.groupModeSelector
        XCTAssertNil(short("hk", urlTest))
        XCTAssertEqual(short("off", selector), "已停用")
        XCTAssertEqual(short("oc", urlTest), "测速组不支持")
        XCTAssertNil(short("oc", selector))
        XCTAssertEqual(short("back", selector), "会形成循环")
        XCTAssertEqual(short(XDialConstants.lineDirect, urlTest), "不能包含直连")
        XCTAssertEqual(short(XDialConstants.lineBlock, selector), "不能包含阻断")
        XCTAssertEqual(short("gone", selector), "已删除")
    }

    // MARK: Refresh failures say which source

    func testRefreshFailureReasons() {
        XCTAssertEqual(AppStore.refreshFailureReason(CoreBridgeError.coreFailure("无法连接服务器。")), "无法连接服务器")
        XCTAssertEqual(AppStore.refreshFailureReason(CoreBridgeError.coreFailure("服务器返回 404")), "服务器返回 404")
        XCTAssertEqual(XDialCopy.refreshFailed(sourceName: "速云机场", reason: "服务器返回 404"), "刷新「速云机场」失败：服务器返回 404")
        XCTAssertEqual(XDialCopy.autoUpdateFailed(sourceName: "速云机场", reason: "无法连接服务器"), "自动更新「速云机场」失败：无法连接服务器")
    }

    // MARK: §8 — log colours

    func testLogColourCodesAreStripped() {
        XCTAssertEqual(RuntimeLogEntry.strippingColorCodes("\u{1B}[36mINFO\u{1B}[0m[0065] [\u{1B}[38;5;140m1234\u{1B}[0m] ok"),
                       "INFO[0065] [1234] ok")
        XCTAssertEqual(RuntimeLogEntry.strippingColorCodes("plain [36m"), "plain [36m")
    }

    // MARK: Delete confirmations

    private func deletionLibrary() -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.sources = [
            XDialSource(id: "sub-1", name: "机场 A", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a")
        ]
        library.lines = [
            XDialLine(id: "de", name: "德国 01", sourceID: "sub-1", type: XDialConstants.lineTypeTrojan, server: "a", serverPort: 443),
            XDialLine(id: "jp", name: "日本 01", sourceID: "sub-1", type: XDialConstants.lineTypeTrojan, server: "b", serverPort: 443),
            XDialLine(id: "tk", name: "东京 VLESS", type: XDialConstants.lineTypeTrojan, server: "c", serverPort: 443),
            XDialLine(id: "us", name: "美国", type: XDialConstants.lineTypeTrojan, server: "d", serverPort: 443)
        ]
        library.groups = [
            XDialLineGroup(id: "fast", name: "低延迟", mode: XDialConstants.groupModeSelector, members: ["tk", "us"]),
            XDialLineGroup(id: "media", name: "流媒体", mode: XDialConstants.groupModeSelector, members: ["de", "tk"]),
            XDialLineGroup(id: "spare", name: "备用", mode: XDialConstants.groupModeSelector, members: ["jp", "us"])
        ]
        library.ruleSets = [
            XDialRuleSet(id: "rs", name: "流媒体网站", kind: XDialConstants.ruleSetInline, domainSuffixes: ["example.com"])
        ]
        library.scenarios.append(XDialScenario(
            id: "daily", name: "日常分流",
            rules: [XDialScenarioRule(ruleSetID: "rs", lineID: "fast"), XDialScenarioRule(ruleSetID: "rs", lineID: "us")],
            finalLineID: XDialConstants.lineDirect
        ))
        return library
    }

    func testDeleteConfirmations() {
        let library = deletionLibrary()

        let sourced = library.lineDeletionImpact(lineID: "de")
        XCTAssertEqual(sourced.confirmationTitle, "删除线路「德国 01」？")
        XCTAssertEqual(sourced.confirmationMessage, "• 「流媒体」少 1 个成员\n刷新「机场 A」时，订阅里还有它就会加回来")

        var loose = library
        loose.groups.removeAll()
        let manual = loose.lineDeletionImpact(lineID: "tk")
        XCTAssertEqual(manual.confirmationTitle, "删除线路「东京 VLESS」？")
        XCTAssertNil(manual.confirmationMessage, "没有额外后果就不写正文")

        let source = library.sourceDeletionImpact(sourceID: "sub-1")
        XCTAssertEqual(source.confirmationTitle, "删除来源「机场 A」？")
        XCTAssertEqual(source.confirmationMessage, "• 会一并删除 2 条线路\n• 「流媒体」「备用」各少 1 个成员")

        // A group the rules use: no forced delete, the reason is the body.
        let group = library.groupDeletionImpact(groupID: "fast")
        XCTAssertEqual(group.confirmationTitle, "不能删除「低延迟」")
        XCTAssertEqual(group.confirmationMessage, "还被「日常分流」的规则用着，先在场景里换掉它")
        XCTAssertEqual(group.blockedMessage, "「低延迟」还被「日常分流」的规则用着，先在场景里换掉它")
        XCTAssertFalse(group.blockedMessage!.contains(" "), "不再多一个空格")
        XCTAssertNil(library.groupDeletionImpact(groupID: "media").confirmationMessage)

        // A line a scenario and a group use: "先换掉它".
        XCTAssertEqual(library.lineDeletionImpact(lineID: "us").blockedMessage, "「美国」还被「日常分流」的规则用着，先在场景里换掉它")
        var detoured = library
        detoured.lines[2].extra = ["detour": .string("us")]
        XCTAssertEqual(detoured.lineDeletionImpact(lineID: "us").blockedMessage,
                       "「美国」还被「日常分流」的规则、「东京 VLESS」用着，先换掉它")

        // A rule set: a forced delete is offered, the body says what it rewrites.
        let ruleSet = library.ruleSetDeletionImpact(ruleSetID: "rs")
        XCTAssertEqual(ruleSet.confirmationTitle, "删除规则集「流媒体网站」？")
        XCTAssertEqual(ruleSet.confirmationMessage, "还被「日常分流」的规则用着，继续会把这些引用一起改掉：\n• 「日常分流」删掉 2 条规则")

        // A scenario: its rules, and the connection keeps it until applied.
        var scenario = library.scenarioDeletionImpact(scenarioID: "daily")
        XCTAssertEqual(scenario.confirmationTitle, "删除场景「日常分流」？")
        XCTAssertEqual(scenario.confirmationMessage, "它的 2 条规则会一起删除")
        scenario.removesRunningScenario = true
        XCTAssertEqual(scenario.confirmationMessage, "它的 2 条规则会一起删除\n连接会继续用它，直到点「立即应用」")
        XCTAssertNil(library.scenarioDeletionImpact(scenarioID: "default").confirmationMessage)
    }

    /// "7 个规则集和 1 个场景", never "和1 个场景": a space before the number after 「和」 as well.
    func testDeletionCountsKeepTheirSpaces() {
        XCTAssertEqual(DeletionImpact.listed(["7 个规则集", "1 个场景"]), "7 个规则集和 1 个场景")
        XCTAssertEqual(DeletionImpact.listed(["3 条线路", "1 个线路组", "1 个规则集"]), "3 条线路、1 个线路组和 1 个规则集")
        XCTAssertEqual(DeletionImpact.listed(["2 条线路"]), "2 条线路")
        XCTAssertEqual(DeletionImpact.listed(["「流媒体」", "「备用」"]), "「流媒体」和「备用」")
        XCTAssertEqual(DeletionImpact.listed([]), "")

        var library = deletionLibrary()
        library.groups.append(XDialLineGroup(id: "follow", name: "机场 A 节点", mode: XDialConstants.groupModeSelector, followSourceID: "sub-1"))
        library.ruleSets.append(XDialRuleSet(id: "own", name: "机场规则", sourceID: "sub-1", domainSuffixes: ["a.example"]))
        let impact = library.sourceDeletionImpact(sourceID: "sub-1")
        XCTAssertEqual(impact.summaryLines.first, "会一并删除 2 条线路、1 个线路组和 1 个规则集")
        for line in impact.summaryLines {
            // Ideographs only: 「、1」 needs no space after the full-width comma.
            XCTAssertNil(line.range(of: #"[\x{4E00}-\x{9FFF}][0-9]|[0-9][\x{4E00}-\x{9FFF}]"#, options: .regularExpression), line)
        }
    }

    func testABlockedLineThatEmptiesAGroup() {
        var library = deletionLibrary()
        library.groups = [XDialLineGroup(id: "solo", name: "单线", mode: XDialConstants.groupModeSelector, members: ["tk"])]
        library.scenarios[0].finalLineID = "solo"
        let impact = library.lineDeletionImpact(lineID: "tk")
        XCTAssertEqual(impact.confirmationTitle, "不能删除「东京 VLESS」")
        XCTAssertEqual(impact.blockedMessage, "「东京 VLESS」删除后，「单线」就没有可用成员了")
    }

    // MARK: S2 / S3 — the banner prompts

    private func everything() -> List.Inputs {
        var inputs = List.Inputs()
        inputs.error = "连接失败"
        inputs.logins = [("oc", "公司 VPN", nil), ("ts", "家里 Tailscale", URL(string: "https://login.example/x"))]
        inputs.reconnectStoppedReason = "网络不可用"
        inputs.isLiveStatusUnavailable = true
        inputs.hasPendingChanges = true
        inputs.pendingSwitchTarget = "全局代理"
        inputs.missingCredentialCount = 5
        inputs.warnings = [("b", "机场 B", 1), ("c", "机场 C", 2)]
        inputs.migrationWarningCount = 3
        inputs.storageWarning = "钥匙串写入失败"
        return inputs
    }

    func testPromptsComeInBannerOrder() {
        let list = List(inputs: { self.everything() })
        let extra = XDialPrompt(id: "install", rank: .installLocation, systemImage: "folder", text: "需要移到「应用程序」文件夹才能连接")
        let prompts = list.prompts(adding: [extra])
        XCTAssertEqual(prompts.map(\.text), [
            "连接失败",
            "「公司 VPN」等待登录",
            "「家里 Tailscale」需要授权",
            "已停止自动重连：网络不可用",
            "实时状态暂不可用",
            "应用后切到「全局代理」",
            "5 条线路需要重新填写密码",
            "「机场 B」有 1 条警告",
            "「机场 C」有 2 条警告",
            "已从旧版迁移，有 3 条警告",
            "配置没有备份，可能被系统清掉",
            "需要移到「应用程序」文件夹才能连接"
        ])
        XCTAssertEqual(prompts.first?.level, .error)
        XCTAssertEqual(prompts.map(\.action), [
            nil, .authenticate(endpointTag: "oc"), .openLogin(endpointTag: "ts", url: URL(string: "https://login.example/x")!),
            .reconnect, nil, .applyChanges, .viewLines, .viewWarnings(sourceID: "b"), .viewWarnings(sourceID: "c"),
            .viewMigrationReport, nil, nil
        ])
        XCTAssertEqual(prompts[5].detail, "应用时网络会短暂中断")
        XCTAssertFalse(prompts[10].isDismissible, "没有备份不能关")
        XCTAssertEqual(List.moreTitle(prompts.count - 1), "另有 11 条")
        XCTAssertNil(List.moreTitle(0))
    }

    func testPromptSentencesForTheirStates() {
        var inputs = List.Inputs()
        inputs.isWaitingToReconnect = true
        inputs.hasPendingChanges = true
        inputs.pendingChangesError = "线路「X」缺少密码"
        inputs.migrationWarningCount = 0
        let prompts = List(inputs: { inputs }).prompts()
        XCTAssertEqual(prompts.map(\.text), ["等待自动重连…", "改动无法应用", "已从旧版迁移"])
        XCTAssertEqual(prompts[0].action, .stopReconnecting)
        XCTAssertEqual(prompts[1].detail, "线路「X」缺少密码")
        XCTAssertTrue(List(inputs: { List.Inputs() }).prompts().isEmpty, "状态正常时不说话")
    }

    func testTVTabsShowWhatBelongsThere() {
        let list = List(inputs: { self.everything() })
        XCTAssertEqual(list.prompts(on: .tvConnection).map(\.id),
                       ["error", "pending-changes", "missing-credentials", "migration", "storage"])
        let configuration = list.prompts(on: .tvConfiguration)
        XCTAssertEqual(configuration.map(\.id),
                       ["error", "pending-changes", "missing-credentials", "warnings-b", "warnings-c", "migration"])
        XCTAssertNil(configuration[2].action, "线路就在这页：不带「查看」")
        XCTAssertEqual(list.prompts(on: .tvConnection)[2].action, .viewLines)
        XCTAssertEqual(list.prompts(on: .tvDiagnostics).map(\.id), ["error", "pending-changes", "storage"])
        XCTAssertNil(list.prompts(on: .lines).first { $0.id == "missing-credentials" }?.action)
    }

    private var count = 0

    func testTheMissingPasswordPromptFollowsTheData() {
        count = 2
        let list = List(inputs: { [unowned self] in
            var inputs = List.Inputs()
            inputs.missingCredentialCount = count
            return inputs
        })
        // Raised by the data, without any credential reset before.
        let prompt = try? XCTUnwrap(list.prompts().first)
        XCTAssertEqual(prompt?.text, "2 条线路需要重新填写密码")

        // Dismissed: gone for this run while the count stays.
        list.dismiss(prompt!)
        XCTAssertTrue(list.prompts().isEmpty)
        XCTAssertTrue(list.prompts().isEmpty)

        // The count changes: back.
        count = 3
        XCTAssertEqual(list.prompts().map(\.text), ["3 条线路需要重新填写密码"])
        list.dismiss(list.prompts()[0])
        XCTAssertTrue(list.prompts().isEmpty)
        count = 1
        XCTAssertEqual(list.prompts().map(\.text), ["1 条线路需要重新填写密码"])

        // All fixed: nothing to say.
        count = 0
        XCTAssertTrue(list.prompts().isEmpty)

        // A prompt without a close button cannot be dismissed.
        let storage = List(inputs: {
            var inputs = List.Inputs()
            inputs.storageWarning = "写入失败"
            return inputs
        })
        storage.dismiss(storage.prompts()[0])
        XCTAssertEqual(storage.prompts().count, 1)
    }

    func testStorePromptsAreClearedInTheStore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xdial-simplify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "xdial-simplify-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let secretStore = InMemorySecretStore()
        let store = AppStore(
            libraryStore: LibraryStore(fileURL: directory.appendingPathComponent("library.enc"), legacyProfilesURL: nil,
                                       secretStore: secretStore, keychainAccessGroup: nil, mirrorsLibraryToKeychain: false),
            secretStore: secretStore,
            coreBridge: LibboxCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend()),
            recoveryCoordinator: NetworkRecoveryCoordinator(userDefaults: UserDefaults(suiteName: suite)!, retryDelays: [0.01],
                                                            pathDebounceInterval: 0, wakeSettleDelay: 0)
        )
        await store.bootstrap()
        let list = XDialPromptList(store: store)
        XCTAssertTrue(list.prompts().isEmpty)
        XCTAssertThrowsError(try store.deleteScenario(id: "default"))
        let error = try XCTUnwrap(list.prompts().first)
        XCTAssertEqual(error.text, "至少需要保留一个分流场景")
        list.dismiss(error)
        XCTAssertNil(store.lastError)
        XCTAssertTrue(list.prompts().isEmpty)
    }
}
