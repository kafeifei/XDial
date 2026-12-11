import Foundation
import XCTest

/// Fixes from the in-VM acceptance of round ten (xdial-v3): the import collision text split for a
/// dialog that offers the other name itself (M3), no "订阅" / "刷新" for a source without a link and
/// a re-import named the way it can really be done (M13), the credential backup named in local time
/// (M8), and a new source that would share an existing source's name (T5).
final class XDialSharedAcceptanceTests: XCTestCase {
    private typealias Refresh = XDialLineRefresh
    private typealias Remedy = XDialEditorInputs.LineRemedy

    private func library() -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.sources = [
            XDialSource(id: "sub-ff228885", name: "W1", kind: XDialConstants.sourceSubscription, url: "https://sub.example/a"),
            XDialSource(id: "config-b79606", name: "config", kind: XDialConstants.sourceImported),
            // The Mac's "另建为「config 2」": imported from config.yaml under a name it did not get by itself.
            XDialSource(id: "config-2-884590", name: "config 2", kind: XDialConstants.sourceImported),
            XDialSource(id: "sub-import", name: "订阅导入", kind: XDialConstants.sourceImported)
        ]
        return library
    }

    private func line(_ sourceID: String) -> XDialLine {
        XDialLine(id: "l-\(sourceID)", name: "Warn1-Plain", sourceID: sourceID, type: XDialConstants.lineTypeTrojan,
                  server: "a.example.com", serverPort: 443, credentialRef: "cred:a")
    }

    // MARK: M3 — what the import does, apart from the advice to rename

    func testImportCollisionTextComesInTwoParts() throws {
        let lib = library()
        let tail = "其中的线路换成新内容里的（新内容里没有的会被移除，线路名称和停用状态保留），本机对这些线路的其他修改也会恢复"
        let config = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "config", url: nil, in: lib))
        XCTAssertTrue(config.updatesSource)
        XCTAssertEqual(config.consequence, "已有来源「config」：这次导入会按新内容更新它——\(tail)")
        XCTAssertEqual(config.renameAdvice, "要另建一个来源，请换个名称")
        // `note` stays what it was: both, for under the name field.
        XCTAssertEqual(config.note, "已有来源「config」：这次导入会按新内容更新它——\(tail)。要另建一个来源，请换个名称")

        let unnamed = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "", url: nil, in: lib))
        XCTAssertEqual(unnamed.renameAdvice, "要另建一个来源，请填写来源名称")
        XCTAssertEqual(unnamed.note, unnamed.consequence + "。要另建一个来源，请填写来源名称")

        // The same link: no name makes another source, so no advice; the note is the consequence.
        let again = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "W1", url: "https://sub.example/a", in: lib))
        XCTAssertTrue(again.updatesSource)
        XCTAssertNil(again.renameAdvice)
        XCTAssertEqual(again.note, again.consequence)
        XCTAssertTrue(again.consequence.hasSuffix("。同一个订阅地址只对应一个来源"))
    }

    // MARK: T5 — a new source with a name already in use

    func testANewSourceWithANameInUseIsReported() throws {
        let lib = library()
        // Text named like the subscription "W1": a second "W1" (the import itself is unchanged).
        let text = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: " W1 ", url: nil, in: lib))
        XCTAssertFalse(text.updatesSource)
        XCTAssertFalse(text.sameSubscriptionURL)
        XCTAssertEqual(text.source.id, "sub-ff228885")
        XCTAssertEqual(text.consequence, "已有来源「W1」：这次导入会另建一个同名来源，列表里分不清两者")
        XCTAssertEqual(text.renameAdvice, "建议换个名称")
        XCTAssertEqual(text.note, "已有来源「W1」：这次导入会另建一个同名来源，列表里分不清两者。建议换个名称")

        // Another link under a name in use, text or a file under a subscription's name: the same.
        XCTAssertEqual(XDialImportCopy.existingSource(forImportNamed: "config", url: "https://sub.example/new", in: lib)?.consequence,
                       "已有来源「config」：这次导入会另建一个同名来源，列表里分不清两者")
        // A new link without a name gets the core's "订阅导入", which a source has already.
        let nameless = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "", url: "https://sub.example/new", in: lib))
        XCTAssertFalse(nameless.updatesSource)
        XCTAssertEqual(nameless.source.id, "sub-import")
        XCTAssertEqual(nameless.renameAdvice, "建议填写来源名称")

        // A name no source has: nothing; what `unusedSourceName` gives is always such a name.
        XCTAssertNil(XDialImportCopy.existingSource(forImportNamed: "W2", url: nil, in: lib))
        XCTAssertNil(XDialImportCopy.existingSource(forImportNamed: "W2", url: "https://sub.example/new", in: lib))
        for base in ["W1", "config", "", "订阅导入"] {
            let name = XDialImportCopy.unusedSourceName(base: base, in: lib)
            XCTAssertNil(XDialImportCopy.existingSource(forImportNamed: name, url: nil, in: lib), name)
        }
    }

    // MARK: M13 — a source without a link is no subscription, and how to re-import it

    func testImportedSourcesAreNeverCalledSubscriptions() {
        let lib = library()
        XCTAssertEqual(Refresh.overwriteNote(for: line("config-2-884590"), in: lib),
                       "这条线路来自导入的来源「config 2」：以后导入时只要把来源名称填为「config 2」，除名称和启用状态外，其余设置都会恢复成导入内容里的样子")
        XCTAssertEqual(Refresh.overwriteNote(for: line("sub-import"), in: lib),
                       "这条线路来自导入的来源「订阅导入」：以后导入时只要把来源名称留空，除名称和启用状态外，其余设置都会恢复成导入内容里的样子")
        XCTAssertEqual(Refresh.detourNote(for: line("config-2-884590"), in: lib),
                       "这条线路来自导入的来源「config 2」：以后导入时只要把来源名称填为「config 2」，前置代理就会恢复成导入内容里的设置")
        XCTAssertEqual(Refresh.deletionNote(for: line("config-2-884590"), in: lib),
                       "这条线路来自导入的来源「config 2」：以后再次导入同一份内容并把来源名称填为「config 2」时，它会被重新加回来")
        XCTAssertEqual(Refresh.deletionNote(for: line("sub-import"), in: lib),
                       "这条线路来自导入的来源「订阅导入」：以后再次导入同一份内容并把来源名称留空时，它会被重新加回来")
        var edited = line("config-2-884590")
        edited.serverPort = 8443
        XCTAssertEqual(Refresh.revertNotice(original: line("config-2-884590"), originalSecrets: [:], edited: edited, editedSecrets: [:], in: lib),
                       "你改的「端口」会在下次导入并把来源名称填为「config 2」时恢复成导入内容里的样子")
        XCTAssertEqual(Remedy.reimportSource(sourceID: "config-2-884590", sourceName: "config 2", nameLeftEmpty: false).message,
                       "本机改不了，可以重新导入同一份内容并把来源名称填为「config 2」，按导入内容更新这条线路；除名称和启用状态外，本机对这个来源里各条线路的修改也会恢复")
        XCTAssertEqual(Remedy.reimportSource(sourceID: "sub-import", sourceName: "订阅导入", nameLeftEmpty: true).action,
                       "重新导入同一份内容并把来源名称留空，按导入内容更新这条线路")
        XCTAssertEqual(XDialImportCopy.linesOnlyNote(sourceName: " 机场 "),
                       "只导入线路，并生成线路组「机场」（手动选择）；有代理线路时另加「机场 自动选优」（自动测速）。不导入内容里自带的线路组、规则集和场景。"
                       + "如果配置库里只有没改过的默认场景，它会改名为「机场」并以这个线路组为出口。")

        // Every text the shared layer makes for a source without a link, with the names taken out.
        var texts: [String] = []
        for sourceID in ["config", "config-b79606", "config-2-884590", "sub-import"] {
            let l = line(sourceID)
            var changed = l
            changed.server = "b.example.com"
            texts += [Refresh.overwriteNote(for: l, in: lib), Refresh.detourNote(for: l, in: lib), Refresh.deletionNote(for: l, in: lib),
                      Refresh.revertNotice(original: l, originalSecrets: [:], edited: changed, editedSecrets: [:], in: lib)].compactMap { $0 }
            for device in [XDialEditorInputs.Device.mac, .iPhone, .tv] {
                texts.append(XDialEditorInputs.remedy(for: l, in: lib, on: device).message)
            }
        }
        for name in ["config", "", "W1", "config 2"] {
            texts += [XDialImportCopy.existingSource(forImportNamed: name, url: nil, in: lib)?.note].compactMap { $0 }
        }
        texts.append(XDialImportCopy.linesOnlyNote(sourceName: "config"))
        XCTAssertGreaterThan(texts.count, 20)
        for text in texts {
            let words = text.replacingOccurrences(of: "「订阅导入」", with: "「」")
            XCTAssertFalse(words.contains("订阅") || words.contains("刷新"), text)
            XCTAssertFalse(words.contains("同一个来源名称"), text)
        }
    }

    // MARK: M8 — the credential backup is named in local time

    func testCredentialBackupIsNamedInLocalTime() throws {
        // 2026-12-11 01:35:15 UTC.
        let date = Date(timeIntervalSince1970: 1_796_952_915)
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        XCTAssertEqual(AppStore.unreadableCredentialsBackupAccount("credentials-v3", at: date, timeZone: shanghai),
                       "credentials-v3.unreadable-20261211-093515")
        XCTAssertEqual(AppStore.unreadableCredentialsBackupAccount("credentials-v3", at: date, timeZone: try XCTUnwrap(TimeZone(identifier: "UTC"))),
                       "credentials-v3.unreadable-20261211-013515")
        // Without a time zone: this device's.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        XCTAssertEqual(AppStore.unreadableCredentialsBackupAccount("credentials-v3", at: date),
                       "credentials-v3.unreadable-" + formatter.string(from: date))
    }
}
