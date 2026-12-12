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

    // MARK: M3 — what the import does, in one short note

    func testImportCollisionNote() throws {
        let lib = library()
        let config = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "config", url: nil, in: lib))
        XCTAssertTrue(config.updatesSource)
        XCTAssertEqual(config.note, "会覆盖已有的「config」及你对其线路的修改；换个名称可另建")

        let unnamed = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "", url: nil, in: lib))
        XCTAssertEqual(unnamed.note, "会覆盖已有的「订阅导入」及你对其线路的修改；填写名称可另建")

        // The same link: no name makes another source, so no advice; another name renames it.
        let again = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "W1", url: "https://sub.example/a", in: lib))
        XCTAssertTrue(again.updatesSource)
        XCTAssertEqual(again.note, "会更新已有的「W1」，你对其中线路的修改会还原")
        XCTAssertEqual(XDialImportCopy.existingSource(forImportNamed: "W9", url: "https://sub.example/a", in: lib)?.note,
                       "会更新已有的「W1」，你对其中线路的修改会还原，并改名为「W9」")
    }

    // MARK: T5 — a new source with a name already in use

    func testANewSourceWithANameInUseIsReported() throws {
        let lib = library()
        // Text named like the subscription "W1": a second "W1" (the import itself is unchanged).
        let text = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: " W1 ", url: nil, in: lib))
        XCTAssertFalse(text.updatesSource)
        XCTAssertFalse(text.sameSubscriptionURL)
        XCTAssertEqual(text.source.id, "sub-ff228885")
        XCTAssertEqual(text.note, "已有同名来源「W1」，建议换个名称")

        // Another link under a name in use, text or a file under a subscription's name: the same.
        XCTAssertEqual(XDialImportCopy.existingSource(forImportNamed: "config", url: "https://sub.example/new", in: lib)?.note,
                       "已有同名来源「config」，建议换个名称")
        // A new link without a name gets the core's "订阅导入", which a source has already.
        let nameless = try XCTUnwrap(XDialImportCopy.existingSource(forImportNamed: "", url: "https://sub.example/new", in: lib))
        XCTAssertFalse(nameless.updatesSource)
        XCTAssertEqual(nameless.source.id, "sub-import")
        XCTAssertEqual(nameless.note, "已有同名来源「订阅导入」，建议填写名称")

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
        XCTAssertEqual(Refresh.deletionNote(for: line("config-2-884590"), in: lib), "再次导入「config 2」时会加回来")
        XCTAssertEqual(Refresh.deletionNote(for: line("sub-import"), in: lib), "再次导入「订阅导入」时会加回来")
        var edited = line("config-2-884590")
        edited.serverPort = 8443
        XCTAssertEqual(Refresh.revertNotice(original: line("config-2-884590"), originalSecrets: [:], edited: edited, editedSecrets: [:], in: lib),
                       "再次导入「config 2」时会还原你改的端口")
        XCTAssertEqual(Remedy.reimportSource(sourceID: "config-2-884590", sourceName: "config 2", nameLeftEmpty: false).message,
                       "可以重新导入「config 2」的原内容，你对其中线路的修改会还原")
        XCTAssertEqual(Remedy.reimportSource(sourceID: "config-2-884590", sourceName: "VPS", nameLeftEmpty: false).credentialMessage,
                       "重新导入「VPS」的原内容可取回密码，你对其中线路的修改会还原")
        XCTAssertEqual(Remedy.reimportSource(sourceID: "sub-import", sourceName: "订阅导入", nameLeftEmpty: true).action,
                       "名称留空重新导入原内容")
        XCTAssertEqual(XDialImportCopy.linesOnlyNote(sourceName: " 机场 ", in: lib), "会生成线路组「机场」，默认场景改用它")
        XCTAssertEqual(XDialImportCopy.linesOnlyNote(sourceName: " ", in: lib), "会生成线路组「来源名」，默认场景改用它")
        var touched = lib
        touched.scenarios[0].name = "我的场景"
        XCTAssertEqual(XDialImportCopy.linesOnlyNote(sourceName: "机场", in: touched), "会生成线路组「机场」")

        // Every text the shared layer makes for a source without a link, with the names taken out.
        var texts: [String] = []
        for sourceID in ["config", "config-b79606", "config-2-884590", "sub-import"] {
            let l = line(sourceID)
            var changed = l
            changed.server = "b.example.com"
            texts += [Refresh.deletionNote(for: l, in: lib),
                      Refresh.revertNotice(original: l, originalSecrets: [:], edited: changed, editedSecrets: [:], in: lib)].compactMap { $0 }
            for device in [XDialEditorInputs.Device.mac, .iPhone, .tv] {
                texts.append(XDialEditorInputs.remedy(for: l, in: lib, on: device).message)
            }
        }
        for name in ["config", "", "W1", "config 2"] {
            texts += [XDialImportCopy.existingSource(forImportNamed: name, url: nil, in: lib)?.note].compactMap { $0 }
        }
        texts.append(XDialImportCopy.linesOnlyNote(sourceName: "config", in: lib))
        XCTAssertGreaterThan(texts.count, 16)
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
