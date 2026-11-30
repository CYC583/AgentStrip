import AgentStripCore
import AppKit
import SwiftUI

/// How the agents are shown on screen.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case strip, mini, notch, dynamic, menubar
    var id: String { rawValue }
    var title: String {
        switch self {
        case .strip: "長條"
        case .mini: "迷你"
        case .notch: "瀏海"
        case .dynamic: "動態"
        case .menubar: "選單列"
        }
    }
    var detail: String {
        switch self {
        case .strip: "貼在任一邊緣的膠囊，額度環＋剩餘百分比"
        case .mini: "更小的膠囊，只佔一點點空間；可拖到任一邊"
        case .menubar: "顯示在 macOS 上方的選單列，不佔用畫面"
        case .notch: "圍繞 MacBook 瀏海，滑過展開；沒有瀏海的螢幕顯示在頂端中央"
        case .dynamic: "任一邊緣一排圖示加光暈，代理工作時變成機器人"
        }
    }
}

/// Appearance choices, shared by the strip, the notch and the settings page.
@MainActor
final class AppearanceSettings: ObservableObject {
    static let shared = AppearanceSettings()

    @Published var mode: AppearanceMode { didSet { UserDefaults.standard.set(mode.rawValue, forKey: "appearanceMode") } }
    @Published var showPercent: Bool { didSet { UserDefaults.standard.set(showPercent, forKey: "showPercent") } }
    @Published var theme: StripTheme { didSet { UserDefaults.standard.set(theme.rawValue, forKey: "stripTheme") } }
    @Published var size: StripSize { didSet { UserDefaults.standard.set(size.rawValue, forKey: "stripSize") } }
    /// How see-through the glass theme is (0.15 almost clear … 1 frosted).
    @Published var glassOpacity: Double { didSet { UserDefaults.standard.set(glassOpacity, forKey: "glassOpacity") } }

    private init() {
        let d = UserDefaults.standard
        mode = d.string(forKey: "appearanceMode").flatMap(AppearanceMode.init(rawValue:)) ?? .strip
        showPercent = d.object(forKey: "showPercent") as? Bool ?? true
        theme = d.string(forKey: "stripTheme").flatMap(StripTheme.init(rawValue:)) ?? .dark
        size = d.string(forKey: "stripSize").flatMap(StripSize.init(rawValue:)) ?? .medium
        glassOpacity = d.object(forKey: "glassOpacity") as? Double ?? 0.85
    }
}

/// What the ring shows: plan quota left, or purchased credits once the plan is used up.
struct QuotaDisplay {
    let fraction: Double?
    let color: Color
    let label: String?

    init(_ s: AgentSummary) {
        let planLeft = s.quota?.maxUsed.map { (100 - $0).rounded() }
        if (planLeft ?? 100) <= 0, let extra = s.quota?.extra {
            fraction = extra.fraction ?? 1
            color = extraColor
            label = extra.short
        } else if let left = planLeft {
            fraction = left / 100
            color = left == 0 ? usageColor(100) : remainingColor(left)
            label = "\(Int(left))%"
        } else {
            fraction = nil
            color = .white.opacity(0.3)
            label = nil
        }
    }
}

/// The agent's own logo; while it works it gently breathes, the way the strip always did.
struct PulsingIcon: View {
    let agent: AgentKind
    let working: Bool
    let size: CGFloat

    var body: some View {
        // Driven by the clock, not by implicit animation, so it can never drag the layout along with it.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !working)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 4.2
            AgentIcon(agent: agent, size: size)
                .scaleEffect(working ? 1 + 0.07 * sin(phase) : 1)
        }
    }
}

// MARK: - Dynamic mode

/// A row of agents along an edge with a soft glow behind each; working agents turn into robots.
struct DynamicView: View {
    @ObservedObject var store: HUDStore
    @ObservedObject var appearance = AppearanceSettings.shared
    let edge: StripEdge
    @State private var openDetail: AgentKind?

