import CoreImage.CIFilterBuiltins
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

#if canImport(WebKit) && !os(tvOS)
import WebKit
#endif

// MARK: - Design Tokens & Formatters

private final class ThemeRenderCache: @unchecked Sendable {
    static let shared = ThemeRenderCache()

    private let lock = NSLock()
    private let byteFormatter: ByteCountFormatter
    private let logTimeFormatter: DateFormatter
    private let ciContext = CIContext()
    private var qrCache: [String: CGImage] = [:]
    private var qrKeys: [String] = []
    private let maxQRCacheEntries = 16

    private init() {
        let bf = ByteCountFormatter()
        bf.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        bf.countStyle = .binary
        bf.allowsNonnumericFormatting = false
        self.byteFormatter = bf

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm:ss"
        self.logTimeFormatter = df
    }

    func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 {
            return "0 B"
        }
        lock.lock()
        defer { lock.unlock() }
        return byteFormatter.string(fromByteCount: bytes)
    }

    func formatLogTime(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return logTimeFormatter.string(from: date)
    }

    func qrCGImage(for string: String) -> (cgImage: CGImage, extent: CGRect)? {
        guard !string.isEmpty else { return nil }
        lock.lock()
        if let cached = qrCache[string] {
            let size = CGRect(x: 0, y: 0, width: cached.width, height: cached.height)
            lock.unlock()
            return (cached, size)
        }
        lock.unlock()

        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))

        lock.lock()
        defer { lock.unlock() }
        if let cached = qrCache[string] {
            return (cached, CGRect(x: 0, y: 0, width: cached.width, height: cached.height))
        }
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else {
            return nil
        }
        if qrKeys.count >= maxQRCacheEntries, let oldest = qrKeys.first {
            qrKeys.removeFirst()
            qrCache.removeValue(forKey: oldest)
        }
        qrKeys.append(string)
        qrCache[string] = cgImage
        return (cgImage, scaled.extent)
    }
}

public enum XDialTheme {
    private static func adaptiveColor(
        light: (r: CGFloat, g: CGFloat, b: CGFloat),
        dark: (r: CGFloat, g: CGFloat, b: CGFloat)
    ) -> Color {
        #if canImport(AppKit)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
        })
        #elseif canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let c = isDark ? dark : light
            return UIColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
        })
        #else
        return Color(red: light.r, green: light.g, blue: light.b)
        #endif
    }

    public static let accent = adaptiveColor(
        light: (0.08, 0.36, 0.78),
        dark: (0.32, 0.62, 0.98)
    )
    public static let connected = adaptiveColor(
        light: (0.06, 0.45, 0.26),
        dark: (0.24, 0.78, 0.52)
    )
    public static let connecting = adaptiveColor(
        light: (0.60, 0.33, 0.02),
        dark: (0.95, 0.68, 0.22)
    )
    public static let failed = adaptiveColor(
        light: (0.74, 0.15, 0.16),
        dark: (0.96, 0.38, 0.36)
    )
    public static let muted = Color.secondary

    // Opaque surface hierarchy (alpha = 1.0) preventing background window / wallpaper bleed-through.
    public static let windowCanvas = adaptiveColor(
        light: (0.937, 0.949, 0.957),
        dark: (0.106, 0.118, 0.125)
    )
    public static let sidebarSurface = adaptiveColor(
        light: (0.957, 0.965, 0.973),
        dark: (0.129, 0.145, 0.161)
    )
    public static let cardSurface = adaptiveColor(
        light: (0.973, 0.976, 0.980),
        dark: (0.145, 0.165, 0.180)
    )
    public static let elevatedSurface = adaptiveColor(
        light: (1.000, 1.000, 1.000),
        dark: (0.169, 0.188, 0.204)
    )
    public static let subtleSurface = adaptiveColor(
        light: (0.918, 0.933, 0.945),
        dark: (0.196, 0.220, 0.243)
    )

    #if canImport(AppKit)
    public static let windowCanvasNSColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.106, green: 0.118, blue: 0.125, alpha: 1)
            : NSColor(srgbRed: 0.937, green: 0.949, blue: 0.957, alpha: 1)
    }

    public static let elevatedSurfaceNSColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.169, green: 0.188, blue: 0.204, alpha: 1)
            : NSColor(srgbRed: 1.000, green: 1.000, blue: 1.000, alpha: 1)
    }
    #endif

    public static func phaseColor(_ phase: TunnelConnectionPhase) -> Color {
        switch phase {
        case .connected:
            return connected
        case .connecting, .reasserting, .disconnecting:
            return connecting
        case .failed:
            return failed
        case .disconnected:
            return Color.secondary.opacity(0.6)
        }
    }

    public static func formatRate(_ bytesPerSecond: Int64) -> String {
        "\(formatBytes(max(0, bytesPerSecond)))/s"
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        ThemeRenderCache.shared.formatBytes(bytes)
    }

    public static func formatLogTime(_ date: Date) -> String {
        ThemeRenderCache.shared.formatLogTime(date)
    }

    public static func makeQRCodeImage(from string: String) -> Image? {
        guard let rendered = ThemeRenderCache.shared.qrCGImage(for: string) else {
            return nil
        }
        #if os(macOS)
        let nsImage = NSImage(
            cgImage: rendered.cgImage,
            size: NSSize(width: rendered.extent.width, height: rendered.extent.height)
        )
        return Image(nsImage: nsImage)
        #else
        let uiImage = UIImage(cgImage: rendered.cgImage)
        return Image(uiImage: uiImage)
        #endif
    }
}

// MARK: - PendingRuntimeChangesBanner

public struct PendingRuntimeChangesBanner: View {
    public let compact: Bool
    public let isApplying: Bool
    /// Names to spell out when applying also switches scenarios (`AppStore.pendingScenarioSwitch`).
    public let scenarioSwitch: (running: String, target: String)?
    /// Why the saved configuration cannot be applied (`AppStore.pendingRuntimeChangesError`).
    public let errorMessage: String?
    public let onApply: () -> Void

    public init(
        compact: Bool = false,
        isApplying: Bool = false,
        scenarioSwitch: (running: String, target: String)? = nil,
        errorMessage: String? = nil,
        onApply: @escaping () -> Void
    ) {
        self.compact = compact
        self.isApplying = isApplying
        self.scenarioSwitch = scenarioSwitch
        self.errorMessage = errorMessage
        self.onApply = onApply
    }

