import Foundation
import XCTest

/// What belongs to a subscription source (the groups and the scenario the importer generated for it)
/// is recognized by ID, with the same derivation as `core/subscription`. These tests run against the
/// real Go core (Libbox), so a change on either side shows up here.
final class XDialSubscriptionOwnershipTests: XCTestCase {
    private var tempDirectory: URL!
    private var defaultsSuiteNames: [String] = []

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdial-ownership-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        for suiteName in defaultsSuiteNames {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        defaultsSuiteNames.removeAll()
        super.tearDown()
    }

    /// A store on the real core bridge and a simulated tunnel.
    @MainActor
    private func makeStore(_ name: String) -> AppStore {
        let secretStore = InMemorySecretStore()
        let suiteName = "xdial-ownership-\(UUID().uuidString)"
        defaultsSuiteNames.append(suiteName)
        let libraryStore = LibraryStore(
            fileURL: tempDirectory.appendingPathComponent("\(name)/library.enc"),
            legacyProfilesURL: nil,
            secretStore: secretStore,
            keychainAccessGroup: nil,
            mirrorsLibraryToKeychain: false
        )
        return AppStore(
            libraryStore: libraryStore,
            secretStore: secretStore,
            coreBridge: LibboxCoreBridge(),
            tunnelController: TunnelController(backend: SimulatedTunnelBackend()),
            recoveryCoordinator: NetworkRecoveryCoordinator(
                userDefaults: UserDefaults(suiteName: suiteName)!,
                retryDelays: [0.01],
                pathDebounceInterval: 0,
                wakeSettleDelay: 0
            ),
            urlSession: .shared
        )
    }

    /// A full Clash subscription: nodes, static groups (one nesting the other, one holding DIRECT)
    /// and rules, i.e. what most people import.
    private let clashSubscription = """
    proxies:
      - {name: "香港 01", type: trojan, server: hk1.example.com, port: 443, password: "pw-1"}
      - {name: "香港 02", type: trojan, server: hk2.example.com, port: 443, password: "pw-2"}
      - {name: "日本 01", type: ss, server: jp1.example.com, port: 8388, cipher: aes-256-gcm, password: "pw-3"}
    proxy-groups:
      - {name: "节点选择", type: select, proxies: ["自动选择", "香港 01", "香港 02", "日本 01", DIRECT]}
      - {name: "自动选择", type: url-test, proxies: ["香港 01", "香港 02", "日本 01"], url: "https://www.gstatic.com/generate_204", interval: 300}
      - {name: "国内", type: select, proxies: [DIRECT, "节点选择"]}
    rules:
      - DOMAIN-SUFFIX,cn,国内
      - DOMAIN-SUFFIX,google.com,节点选择
      - MATCH,节点选择
    """

    // MARK: Item 2

