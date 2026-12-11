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
            + "不导入订阅自带的线路组、规则集和场景。"
            + "如果配置库里只有没改过的默认场景，它会改名为「\(name)」并以这个线路组为出口。"
    }

    /// `linesOnlyNote` before a name was typed.
    public static let linesOnlyNoteWithoutName = linesOnlyNote(sourceName: "")
}
