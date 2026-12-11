import Foundation
import XCTest

/// Tenth round: the source ID of a name exactly as the core derives it, one subscription warning
/// report per source, the words after a refresh removed the line (a renamed node looks the same),
/// and telling before an import that it updates a source already there.
final class XDialSharedRound10Tests: XCTestCase {
    private typealias Refresh = XDialLineRefresh
    private typealias Board = SubscriptionWarningBoard

    // MARK: Item 1 — the core's source ID, scalar by scalar

    func testSourceIDsMatchTheCoreOnSpacesAndLowerCase() {
        // Checked against the core (`normalizeSourceID` and a real `ImportAndApplyWithNotes`), and over
        // every Unicode scalar inside a name and at both ends (no difference).
        let expected: [(String, String)] = [
            ("İstanbul", "istanbul-24ec8f"),       // U+0130: Go lowers it to "i" alone
            ("İ", "i-a65018"),
            ("\u{212A}x", "kx-9e4df2"),            // Kelvin sign → "k"
            ("\u{200B}机场", "sub-2ab993"),          // U+200B is not space for Go: kept, hashed
            ("\u{FEFF}abc", "abc-1c28dc"),          // nor is a BOM
            ("\u{3000}\u{2007}我的节点\u{0085}", "sub-d955bc"), // these are: same as "我的节点"
            ("config", "config-b79606"),
            ("导入订阅", "sub-a29a27"),
            ("导入订阅 2", "2-a039f9")
        ]
        for (name, id) in expected {
            XCTAssertEqual(Refresh.importedSourceID(forName: name), id, name.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " "))
        }
        XCTAssertEqual(Refresh.importedSourceID(forURL: "https://sub.example/a"), "sub-ff228885")
        XCTAssertEqual(Refresh.importedSourceID(forURL: " https://sub.example/b "), "sub-5eb0c664")
        XCTAssertNil(Refresh.importedSourceID(forURL: " \u{3000} "))
        XCTAssertEqual(Refresh.goTrimmed("\u{200B} a \u{200B}"), "\u{200B} a \u{200B}")
        XCTAssertEqual(Refresh.goTrimmed(" \u{301}a "), "\u{301}a", "去掉空格、保留其后的组合符号")

