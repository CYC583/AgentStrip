@preconcurrency import AgentStripCore
import Foundation
import SwiftUI
import UserNotifications

/// "This agent finished and replied" — stays beside the strip until you look at it.
struct Completion: Identifiable, Equatable {
    let id = UUID()
    let agent: AgentKind
    let sessionID: String
    let project: String
    let message: String?
    let at: Date
    let terminal: TerminalLocation?
    let cwd: String?
    let app: String?
}

struct Bubble: Equatable {
    let agent: AgentKind
    let text: String
    let urgent: Bool
}

@MainActor
final class HUDStore: ObservableObject {
    @Published private(set) var summaries: [AgentSummary] = []
    @Published private(set) var bubble: Bubble?
    /// Approvals agents are waiting on, oldest first.
    @Published private(set) var pending: [PendingRequest] = []
    @Published private(set) var hookServerError: String?
    /// When each agent's hooks last reached the app; proves the hooks really run.
    @Published private(set) var lastHookEvent: [AgentKind: Date] = [:]
    @Published private(set) var refreshingQuota = false
    /// False until the first full read of the agents' logs (it can take a few seconds for large histories).
    @Published private(set) var scanned = false
    /// Finished turns you have not looked at yet, newest first.
    @Published private(set) var completions: [Completion] = []
    @Published var playSound: Bool {
        didSet { UserDefaults.standard.set(playSound, forKey: "playSound") }
    }
    private var lastCompletion: [String: Date] = [:]
    private var codexTurnOpen: [String: Bool] = [:]
    @Published var remoteQuotaEnabled: Bool {
        didSet {
            UserDefaults.standard.set(remoteQuotaEnabled, forKey: "remoteQuotaEnabled")
            if remoteQuotaEnabled { refreshQuotas() } else { remoteQuotas = [:]; rebuild() }
        }
    }

    private let readers: [AgentReader] = [ClaudeReader(), CodexReader(), GeminiReader(), CopilotReader(), GrokReader()]
    private let allProviders: [QuotaProvider] = [ClaudeQuotaProvider(), GeminiQuotaProvider(), CopilotQuotaProvider(), GrokQuotaProvider()]
    private var providers: [QuotaProvider] { allProviders.filter { !hiddenAgents.contains($0.agent) } }

    /// Agents the user chose not to see; Gemini is off unless turned back on.
    @Published var hiddenAgents: Set<AgentKind> {
        didSet {
            UserDefaults.standard.set(hiddenAgents.map(\.rawValue), forKey: "hiddenAgents")
            rebuild()
        }
    }
    private let scanQueue = DispatchQueue(label: "agentstrip.scan", qos: .utility)
    private var readings: [AgentKind: AgentReading] = [:]
    private var remoteQuotas: [AgentKind: QuotaSnapshot] = [:]
    private var previousStatus: [AgentKind: SessionStatus] = [:]
    private var bubbleClear: DispatchWorkItem?
    private var timers: [Timer] = []
    private var scanning = false
    private let cache = ReaderCache()
    private var prices = PriceBook.loadLocal()
    /// Quota readings over time per agent and window, used to predict when a window runs out.
    private var quotaHistory: [String: [(at: Date, used: Double)]] = [:]
    /// Alerts already shown, kept across launches so a restart does not repeat them.
    private var notified = Set(UserDefaults.standard.stringArray(forKey: "quotaAlertsShown") ?? []) {
        didSet { UserDefaults.standard.set(Array(notified.suffix(200)), forKey: "quotaAlertsShown") }
    }
    @Published var notifyQuota: Bool {
        didSet { UserDefaults.standard.set(notifyQuota, forKey: "notifyQuota") }
    }
    private var cacheLoaded = false
    private var lastCacheSave = Date.distantPast
    private let server = HookServer()
    /// Conversations between agents.
    let mesh = MeshCoordinator()
    /// Agent process ids the hooks reported, mapped to their session.
    private var sessionByPID: [Int32: (agent: AgentKind, session: String, at: Date)] = [:]
    private var live: [String: LiveSession] = [:]
    /// Rate limits Claude Code handed its status line, the freshest Claude quota there is.
    private var claudeStatusQuota: QuotaSnapshot?

    static let installDirs: [AgentKind: String] = [.claude: ".claude", .codex: ".codex", .gemini: ".gemini",
                                                   .copilot: ".copilot", .grok: ".grok"]

