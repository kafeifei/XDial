import CryptoKit
import Foundation
import os

/// System errors in words people can read. An error that brings no text of its own is spelled by
/// Foundation as its type and a number: 「未能完成操作。（“CryptoKit.CryptoKitError”错误2。）」,
/// 「（OSStatus错误-25300。）」, 「（“Cocoa”错误5377。）」. Such text does not reach the UI: it becomes a
/// plain sentence with at most the bare code to compare against, and the original goes to the
/// system log (subsystem: the app's bundle ID, category `errors`). Errors that do say something
/// (our own, "未能打开文件“library.enc”，因为你没有查看它的权限。") are left as they are.
public enum SystemErrorText {
    /// A library file CryptoKit cannot open: cut short or altered, or sealed with another key
    /// (any `CryptoKitError`, the AES-GCM authentication failure included).
    public static let undecryptableLibrary = "配置库文件已损坏，或者和本机保存的密钥对不上，无法解密"

    /// `error` for a sentence or a reason line.
    public static func describe(_ error: Error) -> String {
        if error is CryptoKitError {
            log(error)
            return "数据已损坏，或者和本机保存的密钥对不上，无法解密"
        }
        let text = error.localizedDescription
        guard spellsOnlyTypeAndCode(error, text: text) else {
            return text
        }
        log(error)
        return "系统错误，错误码 \((error as NSError).code)"
    }

    /// Whether `text` (the error's `localizedDescription`) is Foundation's stand-in, which names the
    /// error's type or domain instead of saying what went wrong.
    static func spellsOnlyTypeAndCode(_ error: Error, text: String) -> Bool {
        let nsError = error as NSError
        if nsError.userInfo[NSLocalizedDescriptionKey] != nil {
            return false
        }
        switch nsError.domain {
        case NSOSStatusErrorDomain, NSMachErrorDomain:
            return true
        case NSCocoaErrorDomain:
            // Known codes have a sentence; unknown ones read "Cocoa error 5377" in every language.
            return text.contains("Cocoa")
        default:
            // A Swift error without a description ("CryptoKit.CryptoKitError"), or a domain that has
            // none for this code ("NSURLErrorDomain").
            return text.contains(nsError.domain)
        }
    }

    /// Writes the original error to the system log.
    static func log(_ error: Error) {
        let nsError = error as NSError
        logger.error(
            "\(String(reflecting: error), privacy: .public) [\(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)]: \(error.localizedDescription, privacy: .public)"
        )
    }

    private static let logger = Logger(subsystem: BuildIdentity.appBundleID, category: "errors")
}
