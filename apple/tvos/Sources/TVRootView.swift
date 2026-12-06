import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

public struct TVRootView: View {
    @Bindable var store: AppStore

    @State private var selectedTab: TVTab = .dashboard
    @State private var showOpenConnectSheet = false
    @State private var inspectingTailscale: TailscaleRuntimeSnapshot?
    @State private var subscriptionName = ""
    @State private var subscriptionURL = ""
    @State private var actionError: String?

    enum TVTab: Hashable {
        case dashboard
        case subscriptions
        case diagnostics
    }

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            dashboardTab
                .tabItem {
                    Label("连接", systemImage: "dial.high.fill")
                }
                .tag(TVTab.dashboard)

            subscriptionsTab
                .tabItem {
                    Label("订阅与配置", systemImage: "square.and.arrow.down")
                }
                .tag(TVTab.subscriptions)

            diagnosticsTab
                .tabItem {
                    Label("诊断与设置", systemImage: "stethoscope")
                }
                .tag(TVTab.diagnostics)
        }
        .sheet(isPresented: $showOpenConnectSheet) {
            if let challenge = store.activeOpenConnectChallenge {
                OpenConnectAuthSheet(
                    endpointTag: challenge.endpointTag,
                    challenge: challenge.challenge,
                    onSubmitForm: { values in
                        try await store.submitOpenConnectForm(
                            endpointTag: challenge.endpointTag,
                            challengeID: challenge.challenge.id,
                            values: values
                        )
                    },
                    onSubmitBrowserFinalURL: { finalURL in
                        try await store.submitOpenConnectBrowserResult(
                            endpointTag: challenge.endpointTag,
                            challengeID: challenge.challenge.id,
                            finalURL: finalURL
                        )
                    },
                    onCancel: {
                        try await store.cancelOpenConnectAuth(
                            endpointTag: challenge.endpointTag,
                            challengeID: challenge.challenge.id
                        )
                    }
                )
            }
        }
        .sheet(item: $inspectingTailscale) { snapshot in
            TailscaleStatusSheet(
                snapshot: snapshot,
                onSelectExitNode: { stableID in
                    try await store.setTailscaleExitNode(endpointTag: snapshot.endpointTag, stableID: stableID)
                },
                onLogout: {
                    try await store.tailscaleLogout(endpointTag: snapshot.endpointTag)
                }
            )
        }
    }

    // MARK: - 1. Dashboard Tab

    private var dashboardTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                heroBanner

                if let err = actionError ?? store.lastError {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(XDialTheme.failed)
                        Text(err)
                            .font(.callout)
                        Spacer()
                        Button("关闭") {
                            actionError = nil
                            store.clearError()
                        }
                    }
                    .padding(20)
                    .background(XDialTheme.failed.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }

                if let challenge = store.activeOpenConnectChallenge {
                    Button {
                        showOpenConnectSheet = true
                    } label: {
                        HStack(spacing: 16) {
                            Image(systemName: "key.fill")
                                .font(.title2)
                                .foregroundStyle(XDialTheme.connecting)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("OpenConnect 需要输入认证凭据")
                                    .font(.headline)
                                Text(challenge.challenge.message.isEmpty ? challenge.endpointTag : challenge.challenge.message)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("打开认证")
                                .font(.callout.weight(.semibold))
                        }
                        .padding(22)
                    }
                    .buttonStyle(.card)
                }

                if let tsAuth = store.tailscaleEndpoints.first(where: { $0.authURL != nil }) {
                    tailscaleLargeQRCodeCard(tsAuth)
                }

                // Scenarios Grid
                VStack(alignment: .leading, spacing: 18) {
                    Text("网络场景")
                        .font(.title3.weight(.semibold))

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 24)], spacing: 24) {
                        ForEach(store.library.scenarios) { scenario in
                            let isSelected = scenario.id == store.activeScenarioID
                            Button {
                                Task { await handleScenarioTap(scenario, isSelected: isSelected) }
                            } label: {
                                tvScenarioCardContent(scenario, isSelected: isSelected)
                            }
                            .buttonStyle(.card)
                        }
                    }
                }
                .focusSection()

                // Groups & Latency
                if !store.runtimeGroups.isEmpty || !store.library.groups.isEmpty {
                    tvGroupsSection
                        .focusSection()
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
        }
    }

    private var heroBanner: some View {
        let phaseColor = XDialTheme.phaseColor(store.connectionPhase)
        return HStack(spacing: 28) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(phaseColor)
                        .frame(width: 14, height: 14)
                    Text(store.connectionPhase.localizedLabel)
                        .font(.headline)
                        .foregroundStyle(phaseColor)
                }

                Text(store.activeScenario?.name ?? "默认直连")
                    .font(.largeTitle.bold())

                if store.connectionPhase.isConnected || store.traffic.trafficAvailable {
                    TrafficRateBadge(traffic: store.traffic, compact: false)
                } else {
                    Text("使用 Siri Remote 选中下方场景卡片即可一键连接或热切换")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                Task { await togglePrimaryConnection() }
            } label: {
                Label(
                    store.connectionPhase.isActive ? "断开连接" : "立即连接",
                    systemImage: store.connectionPhase.isActive ? "stop.fill" : "play.fill"
                )
                .font(.headline)
                .padding(.horizontal, 26)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(store.connectionPhase.isActive ? XDialTheme.failed : XDialTheme.accent)
            .disabled(store.isBusy)
        }
        .padding(28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(phaseColor.opacity(0.45), lineWidth: 2)
        )
    }

    private func tvScenarioCardContent(_ scenario: XDialScenario, isSelected: Bool) -> some View {
        let activeColor = isSelected
            ? (store.connectionPhase.isActive ? XDialTheme.phaseColor(store.connectionPhase) : XDialTheme.accent)
            : Color.secondary
        return HStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(activeColor.opacity(isSelected ? 0.2 : 0.1))
                    .frame(width: 64, height: 64)
                Image(systemName: scenario.icon?.isEmpty == false ? scenario.icon! : "globe")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(isSelected ? activeColor : .primary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(scenario.name)
                        .font(.title3.weight(.semibold))
                    if isSelected {
                        Text(store.connectionPhase.isConnected ? "运行中" : "当前")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(activeColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(activeColor)
                    }
                }
                Text("\(scenario.rules.filter(\.isEnabled).count) 条规则 · 兜底 \(store.library.displayName(forTargetID: scenario.finalLineID))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tailscaleLargeQRCodeCard(_ snapshot: TailscaleRuntimeSnapshot) -> some View {
        HStack(spacing: 32) {
            if let authURL = snapshot.authURL, let qrImage = makeQRCode(from: authURL) {
                qrImage
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 240, height: 240)
                    .padding(14)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 12) {
                Label("Tailscale 扫码登录授权", systemImage: "qrcode")
                    .font(.title2.bold())
                Text("请使用手机相机扫描左侧二维码完成设备授权（端点：\(snapshot.endpointTag)）。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let authURL = snapshot.authURL {
                    Text(authURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Button("查看 Tailscale 详情与 Exit Node") {
                    inspectingTailscale = snapshot
                }
                .buttonStyle(.bordered)
            }
            Spacer()
        }
        .padding(26)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var tvGroupsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("线路组选线与测速")
                .font(.title3.weight(.semibold))

            if !store.runtimeGroups.isEmpty {
                ForEach(store.runtimeGroups) { group in
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text(store.library.displayName(forTargetID: group.tag))
                                .font(.headline)
                            Text(group.type)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                Task { try? await store.triggerURLTest(groupTag: group.tag) }
                            } label: {
                                Label("一键测速", systemImage: "bolt.horizontal")
                            }
                            .buttonStyle(.bordered)
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 18)], spacing: 18) {
                            ForEach(group.members) { member in
                                Button {
                                    Task {
                                        try? await store.selectOutbound(groupTag: group.tag, outboundTag: member.tag)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: group.selected == member.tag ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(group.selected == member.tag ? XDialTheme.accent : .secondary)
                                        Text(store.library.displayName(forTargetID: member.tag))
                                            .lineLimit(1)
                                        Spacer()
                                        LineLatencyBadge(delayMS: member.urlTestDelayMS)
                                    }
                                    .padding(18)
                                }
                                .buttonStyle(.card)
                                .disabled(!group.selectable)
                            }
                        }
                    }
                    .padding(22)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            } else {
                ForEach(store.library.groups) { group in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.name)
                                .font(.headline)
                            Text("模式：\(group.mode) · 成员 \(group.members?.count ?? 0)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("连接后可用遥控器选线")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
        }
    }

    // MARK: - 2. Subscriptions & Config Tab

    private var subscriptionsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("导入远程订阅")
                        .font(.title3.weight(.semibold))

                    HStack(spacing: 16) {
                        TextField("来源名称（例如 公司 / 机场）", text: $subscriptionName)
                        TextField("订阅 URL（https://...）", text: $subscriptionURL)
                            .autocorrectionDisabled()
                        Button(store.isBusy ? "导入中..." : "导入") {
                            Task { await importSubscription() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.isBusy || subscriptionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || subscriptionURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                VStack(alignment: .leading, spacing: 14) {
                    Text("已导入来源 (\(store.library.sources.count)) · 线路 (\(store.library.lines.count))")
                        .font(.title3.weight(.semibold))

                    if store.library.sources.isEmpty {
                        Text("暂无外部订阅来源，请使用上方输入框或 iPhone 连续互通键盘输入订阅地址。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.library.sources) { source in
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(source.name)
                                        .font(.headline)
                                    if let url = source.url {
                                        Text(url)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                if source.url?.isEmpty == false {
                                    Button("刷新") {
                                        Task {
                                            do {
                                                _ = try await store.refreshSubscription(sourceID: source.id)
                                            } catch {
                                                actionError = error.localizedDescription
                                            }
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(18)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                }

                if !store.tailscaleEndpoints.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Tailscale 端点")
                            .font(.title3.weight(.semibold))
                        ForEach(store.tailscaleEndpoints) { ts in
                            Button {
                                inspectingTailscale = ts
                            } label: {
                                HStack {
                                    Text(ts.endpointTag)
                                    Spacer()
                                    Text(ts.stateText.isEmpty ? ts.backendState : ts.stateText)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(18)
                            }
                            .buttonStyle(.card)
                        }
                    }
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
        }
    }

    // MARK: - 3. Diagnostics & Settings Tab

    private var diagnosticsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("路由与 DNS 归因分析 (Explain)")
                        .font(.title3.weight(.semibold))
                    ExplainInspectorView(scenarioName: store.activeScenario?.name ?? "默认") { target in
                        try store.explain(target: target)
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                VStack(alignment: .leading, spacing: 14) {
                    Text("网络设置与身份")
                        .font(.title3.weight(.semibold))
                    Picker("IPv6 策略", selection: Binding(
                        get: { store.library.settings.ipv6Mode ?? "auto" },
                        set: { next in try? store.updateSettings { $0.ipv6Mode = next } }
                    )) {
                        Text("自动 (auto)").tag("auto")
                        Text("优先 IPv4").tag("prefer_ipv4")
                        Text("仅 IPv4").tag("ipv4_only")
                    }
                    HStack {
                        Text("Bundle ID").foregroundStyle(.secondary)
                        Spacer()
                        Text(BuildIdentity.appBundleID)
                    }
                    HStack {
                        Text("Tunnel ID").foregroundStyle(.secondary)
                        Spacer()
                        Text(BuildIdentity.tunnelBundleID)
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("实时运行日志")
                            .font(.title3.weight(.semibold))
                        Spacer()
                        Button("清空") {
                            store.commandStreams.clearLogs()
                        }
                        .buttonStyle(.bordered)
                    }
                    if store.logs.isEmpty {
                        Text("暂无运行日志")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.logs.suffix(40).reversed()) { entry in
                            Text("[\(entry.timestamp.formatted(date: .omitted, time: .standard))] \(entry.message)")
                                .font(.caption.monospaced())
                        }
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 32)
        }
    }

    // MARK: - Helpers

    private func togglePrimaryConnection() async {
        actionError = nil
        do {
            try await store.toggleConnection()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func handleScenarioTap(_ scenario: XDialScenario, isSelected: Bool) async {
        actionError = nil
        do {
            if isSelected && store.connectionPhase.isActive {
                await store.disconnect()
            } else if store.connectionPhase.isActive {
                try await store.switchScenario(scenario.id)
            } else {
                try await store.connect(scenarioID: scenario.id)
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func importSubscription() async {
        actionError = nil
        do {
            _ = try await store.importSubscription(
                fromURL: subscriptionURL.trimmingCharacters(in: .whitespacesAndNewlines),
                name: subscriptionName.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            subscriptionName = ""
            subscriptionURL = ""
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func makeQRCode(from string: String) -> Image? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return Image(uiImage: UIImage(cgImage: cgImage))
    }
}
