import CryptoKit
import Foundation
import Observation

public enum UpdateChannel: String, Codable, Sendable, CaseIterable, Identifiable {
    case stable
    case beta

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stable:
            return "稳定"
        case .beta:
            return "测试"
        }
    }

    public static func resolved(from raw: String?) -> UpdateChannel {
        guard let raw else { return .stable }
        return UpdateChannel(rawValue: raw.lowercased()) ?? .stable
    }
}

public struct WithdrawnVersionRecord: Codable, Sendable, Equatable {
    public var version: String
    public var rollbackTarget: String
    public var reason: String?
    public var rollbackDownloadURL: String?
    public var rollbackSHA256: String?

    public enum CodingKeys: String, CodingKey {
        case version
        case rollbackTarget = "rollback_target"
        case reason
        case rollbackDownloadURL = "rollback_download_url"
        case rollbackSHA256 = "rollback_sha256"
    }

    private enum CamelCodingKeys: String, CodingKey {
        case rollbackTarget
        case rollbackDownloadURL
        case rollbackSHA256
    }

    public init(
        version: String,
        rollbackTarget: String,
        reason: String? = nil,
        rollbackDownloadURL: String? = nil,
        rollbackSHA256: String? = nil
    ) {
        self.version = version
        self.rollbackTarget = rollbackTarget
        self.reason = reason
        self.rollbackDownloadURL = rollbackDownloadURL
        self.rollbackSHA256 = rollbackSHA256
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: CamelCodingKeys.self)
        self.version = try container.decode(String.self, forKey: .version)
        if let target = try container.decodeIfPresent(String.self, forKey: .rollbackTarget) {
            self.rollbackTarget = target
        } else {
            self.rollbackTarget = try camel.decode(String.self, forKey: .rollbackTarget)
        }
        self.reason = try container.decodeIfPresent(String.self, forKey: .reason)
        self.rollbackDownloadURL = try container.decodeIfPresent(String.self, forKey: .rollbackDownloadURL)
            ?? camel.decodeIfPresent(String.self, forKey: .rollbackDownloadURL)
        self.rollbackSHA256 = try container.decodeIfPresent(String.self, forKey: .rollbackSHA256)
            ?? camel.decodeIfPresent(String.self, forKey: .rollbackSHA256)
    }
}

public struct UpdateChannelFeed: Codable, Sendable, Equatable {
    public var latestVersion: String
    public var buildNumber: Int?
    public var downloadURL: String
    public var sha256: String?
    public var releaseNotes: String?
    public var minimumMacOS: String?
    public var minimumSupportedBuild: Int?
    public var withdrawnVersions: [WithdrawnVersionRecord]

    public enum CodingKeys: String, CodingKey {
        case latestVersion = "latest_version"
        case buildNumber = "build_number"
        case downloadURL = "download_url"
        case sha256
        case releaseNotes = "release_notes"
        case minimumMacOS = "minimum_macos"
        case minimumSupportedBuild = "minimum_supported_build"
        case withdrawnVersions = "withdrawn_versions"
    }

    private enum AlternateCodingKeys: String, CodingKey {
        case version
        case marketingVersion
        case marketingVersionSnake = "marketing_version"
        case latestVersionCamel = "latestVersion"
        case build
        case buildNumberCamel = "buildNumber"
        case downloadURLCamel = "downloadURL"
        case url
        /// The single-channel feed of the live update source names these two this way.
        case archiveURL
        case sha256Hex
        case archiveSHA256
        case notes
        case releaseNotesCamel = "releaseNotes"
        case minimumMacOSCamel = "minimumMacOS"
        case minimumSystemVersion
        case minimumBuild
        case minimumSupportedBuildCamel = "minimumSupportedBuild"
        case withdrawnVersionsCamel = "withdrawnVersions"
    }

