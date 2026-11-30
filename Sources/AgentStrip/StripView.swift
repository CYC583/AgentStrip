import AgentStripCore
import AppKit
import SwiftUI


/// Sizes shared by the view and the panel that hosts it.
enum Layout {
    /// Everything scales with the size chosen in 外觀; 迷你 is smaller still and has no labels.
    static var scale: CGFloat {
        let d = UserDefaults.standard
        let size = d.string(forKey: "stripSize").flatMap(StripSize.init(rawValue:))?.scale ?? 1
        return d.string(forKey: "appearanceMode") == AppearanceMode.mini.rawValue ? size * 0.62 : size
    }
    static var showsLabel: Bool {
        let d = UserDefaults.standard
        return d.string(forKey: "appearanceMode") != AppearanceMode.mini.rawValue && (d.object(forKey: "showPercent") as? Bool ?? true)
    }
    static var ring: CGFloat { 40 * scale }
    /// Height of the percentage written under each ring.
    static var label: CGFloat { showsLabel ? 12 : 0 }
    static var spacing: CGFloat { 8 * scale }
    static var pad: CGFloat { 8 * scale }
    static var thickness: CGFloat { ring + pad * 2 }
    static let bubbleZone: CGFloat = 30
    static var verticalWidth: CGFloat { max(ring + pad * 2, 96) }

    /// Along the strip each agent takes its ring, plus its label when the strip runs vertically.
    static func length(count: Int, vertical: Bool = false) -> CGFloat {
        let n = CGFloat(max(count, 1))
        return pad * 2 + n * (ring + (vertical ? label : 0)) + (n - 1) * spacing
    }

    static func windowSize(edge: StripEdge, count: Int) -> CGSize {
        edge.isVertical
            ? CGSize(width: verticalWidth, height: length(count: count, vertical: true) + bubbleZone)
            : CGSize(width: max(length(count: count), 120), height: thickness + label + bubbleZone)
    }
}

extension AgentKind {
    var color: Color { Color(red: rgb.0, green: rgb.1, blue: rgb.2) }
}

func usageColor(_ used: Double) -> Color {
    used >= 90 ? Color(red: 0.95, green: 0.33, blue: 0.30)
        : used >= 70 ? Color(red: 0.98, green: 0.78, blue: 0.25)
        : Color(red: 0.30, green: 0.85, blue: 0.45)
}

struct StripView: View {
    @ObservedObject var store: HUDStore
    let edge: StripEdge
    @State private var openDetail: AgentKind?

    var body: some View {
        let summaries = store.summaries
        ZStack(alignment: alignment) {
            Color.clear
            stack(summaries)
        }
        .frame(width: Layout.windowSize(edge: edge, count: summaries.count).width,
               height: Layout.windowSize(edge: edge, count: summaries.count).height)
    }

    private var alignment: Alignment {
        switch edge {
        case .left: .bottomLeading
        case .right: .bottomTrailing
        case .top: .top
        case .bottom: .bottom
        }
    }

    @ViewBuilder private func stack(_ summaries: [AgentSummary]) -> some View {
        if edge.isVertical {
            VStack(alignment: edge == .left ? .leading : .trailing, spacing: 2) {
                bubbleView.frame(height: Layout.bubbleZone - 2, alignment: .bottom)
                capsule(summaries)
            }
        } else {
            VStack(spacing: 2) {
                if edge == .bottom { bubbleView.frame(height: Layout.bubbleZone - 2, alignment: .bottom) }
                capsule(summaries)
                if edge == .top { bubbleView.frame(height: Layout.bubbleZone - 2, alignment: .top) }
            }
        }
    }