    private var trimmedErrorMessage: String? {
        let trimmed = (errorMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var title: String {
        if trimmedErrorMessage != nil {
            return "配置已保存，但当前无法应用"
        }
        if let scenarioSwitch {
            return "当前运行的是「\(scenarioSwitch.running)」，应用后切到「\(scenarioSwitch.target)」"
        }
        return "配置已保存，运行中的隧道还在用旧配置"
    }

    public var body: some View {
        HStack(spacing: compact ? 10 : 14) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(compact ? .subheadline.weight(.semibold) : .title3.weight(.semibold))
                .foregroundStyle(XDialTheme.connecting)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(compact ? 2 : nil)

                if let trimmedErrorMessage {
                    Text(trimmedErrorMessage)
                        .font(compact ? .caption2 : .caption)
                        .foregroundStyle(XDialTheme.failed)
                        .lineLimit(compact ? 3 : nil)
                }

                // Applying is a full engine reload, not a seamless switch: say what it costs.
                Text(
                    trimmedErrorMessage == nil
                        ? "应用会重载整条隧道，现有连接会短暂中断"
                        : "隧道仍按旧配置运行；修正上面的问题后再应用"
                )
                    .font(compact ? .caption2 : .caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(compact ? 2 : nil)
            }

            Spacer(minLength: 8)

            Button(action: onApply) {
                HStack(spacing: 6) {
                    if isApplying {
                        ProgressView()
                            #if !os(tvOS)
                            .controlSize(.small)
                            #endif
                    }
                    Text(isApplying ? "应用中..." : "立即应用")
                        .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(XDialTheme.connecting)
            .disabled(isApplying)
        }
        .padding(.horizontal, compact ? 12 : 14)
        .padding(.vertical, compact ? 10 : 12)
        .background(
            RoundedRectangle(cornerRadius: compact ? 12 : 14, style: .continuous)
                .fill(XDialTheme.connecting.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 12 : 14, style: .continuous)
                .strokeBorder(XDialTheme.connecting.opacity(0.42), lineWidth: 1)
        )
    }
}

// MARK: - ScenarioOrbCard

public struct ScenarioOrbCard: View {
    public let scenario: XDialScenario
    public let finalLineName: String
    public let isSelected: Bool
    public let appliedScenarioID: String?
    public let phase: TunnelConnectionPhase
    public let onSelect: () -> Void

    public init(
        scenario: XDialScenario,
        finalLineName: String,
        isSelected: Bool,
        appliedScenarioID: String? = nil,
        phase: TunnelConnectionPhase,
        onSelect: @escaping () -> Void
    ) {
        self.scenario = scenario
        self.finalLineName = finalLineName
        self.isSelected = isSelected
        self.appliedScenarioID = appliedScenarioID
        self.phase = phase
        self.onSelect = onSelect
    }

    private var isRunningScenario: Bool {
        guard phase.isConnected else { return false }
        if let appliedScenarioID, !appliedScenarioID.isEmpty {
            return scenario.id == appliedScenarioID
        }
        return isSelected
    }

    private var isPendingScenario: Bool {
        guard phase.isConnected, isSelected, let appliedScenarioID, !appliedScenarioID.isEmpty else {
            return false
        }
        return appliedScenarioID != scenario.id
    }

    private var isHighlighted: Bool {
        isSelected || isRunningScenario
    }

    private var badgeInfo: (text: String, tint: Color)? {
        if phase.isConnected {
            if isRunningScenario {
                return ("运行中", XDialTheme.connected)
            }
            if isPendingScenario {
                return ("待应用", XDialTheme.connecting)
            }
            return nil
        }
        if isSelected {
            return ("当前", activeColor)
        }
        return nil
    }

    private var activeColor: Color {
        if isRunningScenario {
            return XDialTheme.connected
        }
        if isPendingScenario {
            return XDialTheme.connecting
        }
        guard isSelected else { return .secondary }
        return phase.isActive ? XDialTheme.phaseColor(phase) : XDialTheme.accent
    }

    public var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(activeColor.opacity(isHighlighted ? 0.16 : 0.08))
                        .frame(width: 44, height: 44)
                    Circle()
                        .strokeBorder(activeColor.opacity(isHighlighted ? 0.7 : 0.2), lineWidth: isHighlighted ? 2 : 1)
                        .frame(width: 44, height: 44)
                    Image(systemName: ScenarioIconCatalog.symbolName(for: scenario))
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isHighlighted ? activeColor : .primary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(scenario.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let badge = badgeInfo {
                            Text(badge.text)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(badge.tint.opacity(0.15), in: Capsule())
                                .foregroundStyle(badge.tint)
                        }
                    }

                    Text("\(scenario.ruleCountSummary) · 兜底出口 \(finalLineName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(XDialTheme.cardSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isHighlighted ? activeColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: isHighlighted ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - TrafficRateBadge

public struct TrafficRateBadge: View {
    public let traffic: RuntimeTrafficSnapshot
    public let compact: Bool

    public init(traffic: RuntimeTrafficSnapshot, compact: Bool = false) {
        self.traffic = traffic
        self.compact = compact
    }

    public var body: some View {
        HStack(spacing: compact ? 8 : 14) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down")
                    .foregroundStyle(XDialTheme.connected)
                Text(XDialTheme.formatRate(traffic.downlinkBytesPerSecond))
                    .monospacedDigit()
            }

            HStack(spacing: 4) {
                Image(systemName: "arrow.up")
                    .foregroundStyle(XDialTheme.accent)
                Text(XDialTheme.formatRate(traffic.uplinkBytesPerSecond))
                    .monospacedDigit()
            }

            if !compact {
                Divider()
                    .frame(height: 12)
                Text("累计 \(XDialTheme.formatBytes(traffic.downlinkTotalBytes + traffic.uplinkTotalBytes))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(XDialTheme.subtleSurface, in: Capsule())
    }
}

/// Isolates 1 Hz `@Observable` `store.traffic` tracking into a leaf view so parent windows,
/// tabs, lists, and form editors do not re-evaluate their `body` on every traffic tick.
public struct LiveTrafficRateBadge: View {
    public let store: AppStore
    public let compact: Bool
    public let fillsLeadingWidth: Bool
    public let emptyHint: String?

    public init(
        store: AppStore,
        compact: Bool = false,
        fillsLeadingWidth: Bool = false,
        emptyHint: String? = nil
    ) {
        self.store = store
        self.compact = compact
        self.fillsLeadingWidth = fillsLeadingWidth
        self.emptyHint = emptyHint
    }

    public var body: some View {
        if store.connectionPhase.isConnected || store.traffic.trafficAvailable {
            if fillsLeadingWidth {
                TrafficRateBadge(traffic: store.traffic, compact: compact)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TrafficRateBadge(traffic: store.traffic, compact: compact)
                    .fixedSize(horizontal: true, vertical: false)
            }
        } else if let emptyHint {
            Text(emptyHint)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - LineLatencyBadge

public struct LineLatencyBadge: View {
    public let delayMS: Int32

    public init(delayMS: Int32) {
        self.delayMS = delayMS
    }

    private var label: String {
        if delayMS <= 0 {
            return "—"
        }
        return "\(delayMS) ms"
    }

    private var tint: Color {
        if delayMS <= 0 {
            return .secondary
        }
        if delayMS < 120 {
            return XDialTheme.connected
        }
        if delayMS < 280 {
            return XDialTheme.connecting
        }
        return XDialTheme.failed
    }

    public var body: some View {
        Text(label)
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

// MARK: - OpenConnectAuthSheet

public struct OpenConnectAuthSheet: View {
    public let endpointTag: String
    public let challenge: OpenConnectAuthChallengeSnapshot
    public let onSubmitForm: ([String: String]) async throws -> Void
    public let onSubmitBrowserAuth: (String, [(String, String)], [(String, String)]) async throws -> Void
    public let onCancel: () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var fieldValues: [String: String] = [:]
    @State private var browserCallbackURL: String = ""
    /// Manually entered cookie values, keyed by the exact cookie name the server asked for.
    @State private var manualCookieValues: [String: String] = [:]
    /// Manually entered response-header values, keyed by the header name the server asked for.
    @State private var manualHeaderValues: [String: String] = [:]
    @State private var isSubmitting = false
    @State private var submittedChallengeID: String?
    @State private var errorMessage: String?
    #if canImport(WebKit) && !os(tvOS)
    @State private var showEmbeddedWebAuth = false
    @State private var didAutoPresentWebAuth = false
    #endif

    public init(
        endpointTag: String,
        challenge: OpenConnectAuthChallengeSnapshot,
        onSubmitForm: @escaping ([String: String]) async throws -> Void,
        onSubmitBrowserFinalURL: @escaping (String) async throws -> Void,
        onCancel: @escaping () async throws -> Void
    ) {
        self.init(
            endpointTag: endpointTag,
            challenge: challenge,
            onSubmitForm: onSubmitForm,
            onSubmitBrowserAuth: { finalURL, _, _ in
                try await onSubmitBrowserFinalURL(finalURL)
            },
            onCancel: onCancel
        )
    }

    public init(
        endpointTag: String,
        challenge: OpenConnectAuthChallengeSnapshot,
        onSubmitForm: @escaping ([String: String]) async throws -> Void,
        onSubmitBrowserAuth: @escaping (String, [(String, String)], [(String, String)]) async throws -> Void,
        onCancel: @escaping () async throws -> Void
    ) {
        self.endpointTag = endpointTag
        self.challenge = challenge
        self.onSubmitForm = onSubmitForm
        self.onSubmitBrowserAuth = onSubmitBrowserAuth
        self.onCancel = onCancel
    }

    private var isBrowserOnlyChallenge: Bool {
        challenge.browserRequest != nil && challenge.formFields.isEmpty
    }

    private var trimmedBrowserCallbackURL: String {
        browserCallbackURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isAwaitingNextStep: Bool {
        submittedChallengeID == challenge.id
    }

    /// Accepts a bare value as well as a pasted `name=value; Path=/` fragment.
    private static func normalizedPairValue(_ raw: String, name: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerPrefixes = ["\(name.lowercased())=", "\(name.lowercased()):"]
        for prefix in lowerPrefixes where value.lowercased().hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let semicolon = value.firstIndex(of: ";") {
                value = String(value[..<semicolon]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            break
        }
        return value
    }

    private func manualCookieEntries(for browser: OpenConnectBrowserRequestSnapshot) -> [(name: String, value: String)] {
        browser.cookieNames.compactMap { name in
            let value = Self.normalizedPairValue(manualCookieValues[name] ?? "", name: name)
            return value.isEmpty ? nil : (name, value)
        }
    }

    private func manualHeaderEntries(for browser: OpenConnectBrowserRequestSnapshot) -> [(name: String, value: String)] {
        browser.headerNames.compactMap { name in
            let value = Self.normalizedPairValue(manualHeaderValues[name] ?? "", name: name)
            return value.isEmpty ? nil : (name, value)
        }
    }

    private var hasManualBrowserInput: Bool {
        guard let browser = challenge.browserRequest else {
            return false
        }
        switch browser.completionMode {
        case .callback:
            return !trimmedBrowserCallbackURL.isEmpty
        case .cookies:
            return !manualCookieEntries(for: browser).isEmpty
        case .headers:
            return !manualHeaderEntries(for: browser).isEmpty
        case .unsupported:
            return false
        }
    }

    /// Shapes the manual input exactly the way upstream validates the request's completion mode.
    private func manualBrowserResult(for browser: OpenConnectBrowserRequestSnapshot) throws -> OpenConnectBrowserAuthResult {
        switch browser.completionMode {
        case .callback:
            return try browser.callbackResult(redirectURL: trimmedBrowserCallbackURL)
        case .cookies:
            return try browser.cookieResult(cookies: manualCookieEntries(for: browser))
        case .headers:
            return try browser.headerResult(headers: manualHeaderEntries(for: browser))
        case .unsupported:
            throw OpenConnectBrowserAuthError.unsupportedRequest
        }
    }

    private var canSubmit: Bool {
        if isSubmitting || isAwaitingNextStep { return false }
        if isBrowserOnlyChallenge {
            return hasManualBrowserInput
        }
        return true
    }

    /// Whether the login result the server asks for can be entered on this device at all. Apple TV
    /// has no browser to take cookies or response headers from; a request the server sent incomplete
    /// cannot be completed by hand anywhere.
    private static func canCompleteManually(_ mode: OpenConnectBrowserCompletionMode) -> Bool {
        switch mode {
        case .callback:
            return true
        case .cookies, .headers:
            #if os(tvOS)
            return false
            #else
            return true
            #endif
        case .unsupported:
            return false
        }
    }

    /// A submit action is offered at all: not when the only thing to submit is a browser result
    /// that cannot be entered here (it would be a button that can never be pressed).
    private var offersSubmit: Bool {
        guard isBrowserOnlyChallenge, let browser = challenge.browserRequest else {
            return true
        }
        return Self.canCompleteManually(browser.completionMode)
    }

    private var submitTitle: String {
        (isSubmitting || isAwaitingNextStep) ? "提交中..." : "提交"
    }

    public var body: some View {
        NavigationStack {
            Form {
                if !challenge.banner.isEmpty || !challenge.message.isEmpty {
                    Section("认证提示") {
                        if !challenge.banner.isEmpty {
                            Text(challenge.banner)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if !challenge.message.isEmpty {
                            Text(challenge.message)
                                .font(.callout)
                        }
                    }
                }

                if let serverError = challenge.error, !serverError.isEmpty {
                    Section {
                        Text(serverError)
                            .foregroundStyle(XDialTheme.failed)
                            .font(.callout)
                    }
                }

                if let browser = challenge.browserRequest {
                    Section("SSO 浏览器认证") {
                        #if os(tvOS)
                        Text(
                            Self.canCompleteManually(browser.completionMode)
                                ? "Apple TV 没有浏览器：请用手机扫码打开认证地址完成登录，再把下面要求的内容填回这里。"
                                : "这一步无法在 Apple TV 上完成。"
                        )
                            .font(.footnote)
                            .foregroundStyle(Self.canCompleteManually(browser.completionMode) ? Color.secondary : XDialTheme.failed)

                        if Self.canCompleteManually(browser.completionMode),
                           let qrImage = XDialTheme.makeQRCodeImage(from: browser.url) {
                            HStack {
                                Spacer()
                                qrImage
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 220, height: 220)
                                    .padding(12)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                                Spacer()
                            }
                        }

                        Text(browser.url)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        #else
                        Text("推荐使用内置安全网页完成 SSO 登录，登录结果会被自动提交；也可以在系统浏览器里完成后，手动填写下面的内容。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if let authURL = URL(string: browser.url) {
                            #if canImport(WebKit)
                            Button {
                                showEmbeddedWebAuth = true
                            } label: {
                                Label("内置安全网页登录（自动提交登录结果）", systemImage: "lock.shield")
                            }
                            .buttonStyle(.borderedProminent)
                            #endif

                            Button {
                                openURL(authURL)
                            } label: {
                                Label("在系统浏览器中打开", systemImage: "safari")
                            }
                        }
                        #endif

                        manualBrowserEntry(for: browser)
                    }
                }

                if !challenge.formFields.isEmpty {
                    Section("凭据输入") {
                        ForEach(challenge.formFields) { field in
                            formFieldRow(field)
                        }
                    }
                }

                // The outcome of a submit belongs next to the submit action. macOS shows the
                // confirmation action right below the form; elsewhere the toolbar is far away (or, on
                // tvOS, hard to reach), so the form carries an equivalent button of its own.
                if offersSubmit || errorMessage != nil {
                    Section {
                        if let errorMessage {
                            Text(errorMessage)
                                .foregroundStyle(XDialTheme.failed)
                        }
                        #if !os(macOS)
                        if offersSubmit {
                            Button(submitTitle) {
                                Task { await submit() }
                            }
                            .disabled(!canSubmit)
                        }
                        #endif
                    }
                }
            }
            .navigationTitle("OpenConnect 认证")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        Task {
                            try? await onCancel()
                            dismiss()
                        }
                    }
                }
                if offersSubmit {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(submitTitle) {
                            Task { await submit() }
                        }
                        .disabled(!canSubmit)
                    }
                }
            }
            .onAppear {
                syncChallengeState(resetExisting: false)
            }
            .onChange(of: challenge.id) { _, _ in
                submittedChallengeID = nil
                isSubmitting = false
                syncChallengeState(resetExisting: true)
            }
            .onChange(of: challenge.error) { _, nextError in
                if let nextError, !nextError.isEmpty {
                    submittedChallengeID = nil
                    isSubmitting = false
                }
            }
            #if canImport(WebKit) && !os(tvOS)
            .sheet(isPresented: $showEmbeddedWebAuth) {
                if let browser = challenge.browserRequest, let authURL = URL(string: browser.url) {
                    OpenConnectEmbeddedWebAuthSheet(
                        authURL: authURL,
                        browserRequest: browser,
                        onCaptured: { result in
                            showEmbeddedWebAuth = false
                            Task {
                                await submitCapturedBrowserAuth(result)
                            }
                        }
                    )
                }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 380)
        #endif
        .xdialOpaqueSheetSurface()
    }

    /// Manual completion fields. What the server accepts depends on the request's completion mode,
    /// so only the inputs that mode can use are offered, under the names the server asked for.
    @ViewBuilder
    private func manualBrowserEntry(for browser: OpenConnectBrowserRequestSnapshot) -> some View {
        #if os(tvOS)
        if !Self.canCompleteManually(browser.completionMode) {
            // Nothing to type in here: say so and where it can be done instead.
            Text(Self.appleTVWayOut(for: browser.completionMode))
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            manualBrowserFields(for: browser)
        }
        #else
        manualBrowserFields(for: browser)
        #endif
    }

    #if os(tvOS)
    /// Where a browser login Apple TV cannot finish can be finished.
    private static func appleTVWayOut(for mode: OpenConnectBrowserCompletionMode) -> String {
        let what: String
        switch mode {
        case .cookies:
            what = "服务器要求从浏览器里取出登录后的 Cookie"
        case .headers:
            what = "服务器要求从浏览器里取出登录后页面的响应头"
        case .callback, .unsupported:
            what = "服务器下发的浏览器认证请求不完整，无法手动完成"
        }
        return "\(what)，Apple TV 上做不到。可以：\n"
            + "• 在电脑或手机上的 XDial 里连接这条线路完成登录；\n"
            + "• 或者在电脑上完成 SSO 登录、拿到会话 Cookie 后，填进这条线路的「Cookie（SSO 可选）」字段，再回到 Apple TV 重新连接。\n"
            + "现在可以先点「取消」。"
    }
    #endif

    @ViewBuilder
    private func manualBrowserFields(for browser: OpenConnectBrowserRequestSnapshot) -> some View {
        switch browser.completionMode {
        case .callback:
            #if os(tvOS)
            Text("登录完成后浏览器会跳转到以 \(browser.callbackURLPrefixes.joined(separator: " 或 ")) 开头的地址。用 iPhone 复制这个完整地址，选中下面的输入框后在 iPhone 弹出的 Apple TV 键盘里粘贴。")
                .font(.caption)
                .foregroundStyle(.secondary)
            #else
            Text("登录完成后浏览器会跳转到以 \(browser.callbackURLPrefixes.joined(separator: " 或 ")) 开头的地址，把完整地址粘贴到这里。")
                .font(.caption)
                .foregroundStyle(.secondary)
            #endif
            TextField("回调地址", text: $browserCallbackURL)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                // tvOS 27：输入框不显式给字号的话，用全屏键盘编辑过之后回到表单时字号会乱（多数缩成很小）；
                // 只在外层给也不行，得挂在输入框自己身上（tvOS 端的 `tvInputFont` 同一做法）。
                #if os(tvOS)
                .font(.body)
                #endif
                .autocorrectionDisabled()
        case .cookies:
            Text("登录完成后，从浏览器里取出下列 Cookie 的值填入。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(browser.cookieNames, id: \.self) { name in
                SecureField("Cookie：\(name)", text: manualPairBinding($manualCookieValues, name: name))
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    #if os(tvOS)
                    .font(.body)
                    #endif
                    .autocorrectionDisabled()
            }
        case .headers:
            Text("登录完成后，从最终页面的响应头里取出下列任意一项的值填入（至少一项）。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(browser.headerNames, id: \.self) { name in
                SecureField("响应头：\(name)", text: manualPairBinding($manualHeaderValues, name: name))
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    #if os(tvOS)
                    .font(.body)
                    #endif
                    .autocorrectionDisabled()
            }
        case .unsupported:
            Text("服务端下发的浏览器认证请求不完整，无法手动完成；请取消后重新连接。")
                .font(.caption)
                .foregroundStyle(XDialTheme.failed)
        }
    }

    private func manualPairBinding(_ storage: Binding<[String: String]>, name: String) -> Binding<String> {
        Binding<String>(
            get: { storage.wrappedValue[name] ?? "" },
            set: { storage.wrappedValue[name] = $0 }
        )
    }

    @ViewBuilder
    private func formFieldRow(_ field: OpenConnectAuthFormFieldSnapshot) -> some View {
        let key = field.submissionKey.isEmpty ? field.name : field.submissionKey
        let binding = Binding<String>(
            get: { fieldValues[key] ?? field.value },
            set: { fieldValues[key] = $0 }
        )
        let title = field.label.isEmpty ? field.name : field.label

        if !field.options.isEmpty {
            Picker(title, selection: binding) {
                ForEach(field.options) { choice in
                    Text(choice.label.isEmpty ? choice.value : choice.label).tag(choice.value)
                }
            }
        } else if field.kind.lowercased() == "password" {
            SecureField(title, text: binding)
                #if os(tvOS)
                .font(.body)
                #endif
        } else {
            TextField(title, text: binding)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                #if os(tvOS)
                .font(.body)
                #endif
                .autocorrectionDisabled()
        }
    }

    private func syncChallengeState(resetExisting: Bool) {
        if resetExisting {
            fieldValues = [:]
            browserCallbackURL = ""
            manualCookieValues = [:]
            manualHeaderValues = [:]
            errorMessage = nil
            #if canImport(WebKit) && !os(tvOS)
            didAutoPresentWebAuth = false
            #endif
        }
        for field in challenge.formFields {
            let key = field.submissionKey.isEmpty ? field.name : field.submissionKey
            if !field.options.isEmpty {
                let current = fieldValues[key] ?? field.value
                if field.options.contains(where: { $0.value == current }) {
                    fieldValues[key] = current
                } else {
                    let defaultChoice = field.options.first?.value ?? ""
                    fieldValues[key] = defaultChoice
                    if !field.name.isEmpty && field.name != key {
                        fieldValues[field.name] = defaultChoice
                    }
                }
            } else if fieldValues[key] == nil {
                fieldValues[key] = field.value
            }
        }
        #if canImport(WebKit) && !os(tvOS)
        if !didAutoPresentWebAuth,
           isBrowserOnlyChallenge,
           let browser = challenge.browserRequest,
           browser.completionMode != .unsupported,
           URL(string: browser.url) != nil
        {
            didAutoPresentWebAuth = true
            showEmbeddedWebAuth = true
        }
        #endif
    }

    private func markSubmittedAndScheduleUnlockFallback(for targetChallengeID: String) {
        submittedChallengeID = targetChallengeID
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if submittedChallengeID == targetChallengeID && challenge.id == targetChallengeID {
                submittedChallengeID = nil
            }
        }
    }

    private func submit() async {
        let activeChallengeID = challenge.id
        isSubmitting = true
        defer { isSubmitting = false }
        errorMessage = nil
        do {
            if let browser = challenge.browserRequest, hasManualBrowserInput {
                let result = try manualBrowserResult(for: browser)
                try await onSubmitBrowserAuth(result.finalURL, result.cookieTuples, result.headerTuples)
            } else if isBrowserOnlyChallenge {
                errorMessage = "请先完成 SSO 登录，或按上面的说明手动填写登录结果"
                return
            } else {
                try await onSubmitForm(fieldValues)
            }
            markSubmittedAndScheduleUnlockFallback(for: activeChallengeID)
        } catch {
            submittedChallengeID = nil
            errorMessage = error.localizedDescription
        }
    }

    #if canImport(WebKit) && !os(tvOS)
    private func submitCapturedBrowserAuth(_ result: OpenConnectBrowserAuthResult) async {
        let activeChallengeID = challenge.id
        isSubmitting = true
        defer { isSubmitting = false }
        errorMessage = nil
        do {
            try await onSubmitBrowserAuth(result.finalURL, result.cookieTuples, result.headerTuples)
            markSubmittedAndScheduleUnlockFallback(for: activeChallengeID)
        } catch {
            submittedChallengeID = nil
            errorMessage = error.localizedDescription
        }
    }
    #endif
}

#if canImport(WebKit) && !os(tvOS)
private struct OpenConnectEmbeddedWebAuthSheet: View {
    let authURL: URL
    let browserRequest: OpenConnectBrowserRequestSnapshot
    let onCaptured: (OpenConnectBrowserAuthResult) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = true
    @State private var currentURLText: String = ""
    @State private var navigationError: String?
    @State private var reloadToken = UUID()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !currentURLText.isEmpty || isLoading {
                    HStack(spacing: 8) {
                        if isLoading {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(currentURLText.isEmpty ? authURL.absoluteString : currentURLText)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(XDialTheme.cardSurface)
                    Divider()
                }

                if let navigationError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(XDialTheme.failed)
                        Text(navigationError)
                            .font(.caption)
                            .foregroundStyle(XDialTheme.failed)
                            .lineLimit(2)
                        Spacer()
                        Button("重试") {
                            self.navigationError = nil
                            self.reloadToken = UUID()
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(XDialTheme.failed.opacity(0.1))
                    Divider()
                }

                OpenConnectWebView(
                    authURL: authURL,
                    browserRequest: browserRequest,
                    reloadToken: reloadToken,
                    onLoadingChanged: { isLoading = $0 },
                    onURLChanged: { currentURLText = $0 },
                    onNavigationError: { navigationError = $0 },
                    onCaptured: onCaptured
                )
            }
            .navigationTitle("SSO 安全网页登录")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 640)
        #endif
        .xdialOpaqueSheetSurface()
    }
}

#if os(macOS)
private struct OpenConnectWebView: NSViewRepresentable {
    let authURL: URL
    let browserRequest: OpenConnectBrowserRequestSnapshot
    let reloadToken: UUID
    let onLoadingChanged: (Bool) -> Void
    let onURLChanged: (String) -> Void
    let onNavigationError: (String?) -> Void
    let onCaptured: (OpenConnectBrowserAuthResult) -> Void

    func makeCoordinator() -> OpenConnectWebViewCoordinator {
        OpenConnectWebViewCoordinator(
            authURL: authURL,
            browserRequest: browserRequest,
            onLoadingChanged: onLoadingChanged,
            onURLChanged: onURLChanged,
            onNavigationError: onNavigationError,
            onCaptured: onCaptured
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = context.coordinator.makeWebView()
        context.coordinator.loadInitialURL(reloadToken: reloadToken)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.reloadIfNeeded(reloadToken: reloadToken)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: OpenConnectWebViewCoordinator) {
        coordinator.teardown()
    }
}
#elseif os(iOS)
private struct OpenConnectWebView: UIViewRepresentable {
    let authURL: URL
    let browserRequest: OpenConnectBrowserRequestSnapshot
    let reloadToken: UUID
    let onLoadingChanged: (Bool) -> Void
    let onURLChanged: (String) -> Void
    let onNavigationError: (String?) -> Void
    let onCaptured: (OpenConnectBrowserAuthResult) -> Void

    func makeCoordinator() -> OpenConnectWebViewCoordinator {
        OpenConnectWebViewCoordinator(
            authURL: authURL,
            browserRequest: browserRequest,
            onLoadingChanged: onLoadingChanged,
            onURLChanged: onURLChanged,
            onNavigationError: onNavigationError,
            onCaptured: onCaptured
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = context.coordinator.makeWebView()
        context.coordinator.loadInitialURL(reloadToken: reloadToken)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.reloadIfNeeded(reloadToken: reloadToken)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: OpenConnectWebViewCoordinator) {
        coordinator.teardown()
    }
}
#endif

/// Drives the embedded login page and reports a result shaped for the request's completion mode
/// (see `OpenConnectBrowserRequestSnapshot.completionMode`): upstream rejects anything else.
@MainActor
private final class OpenConnectWebViewCoordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    private let authURL: URL
    private let browserRequest: OpenConnectBrowserRequestSnapshot
    private let completionMode: OpenConnectBrowserCompletionMode
    private let onLoadingChanged: (Bool) -> Void
    private let onURLChanged: (String) -> Void
    private let onNavigationError: (String?) -> Void
    private let onCaptured: (OpenConnectBrowserAuthResult) -> Void

    private weak var webView: WKWebView?
    private weak var cookieStore: WKHTTPCookieStore?
    private var lastReloadToken: UUID?
    private var hasCompleted = false
    private var capturedHeaders: [String: String] = [:]

    init(
        authURL: URL,
        browserRequest: OpenConnectBrowserRequestSnapshot,
        onLoadingChanged: @escaping (Bool) -> Void,
        onURLChanged: @escaping (String) -> Void,
        onNavigationError: @escaping (String?) -> Void,
        onCaptured: @escaping (OpenConnectBrowserAuthResult) -> Void
    ) {
        self.authURL = authURL
        self.browserRequest = browserRequest
        self.completionMode = browserRequest.completionMode
        self.onLoadingChanged = onLoadingChanged
        self.onURLChanged = onURLChanged
        self.onNavigationError = onNavigationError
        self.onCaptured = onCaptured
        super.init()
    }

    func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let dataStore = WKWebsiteDataStore.nonPersistent()
        configuration.websiteDataStore = dataStore

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        dataStore.httpCookieStore.add(self)

        self.webView = webView
        self.cookieStore = dataStore.httpCookieStore
        return webView
    }

    func loadInitialURL(reloadToken: UUID) {
        lastReloadToken = reloadToken
        webView?.load(URLRequest(url: authURL))
    }

    func reloadIfNeeded(reloadToken: UUID) {
        guard lastReloadToken != reloadToken else { return }
        lastReloadToken = reloadToken
        webView?.load(URLRequest(url: authURL))
    }

    func teardown() {
        cookieStore?.remove(self)
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        cookieStore = nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        onNavigationError(nil)
        onLoadingChanged(true)
        if let urlString = webView.url?.absoluteString {
            onURLChanged(urlString)
        }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard let urlString = webView.url?.absoluteString else { return }
        onURLChanged(urlString)
        completeWithCallbackIfMatching(urlString)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onLoadingChanged(false)
        onNavigationError(nil)
        let urlString = webView.url?.absoluteString ?? ""
        if !urlString.isEmpty {
            onURLChanged(urlString)
            if completeWithCallbackIfMatching(urlString) {
                return
            }
        }
        evaluateCurrentCookies()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onLoadingChanged(false)
        reportNavigationErrorIfActionable(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onLoadingChanged(false)
        reportNavigationErrorIfActionable(error)
    }

    private func reportNavigationErrorIfActionable(_ error: Error) {
        guard !hasCompleted else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        // WebKit frame load interrupted by policy change (code 102) occurs when intercepting callback URLs.
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        onNavigationError(error.localizedDescription)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let urlString = navigationAction.request.url?.absoluteString else {
            return .allow
        }
        onURLChanged(urlString)
        if completeWithCallbackIfMatching(urlString) {
            // The callback target (often a loopback address nobody listens on) is never loaded.
            return .cancel
        }
        return .allow
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        if completionMode == .headers,
           !hasCompleted,
           let httpResponse = navigationResponse.response as? HTTPURLResponse {
            var foundRequestedHeader = false
            for requested in browserRequest.headerNames {
                if let value = httpResponse.value(forHTTPHeaderField: requested), !value.isEmpty {
                    capturedHeaders[requested] = value
                    foundRequestedHeader = true
                }
            }
            if foundRequestedHeader,
               let result = try? browserRequest.headerResult(
                   headers: capturedHeaders.map { (name: $0.key, value: $0.value) }
               ) {
                finish(result)
            }
        }
        return .allow
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in
            guard let self, !self.hasCompleted else { return }
            self.evaluateCurrentCookies()
        }
    }

    /// Callback mode: the redirect target alone is the result. Cookies and headers are not sent
    /// (upstream rejects a callback response that carries any).
    @discardableResult
    private func completeWithCallbackIfMatching(_ urlString: String) -> Bool {
        guard completionMode == .callback, !hasCompleted,
              let result = try? browserRequest.callbackResult(redirectURL: urlString) else {
            return false
        }
        finish(result)
        return true
    }

    /// Cookie mode: an "early" cookie (the SSO error cookie) ends the flow at once with an empty
    /// final URL; otherwise the flow completes once every requested cookie is present, and reports
    /// the server-mandated final URL verbatim together with exactly those cookies.
    private func evaluateCurrentCookies() {
        guard completionMode == .cookies, !hasCompleted, let cookieStore else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.hasCompleted else { return }
            let supplied = self.prioritizedCookiePairs(await cookieStore.allCookies())
            guard !self.hasCompleted else { return }
            if let early = self.browserRequest.earlyCookieResult(cookies: supplied) {
                self.finish(early)
            } else if let result = try? self.browserRequest.cookieResult(cookies: supplied) {
                self.finish(result)
            }
        }
    }

    /// Non-empty cookies, those scoped to the gateway (final URL host, else the login host) first, so
    /// a same-named cookie of an identity provider never shadows the gateway's own.
    private func prioritizedCookiePairs(_ cookies: [HTTPCookie]) -> [(name: String, value: String)] {
        let gatewayHost = (URL(string: browserRequest.finalURL)?.host ?? authURL.host)?.lowercased()
        func matchesGateway(_ cookie: HTTPCookie) -> Bool {
            guard let gatewayHost else { return false }
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return !domain.isEmpty && (gatewayHost == domain || gatewayHost.hasSuffix("." + domain))
        }
        let nonEmpty = cookies.filter { !$0.value.isEmpty }
        let ordered = nonEmpty.filter(matchesGateway) + nonEmpty.filter { !matchesGateway($0) }
        return ordered.map { (name: $0.name, value: $0.value) }
    }

    private func finish(_ result: OpenConnectBrowserAuthResult) {
        guard !hasCompleted else { return }
        hasCompleted = true
        onCaptured(result)
    }
}
#endif

// MARK: - TailscaleStatusSheet

public struct TailscaleStatusSheet: View {
    private let initialSnapshot: TailscaleRuntimeSnapshot
    private let liveSnapshotProvider: (() -> TailscaleRuntimeSnapshot?)?
    /// The name of the Tailscale line this endpoint belongs to. `nil` uses the snapshot's own
    /// `lineName` (filled in by `AppStore.tailscaleEndpoints`), and only without either the tag.
    private let lineName: String?
    public let onSelectExitNode: (String) async throws -> Void
    public let onLogout: () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var actionError: String?
    @State private var showLogoutConfirmation = false

    public init(
        snapshot: TailscaleRuntimeSnapshot,
        lineName: String? = nil,
        onSelectExitNode: @escaping (String) async throws -> Void,
        onLogout: @escaping () async throws -> Void
    ) {
        self.initialSnapshot = snapshot
        self.liveSnapshotProvider = nil
        self.lineName = lineName
        self.onSelectExitNode = onSelectExitNode
        self.onLogout = onLogout
    }

    public init(
        initialSnapshot: TailscaleRuntimeSnapshot,
        liveSnapshot: @escaping () -> TailscaleRuntimeSnapshot?,
        lineName: String? = nil,
        onSelectExitNode: @escaping (String) async throws -> Void,
        onLogout: @escaping () async throws -> Void
    ) {
        self.initialSnapshot = initialSnapshot
        self.liveSnapshotProvider = liveSnapshot
        self.lineName = lineName
        self.onSelectExitNode = onSelectExitNode
        self.onLogout = onLogout
    }

    private var displayedLineName: String {
        for candidate in [lineName, currentSnapshot.lineName] {
            let trimmed = (candidate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return currentSnapshot.endpointTag
    }

    private var currentSnapshot: TailscaleRuntimeSnapshot {
        liveSnapshotProvider?() ?? initialSnapshot
    }

    /// False when a live provider was supplied and it has nothing any more (tunnel down, command
    /// stream gone). What is shown then is the last known state and every action would fail.
    private var hasLiveSnapshot: Bool {
        guard let liveSnapshotProvider else {
            return true
        }
        return liveSnapshotProvider() != nil
    }

    private var exitNodeOptions: [TailscalePeerSnapshot] {
        currentSnapshot.peers.filter(\.isExitNodeOption)
    }

    public var body: some View {
        NavigationStack {
            List {
                if !hasLiveSnapshot {
                    Section {
                        Label(
                            "隧道未连接或状态流已断开：下面是最后一次获取到的状态，出口节点切换与退出登录暂不可用。",
                            systemImage: "wifi.exclamationmark"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }

                Section("连接状态") {
                    LabeledContent("线路", value: displayedLineName)
                    LabeledContent("状态", value: currentSnapshot.statusDescription)
                    if let networkName = currentSnapshot.networkName {
                        LabeledContent("Tailnet", value: networkName)
                    }
                    if let suffix = currentSnapshot.magicDNSSuffix {
                        LabeledContent("MagicDNS", value: suffix)
                    }
                    if let selfPeer = currentSnapshot.selfPeer, !selfPeer.tailscaleIPs.isEmpty {
                        LabeledContent("本机 IP", value: selfPeer.tailscaleIPs.joined(separator: ", "))
                    }
                }

                if let authURLString = currentSnapshot.authURL, let url = URL(string: authURLString) {
                    Section("需要登录授权") {
                        #if !os(tvOS)
                        Button {
                            openURL(url)
                        } label: {
                            Label("打开 Tailscale 登录链接", systemImage: "person.badge.key")
                        }
                        #endif

                        if let qrImage = XDialTheme.makeQRCodeImage(from: authURLString) {
                            HStack {
                                Spacer()
                                #if os(tvOS)
                                qrImage
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 240, height: 240)
                                    .padding(16)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                #else
                                qrImage
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 156, height: 156)
                                    .padding(8)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                                #endif
                                Spacer()
                            }
                        }

                        Text(authURLString)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                if !exitNodeOptions.isEmpty {
                    Section("Exit Node") {
                        Button {
                            Task { await selectExitNode("") }
                        } label: {
                            HStack {
                                Text("不使用 Exit Node")
                                Spacer()
                                if currentSnapshot.exitNode == nil {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(XDialTheme.accent)
                                }
                            }
                        }
                        .disabled(!hasLiveSnapshot)

                        ForEach(exitNodeOptions) { peer in
                            Button {
                                Task { await selectExitNode(peer.stableID) }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.hostName)
                                        if let ip = peer.tailscaleIPs.first {
                                            Text(ip)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if currentSnapshot.exitNode?.stableID == peer.stableID {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(XDialTheme.accent)
                                    }
                                }
                            }
                            .disabled(!hasLiveSnapshot)
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        showLogoutConfirmation = true
                    } label: {
                        Text("退出当前 Tailscale 登录")
                    }
                    .disabled(!hasLiveSnapshot)
                }

                // What the last action said goes at the end, next to the closing action (macOS shows
                // "完成" right below the list; tvOS gets an equivalent button in the list itself).
                if let actionError {
                    Section {
                        Text(actionError)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
                #if os(tvOS)
                Section {
                    Button("完成") { dismiss() }
                }
                #endif
            }
            .navigationTitle("Tailscale 状态")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog(
                "确认退出 Tailscale 登录？",
                isPresented: $showLogoutConfirmation,
                titleVisibility: .visible
            ) {
                Button("退出登录", role: .destructive) {
                    Task {
                        do {
                            try await onLogout()
                            dismiss()
                        } catch {
                            actionError = error.localizedDescription
                        }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("退出后需重新扫码或使用 Auth Key 登录授权，当前场景中的 Tailscale 流量将不可用。")
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
        .xdialOpaqueSheetSurface()
    }

    private func selectExitNode(_ stableID: String) async {
        actionError = nil
        guard hasLiveSnapshot else {
            actionError = "隧道未连接，无法切换出口节点"
            return
        }
        do {
            try await onSelectExitNode(stableID)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

// MARK: - ExplainInspectorView

public struct ExplainInspectorView: View {
    public let scenarioName: String
    public let onExplain: (String) throws -> ExplainReport
    private let onExplainAsync: ((String) async throws -> ExplainReport)?

    @State private var targetInput = ""
    @State private var report: ExplainReport?
    @State private var errorMessage: String?
    @State private var isExplaining = false

    public init(
        scenarioName: String,
        onExplain: @escaping (String) throws -> ExplainReport
    ) {
        self.scenarioName = scenarioName
        self.onExplain = onExplain
        self.onExplainAsync = nil
    }

    public init(
        scenarioName: String,
        onExplainAsync: @escaping (String) async throws -> ExplainReport
    ) {
        self.scenarioName = scenarioName
        self.onExplain = { _ in
            throw NSError(
                domain: "com.kafeifei.xdial.explain",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "请使用异步归因通道"]
            )
        }
        self.onExplainAsync = onExplainAsync
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                TextField("输入域名或 IP，例如 api.github.com", text: $targetInput)
                    #if !os(tvOS)
                    .textFieldStyle(.roundedBorder)
                    #endif
                    // tvOS 27 编辑后字号会乱，见 OpenConnectAuthSheet 里「回调地址」处的说明。
                    #if os(tvOS)
                    .font(.body)
                    #endif
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .onSubmit { runExplain() }

                Button {
                    runExplain()
                } label: {
                    if isExplaining {
                        ProgressView()
                            #if !os(tvOS)
                            .controlSize(.small)
                            #endif
                    } else {
                        Text("归因分析")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isExplaining || targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(XDialTheme.failed)
            }

            if let report {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label(report.target, systemImage: "scope")
                            .font(.headline)
                        Spacer()
                        Text(report.verdictLabel)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Self.verdictTint(report.verdict).opacity(0.14), in: Capsule())
                            .foregroundStyle(Self.verdictTint(report.verdict))
                    }

                    // Explain works on the SAVED configuration; say so when that is not what runs.
                    if let divergence = report.runtimeDivergenceNote, !divergence.isEmpty {
                        Label(divergence, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(XDialTheme.connecting)
                    }

                    if let uncertain = report.uncertainSummary {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(uncertain)
                                .font(.callout.weight(.medium))
                            if let explanation = report.uncertaintyExplanation {
                                Text(explanation)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Divider()

                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        GridRow {
                            Text("按场景").foregroundStyle(.secondary)
                            Text(report.scenarioName.isEmpty ? scenarioName : report.scenarioName)
                        }
                        GridRow {
                            Text(report.isUncertain ? "都未命中时的出口" : "出口").foregroundStyle(.secondary)
                            Text(report.routeTargetName.isEmpty ? report.routeTargetID : report.routeTargetName)
                                .fontWeight(.medium)
                        }
                        if let rsName = report.matchedRuleSetName ?? report.matchedRuleSetID {
                            GridRow {
                                Text("命中规则集").foregroundStyle(.secondary)
                                Text(rsName)
                            }
                        }
                        if let cond = report.matchedCondition, !cond.isEmpty {
                            GridRow {
                                Text("判定依据").foregroundStyle(.secondary)
                                Text(cond)
                            }
                        }
                        GridRow {
                            Text("DNS 解析").foregroundStyle(.secondary)
                            Text(report.dnsResolutionDescription.isEmpty ? report.dnsServerTag : report.dnsResolutionDescription)
                        }
                    }
                    .font(.callout)

                    if !report.notes.isEmpty {
                        ForEach(report.notes, id: \.self) { note in
                            Text("• \(note)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(14)
                .background(XDialTheme.cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }
        }
    }

    private static func verdictTint(_ verdict: ExplainReport.Verdict) -> Color {
        switch verdict {
        case .ruleMatched:
            return XDialTheme.connected
        case .builtIn:
            return XDialTheme.accent
        case .fallback:
            return XDialTheme.connecting
        case .uncertain:
            return .orange
        }
    }

    private func runExplain() {
        let trimmed = targetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isExplaining else { return }
        errorMessage = nil
        if let onExplainAsync {
            isExplaining = true
            Task { @MainActor in
                defer { isExplaining = false }
                do {
                    report = try await onExplainAsync(trimmed)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            return
        }
        do {
            report = try onExplain(trimmed)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Opaque Window & Sheet Surface Helpers

#if os(macOS)
private struct OpaqueMacWindowChrome: NSViewRepresentable {
    enum SurfaceRole {
        case popover
        case workspace
        case sheet
    }

    let role: SurfaceRole

    func makeNSView(context: Context) -> NSView {
        let view = ChromeObserverView()
        view.role = role
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let view = nsView as? ChromeObserverView {
            view.role = role
            view.applyOpaqueChromeIfNeeded()
        }
    }

    private final class ChromeObserverView: NSView {
        var role: SurfaceRole = .workspace

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                self?.applyOpaqueChromeIfNeeded()
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyOpaqueChromeIfNeeded()
        }

        func applyOpaqueChromeIfNeeded() {
            guard let window else { return }
            switch role {
            case .workspace:
                window.isOpaque = true
                window.backgroundColor = XDialTheme.windowCanvasNSColor
            case .sheet:
                window.isOpaque = true
                window.backgroundColor = XDialTheme.elevatedSurfaceNSColor
            case .popover:
                // Keep borderless rounded popover window corner mask intact while disabling behind-window sampling.
                break
            }
            if let rootView = window.contentView?.superview ?? window.contentView {
                Self.disableBehindWindowSampling(in: rootView)
            }
        }

        private static func disableBehindWindowSampling(in view: NSView) {
            if let effectView = view as? NSVisualEffectView {
                if effectView.blendingMode == .behindWindow {
                    effectView.blendingMode = .withinWindow
                }
                if effectView.state != .inactive {
                    effectView.state = .inactive
                }
            }
            for subview in view.subviews {
                disableBehindWindowSampling(in: subview)
            }
        }
    }
}
#endif

public extension View {
    func xdialOpaquePopoverSurface() -> some View {
        self
            .background(XDialTheme.elevatedSurface)
            #if os(macOS)
            .background(OpaqueMacWindowChrome(role: .popover))
            #endif
    }

    func xdialOpaqueWorkspaceSurface() -> some View {
        self
            .background(XDialTheme.windowCanvas)
            #if os(macOS)
            .background(OpaqueMacWindowChrome(role: .workspace))
            #endif
    }

    func xdialOpaqueSheetSurface() -> some View {
        self
            .background(XDialTheme.elevatedSurface)
            .presentationBackground(XDialTheme.elevatedSurface)
            #if os(macOS)
            .background(OpaqueMacWindowChrome(role: .sheet))
            #endif
    }
}