    public init(
        latestVersion: String,
        buildNumber: Int? = nil,
        downloadURL: String,
        sha256: String? = nil,
        releaseNotes: String? = nil,
        minimumMacOS: String? = nil,
        minimumSupportedBuild: Int? = nil,
        withdrawnVersions: [WithdrawnVersionRecord] = []
    ) {
        self.latestVersion = latestVersion
        self.buildNumber = buildNumber
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.releaseNotes = releaseNotes
        self.minimumMacOS = minimumMacOS
        self.minimumSupportedBuild = minimumSupportedBuild
        self.withdrawnVersions = withdrawnVersions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let alt = try decoder.container(keyedBy: AlternateCodingKeys.self)

        var rawVersion = try container.decodeIfPresent(String.self, forKey: .latestVersion)
        if rawVersion == nil { rawVersion = try alt.decodeIfPresent(String.self, forKey: .version) }
        if rawVersion == nil { rawVersion = try alt.decodeIfPresent(String.self, forKey: .marketingVersion) }
        if rawVersion == nil { rawVersion = try alt.decodeIfPresent(String.self, forKey: .marketingVersionSnake) }
        if rawVersion == nil { rawVersion = try alt.decodeIfPresent(String.self, forKey: .latestVersionCamel) }
        if let ver = rawVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !ver.isEmpty {
            self.latestVersion = ver
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.latestVersion,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing release version")
            )
        }

        var resolvedBuild = Self.decodeFlexibleInt(in: container, key: .buildNumber)
        if resolvedBuild == nil { resolvedBuild = Self.decodeFlexibleInt(in: alt, key: .build) }
        if resolvedBuild == nil { resolvedBuild = Self.decodeFlexibleInt(in: alt, key: .buildNumberCamel) }
        self.buildNumber = resolvedBuild

        var rawDownloadURL = try container.decodeIfPresent(String.self, forKey: .downloadURL)
        if rawDownloadURL == nil { rawDownloadURL = try alt.decodeIfPresent(String.self, forKey: .downloadURLCamel) }
        if rawDownloadURL == nil { rawDownloadURL = try alt.decodeIfPresent(String.self, forKey: .url) }
        if rawDownloadURL == nil { rawDownloadURL = try alt.decodeIfPresent(String.self, forKey: .archiveURL) }
        if let dl = rawDownloadURL?.trimmingCharacters(in: .whitespacesAndNewlines), !dl.isEmpty {
            self.downloadURL = dl
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.downloadURL,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing download URL")
            )
        }

        if let sha = try container.decodeIfPresent(String.self, forKey: .sha256) {
            self.sha256 = sha
        } else {
            self.sha256 = try alt.decodeIfPresent(String.self, forKey: .sha256Hex)
                ?? alt.decodeIfPresent(String.self, forKey: .archiveSHA256)
        }

        var rawNotes = try container.decodeIfPresent(String.self, forKey: .releaseNotes)
        if rawNotes == nil { rawNotes = try alt.decodeIfPresent(String.self, forKey: .releaseNotesCamel) }
        if rawNotes == nil { rawNotes = try alt.decodeIfPresent(String.self, forKey: .notes) }
        self.releaseNotes = rawNotes

        var rawMinOS = try container.decodeIfPresent(String.self, forKey: .minimumMacOS)
        if rawMinOS == nil { rawMinOS = try alt.decodeIfPresent(String.self, forKey: .minimumMacOSCamel) }
        if rawMinOS == nil { rawMinOS = try alt.decodeIfPresent(String.self, forKey: .minimumSystemVersion) }
        self.minimumMacOS = rawMinOS

        var resolvedMinBuild = Self.decodeFlexibleInt(in: container, key: .minimumSupportedBuild)
        if resolvedMinBuild == nil { resolvedMinBuild = Self.decodeFlexibleInt(in: alt, key: .minimumBuild) }
        if resolvedMinBuild == nil { resolvedMinBuild = Self.decodeFlexibleInt(in: alt, key: .minimumSupportedBuildCamel) }
        self.minimumSupportedBuild = resolvedMinBuild

        if let withdrawn = try container.decodeIfPresent([WithdrawnVersionRecord].self, forKey: .withdrawnVersions) {
            self.withdrawnVersions = withdrawn
        } else if let withdrawnCamel = try alt.decodeIfPresent([WithdrawnVersionRecord].self, forKey: .withdrawnVersionsCamel) {
            self.withdrawnVersions = withdrawnCamel
        } else {
            self.withdrawnVersions = []
        }
    }

    private static func decodeFlexibleInt<K: CodingKey>(in container: KeyedDecodingContainer<K>, key: K) -> Int? {
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: key) {
            return intVal
        }
        if let strVal = try? container.decodeIfPresent(String.self, forKey: key) {
            let trimmed = strVal.trimmingCharacters(in: .whitespacesAndNewlines)
            return Int(trimmed)
        }
        return nil
    }
}