    @ViewBuilder private var bubbleView: some View {
        if let b = store.bubble {
            Text(b.text)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Capsule().fill(b.urgent ? Color(red: 0.93, green: 0.42, blue: 0.20) : b.agent.color.opacity(0.92)))
                .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 0.5))
                .fixedSize()
                .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }

    private func capsule(_ summaries: [AgentSummary]) -> some View {
        let layout = edge.isVertical ? AnyLayout(VStackLayout(spacing: Layout.spacing)) : AnyLayout(HStackLayout(spacing: Layout.spacing))
        return layout {
            ForEach(summaries) { s in
                AgentRing(summary: s, unread: store.completions.filter { $0.agent == s.agent }.count)
                    .onTapGesture { openDetail = openDetail == s.agent ? nil : s.agent }
                    .popover(isPresented: Binding(get: { openDetail == s.agent }, set: { if !$0 { openDetail = nil } }),
                             arrowEdge: popoverEdge) {
                        DetailCard(summary: s, store: store)
                    }
                    .help(tooltip(s))
            }
        }
        .padding(Layout.pad)
        .background(
            // No drop shadow: the window is exactly the capsule's size, so a shadow would be cut off at its edge.
            ThemedCapsule()
        )
        .contentShape(Capsule())
        .contextMenu { StripMenu() }
    }

    private var popoverEdge: SwiftUI.Edge {
        switch edge {
        case .left: .trailing
        case .right: .leading
        case .top: .bottom
        case .bottom: .top
        }
    }

    private func tooltip(_ s: AgentSummary) -> String {
        var parts = [s.agent.displayName]
        for w in s.quota?.windows ?? [] { parts.append("\(w.label) \(Int(w.usedPercent.rounded()))%") }
        parts.append("24h \(Format.tokens(s.tokens24h.total)) tokens")
        return parts.joined(separator: " · ")
    }
}

struct AgentRing: View {
    let summary: AgentSummary
    /// Finished turns not looked at yet; shown as a small green count instead of a card.
    var unread = 0
    @ObservedObject private var appearance = AppearanceSettings.shared

