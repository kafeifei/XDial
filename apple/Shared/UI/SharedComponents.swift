import CoreImage.CIFilterBuiltins
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - Design Tokens & Formatters

public enum XDialTheme {
    public static let accent = Color(red: 0.14, green: 0.45, blue: 0.88)
    public static let connected = Color(red: 0.14, green: 0.67, blue: 0.44)
    public static let connecting = Color(red: 0.86, green: 0.58, blue: 0.12)
    public static let failed = Color(red: 0.84, green: 0.25, blue: 0.26)
    public static let muted = Color.secondary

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
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: max(0, bytes))
    }
}

// MARK: - ScenarioOrbCard

public struct ScenarioOrbCard: View {
    public let scenario: XDialScenario
    public let finalLineName: String
    public let isSelected: Bool
    public let phase: TunnelConnectionPhase
    public let onSelect: () -> Void

    public init(
        scenario: XDialScenario,
        finalLineName: String,
        isSelected: Bool,
        phase: TunnelConnectionPhase,
        onSelect: @escaping () -> Void
    ) {
        self.scenario = scenario
        self.finalLineName = finalLineName
        self.isSelected = isSelected
        self.phase = phase
        self.onSelect = onSelect
    }

    private var activeColor: Color {
        guard isSelected else { return .secondary }
        return phase.isActive ? XDialTheme.phaseColor(phase) : XDialTheme.accent
    }

    public var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(activeColor.opacity(isSelected ? 0.16 : 0.08))
                        .frame(width: 44, height: 44)
                    Circle()
                        .strokeBorder(activeColor.opacity(isSelected ? 0.7 : 0.2), lineWidth: isSelected ? 2 : 1)
                        .frame(width: 44, height: 44)
                    Image(systemName: scenario.icon?.isEmpty == false ? scenario.icon! : "globe")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isSelected ? activeColor : .primary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(scenario.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isSelected {
                            Text(phase.isConnected ? "运行中" : "当前")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(activeColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(activeColor)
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
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isSelected ? activeColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.5 : 1)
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
            Label {
                Text(XDialTheme.formatRate(traffic.downlinkBytesPerSecond))
                    .monospacedDigit()
            } icon: {
                Image(systemName: "arrow.down")
                    .foregroundStyle(XDialTheme.connected)
            }

            Label {
                Text(XDialTheme.formatRate(traffic.uplinkBytesPerSecond))
                    .monospacedDigit()
            } icon: {
                Image(systemName: "arrow.up")
                    .foregroundStyle(XDialTheme.accent)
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
        .background(.ultraThinMaterial, in: Capsule())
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
    public let onSubmitBrowserFinalURL: (String) async throws -> Void
    public let onCancel: () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var fieldValues: [String: String] = [:]
    @State private var browserCallbackURL: String = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    public init(
        endpointTag: String,
        challenge: OpenConnectAuthChallengeSnapshot,
        onSubmitForm: @escaping ([String: String]) async throws -> Void,
        onSubmitBrowserFinalURL: @escaping (String) async throws -> Void,
        onCancel: @escaping () async throws -> Void
    ) {
        self.endpointTag = endpointTag
        self.challenge = challenge
        self.onSubmitForm = onSubmitForm
        self.onSubmitBrowserFinalURL = onSubmitBrowserFinalURL
        self.onCancel = onCancel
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
                        Text("请在浏览器完成登录，若未自动回调请粘贴最终回调地址。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if let url = URL(string: browser.url) {
                            Button {
                                openURL(url)
                            } label: {
                                Label("在浏览器打开登录页面", systemImage: "safari")
                            }
                        }

                        TextField("回调 Final URL", text: $browserCallbackURL)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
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
                    Button(isSubmitting ? "提交中..." : "提交") {
                        Task { await submit() }
                    }
                    .disabled(isSubmitting)
                }
            }
            .onAppear {
                for field in challenge.formFields {
                    let key = field.submissionKey.isEmpty ? field.name : field.submissionKey
                    if fieldValues[key] == nil {
                        fieldValues[key] = field.value
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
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

    private func submit() async {
        isSubmitting = true
        defer { isSubmitting = false }
        errorMessage = nil
        do {
            if challenge.browserRequest != nil && !browserCallbackURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await onSubmitBrowserFinalURL(browserCallbackURL.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                try await onSubmitForm(fieldValues)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - TailscaleStatusSheet

public struct TailscaleStatusSheet: View {
    public let snapshot: TailscaleRuntimeSnapshot
    public let onSelectExitNode: (String) async throws -> Void
    public let onLogout: () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var actionError: String?

    public init(
        snapshot: TailscaleRuntimeSnapshot,
        onSelectExitNode: @escaping (String) async throws -> Void,
        onLogout: @escaping () async throws -> Void
    ) {
        self.snapshot = snapshot
        self.onSelectExitNode = onSelectExitNode
        self.onLogout = onLogout
    }

    private var exitNodeOptions: [TailscalePeerSnapshot] {
        snapshot.peers.filter(\.isExitNodeOption)
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("节点状态") {
                    LabeledContent("端点", value: snapshot.endpointTag)
                    LabeledContent("状态", value: snapshot.stateText.isEmpty ? snapshot.backendState : snapshot.stateText)
                    if let networkName = snapshot.networkName {
                        LabeledContent("Tailnet", value: networkName)
                    }
                    if let suffix = snapshot.magicDNSSuffix {
                        LabeledContent("MagicDNS", value: suffix)
                    }
                    if let selfPeer = snapshot.selfPeer, !selfPeer.tailscaleIPs.isEmpty {
                        LabeledContent("本机 IP", value: selfPeer.tailscaleIPs.joined(separator: ", "))
                    }
                }

                if let authURLString = snapshot.authURL, let url = URL(string: authURLString) {
                    Section("需要登录授权") {
                        #if !os(tvOS)
                        Button {
                            openURL(url)
                        } label: {
                            Label("打开 Tailscale 登录链接", systemImage: "person.badge.key")
                        }
                        #endif

                        if let qrImage = makeQRCodeImage(from: authURLString) {
                            HStack {
                                Spacer()
                                qrImage
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 156, height: 156)
                                    .padding(8)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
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
                                if snapshot.exitNode == nil {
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
                                    if snapshot.exitNode?.stableID == peer.stableID {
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
                        Task {
                            do {
                                try await onLogout()
                                dismiss()
                            } catch {
                                actionError = error.localizedDescription
                            }
                        }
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
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }

    private func selectExitNode(_ stableID: String) async {
        actionError = nil
        do {
            try await onSelectExitNode(stableID)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func makeQRCodeImage(from string: String) -> Image? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        #if os(macOS)
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
        return Image(nsImage: nsImage)
        #else
        let uiImage = UIImage(cgImage: cgImage)
        return Image(uiImage: uiImage)
        #endif
    }
}

// MARK: - ExplainInspectorView

public struct ExplainInspectorView: View {
    public let scenarioName: String
    public let onExplain: (String) throws -> ExplainReport

    @State private var targetInput = ""
    @State private var report: ExplainReport?
    @State private var errorMessage: String?

    public init(
        scenarioName: String,
        onExplain: @escaping (String) throws -> ExplainReport
    ) {
        self.scenarioName = scenarioName
        self.onExplain = onExplain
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

                Button("归因分析") {
                    runExplain()
                }
                .buttonStyle(.borderedProminent)
                .disabled(targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    private func runExplain() {
        let trimmed = targetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil
        do {
            report = try onExplain(trimmed)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