    var body: some View {
        let layout = edge.isVertical ? AnyLayout(VStackLayout(spacing: Layout.spacing)) : AnyLayout(HStackLayout(spacing: Layout.spacing))
        let size = Layout.windowSize(edge: edge, count: store.summaries.count)
        ZStack(alignment: edge.isVertical ? (edge == .left ? .bottomLeading : .bottomTrailing) : (edge == .top ? .top : .bottom)) {
            Color.clear
            VStack(spacing: 2) {
                if edge != .top { bubble.frame(height: Layout.bubbleZone - 2, alignment: .bottom) }
                layout {
                    ForEach(store.summaries) { s in
                        DynamicAgent(summary: s, showPercent: appearance.showPercent)
                            .onTapGesture { openDetail = openDetail == s.agent ? nil : s.agent }
                            .popover(isPresented: Binding(get: { openDetail == s.agent }, set: { if !$0 { openDetail = nil } })) {
                                DetailCard(summary: s, store: store)
                            }
                    }
                }
                .padding(Layout.pad)
                .contentShape(Rectangle())
                .contextMenu { StripMenu() }
                if edge == .top { bubble.frame(height: Layout.bubbleZone - 2, alignment: .top) }
            }
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder private var bubble: some View {
        if let b = store.bubble { BubbleLabel(bubble: b) } else { Color.clear.frame(width: 1, height: 1) }
    }
}

struct DynamicAgent: View {
    let summary: AgentSummary
    let showPercent: Bool

    var body: some View {
        let q = QuotaDisplay(summary)
        ZStack {
            // The glow: its colour is how much is left, its strength how busy the agent is.
            Circle().fill(q.color.opacity(summary.status == .idle ? 0.35 : 0.7))
                .frame(width: Layout.ring * 1.15, height: Layout.ring * 1.15)
                .blur(radius: 9)
            PulsingIcon(agent: summary.agent, working: summary.status == .working, size: Layout.ring - 8)
                .shadow(color: .black.opacity(0.4), radius: 2)
        }
        .frame(width: Layout.ring, height: Layout.ring)
        .overlay(alignment: .bottom) {
            if showPercent, let label = q.label {
                PercentLabel(text: label, color: q.color).offset(y: Layout.label)
            }
        }
        .padding(.bottom, Layout.label)
        .contentShape(Circle())
        .help(summary.agent.displayName)
    }
}

// MARK: - Notch mode

/// Sits around the MacBook notch: agents on the two "ears", a glow line under the notch, and a panel that
/// opens on hover with every agent's quota and status.
struct NotchView: View {
    @ObservedObject var store: HUDStore
    @ObservedObject var appearance = AppearanceSettings.shared
    let notchWidth: CGFloat
    let barHeight: CGFloat
    let onExpand: (Bool) -> Void
    @State private var expanded = false

    var body: some View {
        let half = (store.summaries.count + 1) / 2
        let left = Array(store.summaries.prefix(half)), right = Array(store.summaries.dropFirst(half))
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                HStack(spacing: 0) {
                    ear(left).frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 8)
                    Color.clear.frame(width: notchWidth)
                    HStack(spacing: 8) {
                        ear(right)
                        // Short notices sit inside the bar instead of below it.
                        if let b = store.bubble, !expanded {
                            Text(b.text).font(.system(size: 11, weight: .bold))
                                .foregroundStyle(b.urgent ? Color.orange : .white)
                                .lineLimit(1).fixedSize()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 8)
                }
                .frame(height: barHeight)
            }
            .frame(height: barHeight)
            if expanded { expandedPanel.transition(.opacity) }
        }
        // One black shape for the bar and the opened panel, so there is no seam between them;
        // it continues the notch out to both sides and only its lowest corners are rounded.
        .background(UnevenRoundedRectangle(bottomLeadingRadius: expanded ? 18 : 12, bottomTrailingRadius: expanded ? 18 : 12)
            .fill(Color.black))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onHover { inside in
            onExpand(inside)
            withAnimation(.spring(duration: 0.25)) { expanded = inside }
        }
        .contextMenu { StripMenu() }
    }

