import AppKit
import Foundation

public enum SettingsDockProxyProtocol {
    public static let hostPIDArgumentPrefix = "--settings-dock-host-pid="

    public static var activationNotification: Notification.Name {
        Notification.Name(BuildIdentity.settingsDockActivationNotificationName)
    }

    public static var dismissalNotification: Notification.Name {
        Notification.Name(BuildIdentity.settingsDockDismissalNotificationName)
    }

    public static func hostPID(in arguments: [String]) -> pid_t? {
        guard let argument = arguments.first(where: { $0.hasPrefix(hostPIDArgumentPrefix) }) else {
            return nil
        }
        guard let parsed = Int32(argument.dropFirst(hostPIDArgumentPrefix.count)), parsed > 0 else {
            return nil
        }
        return pid_t(parsed)
    }
}

public enum ApplicationLaunchPolicy {
    /// Configures `NSWorkspace.OpenConfiguration` for launching or relaunching a menu-bar agent or
    /// its temporary Settings Dock carrier so macOS Dock never creates a sticky Recent-Applications tile
    /// and background launches never steal keyboard focus.
    public static func configure(_ configuration: NSWorkspace.OpenConfiguration) {
        configuration.addsToRecentItems = false
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
    }
}
