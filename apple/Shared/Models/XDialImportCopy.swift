import Foundation

/// Wording of the subscription import forms that has to say the same on every platform.
public enum XDialImportCopy {
    /// The note under the "仅导入线路" switch, with the group names a lines-only import really creates
    /// (`core/subscription`: a selector group named like the source; with proxy lines also
    /// "<来源名> 自动选优", an auto-test group) and what the first import does to an untouched default
    /// scenario (`XDialLibrary.activateImportedSubscription`: renamed after the source, exiting through
    /// that group).
    ///
    /// Usage: `Text(XDialImportCopy.linesOnlyNote(sourceName: name))` with the name typed so far;
    /// empty or blank shows "来源名". `linesOnlyNoteWithoutName` where the form has no name yet.
    public static func linesOnlyNote(sourceName: String) -> String {
        let typed = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = typed.isEmpty ? "来源名" : typed
        return "只导入线路，并生成线路组「\(name)」（手动选择）；有代理线路时另加「\(name) 自动选优」（自动测速）。"
            + "不导入内容里自带的线路组、规则集和场景。"
            + "如果配置库里只有没改过的默认场景，它会改名为「\(name)」并以这个线路组为出口。"
    }

    /// `linesOnlyNote` before a name was typed.
    public static let linesOnlyNoteWithoutName = linesOnlyNote(sourceName: "")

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
        /// What the import will do: "已有来源「config」：这次导入会按新内容更新它——…也会恢复" /
        /// "已有来源「W1」：这次导入会另建一个同名来源，列表里分不清两者". Where the form offers another
        /// name itself (the Mac's "另建为「config 2」"), show this alone.
        public let consequence: String
        /// How to make a separate source instead, `nil` where a name cannot (the same link, a link's
        /// ID): "要另建一个来源，请换个名称" / "…请填写来源名称" (the name left empty), "建议换个名称" /
        /// "建议填写来源名称" for a duplicate name.
        public let renameAdvice: String?
        /// `consequence` and `renameAdvice` as one text, for under the name field.
        public let note: String

        init(source: XDialSource, sameSubscriptionURL: Bool, updatesSource: Bool, consequence: String, renameAdvice: String?) {
            self.source = source
            self.sameSubscriptionURL = sameSubscriptionURL
            self.updatesSource = updatesSource
            self.consequence = consequence
            self.renameAdvice = renameAdvice
            note = renameAdvice.map { consequence + "。" + $0 } ?? consequence
        }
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
            var consequence = "已有来源「\(source.name)」用的就是这个订阅地址：这次导入会按订阅当前内容更新它——"
                + "其中的线路换成订阅里的（订阅里已经没有的会被移除，线路名称和停用状态保留），本机对这些线路的其他修改也会恢复"
            if !typedName.isEmpty, typedName != source.name {
                consequence += "，来源名称会改成「\(typedName)」"
            }
            consequence += "。同一个订阅地址只对应一个来源"
            return ExistingSourceImport(source: source, sameSubscriptionURL: true, updatesSource: true,
                                        consequence: consequence, renameAdvice: nil)
        }
        // Without a name the core names the source "订阅导入" (`parseWithSourceID`), also one renamed since.
        let newName = typedName.isEmpty ? "订阅导入" : typedName
        let sourceID = XDialLineRefresh.importedSourceID(forURL: link) ?? XDialLineRefresh.importedSourceID(forName: typedName)
        guard let source = library.sources.first(where: { $0.id == sourceID }) else {
            guard let namesake = library.sources.first(where: { XDialLineRefresh.goTrimmed($0.name) == newName }) else {
                return nil
            }
            return ExistingSourceImport(source: namesake, sameSubscriptionURL: false, updatesSource: false,
                                        consequence: "已有来源「\(namesake.name)」：这次导入会另建一个同名来源，列表里分不清两者",
                                        renameAdvice: typedName.isEmpty ? "建议填写来源名称" : "建议换个名称")
        }
        var consequence = "已有来源「\(source.name)」：这次导入会按新内容更新它——"
            + "其中的线路换成新内容里的（新内容里没有的会被移除，线路名称和停用状态保留），本机对这些线路的其他修改也会恢复"
        if newName != source.name {
            consequence += "，来源名称会改成「\(newName)」"
        }
        let renameAdvice = link.isEmpty ? (typedName.isEmpty ? "要另建一个来源，请填写来源名称" : "要另建一个来源，请换个名称") : nil
        return ExistingSourceImport(source: source, sameSubscriptionURL: false, updatesSource: true,
                                    consequence: consequence, renameAdvice: renameAdvice)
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