public struct UpdateReleaseManifest: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var bundleID: String
    public var generatedAt: String?
    public var channels: [String: UpdateChannelFeed]
    public var withdrawnVersions: [WithdrawnVersionRecord]

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case bundleID = "bundle_id"
        case generatedAt = "generated_at"
        case channels
        case withdrawnVersions = "withdrawn_versions"
    }

    private enum SingleChannelCodingKeys: String, CodingKey {
        case schemaVersionCamel = "schemaVersion"
        case bundleIDCamel = "bundleID"
        case bundleIdCamel = "bundleId"
        case generatedAtCamel = "generatedAt"
        case publishedAt
        case publishedAtSnake = "published_at"
        case channel
        case release
        case withdrawnVersionsCamel = "withdrawnVersions"
    }

    public init(
        schemaVersion: Int = 1,
        bundleID: String = "com.kafeifei.xdial.app",
        generatedAt: String? = nil,
        channels: [String: UpdateChannelFeed] = [:],
        withdrawnVersions: [WithdrawnVersionRecord] = []
    ) {
        self.schemaVersion = schemaVersion
        self.bundleID = bundleID
        self.generatedAt = generatedAt
        self.channels = channels
        self.withdrawnVersions = withdrawnVersions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.channels) {
            let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            guard schemaVersion == 1 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .schemaVersion,
                    in: container,
                    debugDescription: "Unsupported update manifest schema_version: \(schemaVersion)"
                )
            }

            let rawBundleID = try container.decode(String.self, forKey: .bundleID)
            let trimmedBundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedBundleID.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .bundleID,
                    in: container,
                    debugDescription: "Update manifest bundle_id must not be empty"
                )
            }

            let channels = try container.decode([String: UpdateChannelFeed].self, forKey: .channels)

            self.schemaVersion = schemaVersion
            self.bundleID = trimmedBundleID
            self.generatedAt = try container.decodeIfPresent(String.self, forKey: .generatedAt)
            self.channels = channels
            self.withdrawnVersions = try container.decodeIfPresent([WithdrawnVersionRecord].self, forKey: .withdrawnVersions) ?? []
            return
        }

        // Single-channel live JSON format (e.g. saymiao.github.io/xdial-updates/{stable,beta}.json).
        let single = try decoder.container(keyedBy: SingleChannelCodingKeys.self)
        var explicitSchema = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
        if explicitSchema == nil {
            explicitSchema = try single.decodeIfPresent(Int.self, forKey: .schemaVersionCamel)
        }
        if let explicitSchema {
            guard explicitSchema == 1 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .schemaVersion,
                    in: container,
                    debugDescription: "Unsupported update manifest schema_version: \(explicitSchema)"
                )
            }
            self.schemaVersion = explicitSchema
        } else {
            self.schemaVersion = 1
        }

        var explicitBundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
        if explicitBundleID == nil { explicitBundleID = try single.decodeIfPresent(String.self, forKey: .bundleIDCamel) }
        if explicitBundleID == nil { explicitBundleID = try single.decodeIfPresent(String.self, forKey: .bundleIdCamel) }
        if let explicitBundleID {
            let trimmed = explicitBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .bundleID,
                    in: container,
                    debugDescription: "Update manifest bundle_id must not be empty"
                )
            }
            self.bundleID = trimmed
        } else {
            self.bundleID = "com.kafeifei.xdial.app"
        }

        var resolvedGeneratedAt = try container.decodeIfPresent(String.self, forKey: .generatedAt)
        if resolvedGeneratedAt == nil { resolvedGeneratedAt = try single.decodeIfPresent(String.self, forKey: .generatedAtCamel) }
        if resolvedGeneratedAt == nil { resolvedGeneratedAt = try single.decodeIfPresent(String.self, forKey: .publishedAt) }
        if resolvedGeneratedAt == nil { resolvedGeneratedAt = try single.decodeIfPresent(String.self, forKey: .publishedAtSnake) }
        self.generatedAt = resolvedGeneratedAt

        let rawChannel = try single.decodeIfPresent(String.self, forKey: .channel)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if single.contains(.release) {
            if let wrappedFeed = try single.decodeIfPresent(UpdateChannelFeed.self, forKey: .release) {
                if let rawChannel, !rawChannel.isEmpty {
                    self.channels = [rawChannel: wrappedFeed]
                } else {
                    self.channels = [
                        UpdateChannel.stable.rawValue: wrappedFeed,
                        UpdateChannel.beta.rawValue: wrappedFeed
                    ]
                }
            } else {
                self.channels = [:]
            }
        } else {
            let feed = try UpdateChannelFeed(from: decoder)
            if let rawChannel, !rawChannel.isEmpty {
                self.channels = [rawChannel: feed]
            } else {
                self.channels = [
                    UpdateChannel.stable.rawValue: feed,
                    UpdateChannel.beta.rawValue: feed
                ]
            }
        }
        if let withdrawn = try container.decodeIfPresent([WithdrawnVersionRecord].self, forKey: .withdrawnVersions) {
            self.withdrawnVersions = withdrawn
        } else if let withdrawnCamel = try single.decodeIfPresent([WithdrawnVersionRecord].self, forKey: .withdrawnVersionsCamel) {
            self.withdrawnVersions = withdrawnCamel
        } else {
            self.withdrawnVersions = []
        }
    }

    public func feed(for channel: UpdateChannel) -> UpdateChannelFeed? {
        bestCandidateFeed(for: channel)
    }

    /// Resolves the best candidate feed for `channel`.
    /// For `.beta`, compares both `"beta"` and `"stable"` feeds using `SemanticVersion` and `buildNumber`
    /// so beta subscribers never fall behind a newer stable release.
    public func bestCandidateFeed(for channel: UpdateChannel) -> UpdateChannelFeed? {
        let stableFeed = channels[UpdateChannel.stable.rawValue]
        guard channel == .beta else {
            return channels[channel.rawValue]
        }
        guard let betaFeed = channels[UpdateChannel.beta.rawValue] else {
            return stableFeed
        }
        guard let stableFeed else {
            return betaFeed
        }
        return Self.isFeed(stableFeed, newerThan: betaFeed) ? stableFeed : betaFeed
    }

    private static func isFeed(_ candidate: UpdateChannelFeed, newerThan baseline: UpdateChannelFeed) -> Bool {
        let candidateSemVer = SemanticVersion(parsing: candidate.latestVersion)
        let baselineSemVer = SemanticVersion(parsing: baseline.latestVersion)

        switch (candidateSemVer, baselineSemVer) {
        case let (.some(lhs), .some(rhs)):
            if lhs != rhs {
                return lhs > rhs
            }
            if let lhsBuild = candidate.buildNumber, let rhsBuild = baseline.buildNumber {
                return lhsBuild > rhsBuild
            }
            return false
        case (.some, .none):
            return true
        case (.none, .some), (.none, .none):
            return false
        }
    }
}

