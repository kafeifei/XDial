import Foundation

/// Short sentences every platform shows in the same words (banner lines, list titles).
public enum XDialCopy {
    /// "5 条线路需要重新填写密码": lines referring to a secret that is no longer stored
    /// (`AppStore.linesMissingCredentials`).
    public static func missingCredentialsTitle(count: Int) -> String {
        "\(count) 条线路需要重新填写密码"
    }

    /// "「备用机场」有 3 条警告": a source's import / refresh warnings, as a banner line.
    public static func warningsTitle(sourceName: String, count: Int) -> String {
        "「\(sourceName)」有 \(count) 条警告"
    }

    /// "「备用机场」的警告": the title of that source's warning list.
    public static func warningsListTitle(sourceName: String) -> String {
        "「\(sourceName)」的警告"
    }

    /// "「速云机场」的导入说明": the title of what a source's import / refresh merely reports (notes).
    public static func notesTitle(sourceName: String) -> String {
        "「\(sourceName)」的导入说明"
    }

    /// "刷新「速云机场」失败：服务器返回 404": a manual refresh that failed (`AppStore.refreshSubscription`).
    public static func refreshFailed(sourceName: String, reason: String) -> String {
        "刷新「\(sourceName)」失败：\(reason)"
    }

    /// "自动更新「速云机场」失败：服务器返回 404" (`AppStore.subscriptionAutoUpdateFailure(sourceID:)`).
    public static func autoUpdateFailed(sourceName: String, reason: String) -> String {
        "自动更新「\(sourceName)」失败：\(reason)"
    }
}
