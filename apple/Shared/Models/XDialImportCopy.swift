import Foundation

/// Wording of the subscription import forms that has to say the same on every platform.
public enum XDialImportCopy {
    /// The note under the "仅导入线路" switch: "会生成线路组「机场」" (the selector group a lines-only
    /// import really creates, `core/subscription`), and "，默认场景改用它" when `library` holds nothing but
    /// the untouched default scenario (`XDialLibrary.activateImportedSubscription` then points it at
    /// that group). A blank name shows "来源名".
    public static func linesOnlyNote(sourceName: String, in library: XDialLibrary) -> String {
        let typed = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = "会生成线路组「\(typed.isEmpty ? "来源名" : typed)」"
        return library.hasOnlyPristineDefaultScenario ? note + "，默认场景改用它" : note
    }

    // MARK: Importing into a source that is already there

    /// A source an import would UPDATE instead of making a new one (`updatesSource`), or, when it
    /// makes a new one, the source that already has its name (`updatesSource` false).
    ///
    /// Updating: the core replaces that source's lines with the import's (lines the new content does
    /// not have go; the line names and the "disabled" the user gave stay; every other change made on
    /// this device to those lines goes, see `XDialLineRefresh`) and renames the source to the name
    /// given, if any. That is by design (importing the same content under the same name updates it),
    /// but it must not happen unseen: two providers' `config.yaml` imported by file name land in ONE
    /// source, the second replacing the first's lines, which no refresh brings back.
    ///
    /// Same name: a subscription is told apart by its link, a text / file import by its name, so text
    /// named like a subscription (or a second link under a name in use) makes a second source of that
    /// name, and with it a second scenario of that name; nothing tells the two apart in the lists.
    public struct ExistingSourceImport: Sendable, Hashable {
        /// The source the import lands in (`updatesSource`), or the one that already has the name the
        /// new source gets; as the library has it now.
        public let source: XDialSource
        /// It has the import's subscription link: the same subscription imported again (a link has
        /// only ever one source, another name does not make a new one).
        public let sameSubscriptionURL: Bool
        /// The import updates `source`. `false`: it makes a NEW source named like `source`; what to
        /// confirm then is the duplicate name, not an update.
        public let updatesSource: Bool
        /// What the import will do, for under the name field (and the Mac's file-name confirmation):
        /// "会更新已有的「机场」，你对其中线路的修改会还原" (the same link), "会覆盖已有的「朋友分享」及你对其
        /// 线路的修改；换个名称可另建" (the same name), "已有同名来源「机场」，建议换个名称" (a new source
        /// with a name in use); "，并改名为「X」" when the import renames the source it updates.
        public let note: String
    }

    /// The source in `library` an import named `name` with the subscription link `url` (`nil` or
    /// blank: text or a file) goes to, exactly as the core decides (`ImportAndApplyWithNotes`,
    /// `normalizeSourceID`):
    /// - with a link: the source that has that link (`sameSubscriptionURL`), else the source whose ID
    ///   is the link's ("sub-" and 8 hex digits; a source whose link was changed afterwards);
    /// - without: the source whose ID the name gives ("<slug>-<hash>", "sub-<hash>" for a name without
    ///   a–z / 0–9, "sub-import" for an empty name). That is the source imported under that name
    ///   before, also when it was renamed since (the note then names it as it is called now).
    /// When it makes a new source: the source that already has the new source's name
    /// (`updatesSource` false), `nil` when none has.
    ///
    /// Usage, while the import form is filled in: `existingSource(forImportNamed: name, url: link,
    /// in: store.library)?.note` under the name field; before an import named automatically (the
    /// Mac's file name), ask when `updatesSource`: update it, or import as `unusedSourceName(base:in:)`.
    public static func existingSource(forImportNamed name: String, url: String?, in library: XDialLibrary) -> ExistingSourceImport? {
        let typedName = XDialLineRefresh.goTrimmed(name)
        let link = XDialLineRefresh.goTrimmed(url ?? "")
        if !link.isEmpty, let source = library.sources.first(where: { XDialLineRefresh.goTrimmed($0.url ?? "") == link }) {
            let note = "会更新已有的「\(source.name)」，你对其中线路的修改会还原" + renamed(source, to: typedName)
            return ExistingSourceImport(source: source, sameSubscriptionURL: true, updatesSource: true, note: note)
        }
        // Without a name the core names the source "订阅导入" (`parseWithSourceID`), also one renamed since.
        let newName = typedName.isEmpty ? "订阅导入" : typedName
        let sourceID = XDialLineRefresh.importedSourceID(forURL: link) ?? XDialLineRefresh.importedSourceID(forName: typedName)
        guard let source = library.sources.first(where: { $0.id == sourceID }) else {
            guard let namesake = library.sources.first(where: { XDialLineRefresh.goTrimmed($0.name) == newName }) else {
                return nil
            }
            return ExistingSourceImport(source: namesake, sameSubscriptionURL: false, updatesSource: false,
                                        note: "已有同名来源「\(namesake.name)」，" + (typedName.isEmpty ? "建议填写名称" : "建议换个名称"))
        }
        // A link's ID does not follow the name: only an import without a link makes another source by name.
        let otherName = link.isEmpty ? (typedName.isEmpty ? "；填写名称可另建" : "；换个名称可另建") : ""
        let note = "会覆盖已有的「\(source.name)」及你对其线路的修改" + renamed(source, to: newName) + otherName
        return ExistingSourceImport(source: source, sameSubscriptionURL: false, updatesSource: true, note: note)
    }

    /// "，并改名为「X」" when an import named `name` renames `source`; "" for a blank or the same name.
    private static func renamed(_ source: XDialSource, to name: String) -> String {
        name.isEmpty || name == source.name ? "" : "，并改名为「\(name)」"
    }

    /// A name for an import named automatically (the file's name on the Mac, "导入订阅" on the TV when
    /// the name field is left empty) under which an import without a link makes a NEW source: no
    /// source in `library` is called that, and none has the ID the name gives (a source imported
    /// under that name and renamed since still has it). `base` itself when free, else "base 2",
    /// "base 3"… A blank `base` counts as "订阅导入" (the name the core gives a nameless import).
    public static func unusedSourceName(base: String, in library: XDialLibrary) -> String {
        let trimmed = XDialLineRefresh.goTrimmed(base)
        let stem = trimmed.isEmpty ? "订阅导入" : trimmed
        let takenNames = Set(library.sources.map { XDialLineRefresh.goTrimmed($0.name) })
        let takenIDs = Set(library.sources.map(\.id))
        func isFree(_ name: String) -> Bool {
            !takenNames.contains(name) && !takenIDs.contains(XDialLineRefresh.importedSourceID(forName: name))
        }
        if isFree(stem) {
            return stem
        }
        var number = 2
        while !isFree("\(stem) \(number)") {
            number += 1
        }
        return "\(stem) \(number)"
    }
}