    var body: some View {
        // The ring is what is LEFT: a full ring is a fresh quota, a short one is nearly spent.
        let q = QuotaDisplay(summary)
        VStack(spacing: 0) {
            ZStack {
                if let f = q.fraction {
                    Circle().stroke(ThemeInk.track, lineWidth: 3.5)
                    if f > 0 {
                        Circle()
                            .trim(from: 0, to: max(0.03, f))
                            .stroke(q.color, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                } else {
                    // No quota reading yet: a dashed ring, so it reads as "unknown" rather than "empty".
                    Circle().stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                }
                PulsingIcon(agent: summary.agent, working: summary.status == .working, size: Layout.ring * 0.7)
                if unread > 0 {
                    Text("\(min(unread, 9))")
                        .font(.system(size: 8, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 13, height: 13)
                        .background(Circle().fill(Color(red: 0.20, green: 0.70, blue: 0.40)))
                        .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                        .offset(x: -14 * Layout.scale, y: -14 * Layout.scale)
                }
                if summary.status == .waiting {
                    Circle().fill(Color(red: 0.93, green: 0.42, blue: 0.20))
                        .frame(width: 13, height: 13)
                        .overlay(Text("!").font(.system(size: 9, weight: .black)).foregroundStyle(.white))
                        .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                        .offset(x: 14 * Layout.scale, y: -14 * Layout.scale)
                }
            }
            .frame(width: Layout.ring, height: Layout.ring)
            if Layout.showsLabel {
                PercentLabel(text: q.label ?? "—", color: q.label == nil ? .secondary : q.color)
                // Purchased balance (e.g. Grok Bot prepaid): always shown under the plan %, unless the ring already shows it.
                if let extra = summary.quota?.extra, q.label != extra.short {
                    Text(extra.short)
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(extraColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
        .contentShape(Rectangle())
        .transaction { $0.animation = nil } // the ring never animates its position
    }
}

struct DetailCard: View {
    let summary: AgentSummary
    var store: HUDStore? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let store { UnreadCompletions(store: store, agent: summary.agent) }
            group("額度") { quotaSection }
            group("近 24 小時用量") { tokenSection }
            group("Sessions") { sessionSection }
        }
        .padding(14)
        .frame(width: 340)
    }

    /// One calm, titled block per topic instead of dividers between everything.
    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }

    private var header: some View {
        HStack(spacing: 8) {
            AgentIcon(agent: summary.agent, size: 24)
            Text(summary.agent.displayName).font(.headline)
            Spacer()
            Text(statusText)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Capsule().fill(statusColor.opacity(0.18)))
                .foregroundStyle(statusColor)
        }
    }

    private var statusText: String {
        switch summary.status {
        case .working: "工作中"
        case .waiting: "等你核准"
        case .idle: "閒置"
        }
    }

    private var statusColor: Color {
        switch summary.status {
        case .working: .green
        case .waiting: .orange
        case .idle: .secondary
        }
    }

    @ViewBuilder private var quotaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(summary.quota?.windows ?? [], id: \.label) { w in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(w.label).font(.callout)
                        Spacer()
                        Text("\(Int(w.usedPercent.rounded()))%").font(.callout.monospacedDigit().weight(.semibold))
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.18))
                            Capsule().fill(usageColor(w.usedPercent))
                                .frame(width: max(4, geo.size.width * w.usedPercent / 100))
                        }
                    }
                    .frame(height: 6)
                    .accessibilityLabel("\(w.label) 已用 \(Int(w.usedPercent.rounded()))%")
                    if w.resetsAt != nil {
                        Text(Format.until(w.resetsAt)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if let extra = summary.quota?.extra {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(extra.label).font(.callout)
                        Spacer()
                        Text(extra.remaining).font(.callout.monospacedDigit().weight(.semibold)).foregroundStyle(extraColor)
                    }
                    if let f = extra.fraction {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.18))
                                Capsule().fill(extraColor).frame(width: max(4, geo.size.width * f))
                            }
                        }
                        .frame(height: 6)
                    }
                    Text((summary.quota?.maxUsed ?? 0) >= 100 ? "方案額度已用完，目前用加購額度" : "方案額度用完後會改用這筆")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let note = summary.quota?.note { Text(note).font(.caption).foregroundStyle(.secondary) }
            if summary.agent == .grok {
                Button("打開 Grok Bot 看餘額") { JumpBack.launch(bundleID: "com.anysphere.sand") }
                    .buttonStyle(.link).font(.caption)
            }
            if let error = summary.quota?.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            }
            if summary.quota == nil { Text("沒有額度資料").font(.caption).foregroundStyle(.secondary) }
            if summary.quota?.error != nil || ((summary.quota?.windows.isEmpty ?? true) && summary.quota?.note == nil) {
                HStack(spacing: 8) {
                    Button("連線") { AppActions.connect(summary.agent) }
                        .buttonStyle(.plain)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.accentColor))
                    Button("連線與設定…") { AppActions.openSettings() }
                        .buttonStyle(.link).font(.caption)
                }
            }
        }
    }

    private var tokenSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Spacer()
                Text("7 天 \(Format.tokens(summary.tokens7d.total))").font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Format.tokens(summary.tokens24h.total)).font(.title2.monospacedDigit().weight(.semibold))
                Text("tokens").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let cost = summary.cost24hUSD, cost > 0 {
                    Text(String(format: "≈ $%.2f", cost)).font(.callout.monospacedDigit())
                }
            }
            HourlyBars(values: summary.hourly, color: summary.agent.color).frame(height: 28)
        }
    }

    @ViewBuilder private var sessionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if summary.sessions.isEmpty {
                Text("沒有最近的 session").font(.callout).foregroundStyle(.secondary)
            }
            // Every session, scrollable, so nothing is hidden behind a count.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(summary.sessions.filter { (summary.sessionStats[$0.id]?.tokens.total ?? 0) > 0 || $0.status() != .idle }) { session in
                        SessionRow(session: session)
                    }
                }
                .padding(.trailing, 6)
            }
            .frame(maxHeight: min(CGFloat(summary.sessions.count) * 46, 280))
        }
    }
}

