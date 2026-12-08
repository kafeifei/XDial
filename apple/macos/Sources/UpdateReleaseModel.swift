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
            return "稳定通道 (Stable)"
        case .beta:
            return "测试通道 (Beta)"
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
}

public struct UpdateChannelFeed: Codable, Sendable, Equatable {
    public var latestVersion: String
    public var buildNumber: Int?
    public var downloadURL: String
    public var sha256: String?
    public var releaseNotes: String?
    public var minimumMacOS: String?
    public var withdrawnVersions: [WithdrawnVersionRecord]

    public enum CodingKeys: String, CodingKey {
        case latestVersion = "latest_version"
        case buildNumber = "build_number"
        case downloadURL = "download_url"
        case sha256
        case releaseNotes = "release_notes"
        case minimumMacOS = "minimum_macos"
        case withdrawnVersions = "withdrawn_versions"
    }

    public init(
        latestVersion: String,
        buildNumber: Int? = nil,
        downloadURL: String,
        sha256: String? = nil,
        releaseNotes: String? = nil,
        minimumMacOS: String? = nil,
        withdrawnVersions: [WithdrawnVersionRecord] = []
    ) {
        self.latestVersion = latestVersion
        self.buildNumber = buildNumber
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.releaseNotes = releaseNotes
        self.minimumMacOS = minimumMacOS
        self.withdrawnVersions = withdrawnVersions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.latestVersion = try container.decode(String.self, forKey: .latestVersion)
        self.buildNumber = try container.decodeIfPresent(Int.self, forKey: .buildNumber)
        self.downloadURL = try container.decode(String.self, forKey: .downloadURL)
        self.sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        self.releaseNotes = try container.decodeIfPresent(String.self, forKey: .releaseNotes)
        self.minimumMacOS = try container.decodeIfPresent(String.self, forKey: .minimumMacOS)
        self.withdrawnVersions = try container.decodeIfPresent([WithdrawnVersionRecord].self, forKey: .withdrawnVersions) ?? []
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

    public var statusSummary: String {
        switch self {
        case .upToDate(let current, let channel):
            return "当前版本 \(current) 已是 \(channel.rawValue) 通道最新健康版本"
        case .updateAvailable(let current, let target, _, _, _, let channel):
            return "发现 \(channel.rawValue) 通道新版本 \(target)（当前 \(current)）"
        case .rollbackRequired(let current, let target, let reason, _, _, _):
            let suffix = reason.map { "（\($0)）" } ?? ""
            return "当前版本 \(current) 已被撤回，需回退至健康版本 \(target)\(suffix)"
        case .identityIsolated(let currentBundleID, let manifestBundleID, let reason):
            return "已启用身份隔离（\(currentBundleID) ≠ \(manifestBundleID)）：\(reason)"
        case .channelUnavailable(let channel):
            return "更新清单未包含 \(channel.rawValue) 通道"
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

@MainActor
@Observable
public final class UpdateReleaseManager {
    public static let defaultManifestURL = URL(string: "https://updates.xdial.app/v3/manifest.json")!
    public static let maxManifestBytes = 1_048_576

    public private(set) var lastDecision: UpdateDecision?
    public private(set) var lastCheckedAt: Date?
    public private(set) var isChecking = false
    public private(set) var checkError: String?

    public let currentVersion: String
    public let currentBuildNumber: Int?
    private let urlSession: URLSession

    public init(
        currentVersion: String = BuildIdentity.appMarketingVersion,
        urlSession: URLSession = .shared,
        currentBuildNumber: Int? = nil
    ) {
        self.currentVersion = currentVersion
        self.urlSession = urlSession
        self.currentBuildNumber = currentBuildNumber ?? Self.defaultAppBuildNumber()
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

    public func checkForUpdates(
        manifestURL: URL = UpdateReleaseManager.defaultManifestURL,
        channel: UpdateChannel
    ) async {
        guard !isChecking else { return }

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

        do {
            var request = URLRequest(
                url: manifestURL,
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
            _ = try evaluateLocalManifestData(data, channel: channel)
        } catch {
            checkError = error.localizedDescription
        }
    }
}