        // A source imported under such a name is one a same-name import lands in again.
        var library = XDialLibrary.defaultLibrary()
        library.sources = [XDialSource(id: "istanbul-24ec8f", name: "İstanbul", kind: XDialConstants.sourceImported)]
        let line = XDialLine(id: "a", name: "A", sourceID: "istanbul-24ec8f", type: XDialConstants.lineTypeTrojan)
        XCTAssertEqual(Refresh.overwriter(of: line, in: library),
                       .reimport(sourceID: "istanbul-24ec8f", sourceName: "İstanbul", nameLeftEmpty: false))
    }

    // MARK: Item 2 — one warning report per source

    func testAnAutomaticUpdateNeverPushesOutAnotherSourcesWarnings() {
        var board = Board()
        board.record(["场景「家」的兜底出口已回退为直连"], sourceID: "a", sourceName: "A", operation: .autoUpdated, importWarningsBefore: [])
        board.record(["节点「x」已跳过"], sourceID: "b", sourceName: "B", operation: .autoUpdated, importWarningsBefore: [])
        XCTAssertEqual(board.reports.map(\.sourceID), ["b", "a"])
        XCTAssertEqual(board.reports.map(\.warnings), [["节点「x」已跳过"], ["场景「家」的兜底出口已回退为直连"]])

        // B updates again, with nothing: its earlier warning was one every run repeats while it holds
        // (an import warning), so it is gone; A's once-only warning is untouched.
        board.record([], sourceID: "b", sourceName: "B", operation: .autoUpdated, importWarningsBefore: ["节点「x」已跳过"])
        XCTAssertEqual(board.reports.map(\.sourceID), ["a"])
        // A updates again: its once-only warning stays, ahead of the new ones; repeated ones are not doubled.
        board.record(["节点「y」已跳过"], sourceID: "a", sourceName: "A", operation: .autoUpdated, importWarningsBefore: [])
        XCTAssertEqual(board.reports.first?.warnings, ["场景「家」的兜底出口已回退为直连", "节点「y」已跳过"])
        board.record(["节点「y」已跳过"], sourceID: "a", sourceName: "A 新名", operation: .autoUpdated, importWarningsBefore: ["节点「y」已跳过"])
        XCTAssertEqual(board.reports.first?.warnings, ["场景「家」的兜底出口已回退为直连", "节点「y」已跳过"])
        XCTAssertEqual(board.reports.first?.sourceName, "A 新名")
        // Nothing new, nothing that held: the once-only warning still waits to be seen, where it was.
        board.record(["节点「z」已跳过"], sourceID: "c", sourceName: "C", operation: .autoUpdated, importWarningsBefore: [])
        board.record([], sourceID: "a", sourceName: "A", operation: .autoUpdated, importWarningsBefore: ["节点「y」已跳过"])
        XCTAssertEqual(board.reports.map(\.sourceID), ["c", "a"])
        XCTAssertEqual(board.reports.last?.warnings, ["场景「家」的兜底出口已回退为直连"])
    }

    func testRunsByHandOnlyTouchTheirOwnSource() {
        var board = Board()
        board.record(["A 一次性"], sourceID: "a", sourceName: "A", operation: .autoUpdated, importWarningsBefore: [])
        board.record(["B 旧"], sourceID: "b", sourceName: "B", operation: .imported, importWarningsBefore: [])
        // A manual refresh / import of B without warnings clears B's report only.
        board.record([], sourceID: "b", sourceName: "B", operation: .refreshed, importWarningsBefore: [])
        XCTAssertEqual(board.reports.map(\.sourceID), ["a"])
        board.record([], sourceID: "new", sourceName: "新来源", operation: .imported, importWarningsBefore: [])
        XCTAssertEqual(board.reports.map(\.sourceID), ["a"])
        // By hand, the source's report becomes that run's (the user is looking at it), in front.
        board.record(["B 新"], sourceID: "b", sourceName: "B", operation: .refreshed, importWarningsBefore: [])
        board.record(["A 手动"], sourceID: "a", sourceName: "A", operation: .refreshed, importWarningsBefore: [])
        XCTAssertEqual(board.reports.map(\.warnings), [["A 手动"], ["B 新"]])
        XCTAssertEqual(board.reports.first?.operation, .refreshed)
    }

    func testDismissingAReport() {
        var board = Board()
        board.record(["A1"], sourceID: "a", sourceName: "A", operation: .autoUpdated, importWarningsBefore: [])
        board.record(["B1"], sourceID: "b", sourceName: "B", operation: .autoUpdated, importWarningsBefore: [])
        let shown = board.reports[0]
        // An automatic update of B came in while its list was open: only what was seen goes.
        board.record(["B2"], sourceID: "b", sourceName: "B", operation: .autoUpdated, importWarningsBefore: [])
        XCTAssertEqual(board.reports[0].warnings, ["B1", "B2"])
        board.dismiss(shown)
        XCTAssertEqual(board.reports.map(\.warnings), [["B2"], ["A1"]])
        // The banner's "关闭": the newest one; then the next source's shows.
        board.dismissNewest()
        XCTAssertEqual(board.reports.map(\.sourceID), ["a"])
        board.record(["B3"], sourceID: "b", sourceName: "B", operation: .autoUpdated, importWarningsBefore: [])
        board.dismiss(sourceID: "a")
        XCTAssertEqual(board.reports.map(\.sourceID), ["b"])
        board.dismissAll()
        XCTAssertTrue(board.reports.isEmpty)
        board.dismissNewest()
        board.dismiss(shown)
        XCTAssertTrue(board.reports.isEmpty)
    }

    // MARK: Item 3 — after a refresh removed the line

    func testTheLineGoneAfterARefreshMayHaveBeenRenamed() {
        let message = XDialEditorInputs.messageAfterRefresh(lineRemoved: true, sourceName: "机场")
        XCTAssertEqual(message,
                       "刷新后这条线路已不在配置库里：订阅「机场」里已经没有叫这个名字的节点。如果只是订阅给它改了名，它会以新名字出现在线路列表里；"
                       + "确实没有了的话，需要时请重新添加或导入。这里列出的问题本机改不了，另存为手动线路也改不了")
        XCTAssertFalse(message.contains("删除"))
        XCTAssertFalse(message.contains("已经没有这条线路"), "改名也会这样，不能说订阅里没有了")
    }

    // MARK: Item 4 — an import that updates a source already there

    private func library() -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.sources = [
            XDialSource(id: "sub-ff228885", name: "机场", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a"),
            XDialSource(id: "sub-d955bc", name: "我的节点", kind: XDialConstants.sourceImported),
            // Imported from "config.yaml" on the Mac, renamed since.
            XDialSource(id: "config-b79606", name: "公司", kind: XDialConstants.sourceImported),
            XDialSource(id: "sub-import", name: "订阅导入", kind: XDialConstants.sourceImported),
            // Imported with "https://sub.example/b", link changed afterwards.
            XDialSource(id: "sub-5eb0c664", name: "旧链接", kind: XDialConstants.sourceSubscription, url: "https://sub.example/c")
        ]
        return library
    }

    func testWhereAnImportLands() throws {
        let lib = library()
        let tail = "其中的线路换成新内容里的（新内容里没有的会被移除，线路名称和停用状态保留），本机对这些线路的其他修改也会恢复"

        // A Chinese name, imported before (spaces around it as the core trims them).
        let mine = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: " 我的节点\u{3000}", url: nil, in: lib))
        XCTAssertEqual(mine.source.id, "sub-d955bc")
        XCTAssertFalse(mine.sameSubscriptionURL)
        XCTAssertEqual(mine.note, "已有来源「我的节点」：这次导入会按新内容更新它——\(tail)。要另建一个来源，请换个名称")
        XCTAssertNil(XDialImportCopy.existingSource(forImportNamed: "我的节点 2", url: nil, in: lib))

        // The ID of the name is a source's that was renamed since: it lands there all the same.
        let config = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "config", url: nil, in: lib))
        XCTAssertEqual(config.source.id, "config-b79606")
        XCTAssertEqual(config.note, "已有来源「公司」：这次导入会按新内容更新它——\(tail)，来源名称会改成「config」。要另建一个来源，请换个名称")

        // The name left empty: the source "订阅导入" (renamed or not, it is named that again).
        let unnamed = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "  ", url: nil, in: lib))
        XCTAssertEqual(unnamed.source.id, "sub-import")
        XCTAssertEqual(unnamed.note, "已有来源「订阅导入」：这次导入会按新内容更新它——\(tail)。要另建一个来源，请填写来源名称")
        var renamed = lib
        renamed.sources[3].name = "我改的名"
        XCTAssertEqual(XDialImportCopy.existingSource(forImportNamed: "", url: "", in: renamed)?.note,
                       "已有来源「我改的名」：这次导入会按新内容更新它——\(tail)，来源名称会改成「订阅导入」。要另建一个来源，请填写来源名称")
        var withoutUnnamed = lib
        withoutUnnamed.sources.remove(at: 3)
        XCTAssertNil(XDialImportCopy.existingSource(forImportNamed: "", url: nil, in: withoutUnnamed))

        // The same subscription link again: whatever the name, that source; a typed name renames it.
        let again = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "", url: " https://sub.example/a ", in: lib))
        XCTAssertEqual(again.source.id, "sub-ff228885")
        XCTAssertTrue(again.sameSubscriptionURL)
        XCTAssertEqual(again.note,
                       "已有来源「机场」用的就是这个订阅地址：这次导入会按订阅当前内容更新它——其中的线路换成订阅里的（订阅里已经没有的会被移除，"
                       + "线路名称和停用状态保留），本机对这些线路的其他修改也会恢复。同一个订阅地址只对应一个来源")
        XCTAssertEqual(XDialImportCopy.existingSource(forImportNamed: "机场", url: "https://sub.example/a", in: lib)?.note, again.note)
        XCTAssertTrue(XDialImportCopy.existingSource(forImportNamed: "新名", url: "https://sub.example/a", in: lib)?.note
                        .contains("，来源名称会改成「新名」。同一个订阅地址只对应一个来源") == true)

        // Same name, another link (or no link): a new source, as the core does; since the in-VM
        // acceptance it is reported as a source of the same name (`XDialSharedAcceptanceTests`).
        XCTAssertEqual(XDialImportCopy.existingSource(forImportNamed: "机场", url: "https://sub.example/other", in: lib)?.updatesSource, false)
        XCTAssertEqual(XDialImportCopy.existingSource(forImportNamed: "机场", url: nil, in: lib)?.updatesSource, false)

        // A link no source has, whose ID is a source's whose link was changed: that source.
        let moved = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "", url: "https://sub.example/b", in: lib))
        XCTAssertEqual(moved.source.id, "sub-5eb0c664")
        XCTAssertFalse(moved.sameSubscriptionURL)
        XCTAssertFalse(moved.note.contains("换个名称"), "名称决定不了按地址算出的来源")
    }

    func testNamesForAutomaticImportsMakeNewSources() {
        var lib = library()
        // Free: the base itself.
        XCTAssertEqual(XDialImportCopy.unusedSourceName(base: "导入订阅", in: lib), "导入订阅")
        lib.sources.append(XDialSource(id: "sub-a29a27", name: "导入订阅", kind: XDialConstants.sourceImported))
        lib.sources.append(XDialSource(id: "x-1", name: "导入订阅 2", kind: XDialConstants.sourceImported))
        XCTAssertEqual(XDialImportCopy.unusedSourceName(base: "导入订阅", in: lib), "导入订阅 3")
        // "config" is free as a name ("公司" now), but its ID is taken: "config 2".
        XCTAssertEqual(XDialImportCopy.unusedSourceName(base: "config", in: lib), "config 2")
        XCTAssertNil(XDialImportCopy.existingSource(forImportNamed: "config 2", url: nil, in: lib))
        // A name some source has, under another ID (a link's): not that either.
        XCTAssertEqual(XDialImportCopy.unusedSourceName(base: " 机场 ", in: lib), "机场 2")
        // Blank: the core's name for a nameless import, numbered past the source that has it.
        XCTAssertEqual(XDialImportCopy.unusedSourceName(base: " ", in: lib), "订阅导入 2")
        for base in ["导入订阅", "config", "机场", "", "我的节点"] {
            let name = XDialImportCopy.unusedSourceName(base: base, in: lib)
            XCTAssertNil(XDialImportCopy.existingSource(forImportNamed: name, url: nil, in: lib), name)
            XCTAssertFalse(lib.sources.contains { $0.name == name }, name)
        }
    }
}