struct SessionRow: View {
    let session: SessionInfo
    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.title ?? session.projectName).font(.callout).lineLimit(1).truncationMode(.tail)
                HStack(spacing: 4) {
                    if session.cwd != nil {
                        Label(session.projectName, systemImage: "folder").labelStyle(.titleAndIcon)
                            .font(.caption2.weight(.medium)).foregroundStyle(.primary.opacity(0.75))
                    }
                    Text(Format.ago(session.lastActivity)).font(.caption2).foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            iconButton(copied ? "checkmark" : "doc.on.doc",
                       help: JumpBack.resumeCommand(session) == nil ? "複製 session ID" : "複製續聊指令") {
                JumpBack.copyResume(session)
                copied = true
            }
            let reachable = true
            iconButton("arrow.uturn.backward", help: "跳回這個 session") {
                JumpBack.focus(agent: session.agent, sessionID: session.id, terminal: session.terminal, cwd: session.cwd, app: session.app)
            }
            .disabled(!reachable)
            .opacity(reachable ? 1 : 0.35)
        }
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var dotColor: Color {
        switch session.status() {
        case .working: .green
        case .waiting: .orange
        case .idle: .gray
        }
    }
}

struct HourlyBars: View {
    let values: [Int]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let peak = max(values.max() ?? 0, 1)
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(values.indices, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(values[i] > 0 ? color.opacity(0.85) : Color.secondary.opacity(0.15))
                        .frame(height: max(2, geo.size.height * CGFloat(values[i]) / CGFloat(peak)))
                }
            }
        }
        .accessibilityLabel("過去 24 小時每小時 token 用量")
    }
}

enum JumpBack {
    /// Single-quotes a path for a POSIX shell.
    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func resumeCommand(_ s: SessionInfo) -> String? {
        let id = shellQuote(s.id)
        let resume: String
        switch s.agent {
        case .claude: resume = "claude --resume \(id)"
        case .codex: resume = "codex resume \(id)"
        case .copilot: resume = "copilot --resume \(id)"
        case .gemini, .grok: return nil
        }
        guard let cwd = s.cwd else { return resume }
        return "cd \(shellQuote(cwd)) && \(resume)"
    }