public struct SemanticVersion: Comparable, Sendable, Equatable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    public init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withoutPrefix = trimmed.hasPrefix("v") || trimmed.hasPrefix("V")
            ? String(trimmed.dropFirst())
            : trimmed
        guard !withoutPrefix.isEmpty, !withoutPrefix.hasPrefix("+"), !withoutPrefix.hasPrefix("-") else {
            return nil
        }
        let buildParts = withoutPrefix.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        let withoutBuild = buildParts[0]
        guard !withoutBuild.isEmpty else { return nil }
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = parts[0].split(separator: ".", omittingEmptySubsequences: false)

        func parseNumericComponent(_ component: Substring) -> Int? {
            guard !component.isEmpty,
                  component.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = Int(component),
                  value >= 0 else {
                return nil
            }
            return value
        }

        guard (1...3).contains(coreParts.count),
              let major = parseNumericComponent(coreParts[0]) else {
            return nil
        }
        let minor = coreParts.count > 1 ? parseNumericComponent(coreParts[1]) : 0
        let patch = coreParts.count > 2 ? parseNumericComponent(coreParts[2]) : 0
        guard let minor, let patch else { return nil }

        self.major = major
        self.minor = minor
        self.patch = patch
        if parts.count == 2 && !parts[1].isEmpty {
            self.prerelease = parts[1].split(separator: ".").map(String.init)
        } else {
            self.prerelease = []
        }
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false } // release > prerelease
        if rhs.prerelease.isEmpty { return true }

        let count = max(lhs.prerelease.count, rhs.prerelease.count)
        for index in 0..<count {
            if index >= lhs.prerelease.count { return true }
            if index >= rhs.prerelease.count { return false }
            let left = lhs.prerelease[index]
            let right = rhs.prerelease[index]
            if left == right { continue }
            if let lNum = Int(left), let rNum = Int(right) {
                return lNum < rNum
            }
            if Int(left) != nil { return true }
            if Int(right) != nil { return false }
            return left < right
        }
        return false
    }
}