    /// The usual case: a full Clash import, later deleted. Its static groups do not follow the
    /// source, so they used to count as "the user's own groups": the plain delete was refused, and
    /// the groups holding DIRECT stayed behind as orphans.
    @MainActor
    func testDeletingAFullClashSubscriptionTakesItsStaticGroupsAlong() async throws {
        let store = makeStore("clash-delete")
        await store.bootstrap()
        XCTAssertTrue(store.isBootstrapped)

        let result = try store.importSubscription(
            content: Data(clashSubscription.utf8),
            sourceName: "机场",
            sourceURL: "https://sub.example.com/clash?token=abc",
            activateAfterImport: true
        )
        let sourceID = result.source.id
        XCTAssertEqual(result.lines.count, 3)
        // Was always empty for a full import.
        XCTAssertEqual(Set(result.groups.map(\.name)), ["节点选择", "自动选择", "国内"])
        XCTAssertEqual(Set(store.library.groups.map(\.name)), ["节点选择", "自动选择", "国内"])

        let prefix = XDialLibrary.ownedGroupIDPrefix(forSourceID: sourceID)
        for group in store.library.groups {
            XCTAssertTrue(group.id.hasPrefix(prefix), "\(group.id) 不以 \(prefix) 开头")
            XCTAssertNil(group.followSourceID, "静态组不跟随来源")
            XCTAssertTrue(store.library.isGroupOwned(group, bySourceID: sourceID))
        }
        // The scenario the import generated carries the ID the Swift side derives, and a first
        // import makes it the active one.
        let scenario = try XCTUnwrap(result.scenario)
        XCTAssertEqual(scenario.id, XDialLibrary.ownedScenarioID(forSourceID: sourceID))
        XCTAssertEqual(store.library.ownedScenario(forSourceID: sourceID)?.id, scenario.id)
        XCTAssertEqual(store.activeScenarioID, scenario.id)

        // A plain delete goes through: nothing of the user's own is involved.
        let impact = store.sourceDeletionImpact(sourceID: sourceID)
        XCTAssertFalse(impact.isBlocked, impact.blockingReferences.joined(separator: "、"))
        XCTAssertEqual(impact.blockingReferences, [])
        XCTAssertEqual(impact.emptiedGroups, [])
        XCTAssertEqual(Set(impact.removedGroups.map(\.name)), ["节点选择", "自动选择", "国内"])
        XCTAssertEqual(impact.removedScenarios.map(\.id), [scenario.id])

        try store.deleteSource(id: sourceID)
        XCTAssertEqual(store.library.sources, [])
        XCTAssertEqual(store.library.lines, [])
        XCTAssertEqual(store.library.groups, [], "留下了孤儿线路组")
        XCTAssertEqual(store.library.ruleSets, [])
        XCTAssertFalse(store.library.scenarios.contains { $0.id == scenario.id })
        XCTAssertFalse(store.library.scenarios.isEmpty)
        XCTAssertEqual(store.credentials, [:])
        // The real validator agrees with what is left.
        XCTAssertNoThrow(try LibboxCoreBridge().validateLibrary(store.library))
    }

    /// A group the user built is still the user's: one that only held the source's nodes blocks a
    /// plain delete (it would be left empty), one that also holds something else just loses them.
    @MainActor
    func testGroupsOfTheUsersOwnAreNotTakenForTheSourcesGroups() async throws {
        let store = makeStore("clash-user-groups")
        await store.bootstrap()
        let result = try store.importSubscription(
            content: Data(clashSubscription.utf8),
            sourceName: "机场",
            sourceURL: "https://sub.example.com/clash?token=abc"
        )
        let sourceID = result.source.id
        let lineIDs = result.lines.map(\.id)
        let generatedSelector = try XCTUnwrap(result.groups.first { $0.name == "节点选择" })

        try store.createGroup(XDialLineGroup(id: "my-only-nodes", name: "我的香港", members: Array(lineIDs.prefix(2))))
        try store.createGroup(XDialLineGroup(id: "my-mixed", name: "我的混合", members: [lineIDs[0], XDialConstants.lineDirect], selected: lineIDs[0]))
        try store.createGroup(XDialLineGroup(id: "my-nested", name: "我的嵌套", members: [generatedSelector.id]))
        for id in ["my-only-nodes", "my-mixed", "my-nested"] {
            let group = try XCTUnwrap(store.library.groups.first { $0.id == id })
            XCTAssertFalse(store.library.isGroupOwned(group, bySourceID: sourceID), id)
        }

        let impact = store.sourceDeletionImpact(sourceID: sourceID)
        XCTAssertTrue(impact.isBlocked)
        XCTAssertTrue(impact.requiresForce)
        XCTAssertEqual(Set(impact.emptiedGroups.map(\.id)), ["my-only-nodes", "my-nested"])
        XCTAssertEqual(
            Set(impact.blockingReferences),
            ["线路组「我的香港」（删除后将没有可用成员）", "线路组「我的嵌套」（删除后将没有可用成员）"]
        )
        XCTAssertEqual(impact.prunedGroups.map(\.id), ["my-mixed"])
        XCTAssertEqual(impact.prunedGroups.first?.newSelected, XDialConstants.lineDirect)
        // The generated groups are not reported as "the user's groups left empty".
        XCTAssertFalse(impact.emptiedGroups.contains { $0.id.hasPrefix(XDialLibrary.ownedGroupIDPrefix(forSourceID: sourceID)) })

        XCTAssertThrowsError(try store.deleteSource(id: sourceID))
        XCTAssertEqual(store.library.sources.map(\.id), [sourceID], "被拒绝的删除不能改动配置库")

        try store.deleteSource(id: sourceID, forceCascade: true)
        XCTAssertEqual(store.library.sources, [])
        XCTAssertEqual(store.library.lines, [])
        XCTAssertEqual(store.library.groups.map(\.id), ["my-mixed"])
        XCTAssertEqual(store.library.groups.first?.members, [XDialConstants.lineDirect])
        XCTAssertEqual(store.library.groups.first?.selected, XDialConstants.lineDirect)
        XCTAssertNoThrow(try LibboxCoreBridge().validateLibrary(store.library))
    }