    static func copyResume(_ s: SessionInfo) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(resumeCommand(s) ?? s.id, forType: .string)
    }

    static func openTerminal(cwd: String?) {
        guard let cwd, FileManager.default.fileExists(atPath: cwd) else { return }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([URL(fileURLWithPath: cwd)], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Brings back the conversation itself, trying each step of the plan until one works:
    /// the agent's app (Codex opens the thread), a multiplexer pane, the exact terminal tab, the editor's project window.
    static func focus(agent: AgentKind, sessionID: String?, terminal: TerminalLocation?, cwd: String?, app: String?) {
        let steps = JumpPlan.steps(agent: agent, sessionID: sessionID, terminal: terminal, cwd: cwd, app: app)
        DispatchQueue.global(qos: .userInitiated).async {
            for step in steps where perform(step, host: terminal?.hostBundleID) { return }
        }
    }

    private static func perform(_ step: JumpStep, host: String?) -> Bool {
        switch step {
        case .openURL(let s):
            guard let url = URL(string: s), NSWorkspace.shared.urlForApplication(toOpen: url) != nil else { return false }
            return NSWorkspace.shared.open(url)
        case .itermSession(let id):
            return runAppleScript("""
            tell application "iTerm2"
              repeat with w in windows
                repeat with t in tabs of w
                  repeat with s in sessions of t
                    if unique id of s is "\(id)" then
                      select w
                      select t
                      select s
                      activate
                      return true
                    end if
                  end repeat
                end repeat
              end repeat
            end tell
            return false
            """)
        case .terminalTab(let tty):
            return runAppleScript("""
            tell application "Terminal"
              repeat with w in windows
                repeat with t in tabs of w
                  if tty of t is "\(tty)" then
                    set selected of t to true
                    set index of w to 1
                    activate
                    return true
                  end if
                end repeat
              end repeat
            end tell
            return false
            """)
        case .cli(let tool, let args):
            // Only tools already on the user's PATH; nothing is installed. Arguments are passed, never interpolated.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", #"command -v "$0" >/dev/null && exec "$0" "$@""#, tool] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return false }
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return false }
            if let host { DispatchQueue.main.async { _ = activate(bundleID: host) } }
            return true
        case .openFolder(let bundleID, let path):
            guard FileManager.default.fileExists(atPath: path),
                  let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
            NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
            return true
        case .activate(let bundleID):
            return DispatchQueue.main.sync { activate(bundleID: bundleID) || launch(bundleID: bundleID) }
        case .terminalAtFolder(let path):
            DispatchQueue.main.async { openTerminal(cwd: path) }
            return true
        }
    }

    @discardableResult
    static func launch(bundleID: String) -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    static func matches(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }

    @discardableResult
    static func activate(bundleID: String) -> Bool {
        guard matches(bundleID, #"^[A-Za-z0-9.-]{3,200}$"#),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return false }
        return app.activate()
    }

    /// Values interpolated into scripts are checked against strict patterns first.
    static func runAppleScript(_ source: String) -> Bool {
        if !Thread.isMainThread { return DispatchQueue.main.sync { runAppleScript(source) } }
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil && result?.booleanValue == true
    }
}

/// Purchased credits are shown in blue so they never read as plan quota.
let extraColor = Color(red: 0.38, green: 0.62, blue: 1.0)

/// Green while plenty is left, yellow under 30%, red under 10%.
func remainingColor(_ remaining: Double) -> Color { usageColor(100 - remaining) }

/// The agent's own app icon when its desktop app is installed, otherwise a monogram.
struct AgentIcon: View {
    let agent: AgentKind
    let size: CGFloat

    static let bundleIDs: [AgentKind: String] = [
        .claude: "com.anthropic.claudefordesktop",
        .codex: "com.openai.codex",
        .gemini: "com.google.GeminiMacOS",
        .grok: "com.anysphere.sand",
        .copilot: "com.github.GitHubClient",
    ]

    static let cache: [AgentKind: NSImage] = {
        var icons: [AgentKind: NSImage] = [:]
        for (agent, id) in bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                icons[agent] = NSWorkspace.shared.icon(forFile: url.path)
            }
        }
        return icons
    }()

    var body: some View {
        ZStack {
            Circle().fill(Color(white: 0.13))
            if let icon = Self.cache[agent] {
                // App icons carry transparent margins; scale up so the artwork fills the circle.
                Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
                    .scaleEffect(1.22)
                    .clipShape(Circle())
            } else {
                Text(agent.monogram)
                    .font(.system(size: size * 0.5, weight: .heavy, design: .rounded))
                    .foregroundStyle(agent.color)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(agent.displayName)
    }
}

/// Finished turns of one agent, shown at the top of its detail card (the strip only shows a count).
struct UnreadCompletions: View {
    @ObservedObject var store: HUDStore
    let agent: AgentKind

    var body: some View {
        let items = store.completions.filter { $0.agent == agent }
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("剛完成").font(.caption.weight(.semibold)).foregroundStyle(.green)
                    Spacer()
                    Button("全部標為已讀") { items.forEach(store.dismiss) }.buttonStyle(.link).font(.caption)
                }
                ForEach(items) { c in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(c.project).font(.callout.weight(.semibold)).lineLimit(1)
                            Text(Format.ago(c.at)).font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Button { store.dismiss(c) } label: { Image(systemName: "xmark").font(.caption2) }
                                .buttonStyle(.borderless).accessibilityLabel("標為已讀")
                        }
                        if let m = c.message { Text(m).font(.caption).lineLimit(3).foregroundStyle(.secondary) }
                        Button("回到 session") { store.open(c) }.buttonStyle(.link).font(.caption)
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.1)))
                }
            }
            Divider()
        }
    }
}