    init() {
        // On unless the user turned it off in the menu.
        remoteQuotaEnabled = UserDefaults.standard.object(forKey: "remoteQuotaEnabled") as? Bool ?? true
        playSound = UserDefaults.standard.object(forKey: "playSound") as? Bool ?? true
        notifyQuota = UserDefaults.standard.object(forKey: "notifyQuota") as? Bool ?? true
        let hidden = UserDefaults.standard.stringArray(forKey: "hiddenAgents") ?? [AgentKind.gemini.rawValue]
        hiddenAgents = Set(hidden.compactMap(AgentKind.init(rawValue:)))
    }

    func start() {
        server.onMessage = { [weak self] in self?.handle($0) }
        server.onApproval = { [weak self] in self?.enqueue($0) }
        server.onAbandoned = { [weak self] id in self?.drop(id) }
        server.onMesh = { [weak self] req, respond in self?.mesh.handle(req, respond: respond) }
        mesh.hud = self
        do { try server.start() } catch { hookServerError = "核准橋接無法啟動：\(error.localizedDescription)" }
        Task {
            if await PriceBook.refreshIfStale() { prices = PriceBook.loadLocal(); rebuild() }
        }
        if notifyQuota, Self.canNotify { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        scan()
        if remoteQuotaEnabled { refreshQuotas() }
        timers = [
            Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in Task { @MainActor in self?.scan() } },
            Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
                Task { @MainActor in if self?.remoteQuotaEnabled == true { self?.refreshQuotas() } }
            },
        ]
    }

    /// Writes every reader's progress now (called when the app quits).
    func saveCacheNow() {
        let readers = readers, cache = cache
        scanQueue.sync { for r in readers { try? cache.save(r.exportState(), for: r.agent) } }
    }

    /// Blocking scan, used by --dump and --snapshot.
    func scanNow() {
        if !cacheLoaded {
            cacheLoaded = true
            for r in readers { if let s = cache.load(r.agent) { r.importState(s) } }
        }
        let now = Date()
        for r in readers { readings[r.agent] = r.scan(now: now) }
        scanned = true
        rebuild()
    }

    private func scan() {
        guard !scanning else { return }
        scanning = true
        let readers = readers
        let cache = cache
        let loadCache = !cacheLoaded
        cacheLoaded = true
        let saveCache = Date().timeIntervalSince(lastCacheSave) > 60
        if saveCache { lastCacheSave = Date() }
        scanQueue.async { [weak self] in
            // First scan of this run: resume from the saved progress so only new log lines are read.
            if loadCache { for r in readers { if let s = cache.load(r.agent) { r.importState(s) } } }
            let now = Date()
            var results: [AgentKind: AgentReading] = [:]
            for r in readers { results[r.agent] = r.scan(now: now) }
            if saveCache { for r in readers { try? cache.save(r.exportState(), for: r.agent) } }
            Task { @MainActor in
                guard let self else { return }
                self.readings = results
                self.scanning = false
                self.scanned = true
                self.detectCodexCompletions(results[.codex])
                self.rebuild()
            }
        }
    }

    func refreshQuotas() {
        refreshingQuota = true
        Task {
            defer { refreshingQuota = false }
            await withTaskGroup(of: (AgentKind, QuotaSnapshot).self) { group in
                for p in providers { group.addTask { (p.agent, await p.fetch()) } }
                for await (agent, snap) in group where remoteQuotaEnabled { remoteQuotas[agent] = snap }
            }
            rebuild()
        }
    }

    // MARK: Hooks

    private func key(_ m: HookMessage) -> String { m.agent.rawValue + "|" + m.sessionID }

    private func handle(_ m: HookMessage) {
        lastHookEvent[m.agent] = Date()
        for pid in m.ancestors ?? [] { sessionByPID[pid] = (m.agent, m.sessionID, Date()) }
        if m.kind == .statusLine, let windows = m.quota {
            claudeStatusQuota = QuotaSnapshot(windows: windows.map {
                QuotaWindow(label: $0.label, usedPercent: $0.usedPercent, resetsAt: $0.resetsAt.map(Date.init(timeIntervalSince1970:)))
            }, note: "來自 Claude Code", fetchedAt: Date())
        }
        var l = live[key(m)] ?? LiveSession(agent: m.agent, sessionID: m.sessionID, kind: m.kind, since: Date())
        // A status line refresh says nothing about whether a turn is running.
        if m.kind != .statusLine { l.kind = m.kind }
        l.since = Date()
        l.cwd = m.cwd ?? l.cwd
        l.terminal = m.terminal ?? l.terminal
        live[key(m)] = l
        if m.kind == .finished, !hiddenAgents.contains(m.agent) {
            addCompletion(agent: m.agent, sessionID: m.sessionID, cwd: l.cwd, message: m.lastMessage, terminal: l.terminal, app: nil)
        }
        rebuild()
    }

    /// Codex desktop sessions report finished turns in their log even without hooks.
    private func detectCodexCompletions(_ reading: AgentReading?) {
        guard let reading, !hiddenAgents.contains(.codex) else { return }
        let first = codexTurnOpen.isEmpty
        for s in reading.sessions where !s.isSubagent {
            let was = codexTurnOpen[s.id]
            codexTurnOpen[s.id] = s.turnOpen
            guard !first, was == true, !s.turnOpen, Date().timeIntervalSince(s.lastActivity) < 120 else { continue }
            addCompletion(agent: .codex, sessionID: s.id, cwd: s.cwd, message: s.lastMessage, terminal: s.terminal, app: s.app)
        }
    }

    private func addCompletion(agent: AgentKind, sessionID: String, cwd: String?, message: String?,
                               terminal: TerminalLocation?, app: String?) {
        let k = agent.rawValue + "|" + sessionID
        // A hook and the log can both report the same finish.
        if let last = lastCompletion[k], Date().timeIntervalSince(last) < 30 { return }
        lastCompletion[k] = Date()
        let project = cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "未知專案"
        let c = Completion(agent: agent, sessionID: sessionID, project: project, message: message, at: Date(),
                           terminal: terminal, cwd: cwd, app: app)
        withAnimation(.easeOut(duration: 0.2)) { completions = Array(([c] + completions).prefix(20)) }
        show(Bubble(agent: agent, text: "\(agent.displayName) 完成", urgent: false), for: 6)
        if playSound { NSSound(named: "Glass")?.play() }
    }

    func dismiss(_ c: Completion) { withAnimation { completions.removeAll { $0.id == c.id } } }
    func dismissAllCompletions() { withAnimation { completions.removeAll() } }

    func open(_ c: Completion) {
        JumpBack.focus(agent: c.agent, sessionID: c.sessionID, terminal: c.terminal, cwd: c.cwd, app: c.app)
        dismiss(c)
    }

    private func enqueue(_ r: PendingRequest) {
        pending.append(r)
        handle(r.message)
    }

    private func drop(_ id: UUID) {
        pending.removeAll { $0.id == id }
        rebuild()
    }

    func answer(_ r: PendingRequest, _ decision: Decision, answers: [String: [String]]? = nil) {
        server.answer(r, with: HookReply(decision, answers: answers))
        pending.removeAll { $0.id == r.id }
        if var l = live[key(r.message)] {
            l.kind = decision == .deny ? .idle : .working
            l.since = Date()
            live[key(r.message)] = l
        }
        rebuild()
    }

    private func liveSessions(now: Date) -> [LiveSession] {
        live = live.filter { now.timeIntervalSince($0.value.since) < 24 * 3600 }
        let waitingKeys = Set(pending.map { key($0.message) })
        return live.map { k, v in
            var l = v
            l.pendingApproval = waitingKeys.contains(k)
            return l
        }
    }

    private func quotaSource(_ agent: AgentKind) -> QuotaSnapshot? {
        let remote = remoteQuotas[agent]
        guard agent == .claude, let fromStatus = claudeStatusQuota else { return remote }
        // Prefer whichever is newer; a failed remote fetch never hides what Claude Code reported.
        if let remote, remote.error == nil, (remote.fetchedAt ?? .distantPast) > (fromStatus.fetchedAt ?? .distantPast) { return remote }
        return fromStatus
    }

    private func rebuild() {
        let now = Date()
        let home = NSHomeDirectory()
        let liveNow = liveSessions(now: now)
        summaries = AgentKind.allCases.filter { !hiddenAgents.contains($0) }.compactMap { agent in
            var s = AgentSummary.build(agent: agent, reading: readings[agent] ?? AgentReading(),
                                       remoteQuota: quotaSource(agent), now: now, live: liveNow, prices: prices)
            s.installed = FileManager.default.fileExists(atPath: home + "/" + (Self.installDirs[agent] ?? ""))
            if s.quota == nil, !remoteQuotaEnabled, agent != .codex, agent != .grok {
                s.quota = QuotaSnapshot(note: "線上額度查詢未開啟（選單列可開啟）")
            }
            if agent == .grok, s.quota == nil { s.quota = QuotaSnapshot(note: "尚未讀到 Grok Bot 的額度（開一次 Grok Bot 即可）") }
            return s.installed ? s : nil
        }
        announceTransitions()
        trackQuotas(now: now)
    }

    // MARK: Quota forecasts and alerts

    private func trackQuotas(now: Date) {
        for s in summaries {
            for w in s.quota?.windows ?? [] {
                let key = "\(s.agent.rawValue)|\(w.label)"
                var h = quotaHistory[key] ?? []
                if h.last?.used != w.usedPercent { h.append((now, w.usedPercent)) }
                // A drop means the window reset; start over.
                if let last = h.dropLast().last, w.usedPercent < last.used - 5 { h = [(now, w.usedPercent)] }
                quotaHistory[key] = h.filter { now.timeIntervalSince($0.at) < 3 * 3600 }
                alertIfNeeded(agent: s.agent, window: w)
            }
        }
    }

    /// When the window will be used up at the pace of the last hours, if that comes before its reset.
    func runsOutAt(agent: AgentKind, window: QuotaWindow, now: Date = Date()) -> Date? {
        guard let h = quotaHistory["\(agent.rawValue)|\(window.label)"], let first = h.first, let last = h.last,
              last.at.timeIntervalSince(first.at) > 600, last.used > first.used, window.usedPercent < 100 else { return nil }
        let perSecond = (last.used - first.used) / last.at.timeIntervalSince(first.at)
        let at = now.addingTimeInterval((100 - window.usedPercent) / perSecond)
        if let reset = window.resetsAt, at >= reset { return nil }
        return at
    }

    /// System notifications need a real app bundle; the bare build product (used by --dump) has none.
    static let canNotify = Bundle.main.bundleIdentifier != nil

    private func alertIfNeeded(agent: AgentKind, window w: QuotaWindow) {
        guard notifyQuota, Self.canNotify, !hiddenAgents.contains(agent) else { return }
        for level in [90.0, 70.0] where w.usedPercent >= level {
            let key = "\(agent.rawValue)|\(w.label)|\(Int(level))|\(w.resetsAt?.timeIntervalSince1970 ?? 0)"
            guard notified.insert(key).inserted else { return }
            let content = UNMutableNotificationContent()
            content.title = "\(agent.displayName) \(w.label)額度剩 \(Int((100 - w.usedPercent).rounded()))%"
            content.body = w.resetsAt.map { Format.until($0) } ?? "留意用量"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: key, content: content, trigger: nil))
            return
        }
    }

    /// Every recorded call of one session, newest first, for the session detail view.
    func calls(agent: AgentKind, session: String) -> [TokenSample] {
        (readings[agent]?.samples ?? []).filter { $0.sessionID == session }.sorted { $0.timestamp > $1.timestamp }
    }

    func priceBook() -> PriceBook { prices }

    private func announceTransitions() {
        for s in summaries {
            let before = previousStatus[s.agent]
            previousStatus[s.agent] = s.status
            // On first sight only a waiting agent is worth a bubble; otherwise announce changes.
            guard before != s.status, before != nil || s.status == .waiting else { continue }
            switch s.status {
            case .waiting: show(Bubble(agent: s.agent, text: "等你核准", urgent: true), for: nil)
            case .working: show(Bubble(agent: s.agent, text: "開工！", urgent: false), for: 4)
            case .idle where before == .working: show(Bubble(agent: s.agent, text: "完成", urgent: false), for: 5)
            case .idle: if bubble?.agent == s.agent { withAnimation { bubble = nil } }
            }
        }
    }

    private func show(_ b: Bubble, for seconds: Double?) {
        bubbleClear?.cancel()
        withAnimation(.spring(duration: 0.3)) { bubble = b }
        guard let seconds else { return }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.25)) { if self?.bubble == b { self?.bubble = nil } }
        }
        bubbleClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func summary(for agent: AgentKind) -> AgentSummary? { summaries.first { $0.agent == agent } }

    /// The session whose hooks ran under one of these processes (the agent process is a shared ancestor).
    func session(forAncestors pids: [Int32], agent: AgentKind) -> String? {
        pids.lazy.compactMap { self.sessionByPID[$0] }.first { $0.agent == agent }?.session
    }

    /// True while the session is in a turn or waiting on the user; messages wait until it is free.
    func isBusy(agent: AgentKind, sessionID: String) -> Bool {
        if pending.contains(where: { $0.message.agent == agent && $0.message.sessionID == sessionID }) { return true }
        guard let s = summary(for: agent)?.sessions.first(where: { $0.id == sessionID }) else { return false }
        return s.status() != .idle
    }

    func announce(_ b: Bubble) { show(b, for: b.urgent ? 8 : 4) }

    /// For --dump only.
    func fetchQuotasNow() async {
        for p in providers { remoteQuotas[p.agent] = await p.fetch() }
        rebuild()
    }

    /// For --snapshot only.
    func setBubbleForPreview(_ b: Bubble?) { bubble = b }
}