    /// A lines-only import still has its followed default group, and that one is owned as before.
    @MainActor
    func testFollowedDefaultGroupOfALinesOnlyImportIsOwned() async throws {
        let store = makeStore("lines-only")
        await store.bootstrap()
        let result = try store.importSubscription(
            content: Data(clashSubscription.utf8),
            sourceName: "机场",
            sourceURL: "https://sub.example.com/clash?token=abc",
            linesOnly: true,
            activateAfterImport: true
        )
        let sourceID = result.source.id
        XCTAssertFalse(result.groups.isEmpty)
        XCTAssertTrue(result.groups.allSatisfy { $0.followSourceID == sourceID })
        XCTAssertNil(result.scenario)
        // First import without a scenario of its own: the default scenario exits through the group.
        XCTAssertEqual(store.library.activeScenario()?.finalLineID, result.groups.first?.id)

        // The default scenario now points at the source's group: that is the user's configuration.
        let impact = store.sourceDeletionImpact(sourceID: sourceID)
        XCTAssertTrue(impact.requiresForce)
        XCTAssertEqual(impact.emptiedGroups, [])
        try store.deleteSource(id: sourceID, forceCascade: true)
        XCTAssertEqual(store.library.groups, [])
        XCTAssertEqual(store.library.activeScenario()?.finalLineID, XDialConstants.lineDirect)
    }

    // MARK: Item 3

    /// The ID derivations are mirrors of Go code. Ask the real parser what it generates for source
    /// IDs with upper case, dots, underscores, colons and more than 32 / 48 characters.
    func testOwnedGroupAndScenarioIDsMatchWhatTheGoImporterGenerates() throws {
        let bridge = LibboxCoreBridge()
        let sourceIDs = [
            "sub-1a2b3c4d",
            "MyAirport",
            "my.sub_v2:main",
            "Work.VPN-2026",
            "a",
            "exactly-thirty-two-characters-ab",
            "exactly-thirty-three-characters-a",
            "a-very-long-source-identifier-that-goes-well-beyond-forty-eight-characters",
            "UPPER_lower.MiXeD:with-many__separators..and--a-long-tail-0123456789"
        ]
        for sourceID in sourceIDs {
            let parsed = try bridge.parseSubscription(
                content: Data(clashSubscription.utf8),
                sourceID: sourceID,
                sourceName: "机场",
                sourceURL: "",
                linesOnly: false
            )
            XCTAssertEqual(parsed.source.id, sourceID, "来源 ID 被改写了")
            let scenario = try XCTUnwrap(parsed.scenario, sourceID)
            XCTAssertEqual(XDialLibrary.ownedScenarioID(forSourceID: sourceID), scenario.id, sourceID)

            let prefix = XDialLibrary.ownedGroupIDPrefix(forSourceID: sourceID)
            XCTAssertEqual(parsed.groups.count, 3, sourceID)
            for group in parsed.groups {
                XCTAssertTrue(group.id.hasPrefix(prefix), "\(sourceID): \(group.id) 不以 \(prefix) 开头")
            }

            // In a library, the same answers come out of the instance helpers.
            var library = XDialLibrary.defaultLibrary()
            library.sources = [parsed.source]
            library.lines = parsed.lines
            library.groups = parsed.groups + [XDialLineGroup(id: "grp-mine", name: "我的", members: [parsed.lines[0].id])]
            library.ruleSets = parsed.ruleSets
            library.scenarios.append(scenario)
            XCTAssertEqual(library.groupsOwned(bySourceID: sourceID).map(\.id), parsed.groups.map(\.id), sourceID)
            XCTAssertEqual(library.ownedScenario(forSourceID: sourceID)?.id, scenario.id, sourceID)
            let impact = library.sourceDeletionImpact(sourceID: sourceID)
            XCTAssertEqual(impact.removedScenarios.map(\.id), [scenario.id], sourceID)
            XCTAssertEqual(impact.emptiedGroups.map(\.id), ["grp-mine"], sourceID)
        }
    }

