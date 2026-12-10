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
    public let onApply: () -> Void

    public init(
        compact: Bool = false,
        isApplying: Bool = false,
        onApply: @escaping () -> Void
    ) {
        self.compact = compact
        self.isApplying = isApplying
        self.onApply = onApply
    }

    public var body: some View {
        HStack(spacing: compact ? 10 : 14) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(compact ? .subheadline.weight(.semibold) : .title3.weight(.semibold))
                .foregroundStyle(XDialTheme.connecting)

            VStack(alignment: .leading, spacing: 2) {
                Text("配置已保存，当前连接尚未生效")
                    .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(compact ? 2 : nil)

                if !compact {
                    Text("点击立即重编译并热重载至运行中的隧道")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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

                    Text("\(scenario.rules.filter(\.isEnabled).count) 条规则 · 兜底 \(finalLineName)")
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
    @State private var manualWebvpnCookie: String = ""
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

    private var normalizedWebvpnCookie: String {
        var raw = manualWebvpnCookie.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.lowercased().hasPrefix("webvpn=") {
            raw = String(raw.dropFirst("webvpn=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw
    }

    private var isAwaitingNextStep: Bool {
        submittedChallengeID == challenge.id
    }

    private var canSubmit: Bool {
        if isSubmitting || isAwaitingNextStep { return false }
        if isBrowserOnlyChallenge {
            return !trimmedBrowserCallbackURL.isEmpty || !normalizedWebvpnCookie.isEmpty
        }
        return true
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
                        Text("Apple TV 无内置浏览器，请用手机扫码查看认证地址，或在电脑/手机端完成获取 Cookie 后填入配置")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if let qrImage = XDialTheme.makeQRCodeImage(from: browser.url) {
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

                        TextField("回调 Final URL", text: $browserCallbackURL)
                            .autocorrectionDisabled()
                        SecureField("webvpn Cookie（可选）", text: $manualWebvpnCookie)
                            .autocorrectionDisabled()
                        #else
                        Text("推荐使用内置安全网页完成 SSO 登录，系统将自动捕获 Cookie 与回调地址；也可使用系统浏览器并粘贴回调地址或 webvpn Cookie。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if let authURL = URL(string: browser.url) {
                            #if canImport(WebKit)
                            Button {
                                showEmbeddedWebAuth = true
                            } label: {
                                Label("内置安全网页登录（自动捕获 Cookie 与回调）", systemImage: "lock.shield")
                            }
                            .buttonStyle(.borderedProminent)
                            #endif

                            Button {
                                openURL(authURL)
                            } label: {
                                Label("在系统浏览器中打开", systemImage: "safari")
                            }
                        }

                        TextField("回调 Final URL", text: $browserCallbackURL)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                        SecureField("webvpn Cookie（外部浏览器可选）", text: $manualWebvpnCookie)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                        #endif
                    }
                }

                if !challenge.formFields.isEmpty {
                    Section("凭据输入") {
                        ForEach(challenge.formFields) { field in
                            formFieldRow(field)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(XDialTheme.failed)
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
                ToolbarItem(placement: .confirmationAction) {
                    Button((isSubmitting || isAwaitingNextStep) ? "提交中..." : "提交") {
                        Task { await submit() }
                    }
                    .disabled(!canSubmit)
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
                        onCaptured: { finalURL, cookies in
                            showEmbeddedWebAuth = false
                            Task {
                                await submitCapturedBrowserAuth(finalURL: finalURL, cookies: cookies)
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
        } else {
            TextField(title, text: binding)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
        }
    }

    private func syncChallengeState(resetExisting: Bool) {
        if resetExisting {
            fieldValues = [:]
            browserCallbackURL = ""
            manualWebvpnCookie = ""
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
            if let browser = challenge.browserRequest,
               (!trimmedBrowserCallbackURL.isEmpty || !normalizedWebvpnCookie.isEmpty) {
                let resolvedFinalURL = !trimmedBrowserCallbackURL.isEmpty
                    ? trimmedBrowserCallbackURL
                    : (browser.finalURL.isEmpty ? browser.url : browser.finalURL)
                let cookies: [(String, String)] = normalizedWebvpnCookie.isEmpty
                    ? []
                    : [("webvpn", normalizedWebvpnCookie)]
                try await onSubmitBrowserAuth(resolvedFinalURL, cookies, [])
            } else if isBrowserOnlyChallenge {
                errorMessage = "请先完成 SSO 登录，或输入回调 Final URL / webvpn Cookie"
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
    private func submitCapturedBrowserAuth(finalURL: String, cookies: [(String, String)]) async {
        let activeChallengeID = challenge.id
        browserCallbackURL = finalURL
        isSubmitting = true
        defer { isSubmitting = false }
        errorMessage = nil
        do {
            try await onSubmitBrowserAuth(finalURL, cookies, [])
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
    let onCaptured: (String, [(String, String)]) -> Void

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
    let onCaptured: (String, [(String, String)]) -> Void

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
    let onCaptured: (String, [(String, String)]) -> Void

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

@MainActor
private final class OpenConnectWebViewCoordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    private let authURL: URL
    private let browserRequest: OpenConnectBrowserRequestSnapshot
    private let onLoadingChanged: (Bool) -> Void
    private let onURLChanged: (String) -> Void
    private let onNavigationError: (String?) -> Void
    private let onCaptured: (String, [(String, String)]) -> Void

    private weak var webView: WKWebView?
    private weak var cookieStore: WKHTTPCookieStore?
    private var lastReloadToken: UUID?
    private var hasCompleted = false

    init(
        authURL: URL,
        browserRequest: OpenConnectBrowserRequestSnapshot,
        onLoadingChanged: @escaping (Bool) -> Void,
        onURLChanged: @escaping (String) -> Void,
        onNavigationError: @escaping (String?) -> Void,
        onCaptured: @escaping (String, [(String, String)]) -> Void
    ) {
        self.authURL = authURL
        self.browserRequest = browserRequest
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
        if matchesCallbackPrefix(urlString) {
            triggerCompletion(finalURLString: urlString)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onLoadingChanged(false)
        onNavigationError(nil)
        let urlString = webView.url?.absoluteString ?? ""
        if !urlString.isEmpty {
            onURLChanged(urlString)
            if matchesCallbackPrefix(urlString) {
                triggerCompletion(finalURLString: urlString)
                return
            }
        }
        evaluateCurrentCookies(currentURLString: urlString)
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
        if matchesCallbackPrefix(urlString) {
            triggerCompletion(finalURLString: urlString)
            return .cancel
        }
        return .allow
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in
            guard let self, !self.hasCompleted else { return }
            let urlString = self.webView?.url?.absoluteString ?? ""
            self.evaluateCurrentCookies(currentURLString: urlString)
        }
    }

    private func matchesCallbackPrefix(_ urlString: String) -> Bool {
        let lower = urlString.lowercased()
        return browserRequest.callbackURLPrefixes.contains { prefix in
            !prefix.isEmpty && lower.hasPrefix(prefix.lowercased())
        }
    }

    private func evaluateCurrentCookies(currentURLString: String) {
        guard !hasCompleted, let cookieStore else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.hasCompleted else { return }
            let cookies = await cookieStore.allCookies()
            if self.shouldCompleteWithCookies(cookies) {
                let resolvedURL = currentURLString.isEmpty
                    ? (self.browserRequest.finalURL.isEmpty ? self.authURL.absoluteString : self.browserRequest.finalURL)
                    : currentURLString
                self.finish(finalURLString: resolvedURL, cookies: cookies)
            }
        }
    }

    private func triggerCompletion(finalURLString: String) {
        guard !hasCompleted else { return }
        guard let cookieStore else {
            finish(finalURLString: finalURLString, cookies: [])
            return
        }
        Task { @MainActor [weak self] in
            guard let self, !self.hasCompleted else { return }
            let cookies = await cookieStore.allCookies()
            self.finish(finalURLString: finalURLString, cookies: cookies)
        }
    }

    private func shouldCompleteWithCookies(_ cookies: [HTTPCookie]) -> Bool {
        let presentNames = Set(
            cookies
                .filter { !$0.value.isEmpty }
                .map { $0.name.lowercased() }
        )
        guard !presentNames.isEmpty else { return false }

        let earlyNames = Set(browserRequest.earlyCookieNames.map { $0.lowercased() }.filter { !$0.isEmpty })
        if !earlyNames.isEmpty && !earlyNames.isDisjoint(with: presentNames) {
            return true
        }

        if browserRequest.callbackURLPrefixes.isEmpty {
            let requiredNames = Set(browserRequest.cookieNames.map { $0.lowercased() }.filter { !$0.isEmpty })
            if !requiredNames.isEmpty && requiredNames.isSubset(of: presentNames) {
                return true
            }
            if presentNames.contains("webvpn") {
                return true
            }
        }

        return false
    }

    private func finish(finalURLString: String, cookies: [HTTPCookie]) {
        guard !hasCompleted else { return }
        hasCompleted = true
        let captured = extractCapturedCookies(from: cookies, finalURLString: finalURLString)
        onCaptured(finalURLString, captured)
    }

    private func extractCapturedCookies(from cookies: [HTTPCookie], finalURLString: String) -> [(String, String)] {
        let allowedNames = Set(
            (browserRequest.cookieNames + browserRequest.earlyCookieNames)
                .map { $0.lowercased() }
                .filter { !$0.isEmpty }
        )
        let targetHost = (URL(string: finalURLString)?.host ?? authURL.host)?.lowercased()

        let filtered = cookies.filter { cookie in
            guard !cookie.value.isEmpty else { return false }
            if !allowedNames.isEmpty {
                return allowedNames.contains(cookie.name.lowercased())
            }
            guard let targetHost else { return true }
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            guard !domain.isEmpty else { return true }
            return targetHost == domain || targetHost.hasSuffix("." + domain)
        }

        var seen = Set<String>()
        var deduplicated: [(String, String)] = []
        for cookie in filtered {
            if seen.insert(cookie.name).inserted {
                deduplicated.append((cookie.name, cookie.value))
            }
        }
        return deduplicated
    }
}
#endif

// MARK: - TailscaleStatusSheet

public struct TailscaleStatusSheet: View {
    private let initialSnapshot: TailscaleRuntimeSnapshot
    private let liveSnapshotProvider: (() -> TailscaleRuntimeSnapshot?)?
    public let onSelectExitNode: (String) async throws -> Void
    public let onLogout: () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var actionError: String?
    @State private var showLogoutConfirmation = false

    public init(
        snapshot: TailscaleRuntimeSnapshot,
        onSelectExitNode: @escaping (String) async throws -> Void,
        onLogout: @escaping () async throws -> Void
    ) {
        self.initialSnapshot = snapshot
        self.liveSnapshotProvider = nil
        self.onSelectExitNode = onSelectExitNode
        self.onLogout = onLogout
    }

    public init(
        initialSnapshot: TailscaleRuntimeSnapshot,
        liveSnapshot: @escaping () -> TailscaleRuntimeSnapshot?,
        onSelectExitNode: @escaping (String) async throws -> Void,
        onLogout: @escaping () async throws -> Void
    ) {
        self.initialSnapshot = initialSnapshot
        self.liveSnapshotProvider = liveSnapshot
        self.onSelectExitNode = onSelectExitNode
        self.onLogout = onLogout
    }

    private var currentSnapshot: TailscaleRuntimeSnapshot {
        liveSnapshotProvider?() ?? initialSnapshot
    }

    private var exitNodeOptions: [TailscalePeerSnapshot] {
        currentSnapshot.peers.filter(\.isExitNodeOption)
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("节点状态") {
                    LabeledContent("端点", value: currentSnapshot.endpointTag)
                    LabeledContent("状态", value: currentSnapshot.stateText.isEmpty ? currentSnapshot.backendState : currentSnapshot.stateText)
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
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        showLogoutConfirmation = true
                    } label: {
                        Text("退出当前 Tailscale 登录")
                    }
                }

                if let actionError {
                    Section {
                        Text(actionError)
                            .foregroundStyle(XDialTheme.failed)
                    }
                }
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
                        Text(report.isFallback ? "兜底路由" : "规则命中")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (report.isFallback ? XDialTheme.connecting : XDialTheme.connected).opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(report.isFallback ? XDialTheme.connecting : XDialTheme.connected)
                    }

                    Divider()

                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        GridRow {
                            Text("当前场景").foregroundStyle(.secondary)
                            Text(scenarioName)
                        }
                        GridRow {
                            Text("出口线路").foregroundStyle(.secondary)
                            Text("\(report.routeTargetName) (\(report.routeTargetID))")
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
                                Text("命中条件").foregroundStyle(.secondary)
                                Text(cond).font(.callout.monospaced())
                            }
                        }
                        GridRow {
                            Text("DNS 视角").foregroundStyle(.secondary)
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
