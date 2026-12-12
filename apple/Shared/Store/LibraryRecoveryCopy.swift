import Foundation

/// Wording of the screen shown while the library cannot be loaded (`AppStore.bootstrapFailure`), the
/// same on every platform: a title saying what broke, one sentence on what the way out costs, and
/// the confirmation of each irreversible way out. `BootstrapFailure.message` stays the small grey
/// reason under it; `BootstrapFailure.title` is for diagnostics and the command line.
public enum LibraryRecoveryCopy {
    /// The irreversible ways out, each behind a confirmation.
    public enum Action: Sendable, Hashable, CaseIterable {
        /// `AppStore.resetUnreadableCredentials()` (`BootstrapFailure.canResetCredentials`).
        case resetCredentials
        /// `AppStore.skipLegacyMigrationAndStartFresh()` (`canSkipLegacyMigration`).
        case skipLegacyMigration
        /// `AppStore.backupUnreadableLibraryAndReset()` (`canBackupAndReset`).
        case backupAndReset

        public var buttonTitle: String {
            switch self {
            case .resetCredentials: return "清除已保存的密码"
            case .skipLegacyMigration: return "跳过旧版配置迁移"
            case .backupAndReset: return "备份并重置"
            }
        }

        public var confirmationTitle: String {
            switch self {
            case .resetCredentials: return "清除已保存的密码？"
            case .skipLegacyMigration: return "跳过旧版配置迁移？"
            case .backupAndReset: return "备份并重置配置库？"
            }
        }

        public var confirmationMessage: String {
            switch self {
            case .resetCredentials: return "所有线路需要重新填写密码，损坏的数据会另存备份"
            case .skipLegacyMigration: return "旧版配置不会导入，旧文件原样保留"
            case .backupAndReset: return "会另存一份备份，再新建空配置库"
            }
        }
    }

    /// "密码数据已损坏" / "配置库读不出来" / "旧版配置迁移失败" …
    public static func title(for failure: BootstrapFailure) -> String {
        switch failure.kind {
        case .legacyMigration:
            return "旧版配置迁移失败"
        case .libraryUnreadable:
            return "配置库读不出来"
        case .credentialsUnreadable:
            return failure.isCredentialDataCorrupt ? "密码数据已损坏" : "暂时读不出已保存的密码"
        case .other:
            return "配置库没有加载成功"
        }
    }

    /// One sentence under the title: what the way out does, or what to do before "重试".
    public static func consequence(for failure: BootstrapFailure) -> String {
        switch failure.kind {
        case .legacyMigration:
            return "重试不行的话，可以跳过迁移，从空配置库开始"
        case .libraryUnreadable:
            return "重试不行的话，可以备份后新建空配置库"
        case .credentialsUnreadable:
            if failure.isCredentialDataCorrupt {
                return "清除已保存的密码后可以继续使用，线路和场景都保留"
            }
            #if os(macOS)
            return "解锁登录钥匙串并允许 XDial 访问后重试"
            #elseif os(tvOS)
            return "Apple TV 刚启动时可能还读不到，稍等后重试"
            #else
            return "解锁设备后重试"
            #endif
        case .other:
            return "请稍后重试"
        }
    }

    /// The ways out `failure` offers, in the order of the buttons after "重试".
    public static func actions(for failure: BootstrapFailure) -> [Action] {
        Action.allCases.filter { action in
            switch action {
            case .resetCredentials: return failure.canResetCredentials
            case .skipLegacyMigration: return failure.canSkipLegacyMigration
            case .backupAndReset: return failure.canBackupAndReset
            }
        }
    }

    /// After "重试" did not bring the library up.
    public static let retryFailed = "已重试，仍未成功"
    /// After a way out ran but the library still did not come up.
    public static let actionDidNotLoad = "已处理，但配置库仍未加载"
}