    func testSubscriptionSlugMirrorsSanitizeSlug() {
        XCTAssertEqual(XDialLibrary.subscriptionSlug("My.Sub_v2:Main"), "my-sub-v2-main")
        XCTAssertEqual(XDialLibrary.subscriptionSlug("--Hello  World!!"), "hello-world")
        XCTAssertEqual(XDialLibrary.subscriptionSlug("机场 Premium"), "premium")
        XCTAssertEqual(XDialLibrary.subscriptionSlug("机场"), "")
        XCTAssertEqual(XDialLibrary.subscriptionSlug("abcdefghij-klmnopqrst", maxLength: 11), "abcdefghij")
        XCTAssertEqual(XDialLibrary.subscriptionSlug("abcdefghij-klmnopqrst", maxLength: 12), "abcdefghij-k")
        // Go lowercases scalar by scalar: U+0130 becomes a plain "i", the Kelvin sign a "k".
        XCTAssertEqual(XDialLibrary.subscriptionSlug("\u{0130}stanbul \u{212A}1"), "istanbul-k1")

        XCTAssertEqual(XDialLibrary.ownedGroupIDPrefix(forSourceID: "sub-1a2b3c4d"), "sub-1a2b3c4d-grp-")
        XCTAssertEqual(XDialLibrary.ownedGroupIDPrefix(forSourceID: "机场"), "sub-grp-")
        XCTAssertEqual(XDialLibrary.ownedGroupIDPrefix(forSourceID: "a-very-long-source-identifier"), "a-very-long-source-i-grp-")
        XCTAssertEqual(XDialLibrary.ownedScenarioID(forSourceID: "My.Sub_v2:Main"), "my-sub-v2-main-scenario")
        XCTAssertEqual(XDialLibrary.ownedScenarioID(forSourceID: "机场"), "sub-scenario")
    }

