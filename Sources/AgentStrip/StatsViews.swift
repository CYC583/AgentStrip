import AgentStripCore
import AppKit
import Charts
import SwiftUI
import UniformTypeIdentifiers

enum StatsRange: String, CaseIterable, Identifiable {
    case day = "24 小時", week = "7 天", month = "30 天"
    var id: String { rawValue }
}

// MARK: - Overview

struct OverviewView: View {
    @ObservedObject var store: HUDStore
    @State private var range: StatsRange = .week

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 10) {
                    Text("總覽").font(.largeTitle.weight(.bold))
                    if !store.scanned {
                        ProgressView().controlSize(.small)
                        Text("讀取各代理的紀錄中…").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $range) { ForEach(StatsRange.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented).frame(width: 240)
                    Button { exportCSV() } label: { Label("匯出 CSV", systemImage: "square.and.arrow.up") }
                }
                totals
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 12)], spacing: 12) {
                    ForEach(store.summaries) { s in AgentQuotaCard(store: store, summary: s, range: range) }
                }
                section(range == .month ? "近 30 天每日用量" : "近 7 天每日用量") { dailyChart }
                section("活動熱度（近 7 天，每小時）") { ActivityHeatmap(summaries: store.summaries) }
                section("模型（\(range == .month ? "30 天" : "7 天")）") { modelTable }
                Text("成本是照各家公開 API 定價換算的等值金額（≈），用來比較用量；訂閱方案實際不會這樣收費。Grok 用的是它紀錄裡的實際花費。定價表每天自動更新。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func tokens(_ s: AgentSummary) -> TokenCounts {
        switch range { case .day: s.tokens24h; case .week: s.tokens7d; case .month: s.tokens30d }
    }

    private func cost(_ s: AgentSummary) -> Double? {
        switch range { case .day: s.cost24h; case .week: s.cost7d; case .month: s.cost30d }
    }

    private var totals: some View {
        let all = store.summaries.map(tokens).reduce(TokenCounts(), +)
        let costs = store.summaries.compactMap(cost)
        let working = store.summaries.flatMap(\.sessions).filter { $0.status() == .working }.count
        return HStack(spacing: 12) {
            stat("Tokens", Format.tokens(all.total), range.rawValue)
            stat("成本", costs.isEmpty ? "—" : Format.usd(costs.reduce(0, +)), range.rawValue)
            stat("快取命中率", Format.percent(cacheHitRate(all)), "越高越省")
            stat("工作中", "\(working)", "個 session")
            stat("等你處理", "\(store.pending.count + store.mesh.approvals.count)", "個請求")
        }
    }

    private func stat(_ title: String, _ value: String, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.monospacedDigit().weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Text(unit).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
    }

    private struct DayPoint: Identifiable {
        let id = UUID()
        let day: Date
        let agent: String
        let tokens: Int
    }

    private var dailyChart: some View {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let month = range == .month
        let points = store.summaries.flatMap { s in
            (month ? s.daily30 : s.daily).enumerated().map { i, v in
                DayPoint(day: cal.date(byAdding: .day, value: i - (month ? 29 : 6), to: today)!, agent: s.agent.displayName, tokens: v)
            }
        }
        return Chart(points) { p in
            BarMark(x: .value("日期", p.day, unit: .day), y: .value("Tokens", p.tokens))
                .foregroundStyle(by: .value("代理", p.agent))
        }
        .chartForegroundStyleScale(domain: store.summaries.map(\.agent.displayName), range: store.summaries.map(\.agent.color))
        .chartYAxis { AxisMarks { v in
            AxisGridLine()
            AxisValueLabel { if let n = v.as(Int.self) { Text(Format.tokens(n)) } }
        } }
        .frame(height: 220)
    }

    private var modelTable: some View {
        let month = range == .month
        let rows = store.summaries.flatMap { s in
            (month ? s.models30d : s.models7d).map { (agent: s.agent, model: $0.key, tokens: $0.value, cost: s.costByModel30d[$0.key]) }
        }
        .filter { $0.tokens > 0 }
        .sorted { $0.tokens > $1.tokens }
        let total = max(1, rows.map(\.tokens).reduce(0, +))
        return VStack(spacing: 0) {
            HStack {
                Text("模型").frame(maxWidth: .infinity, alignment: .leading)
                Text("占比").frame(width: 170, alignment: .leading)
                Text("Tokens").frame(width: 80, alignment: .trailing)
                Text("30 天成本").frame(width: 90, alignment: .trailing)
            }
            .font(.caption).foregroundStyle(.secondary).padding(.bottom, 6)
            ForEach(Array(rows.prefix(15).enumerated()), id: \.offset) { _, r in
                HStack(spacing: 10) {
                    AgentIcon(agent: r.agent, size: 18)
                    Text(r.model).font(.callout.monospaced()).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        GeometryReader { geo in
                            Capsule().fill(r.agent.color.opacity(0.8))
                                .frame(width: max(3, geo.size.width * CGFloat(r.tokens) / CGFloat(total)))
                        }
                        .frame(width: 120, height: 6)
                        Text(String(format: "%.0f%%", Double(r.tokens) * 100 / Double(total)))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .frame(width: 170, alignment: .leading)
                    Text(Format.tokens(r.tokens)).font(.callout.monospacedDigit()).frame(width: 80, alignment: .trailing)
                    Text(r.cost.map { Format.usd($0) } ?? "無定價").font(.callout.monospacedDigit())
                        .foregroundStyle(r.cost == nil ? Color.secondary : Color.primary)
                        .frame(width: 90, alignment: .trailing)
                }
                .padding(.vertical, 6)
                Divider()
            }
            if rows.isEmpty { Text("還沒有資料").foregroundStyle(.secondary) }
        }
    }

    // MARK: CSV

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "AgentStrip-用量.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var lines = ["agent,session,project,timestamp,model,turn,input,output,reasoning,cache_read,cache_write,context,cost_usd,tools"]
        let prices = store.priceBook()
        let iso = ISO8601DateFormatter()
        for s in store.summaries {
            let projects = Dictionary(s.sessions.map { ($0.id, $0.projectName) }, uniquingKeysWith: { a, _ in a })
            for id in s.sessionStats.keys {
                for c in store.calls(agent: s.agent, session: id) {
                    let t = c.tokens
                    let fields: [String] = [s.agent.rawValue, id, projects[id] ?? "", iso.string(from: c.timestamp), c.model ?? "",
                                            c.turnID ?? "", "\(t.input)", "\(t.output)", "\(t.reasoning)", "\(t.cacheRead)",
                                            "\(t.cacheWrite)", c.context.map(String.init) ?? "",
                                            prices.cost(of: c).map { String(format: "%.6f", $0) } ?? "",
                                            (c.tools ?? []).joined(separator: " ")]
                    lines.append(fields.map(Self.csvField).joined(separator: ","))
                }
            }
        }
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func csvField(_ s: String) -> String {
        s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }
}