public enum UpdateDecision: Sendable, Equatable {
    case upToDate(currentVersion: String, channel: UpdateChannel)
    case updateAvailable(
        currentVersion: String,
        targetVersion: String,
        downloadURL: URL?,
        sha256: String?,
        releaseNotes: String?,
        channel: UpdateChannel
    )
    case rollbackRequired(
        currentVersion: String,
        rollbackTarget: String,
        reason: String?,
        downloadURL: URL?,
        sha256: String?,
        channel: UpdateChannel
    )
    case identityIsolated(currentBundleID: String, manifestBundleID: String, reason: String)
    case channelUnavailable(UpdateChannel)

    public var requiresAction: Bool {
        switch self {
        case .updateAvailable, .rollbackRequired:
            return true
        case .upToDate, .identityIsolated, .channelUnavailable:
            return false
        }
    }

    public var isRollbackRequired: Bool {
        if case .rollbackRequired = self {
            return true
        }
        return false
    }

    public var actionDownloadURL: URL? {
        switch self {
        case .updateAvailable(_, _, let url, _, _, _),
             .rollbackRequired(_, _, _, let url, _, _):
            guard let url, url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else {
                return nil
            }
            return url
        case .upToDate, .identityIsolated, .channelUnavailable:
            return nil
        }
    }

    /// One sentence for the diagnostics page and the banner slot.
    public var statusSummary: String {
        switch self {
        case .upToDate:
            return "已是最新"
        case .updateAvailable(_, let target, _, _, _, _):
            return "发现新版本 \(target)"
        case .rollbackRequired(_, let target, _, _, _, _):
            return "这个版本已撤回，请回退到 \(target)"
        case .identityIsolated:
            return BuildIdentity.isDevelopmentIdentity ? "开发版不检查更新" : "更新包不属于这个应用，已忽略"
        case .channelUnavailable(let channel):
            return "更新源里没有「\(channel.displayName)」通道"
        }
    }
}