    /// Two sources whose IDs agree in their first 20 slug characters share the group prefix (a limit
    /// of the ID scheme). The decision is Go's `sourceGroupIDs`, rule for rule: a prefixed static
    /// group holding a line of the source is the source's; one holding only lines of others is not;
    /// one holding no line at all (only groups / direct) counts for every source sharing the prefix.
    /// Deleting one source must not take the other's groups, and a scenario under the legacy ID two
    /// sources could claim is attributed to neither.
    func testSourcesSharingAPrefixKeepTheirOwnGroups() {
        let sourceA = "my-long-subscription-name-aaaaaa"
        let sourceB = "my-long-subscription-name-bbbbbb"
        let prefix = XDialLibrary.ownedGroupIDPrefix(forSourceID: sourceA)
        XCTAssertEqual(prefix, XDialLibrary.ownedGroupIDPrefix(forSourceID: sourceB))

        var library = XDialLibrary.defaultLibrary()
        library.sources = [
            XDialSource(id: sourceA, name: "A", kind: XDialConstants.sourceSubscription),
            XDialSource(id: sourceB, name: "B", kind: XDialConstants.sourceSubscription)
        ]
        func line(_ id: String, _ sourceID: String?) -> XDialLine {
            XDialLine(id: id, name: id, sourceID: sourceID, type: XDialConstants.lineTypeSOCKS, server: "\(id).example", serverPort: 1080)
        }
        library.lines = [line("a1", sourceA), line("b1", sourceB), line("mine", nil)]
        library.groups = [
            XDialLineGroup(id: "\(prefix)auto-111111", name: "A 自动", members: ["a1"]),
            XDialLineGroup(id: "\(prefix)select-222222", name: "A 选择", members: ["\(prefix)auto-111111", XDialConstants.lineDirect]),
            XDialLineGroup(id: "\(prefix)auto-333333", name: "B 自动", members: ["b1", XDialConstants.lineDirect]),
            // Prefixed, but only a manual line in it: nobody's import.
            XDialLineGroup(id: "\(prefix)manual-444444", name: "手动", members: ["mine"]),
            // Prefixed, the source's line plus a foreign one: still the source's (it has its own line).
            XDialLineGroup(id: "\(prefix)mixed-555555", name: "A 混合", members: ["a1", "mine"])
        ]
        XCTAssertEqual(library.groupsOwned(bySourceID: sourceA).map(\.name), ["A 自动", "A 选择", "A 混合"])
        XCTAssertEqual(library.groupsOwned(bySourceID: sourceB).map(\.name), ["A 选择", "B 自动"])
        // A group the user built is never owned, whatever it holds.
        let userGroup = XDialLineGroup(id: "my-group", name: "我的", members: ["a1"])
        XCTAssertFalse(library.isGroupOwned(userGroup, bySourceID: sourceA))
        // A group following another source is that source's only.
        let following = XDialLineGroup(id: "\(prefix)follow-666666", name: "跟随 B", members: ["a1"], followSourceID: sourceB)
        XCTAssertFalse(library.isGroupOwned(following, bySourceID: sourceA))

        let afterDeletingA = library.applying(library.sourceDeletionPlan(sourceID: sourceA))
        XCTAssertEqual(afterDeletingA.groups.map(\.name), ["B 自动", "手动"])
        XCTAssertEqual(afterDeletingA.lines.map(\.id), ["b1", "mine"])
        XCTAssertEqual(afterDeletingA.groupsOwned(bySourceID: sourceB).map(\.name), ["B 自动"])

        // Legacy scenario IDs: only the first 32 slug characters, here identical for both sources.
        let longA = "a-source-id-well-beyond-thirty-two-characters-A"
        let longB = "a-source-id-well-beyond-thirty-two-characters-B"
        let legacyID = "a-source-id-well-beyond-thirty-t-scenario"
        XCTAssertNotEqual(XDialLibrary.ownedScenarioID(forSourceID: longA), XDialLibrary.ownedScenarioID(forSourceID: longB))
        var legacyLibrary = XDialLibrary.defaultLibrary()
        legacyLibrary.sources = [XDialSource(id: longA, name: "A")]
        legacyLibrary.scenarios.append(XDialScenario(id: legacyID, name: "旧场景"))
        XCTAssertEqual(legacyLibrary.ownedScenario(forSourceID: longA)?.id, legacyID)
        legacyLibrary.sources.append(XDialSource(id: longB, name: "B"))
        XCTAssertNil(legacyLibrary.ownedScenario(forSourceID: longA))
        XCTAssertNil(legacyLibrary.ownedScenario(forSourceID: longB))
        // The current form is never ambiguous.
        legacyLibrary.scenarios.append(XDialScenario(id: XDialLibrary.ownedScenarioID(forSourceID: longB), name: "B 场景"))
        XCTAssertEqual(legacyLibrary.ownedScenario(forSourceID: longB)?.name, "B 场景")
    }

    // MARK: Round 3, item 13 — the group ID's hash decides

    /// Group names of every shape: no slug characters at all, mixed, longer than 32 slug characters,
    /// the two scalars Go lowercases to ASCII, emoji.
    private let clashWithManyGroupNames = """
    proxies:
      - {name: "香港 01", type: trojan, server: hk1.example.com, port: 443, password: "pw-1"}
      - {name: "日本 01", type: ss, server: jp1.example.com, port: 8388, cipher: aes-256-gcm, password: "pw-3"}
    proxy-groups:
      - {name: "节点选择", type: select, proxies: ["香港 01", "日本 01", DIRECT]}
      - {name: "Auto Select ✈️", type: url-test, proxies: ["香港 01", "日本 01"], url: "https://www.gstatic.com/generate_204", interval: 300}
      - {name: "A Very Long Group Name That Goes Well Beyond Thirty-Two Characters", type: select, proxies: ["香港 01"]}
      - {name: "\u{0130}stanbul \u{212A}elvin", type: select, proxies: ["日本 01"]}
      - {name: "--Edge--Case--", type: select, proxies: [DIRECT]}
    rules:
      - MATCH,节点选择
    """

