import CryptoKit
import Foundation
import XCTest

/// An error type with no words of its own: Foundation spells it "未能完成操作。（<模块>.BareSystemError错误0。）".
private enum BareSystemError: Error {
    case boom
}

/// No internal ID in front of users: the credential backup is not named by its keychain account,
/// new objects take an ID from their name instead of asking for one, the reserved-ID conflict
/// reads as a sentence, and error texts that already name objects (the core's cycle report) are
/// not rewritten a second time.
final class XDialSharedIDDisplayTests: XCTestCase {
    // MARK: Credential backup

    func testCredentialBackupNoteNamesNoKeychainItem() {
        XCTAssertEqual(AppStore.unreadableCredentialsBackupNote(keychainAccessHint: false), "原数据已另存一份备份")
        XCTAssertEqual(
            AppStore.unreadableCredentialsBackupNote(keychainAccessHint: true),
            "原数据已另存一份备份，可在「钥匙串访问」中搜索 xdial 找到"
        )
        #if os(macOS)
        XCTAssertTrue(AppStore.unreadableCredentialsBackupShowsKeychainAccessHint)
        #else
        XCTAssertFalse(AppStore.unreadableCredentialsBackupShowsKeychainAccessHint)
        #endif
        // The hint holds for every identity: Keychain Access lists the item under its service.
        XCTAssertTrue(BuildIdentity.credentialKeychainService.contains("xdial"))
        for keychainAccessHint in [false, true] {
            let note = AppStore.unreadableCredentialsBackupNote(keychainAccessHint: keychainAccessHint)
            XCTAssertFalse(note.contains(BuildIdentity.credentialKeychainAccount), note)
            XCTAssertFalse(note.contains("unreadable"), note)
            XCTAssertFalse(note.contains("条目"), note)
        }
    }

    // MARK: New object IDs

    private func library() -> XDialLibrary {
        var library = XDialLibrary.defaultLibrary()
        library.lines = [
            XDialLine(id: "hk", name: "香港", type: XDialConstants.lineTypeTrojan, server: "a.example.com", serverPort: 443, credentialRef: "cred:hk")
        ]
        return library
    }

    func testNewObjectIDComesFromTheName() {
        var lib = library()
        // Readable where the name allows.
        XCTAssertEqual(lib.uniqueID(basedOn: "HK 01", kind: .line), "line-hk-01")
        XCTAssertEqual(lib.uniqueID(basedOn: " Auto Select ", kind: .group), "grp-auto-select")
        XCTAssertEqual(lib.uniqueID(basedOn: "Office", kind: .ruleSet), "rs-office")
        XCTAssertEqual(lib.uniqueID(basedOn: "香港 01", kind: .line), "line-01")
        // No ASCII letters or digits: the kind and 6 hex digits of the name's SHA-256, the same
        // every time (checking and saving agree), different for another name.
        XCTAssertEqual(lib.uniqueID(basedOn: "香港节点", kind: .line), "line-fc265e")
        XCTAssertEqual(lib.uniqueID(basedOn: " 香港节点 ", kind: .line), "line-fc265e")
        XCTAssertEqual(lib.uniqueID(basedOn: "日本节点", kind: .line), "line-2ef4d3")
        XCTAssertEqual(lib.uniqueID(basedOn: "工作", kind: .scenario), "scn-bc62d1")
        XCTAssertEqual(lib.uniqueID(basedOn: "内网", kind: .ruleSet), "rs-4f8389")

        // Never one already taken, whatever kind holds it, nor a reserved one.
        lib.lines.append(XDialLine(id: "line-fc265e", name: "香港节点", type: XDialConstants.lineTypeTrojan,
                                   server: "b.example.com", serverPort: 443, credentialRef: "cred:b"))
        XCTAssertEqual(lib.uniqueID(basedOn: "香港节点", kind: .line), "line-fc265e-2")
        XCTAssertEqual(lib.uniqueID(basedOn: "香港节点", kind: .group), "grp-fc265e")
        lib.ruleSets.append(XDialRuleSet(id: "line-hk-01", name: "HK 01", kind: XDialConstants.ruleSetInline))
        XCTAssertEqual(lib.uniqueID(basedOn: "HK 01", kind: .line), "line-hk-01-2")
        XCTAssertEqual(lib.uniqueID(basedOn: "line hk 01", kind: .scenario), "scn-line-hk-01")
        XCTAssertEqual(lib.uniqueID(basedOn: "Direct", kind: .line, prefix: ""), "direct-2")
        XCTAssertEqual(lib.uniqueID(basedOn: "block", kind: .ruleSet, prefix: ""), "block-2")

        // What it gives always passes the new-object check, so its conflict texts never show up
        // when creating.
        for kind in [XDialObjectKind.line, .group, .ruleSet, .scenario, .source] {
            for name in ["HK 01", "香港节点", "Direct", "   ", "工作"] {
                let id = lib.uniqueID(basedOn: name, kind: kind)
                XCTAssertNil(XDialEditorValidation.newObjectIDProblem(id, kind: kind, in: lib), "\(kind) \(name) -> \(id)")
            }
        }
    }