    private func ear(_ agents: [AgentSummary]) -> some View {
        HStack(spacing: 6) {
            ForEach(agents) { s in
                let q = QuotaDisplay(s)
                ZStack {
                    Circle().stroke(Color.white.opacity(0.12), lineWidth: 2)
                    if let f = q.fraction, f > 0 {
                        Circle().trim(from: 0, to: max(0.03, f)).stroke(q.color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    PulsingIcon(agent: s.agent, working: s.status == .working, size: barHeight - 14)
                }
                .frame(width: barHeight - 8, height: barHeight - 8)
                .help("\(s.agent.displayName) \(q.label ?? "")")
            }
        }
    }

    private var expandedPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(store.summaries) { s in
                let q = QuotaDisplay(s)
                HStack(spacing: 10) {
                    AgentIcon(agent: s.agent, size: 22)
                    Text(s.agent.displayName).font(.callout.weight(.semibold)).foregroundStyle(.white)
                    Text(statusText(s.status)).font(.caption).foregroundStyle(.white.opacity(0.6))
                    Spacer()
                    Text("24h \(Format.tokens(s.tokens24h.total))").font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.6))
                    Text(q.label ?? "—").font(.callout.monospacedDigit().weight(.bold)).foregroundStyle(q.color)
                        .frame(width: 56, alignment: .trailing)
                }
            }
            HStack {
                Button("打開 AgentStrip") { AppActions.openMain() }
                Spacer()
                Button("對話") { AppActions.openConversations() }
            }
            .buttonStyle(.link).font(.caption)
        }
        .padding(14)
    }

    private func statusText(_ s: SessionStatus) -> String {
        switch s { case .working: "工作中"; case .waiting: "等你"; case .idle: "閒置" }
    }
}

// MARK: - Shared pieces

struct BubbleLabel: View {
    let bubble: Bubble
    var body: some View {
        Text(bubble.text)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(bubble.urgent ? Color(red: 0.93, green: 0.42, blue: 0.20) : bubble.agent.color.opacity(0.92)))
            .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 0.5))
            .fixedSize()
            .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
    }
}

/// The right-click menu every appearance shares.
struct StripMenu: View {
    var body: some View {
        Button("打開 AgentStrip") { AppActions.openMain() }
        Button("對話紀錄") { AppActions.openConversations() }
        Button("連線與設定…") { AppActions.openSettings() }
        Menu("外觀") {
            ForEach(AppearanceMode.allCases) { m in
                Button((AppearanceSettings.shared.mode == m ? "✓ " : "") + m.title) { AppearanceSettings.shared.mode = m }
            }
        }
        Divider()
        Button("隱藏（從 Dock 或選單列可再打開）") { AppActions.hideStrip() }
        Button("結束 AgentStrip") { NSApp.terminate(nil) }
    }
}

/// The small "75%" under a ring.
struct PercentLabel: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
            .foregroundStyle(color)
            .fixedSize()
            .frame(height: Layout.label)
    }
}

enum StripTheme: String, CaseIterable, Identifiable {
    case dark, light, glass
    var id: String { rawValue }
    var title: String {
        switch self { case .dark: "深色"; case .light: "淺色"; case .glass: "玻璃" }
    }
}

enum StripSize: String, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var title: String {
        switch self { case .small: "小"; case .medium: "中"; case .large: "大" }
    }
    var scale: CGFloat {
        switch self { case .small: 0.82; case .medium: 1; case .large: 1.2 }
    }
}

/// The capsule behind the agents, in the chosen theme.
struct ThemedCapsule: View {
    @ObservedObject private var appearance = AppearanceSettings.shared
    var body: some View {
        switch appearance.theme {
        case .dark:
            Capsule().fill(Color.black.opacity(0.88)).overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
        case .light:
            Capsule().fill(Color.white.opacity(0.95)).overlay(Capsule().stroke(Color.black.opacity(0.12), lineWidth: 1))
        case .glass:
            // Real glass: blurs whatever is behind the window, not just the window itself.
            BehindWindowBlur().opacity(appearance.glassOpacity)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 0.8))
        }
    }
}

/// Menu-bar mode: one small ring per agent, drawn into the status item's image.
struct MenuBarRings: View {
    let summaries: [AgentSummary]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(summaries) { s in
                let q = QuotaDisplay(s)
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.2), lineWidth: 2)
                    if let f = q.fraction, f > 0 {
                        Circle().trim(from: 0, to: max(0.03, f)).stroke(q.color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    AgentIcon(agent: s.agent, size: 11)
                }
                .frame(width: 16, height: 16)
            }
        }
        .padding(.horizontal, 2)
    }
}

/// macOS's own frosted glass, blending with the desktop and windows behind the HUD.
struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Ring track and label colours that read well on each theme.
enum ThemeInk {
    @MainActor static var track: Color {
        AppearanceSettings.shared.theme == .light ? Color.black.opacity(0.1) : Color.white.opacity(0.18)
    }
}