extension UpdateReleaseManifest {
    /// Evaluates whether the running app should stay on `currentVersion`, upgrade,
    /// roll back to a healthy `rollback_target`, or reject the manifest due to identity isolation.
    public func evaluate(
        currentVersion: String,
        channel: UpdateChannel,
        appBundleID: String = BuildIdentity.appBundleID,
        isDevelopmentIdentity: Bool = BuildIdentity.isDevelopmentIdentity,
        currentBuildNumber: Int? = nil
    ) -> UpdateDecision {
        if isDevelopmentIdentity {
            return .identityIsolated(
                currentBundleID: appBundleID,
                manifestBundleID: bundleID,
                reason: "Debug 开发身份（\(appBundleID)）禁止拉取或覆盖正式版更新"
            )
        }

        if !bundleID.isEmpty && bundleID != appBundleID {
            return .identityIsolated(
                currentBundleID: appBundleID,
                manifestBundleID: bundleID,
                reason: "安装包 Bundle ID 不匹配，拒绝跨身份更新"
            )
        }

        guard let feed = bestCandidateFeed(for: channel) else {
            return .channelUnavailable(channel)
        }

        // Check channel-specific withdrawn_versions first, then manifest-wide withdrawn_versions.
        let normalizedCurrent = normalizeVersionTag(currentVersion)
        let directWithdrawn = channels[channel.rawValue]?.withdrawnVersions ?? []
        let withdrawnPool = feed.withdrawnVersions + directWithdrawn + withdrawnVersions
        if let withdrawn = withdrawnPool.first(where: { normalizeVersionTag($0.version) == normalizedCurrent }),
           !withdrawn.rollbackTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let rollbackURL = validatedHTTPSURL(withdrawn.rollbackDownloadURL)
            return .rollbackRequired(
                currentVersion: currentVersion,
                rollbackTarget: withdrawn.rollbackTarget,
                reason: withdrawn.reason,
                downloadURL: rollbackURL,
                sha256: withdrawn.rollbackSHA256,
                channel: channel
            )
        }

        guard let currentSemVer = SemanticVersion(parsing: currentVersion),
              let latestSemVer = SemanticVersion(parsing: feed.latestVersion) else {
            return .upToDate(currentVersion: currentVersion, channel: channel)
        }

        guard let validatedDownloadURL = validatedHTTPSURL(feed.downloadURL) else {
            return .upToDate(currentVersion: currentVersion, channel: channel)
        }

        if latestSemVer > currentSemVer {
            if let feedBuild = feed.buildNumber, let curBuild = currentBuildNumber, feedBuild < curBuild {
                return .upToDate(currentVersion: currentVersion, channel: channel)
            }
            return .updateAvailable(
                currentVersion: currentVersion,
                targetVersion: feed.latestVersion,
                downloadURL: validatedDownloadURL,
                sha256: feed.sha256,
                releaseNotes: feed.releaseNotes,
                channel: channel
            )
        }

        if latestSemVer == currentSemVer,
           let feedBuild = feed.buildNumber,
           let curBuild = currentBuildNumber,
           feedBuild > curBuild {
            return .updateAvailable(
                currentVersion: currentVersion,
                targetVersion: feed.latestVersion,
                downloadURL: validatedDownloadURL,
                sha256: feed.sha256,
                releaseNotes: feed.releaseNotes,
                channel: channel
            )
        }

        return .upToDate(currentVersion: currentVersion, channel: channel)
    }

    private func validatedHTTPSURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    private func normalizeVersionTag(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }
}

public enum UpdateReleaseError: LocalizedError, Sendable {
    case invalidHTTPResponse
    case unexpectedHTTPStatus(Int)
    case manifestTooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidHTTPResponse:
            return "更新源返回了无效的 HTTP 响应"
        case .unexpectedHTTPStatus(let statusCode):
            return "更新源返回异常 HTTP 状态码：\(statusCode)"
        case .manifestTooLarge(let bytes):
            return "更新清单体积超出 1 MiB 安全限制（\(bytes) 字节）"
        }
    }
}