struct AgentQuotaCard: View {
    @ObservedObject var store: HUDStore
    let summary: AgentSummary
    let range: StatsRange

    var body: some View {
        let tokens = range == .day ? summary.tokens24h : range == .week ? summary.tokens7d : summary.tokens30d
        let cost = range == .day ? summary.cost24h : range == .week ? summary.cost7d : summary.cost30d
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AgentRing(summary: summary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.agent.displayName).font(.headline)
                    Text("\(Format.tokens(tokens.total)) tokens · \(Format.usd(cost)) · 快取 \(Format.percent(cacheHitRate(tokens)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(summary.quota?.windows ?? [], id: \.label) { w in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(w.label).font(.caption)
                        Spacer()
                        Text("剩 \(Int((100 - w.usedPercent).rounded()))%").font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(remainingColor(100 - w.usedPercent))
                        Text(Format.until(w.resetsAt)).font(.caption2).foregroundStyle(.secondary)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.18))
                            Capsule().fill(remainingColor(100 - w.usedPercent))
                                .frame(width: max(4, geo.size.width * w.usedPercent / 100))
                        }
                    }
                    .frame(height: 5)
                    if let out = store.runsOutAt(agent: summary.agent, window: w) {
                        Text("照目前速度約 \(Format.until(out).replacingOccurrences(of: "後重置", with: "後")) 用完")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
            if let extra = summary.quota?.extra {
                HStack {
                    Text(extra.label).font(.caption)
                    Spacer()
                    Text(extra.remaining).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(extraColor)
                }
            }
            if let note = summary.quota?.note {
                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let error = summary.quota?.error {
                Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
        }
        .padding(14)
        // Same height for every agent so the grid lines up.
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.08)))
    }
}

