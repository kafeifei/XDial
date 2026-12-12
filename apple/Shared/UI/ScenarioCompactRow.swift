import SwiftUI

/// The mark a scenario carries, one judgement for every platform: the Mac menu bar and the iPhone home
/// page (`ScenarioCompactRow`), the TV scenario cards (`title`).
public enum ScenarioMark: Sendable, Equatable {
    /// Not connected, picked for the next connection: ✓ ("当前" where a word is shown).
    case current
    /// What the connected tunnel runs: ● 运行中.
    case running
    /// Picked while connected, the tunnel still runs another until applied: 待应用.
    case pending

    /// `nil` for no mark. `appliedScenarioID`: what the tunnel runs (`AppStore.appliedScenarioID`); `nil`
    /// or empty when not known, the selected one is taken as running then.
    public init?(scenarioID: String, isSelected: Bool, appliedScenarioID: String?, phase: TunnelConnectionPhase) {
        guard phase.isConnected else {
            guard isSelected else { return nil }
            self = .current
            return
        }
        let applied = (appliedScenarioID ?? "").isEmpty ? nil : appliedScenarioID
        if applied.map({ $0 == scenarioID }) ?? isSelected {
            self = .running
        } else if isSelected {
            self = .pending
        } else {
            return nil
        }
    }

    public var title: String {
        switch self {
        case .current: "当前"
        case .running: "运行中"
        case .pending: "待应用"
        }
    }
}

/// One scenario as a compact row: icon, name and its mark (`ScenarioMark`), 28 points on the Mac (the
/// menu bar), 44 on the iPhone (the home page). Its rules and fallback exit are in the Mac's help only.
/// The TV has cards of its own.
public struct ScenarioCompactRow: View {
    public let scenario: XDialScenario
    /// Shown in the Mac's help.
    public let finalLineName: String
    public let isSelected: Bool
    public let appliedScenarioID: String?
    public let phase: TunnelConnectionPhase
    public let onSelect: () -> Void
    #if os(macOS)
    @State private var isHovered = false
    private static let height: CGFloat = 28
    #else
    private static let height: CGFloat = 44
    #endif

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

    public var body: some View {
        let mark = ScenarioMark(scenarioID: scenario.id, isSelected: isSelected, appliedScenarioID: appliedScenarioID, phase: phase)
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Image(systemName: ScenarioIconCatalog.symbolName(for: scenario))
                    .foregroundStyle(mark == .running ? XDialTheme.connected : isSelected ? XDialTheme.accent : .secondary)
                    .frame(width: 18)
                Text(scenario.name)
                    .lineLimit(1)
                Spacer(minLength: 8)
                switch mark {
                case .running?:
                    Circle()
                        .fill(XDialTheme.connected)
                        .frame(width: 7, height: 7)
                    Text(ScenarioMark.running.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .pending?:
                    Text(ScenarioMark.pending.title)
                        .font(.caption)
                        .foregroundStyle(XDialTheme.connecting)
                case .current?:
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(XDialTheme.accent)
                case nil:
                    EmptyView()
                }
            }
            #if os(macOS)
            .font(.callout)
            #endif
            .padding(.horizontal, 8)
            .frame(height: Self.height)
            #if os(macOS)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.07) : Color.clear)
            )
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The ✓ and the dot are images: VoiceOver reads the name, "运行中" / "待应用" as the value, and
        // "已选定" for the selected one (the ✓ while not connected), not the icon's symbol name.
        .accessibilityLabel(scenario.name)
        .accessibilityValue(mark.map { $0 == .current ? "" : $0.title } ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        #if os(macOS)
        .onHover { isHovered = $0 }
        .help("\(scenario.ruleCountSummary) · 兜底出口 \(finalLineName)\n"
            + (phase.isActive ? "立即切换，网络会短暂中断" : "选为下次连接的场景"))
        #endif
    }
}