/// Preference and cadence for background update checks. Checks only surface a notice (menu bar badge and
/// the workspace update card); nothing is downloaded or installed automatically.
/// Stored in `UserDefaults` because the shared library settings have no field for it.
public enum AutoUpdateCheckPolicy {
    public static let enabledDefaultsKey = "com.kafeifei.xdial.updates.autoCheckEnabled"
    public static let checkInterval: TimeInterval = 24 * 60 * 60
    /// Delay after launch before the first check, leaving time for the library (and its update channel) to load.
    public static let initialDelaySeconds = 20
    /// How often the scheduler wakes up to see whether a check is due (also the retry cadence after a failure).
    public static let pollIntervalSeconds = 60 * 60

    /// On unless the user switched it off.
    public static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    public static func isDue(lastCheckedAt: Date?, now: Date = Date()) -> Bool {
        guard let lastCheckedAt else { return true }
        return now.timeIntervalSince(lastCheckedAt) >= checkInterval
    }
}

@MainActor
@Observable
public final class UpdateReleaseManager {
    public static let stableManifestURL = URL(string: "https://saymiao.github.io/xdial-updates/stable.json")!
    public static let betaManifestURL = URL(string: "https://saymiao.github.io/xdial-updates/beta.json")!
    public static let defaultManifestURL = stableManifestURL
    public static let maxManifestBytes = 1_048_576

    public static func manifestURL(for channel: UpdateChannel) -> URL {
        switch channel {
        case .stable:
            return stableManifestURL
        case .beta:
            return betaManifestURL
        }
    }

    public private(set) var lastDecision: UpdateDecision?
    public private(set) var lastCheckedAt: Date?
    public private(set) var isChecking = false
    /// Why the last check the user asked for failed. A background check that fails leaves no message:
    /// there is nothing to do about it, and "上次检查" simply keeps its time.
    public private(set) var checkError: String?
    /// The conclusion on record comes from a check the user asked for ("已是最新" is only said then).
    public private(set) var lastCheckWasUserInitiated = false
    /// Advanced whenever the conclusion on record stops describing what the user is looking at (the
    /// channel changed). A check that was already on the wire then discards its answer.
    @ObservationIgnored private var checkEpoch = 0

    public let currentVersion: String
    public let currentBuildNumber: Int?
    private let urlSession: URLSession

    public init(
        currentVersion: String? = nil,
        urlSession: URLSession = .shared,
        currentBuildNumber: Int? = nil
    ) {
        self.currentVersion = currentVersion ?? Self.defaultInstalledReleaseVersion()
        self.urlSession = urlSession
        self.currentBuildNumber = currentBuildNumber ?? Self.defaultAppBuildNumber()
    }