/// Seven rows (days) by 24 columns (hours); darker means more tokens.
struct ActivityHeatmap: View {
    let summaries: [AgentSummary]

    var body: some View {
        var grid = Array(repeating: Array(repeating: 0, count: 24), count: 7)
        for s in summaries { for d in 0..<7 { for h in 0..<24 { grid[d][h] += s.activity7d[d][h] } } }
        let peak = max(1, grid.flatMap { $0 }.max() ?? 1)
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(0..<7, id: \.self) { d in
                HStack(spacing: 3) {
                    Text(cal.date(byAdding: .day, value: d - 6, to: today)!.formatted(.dateTime.weekday(.abbreviated)))
                        .font(.caption2).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
                    ForEach(0..<24, id: \.self) { h in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.accentColor.opacity(grid[d][h] == 0 ? 0.06 : 0.15 + 0.85 * Double(grid[d][h]) / Double(peak)))
                            .frame(height: 14)
                            .help("\(h):00 · \(Format.tokens(grid[d][h])) tokens")
                    }
                }
            }
            HStack(spacing: 3) {
                Spacer().frame(width: 34)
                ForEach([0, 6, 12, 18], id: \.self) { h in
                    Text("\(h) 時").font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

// MARK: - Sessions

struct SessionsView: View {
    @ObservedObject var store: HUDStore
    @State private var selected: String?

    private struct Row: Identifiable {
        let session: SessionInfo
        let stats: SessionStats?
        var id: String { session.agent.rawValue + "|" + session.id }
    }

    var body: some View {
        // Sessions with no recorded usage that are not running say nothing; leave them out.
        let rows = store.summaries.flatMap { s in s.sessions.map { Row(session: $0, stats: s.sessionStats[$0.id]) } }
            .filter { ($0.stats?.tokens.total ?? 0) > 0 || $0.session.status() != .idle }
            .sorted { $0.session.lastActivity > $1.session.lastActivity }
        HSplitView {
            List(selection: $selected) {
                ForEach(rows) { r in
                    HStack(spacing: 10) {
                        AgentIcon(agent: r.session.agent, size: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.session.title ?? r.session.projectName).lineLimit(1)
                            HStack(spacing: 6) {
                                if r.session.cwd != nil {
                                    Label(r.session.projectName, systemImage: "folder").font(.caption.weight(.medium))
                                }
                                Text(Format.ago(r.session.lastActivity)).font(.caption).foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(Format.tokens(r.stats?.tokens.total ?? 0)).font(.caption.monospacedDigit())
                            Text(Format.usd(r.stats?.cost)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(r.id)
                }
            }
            .frame(minWidth: 320, idealWidth: 380)
            .overlay { if rows.isEmpty { Text("24 小時內沒有 session").foregroundStyle(.secondary) } }
            Group {
                if let id = selected ?? rows.first?.id, let r = rows.first(where: { $0.id == id }) {
                    SessionDetail(store: store, session: r.session, stats: r.stats)
                } else {
                    Color.clear
                }
            }
            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Sessions（24 小時內）")
    }
}

/// One session: totals, models, and every call grouped by turn.
struct SessionDetail: View {
    @ObservedObject var store: HUDStore
    let session: SessionInfo
    let stats: SessionStats?

    private struct Turn: Identifiable {
        let id: String
        let calls: [TokenSample]
        var total: TokenCounts { calls.map(\.tokens).reduce(TokenCounts(), +) }
        var start: Date { calls.map(\.timestamp).min() ?? .distantPast }
    }

    var body: some View {
        let turns = groupTurns(store.calls(agent: session.agent, session: session.id))
        let prices = store.priceBook()
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    AgentIcon(agent: session.agent, size: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.title ?? session.projectName).font(.headline).lineLimit(2)
                        Text("\(session.agent.displayName) · \(session.cwd ?? "—")").font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    // Buttons stay whole on narrow windows: the title gives way first.
                    HStack(spacing: 6) {
                        Button("跳回") {
                            JumpBack.focus(agent: session.agent, sessionID: session.id, terminal: session.terminal, cwd: session.cwd, app: session.app)
                        }
                        Button("複製指令") { JumpBack.copyResume(session) }
                    }
                    .fixedSize()
                }
                if let st = stats {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: 10) {
                        fact("Tokens", Format.tokens(st.tokens.total))
                        fact("成本", Format.usd(st.cost))
                        fact("回合", st.turns > 0 ? "\(st.turns)" : "—")
                        fact("呼叫", "\(st.calls)")
                        fact("快取命中率", Format.percent(st.cacheHit))
                        fact("目前 context", st.lastContext.map(Format.tokens) ?? "—")
                        fact("輸入／輸出", "\(Format.tokens(st.tokens.input)) / \(Format.tokens(st.tokens.output))")
                        fact("快取讀／寫", "\(Format.tokens(st.tokens.cacheRead)) / \(Format.tokens(st.tokens.cacheWrite))")
                    }
                    if st.models.count > 1 {
                        Text("模型：" + st.models.sorted { $0.value > $1.value }.map { "\($0.key) \(Format.tokens($0.value))" }.joined(separator: "、"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text("每回合明細").font(.headline)
                if turns.isEmpty { Text("沒有紀錄").foregroundStyle(.secondary) }
                ForEach(turns) { turn in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(turn.start.formatted(date: .abbreviated, time: .shortened)).font(.callout.weight(.semibold))
                            Spacer()
                            Text("\(turn.calls.count) 次呼叫 · \(Format.tokens(turn.total.total)) tokens · 快取 \(Format.percent(cacheHitRate(turn.total)))")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        ForEach(Array(turn.calls.sorted { $0.timestamp < $1.timestamp }.enumerated()), id: \.offset) { _, c in
                            // Flexible columns: on a narrow window the model name and tools shrink instead of being cut off.
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 8) {
                                    Text(c.timestamp.formatted(date: .omitted, time: .standard)).font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary).fixedSize()
                                    Text(c.model ?? "—").font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Text(Format.usd(prices.cost(of: c))).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                                }
                                HStack(spacing: 8) {
                                    Text("ctx \(c.context.map(Format.tokens) ?? "—") · +\(Format.tokens(c.tokens.input + c.tokens.cacheWrite)) in · \(Format.tokens(c.tokens.output + c.tokens.reasoning)) out")
                                        .font(.caption.monospacedDigit()).lineLimit(1)
                                    if let tools = c.tools, !tools.isEmpty {
                                        Text(tools.joined(separator: ", ")).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.tail)
                                    }
                                }
                            }
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
                }
            }
            .padding(16)
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit().weight(.medium)).lineLimit(1).minimumScaleFactor(0.7)
        }
    }

    /// Calls with a turn id group by it; the rest group by gaps of more than five minutes.
    private func groupTurns(_ calls: [TokenSample]) -> [Turn] {
        var byID: [String: [TokenSample]] = [:]
        var loose: [[TokenSample]] = []
        for c in calls.sorted(by: { $0.timestamp < $1.timestamp }) {
            if let t = c.turnID { byID[t, default: []].append(c); continue }
            if let last = loose.last?.last, c.timestamp.timeIntervalSince(last.timestamp) < 300 {
                loose[loose.count - 1].append(c)
            } else {
                loose.append([c])
            }
        }
        let turns = byID.map { Turn(id: $0.key, calls: $0.value) }
            + loose.enumerated().map { Turn(id: "gap-\($0.offset)", calls: $0.element) }
        return Array(turns.sorted { $0.start > $1.start }.prefix(60))
    }
}