    /// The Swift derivation of a group's ID must give, byte for byte, what the Go parser generates:
    /// otherwise the hash proves nothing and every generated group falls back to the member rule.
    func testGeneratedGroupIDsAreReproducedByteForByte() throws {
        let bridge = LibboxCoreBridge()
        let sourceIDs = [
            "sub-1a2b3c4d",
            "MyAirport",
            "my.sub_v2:main",
            "a",
            "a-very-long-source-identifier-that-goes-well-beyond-forty-eight-characters",
            "UPPER_lower.MiXeD:with-many__separators..and--a-long-tail-0123456789"
        ]
        for sourceID in sourceIDs {
            let full = try bridge.parseSubscription(
                content: Data(clashWithManyGroupNames.utf8),
                sourceID: sourceID,
                sourceName: "机场",
                sourceURL: "",
                linesOnly: false
            )
            XCTAssertEqual(full.groups.count, 5, sourceID)
            for group in full.groups {
                XCTAssertEqual(XDialLibrary.generatedGroupIDBase(sourceID: sourceID, name: group.name), group.id, "\(sourceID)「\(group.name)」")
                XCTAssertTrue(XDialLibrary.isGeneratedGroup(group, ofSourceID: sourceID), "\(sourceID)「\(group.name)」")
            }

            // Lines only: the default selector is named like the source and hashed on that name plus
            // " 节点选择"; the auto-test group on its own name.
            let linesOnly = try bridge.parseSubscription(
                content: Data(clashWithManyGroupNames.utf8),
                sourceID: sourceID,
                sourceName: "机场 Premium",
                sourceURL: "",
                linesOnly: true
            )
            XCTAssertFalse(linesOnly.groups.isEmpty, sourceID)
            for group in linesOnly.groups {
                XCTAssertTrue(XDialLibrary.isGeneratedGroup(group, ofSourceID: sourceID), "\(sourceID)「\(group.name)」\(group.id)")
            }
            let selector = try XCTUnwrap(linesOnly.groups.first { $0.name == "机场 Premium" }, "\(linesOnly.groups.map(\.name))")
            XCTAssertEqual(XDialLibrary.generatedGroupIDBase(sourceID: sourceID, name: "机场 Premium 节点选择"), selector.id)
        }

        // The collision suffix, and nothing else, may follow the base.
        let base = XDialLibrary.generatedGroupIDBase(sourceID: "sub-1", name: "节点选择")
        XCTAssertTrue(XDialLibrary.isGeneratedID(base, from: base))
        XCTAssertTrue(XDialLibrary.isGeneratedID(base + "-2", from: base))
        XCTAssertTrue(XDialLibrary.isGeneratedID(base + "-12", from: base))
        XCTAssertFalse(XDialLibrary.isGeneratedID(base + "-", from: base))
        XCTAssertFalse(XDialLibrary.isGeneratedID(base + "-2a", from: base))
        XCTAssertFalse(XDialLibrary.isGeneratedID(base + "x", from: base))
        // The hash covers the full source ID, beyond the 20 characters of the prefix.
        XCTAssertNotEqual(
            XDialLibrary.generatedGroupIDBase(sourceID: "my-long-subscription-name-aaaaaa", name: "节点选择"),
            XDialLibrary.generatedGroupIDBase(sourceID: "my-long-subscription-name-bbbbbb", name: "节点选择")
        )
    }