    private static func defaultInstalledReleaseVersion() -> String {
        if let rawTag = (Bundle.main.infoDictionary?["XDialReleaseTag"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTag.isEmpty,
           SemanticVersion(parsing: rawTag) != nil {
            return rawTag.hasPrefix("v") || rawTag.hasPrefix("V")
                ? String(rawTag.dropFirst())
                : rawTag
        }
        return BuildIdentity.appMarketingVersion
    }

    private static func defaultAppBuildNumber() -> Int? {
        guard Bundle.main.bundleIdentifier == BuildIdentity.appBundleID else {
            return nil
        }
        return Int(BuildIdentity.appBuildNumber)
    }

    public static func verifySHA256(of data: Data, expectedHex: String) -> Bool {
        let normalizedExpected = expectedHex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard normalizedExpected.count == 64,
              normalizedExpected.allSatisfy({ $0.isHexDigit }) else {
            return false
        }
        let digest = SHA256.hash(data: data)
        let actualHex = digest.map { String(format: "%02x", $0) }.joined()
        return actualHex == normalizedExpected
    }

    public func evaluateLocalManifestData(_ data: Data, channel: UpdateChannel) throws -> UpdateDecision {
        let manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: data)
        let decision = manifest.evaluate(
            currentVersion: currentVersion,
            channel: channel,
            currentBuildNumber: currentBuildNumber
        )
        self.lastDecision = decision
        self.lastCheckedAt = Date()
        self.checkError = nil
        return decision
    }

    /// Forgets the conclusion of the last check.
    public func discardLastCheck() {
        checkEpoch += 1
        lastDecision = nil
        lastCheckedAt = nil
        checkError = nil
    }

    /// The update channel changed. What is on record ("已是最新", a download offer, an error) describes
    /// the previous channel, so it is dropped and the new channel is checked right away.
    public func checkAfterChannelChange(to channel: UpdateChannel) async {
        discardLastCheck()
        let epoch = checkEpoch
        // A check of the previous channel may still be on the wire, and `checkForUpdates` does not
        // start a second one. Its answer is discarded; wait for it to get out of the way.
        while isChecking {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled {
                return
            }
        }
        // The channel was switched again while waiting: that switch runs its own check.
        guard epoch == checkEpoch else { return }
        // The user just picked the channel and is looking at the answer.
        await checkForUpdates(channel: channel, userInitiated: true)
    }

    /// `userInitiated`: the user pressed "检查更新" (or changed the channel); only such a check reports
    /// a failure.
    public func checkForUpdates(
        manifestURL: URL? = nil,
        channel: UpdateChannel,
        userInitiated: Bool = false
    ) async {
        guard !isChecking else { return }
        let epoch = checkEpoch
        lastCheckWasUserInitiated = userInitiated

        if BuildIdentity.isDevelopmentIdentity {
            self.lastDecision = .identityIsolated(
                currentBundleID: BuildIdentity.appBundleID,
                manifestBundleID: "com.kafeifei.xdial.app",
                reason: "Debug 开发身份（\(BuildIdentity.appBundleID)）不自动检查正式版更新源"
            )
            self.lastCheckedAt = Date()
            self.checkError = nil
            return
        }

        isChecking = true
        defer { isChecking = false }
        checkError = nil

        let targetURL = manifestURL ?? Self.manifestURL(for: channel)
        do {
            let data = try await fetchManifestBytes(from: targetURL)
            var manifest = try JSONDecoder().decode(UpdateReleaseManifest.self, from: data)
            if manifestURL == nil,
               channel == .beta,
               manifest.channels[UpdateChannel.stable.rawValue] == nil,
               let stableData = try? await fetchManifestBytes(from: Self.stableManifestURL),
               let stableManifest = try? JSONDecoder().decode(UpdateReleaseManifest.self, from: stableData),
               let stableFeed = stableManifest.channels[UpdateChannel.stable.rawValue] {
                manifest.channels[UpdateChannel.stable.rawValue] = stableFeed
            }
            let decision = manifest.evaluate(
                currentVersion: currentVersion,
                channel: channel,
                currentBuildNumber: currentBuildNumber
            )
            guard epoch == checkEpoch else { return }
            self.lastDecision = decision
            self.lastCheckedAt = Date()
            self.checkError = nil
        } catch {
            guard epoch == checkEpoch, userInitiated else { return }
            checkError = Self.failureText(error)
        }
    }

    /// A failed check in words: a manifest that does not read as one is "更新源格式不对", not
    /// Foundation's "未能读取数据，因为数据丢失。".
    static func failureText(_ error: Error) -> String {
        if error is DecodingError {
            return "更新源格式不对"
        }
        if let urlError = error as? URLError {
            return urlError.code == .notConnectedToInternet ? "没有网络连接" : "连不上更新源"
        }
        return SystemErrorText.describe(error)
    }

    private func fetchManifestBytes(from url: URL) async throws -> Data {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        request.httpMethod = "GET"
        let (data, response) = try await urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw UpdateReleaseError.invalidHTTPResponse
        }
        guard httpResponse.statusCode == 200 else {
            throw UpdateReleaseError.unexpectedHTTPStatus(httpResponse.statusCode)
        }
        if httpResponse.expectedContentLength > 0 && httpResponse.expectedContentLength > Int64(Self.maxManifestBytes) {
            throw UpdateReleaseError.manifestTooLarge(Int(httpResponse.expectedContentLength))
        }
        guard data.count <= Self.maxManifestBytes else {
            throw UpdateReleaseError.manifestTooLarge(data.count)
        }
        return data
    }
}