    func testReservedIDConflictReadsAsASentence() throws {
        let lib = library()
        XCTAssertEqual(
            XDialEditorValidation.newObjectIDProblem("direct", kind: .group, in: lib)?.message,
            "线路组 ID「direct」已被系统占用，请换一个"
        )
        let owner = try XCTUnwrap(lib.conflictDescription(forID: "block", kind: .line))
        XCTAssertEqual(
            AppStoreError.objectIDConflict(kind: .line, id: "block", existing: owner).localizedDescription,
            "线路 ID「block」已被系统占用，请换一个 ID"
        )
        XCTAssertEqual(
            XDialEditorValidation.newObjectIDProblem("hk", kind: .line, in: lib)?.message,
            "线路 ID「hk」已被线路「香港」占用，请换一个"
        )
    }

    // MARK: System errors on the library failure screen

    func testUndecryptableLibraryFileReadsAsASentence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xdial-id-display-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("library.enc")
        let secrets = InMemorySecretStore()
        func store() -> LibraryStore {
            LibraryStore(fileURL: fileURL, legacyProfilesURL: nil, secretStore: secrets, keychainAccessGroup: nil, mirrorsLibraryToKeychain: false)
        }
        _ = try store().initializeFreshLibrarySkippingLegacyMigration()
        let sealed = try Data(contentsOf: fileURL)
        var altered = sealed
        altered[altered.count - 1] ^= 0x01