    /// Two sources whose IDs share the first 20 slug characters, both imported for real with the same
    /// groups. Go's `sourceGroupIDs`: a group whose ID verifies against one source is that source's,
    /// whatever it holds (②, ③); only a group no source verifies (renamed) falls back to its members (④).
    func testTheHashTellsSourcesSharingAPrefixApart() throws {
        let bridge = LibboxCoreBridge()
        let sourceA = "my-long-subscription-name-aaaaaa"
        let sourceB = "my-long-subscription-name-bbbbbb"
        XCTAssertEqual(XDialLibrary.ownedGroupIDPrefix(forSourceID: sourceA), XDialLibrary.ownedGroupIDPrefix(forSourceID: sourceB))
        let parsedA = try bridge.parseSubscription(content: Data(clashSubscription.utf8), sourceID: sourceA, sourceName: "A", sourceURL: "", linesOnly: false)
        let parsedB = try bridge.parseSubscription(content: Data(clashSubscription.utf8), sourceID: sourceB, sourceName: "B", sourceURL: "", linesOnly: false)
        XCTAssertTrue(Set(parsedA.groups.map(\.id)).isDisjoint(with: parsedB.groups.map(\.id)))

        var library = XDialLibrary.defaultLibrary()
        library.sources = [parsedA.source, parsedB.source]
        library.lines = parsedA.lines + parsedB.lines + [
            XDialLine(id: "mine", name: "我的", type: XDialConstants.lineTypeSOCKS, server: "mine.example", serverPort: 1080)
        ]
        library.groups = parsedA.groups + parsedB.groups
        func group(_ parsed: SubscriptionImportResult, _ name: String) -> XDialLineGroup {
            parsed.groups.first { $0.name == name }!
        }

        // "国内" holds only DIRECT and a group, no line: it used to count for both sources.
        XCTAssertEqual(library.groupsOwned(bySourceID: sourceA).map(\.id), parsedA.groups.map(\.id))
        XCTAssertEqual(library.groupsOwned(bySourceID: sourceB).map(\.id), parsedB.groups.map(\.id))
        XCTAssertEqual(library.generatedGroupOwner(group(parsedB, "国内")), sourceB)
        XCTAssertFalse(library.isGroupOwned(group(parsedB, "国内"), bySourceID: sourceA))

        // ②: B's group now holding only A's nodes is still B's, not A's.
        let bAuto = group(parsedB, "自动选择")
        let aLineIDs = parsedA.lines.map(\.id)
        library.groups[library.groups.firstIndex { $0.id == bAuto.id }!].members = aLineIDs
        // ③: A's group now holding only a line of the user's own is still A's.
        let aSelect = group(parsedA, "节点选择")
        library.groups[library.groups.firstIndex { $0.id == aSelect.id }!].members = ["mine"]
        XCTAssertEqual(library.groupsOwned(bySourceID: sourceA).map(\.id), parsedA.groups.map(\.id))
        XCTAssertEqual(library.groupsOwned(bySourceID: sourceB).map(\.id), parsedB.groups.map(\.id))

        // ④: renamed, the hash no longer verifies; the members decide as before.
        let aAuto = group(parsedA, "自动选择")
        let aAutoIndex = library.groups.firstIndex { $0.id == aAuto.id }!
        library.groups[aAutoIndex].name = "我的自动"
        XCTAssertNil(library.generatedGroupOwner(library.groups[aAutoIndex]))
        XCTAssertTrue(library.isGroupOwned(library.groups[aAutoIndex], bySourceID: sourceA), "含本来源线路")
        XCTAssertFalse(library.isGroupOwned(library.groups[aAutoIndex], bySourceID: sourceB), "只含外来线路")
        library.groups[aAutoIndex].members = parsedB.lines.map(\.id)
        XCTAssertFalse(library.isGroupOwned(library.groups[aAutoIndex], bySourceID: sourceA))
        XCTAssertTrue(library.isGroupOwned(library.groups[aAutoIndex], bySourceID: sourceB))
        library.groups[aAutoIndex].members = [XDialConstants.lineDirect]
        XCTAssertTrue(library.isGroupOwned(library.groups[aAutoIndex], bySourceID: sourceA), "不含任何外来线路")
        XCTAssertTrue(library.isGroupOwned(library.groups[aAutoIndex], bySourceID: sourceB))

        // Deleting A leaves every group B generated, the line-less "国内" included.
        library.groups[aAutoIndex].name = aAuto.name
        library.groups[aAutoIndex].members = aAuto.members
        library.groups[library.groups.firstIndex { $0.id == bAuto.id }!].members = bAuto.members
        let afterDeletingA = library.applying(library.sourceDeletionPlan(sourceID: sourceA))
        XCTAssertEqual(Set(afterDeletingA.groups.map(\.id)), Set(parsedB.groups.map(\.id)))
        XCTAssertEqual(afterDeletingA.groupsOwned(bySourceID: sourceB).map(\.id), parsedB.groups.map(\.id))
    }
}