        // Cut short (CryptoKitError.incorrectParameterSize, what tvOS showed as "CryptoKit.CryptoKitError
        // 错误 2"), altered (AES-GCM authentication failure), sealed with another key.
        let wrongKey = Data(repeating: 7, count: 32)
        for (contents, key) in [(Data(sealed.prefix(10)), nil), (altered, nil), (sealed, wrongKey)] as [(Data, Data?)] {
            try contents.write(to: fileURL)
            if let key {
                try secrets.saveSecretData(key, service: BuildIdentity.libraryKeychainService,
                                           account: BuildIdentity.libraryKeychainAccount, accessGroup: nil)
            }
            XCTAssertThrowsError(try store().load()) { error in
                XCTAssertEqual(error.localizedDescription, "配置库文件已损坏，或者和本机保存的密钥对不上，无法解密")
                let failure = BootstrapFailure.classify(error, whileLoadingCredentials: false)
                XCTAssertEqual(failure.kind, .libraryUnreadable)
                XCTAssertTrue(failure.canBackupAndReset)
                XCTAssertEqual(failure.message, "配置库文件已损坏，或者和本机保存的密钥对不上，无法解密")
            }
        }
    }

    func testSystemErrorsWithoutWordsShowOnlyTheirCode() {
        let crypto: [CryptoKitError] = [
            .incorrectKeySize, .incorrectParameterSize, .authenticationFailure, .underlyingCoreCryptoError(error: 7),
            .wrapFailure, .unwrapFailure, .invalidParameter
        ]
        for error in crypto {
            XCTAssertEqual(SystemErrorText.describe(error), "数据已损坏，或者和本机保存的密钥对不上，无法解密")
        }
        let bare: [(Error, String)] = [
            (NSError(domain: NSOSStatusErrorDomain, code: -25300), "系统错误，错误码 -25300"),
            (NSError(domain: NSCocoaErrorDomain, code: 5377), "系统错误，错误码 5377"),
            (NSError(domain: NSMachErrorDomain, code: 5), "系统错误，错误码 5"),
            (NSError(domain: NSURLErrorDomain, code: -1009), "系统错误，错误码 -1009"),
            (BareSystemError.boom, "系统错误，错误码 0")
        ]
        for (error, expected) in bare {
            XCTAssertEqual(SystemErrorText.describe(error), expected, error.localizedDescription)
            XCTAssertEqual(BootstrapFailure.classify(error, whileLoadingCredentials: false).message, expected)
        }
        // Inside the library's own errors.
        XCTAssertEqual(
            LibraryStoreError.corruptedVault("无法读取配置库文件 (\(SystemErrorText.describe(NSError(domain: NSCocoaErrorDomain, code: 5377))))")
                .localizedDescription,
            "配置库已损坏或无法解密：无法读取配置库文件 (系统错误，错误码 5377)"
        )
        XCTAssertEqual(LibraryStoreError.lockFailed(35).localizedDescription, "无法获取配置库文件锁（错误码 35）")
        XCTAssertEqual(SecretStoreError.unexpectedStatus(-99_999, operation: "读取").localizedDescription, "钥匙串读取失败（错误码 -99999）")
        let known = SecretStoreError.unexpectedStatus(errSecItemNotFound, operation: "读取").localizedDescription
        XCTAssertFalse(known.contains("OSStatus"), known)
        XCTAssertTrue(known.hasPrefix("钥匙串读取失败：") && known.hasSuffix(" (-25300)"), known)

        // Errors that say something are left alone.
        let missingFile = CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: "/tmp/xdial/library.enc"])
        XCTAssertEqual(SystemErrorText.describe(missingFile), missingFile.localizedDescription)
        XCTAssertEqual(SystemErrorText.describe(POSIXError(.EACCES)), POSIXError(.EACCES).localizedDescription)
        XCTAssertEqual(SystemErrorText.describe(NSError(domain: "Some.Domain", code: 1, userInfo: [NSLocalizedDescriptionKey: "磁盘已满"])), "磁盘已满")
        XCTAssertEqual(SystemErrorText.describe(LibraryStoreError.missingEncryptionKey), LibraryStoreError.missingEncryptionKey.localizedDescription)
    }

    // MARK: Core errors that already carry names

    func testCycleReportByNameIsLeftAsItIs() {
        var lib = library()
        lib.scenarios[0].name = #"工作 "gone""#
        let cycle = "线路或线路组存在循环引用：「Hop A」→「Hop B」→「Hop A」"

        // The core's new form; the bare "groups" path adds nothing (A and B may be lines).
        XCTAssertEqual(CoreErrorHumanizer.humanize("groups: \(cycle)", library: lib), cycle)
        XCTAssertEqual(
            CoreErrorHumanizer.humanize("刷新订阅后配置校验失败：groups: \(cycle)", library: lib),
            "刷新订阅后配置校验失败：\(cycle)"
        )
        XCTAssertEqual(
            CoreErrorHumanizer.humanize("groups: \(cycle); lines[0].server_port: 端口不能为空", library: lib),
            "配置有 2 个问题：\n• \(cycle)\n• 线路「香港」的端口：端口不能为空"
        )

        // Names holding quotes, arrows, colons or brackets stay as they are, even when the quoted
        // part is the ID of something else ("hk" is the line 香港).
        let odd = #"线路或线路组存在循环引用：「备用 "hk"」→「A -> B: "x"」→「[hk]」→「备用 "hk"」"#
        XCTAssertEqual(CoreErrorHumanizer.humanize("groups: \(odd)", library: lib), odd)
        XCTAssertEqual(
            CoreErrorHumanizer.humanize(#"scenarios[0]: 场景「工作 "gone"」引用的出口 "gone" 不存在"#, library: lib),
            #"场景「工作 "gone"」引用的出口不存在"#
        )
        // Quoted IDs outside 「」 are still named.
        XCTAssertEqual(
            CoreErrorHumanizer.humanize(#"scenarios[0]: 场景「工作 "gone"」引用的线路 "hk" 已停用"#, library: lib),
            #"场景「工作 "gone"」引用的线路「香港」已停用"#
        )
    }
}
