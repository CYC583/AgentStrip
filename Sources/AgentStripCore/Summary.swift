import Foundation

/// Everything the HUD shows for one agent.
public struct AgentSummary: Identifiable, Sendable {
    public var id: AgentKind { agent }
    public let agent: AgentKind
    public var quota: QuotaSnapshot?
    public var tokens24h = TokenCounts()
    public var tokens7d = TokenCounts()
    public var tokens30d = TokenCounts()
    /// 30 daily buckets of total tokens, oldest first (today last).
    public var daily30: [Int] = Array(repeating: 0, count: 30)
    /// Tokens per model over the last 30 days.
    public var models30d: [String: Int] = [:]
    /// Estimated cost (≈) per period; nil when no call in it could be priced.
    public var cost24h: Double?
    public var cost7d: Double?
    public var cost30d: Double?
    public var costByModel30d: [String: Double] = [:]
    /// Tokens of models with no known price, so the UI can say the cost is partial.
    public var unpricedTokens30d = 0
    public var cacheHit24h: Double?
    public var cacheHit7d: Double?
    public var cacheHit30d: Double?
    /// Tokens by day (0 = six days ago … 6 = today) and hour of day, for the activity heat map.
    public var activity7d: [[Int]] = Array(repeating: Array(repeating: 0, count: 24), count: 7)
    public var sessionStats: [String: SessionStats] = [:]
    /// 24 hourly buckets of total tokens, oldest first.
    public var hourly: [Int] = Array(repeating: 0, count: 24)
    public var cost24hUSD: Double?
    public var sessions: [SessionInfo] = []
    public var status: SessionStatus = .idle
    public var installed = true
    /// Tokens per model over the last 7 days.
    public var models7d: [String: Int] = [:]
    /// 7 daily buckets of total tokens, oldest first (today last).
    public var daily: [Int] = Array(repeating: 0, count: 7)

    public init(agent: AgentKind) { self.agent = agent }

    public static func build(agent: AgentKind, reading: AgentReading, remoteQuota: QuotaSnapshot?, now: Date,
                             live: [LiveSession] = [], prices: PriceBook = PriceBook()) -> AgentSummary {
        var reading = reading
        reading.sessions = LiveSession.merge(live.filter { $0.agent == agent }, into: reading.sessions, now: now)
        var s = AgentSummary(agent: agent)
        let dayAgo = now.addingTimeInterval(-24 * 3600)
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        func add(_ total: inout Double?, _ value: Double?) { if let value { total = (total ?? 0) + value } }
        var turns: [String: Set<String>] = [:]
        for sample in reading.samples {
            let days = cal.dateComponents([.day], from: cal.startOfDay(for: sample.timestamp), to: today).day ?? 999
            guard (0..<30).contains(days) else { continue }
            let model = sample.model ?? "未標示"
            let cost = prices.cost(of: sample)
            s.tokens30d = s.tokens30d + sample.tokens
            s.models30d[model, default: 0] += sample.tokens.total
            s.daily30[29 - days] += sample.tokens.total
            add(&s.cost30d, cost)
            if let cost { s.costByModel30d[model, default: 0] += cost } else { s.unpricedTokens30d += sample.tokens.total }

            var st = s.sessionStats[sample.sessionID] ?? SessionStats()
            st.tokens = st.tokens + sample.tokens
            st.calls += 1
            add(&st.cost, cost)
            st.models[model, default: 0] += sample.tokens.total
            if sample.timestamp >= (st.lastCallAt ?? .distantPast) {
                st.lastCallAt = sample.timestamp
                st.lastContext = sample.context
            }
            if let turn = sample.turnID { turns[sample.sessionID, default: []].insert(turn) }
            s.sessionStats[sample.sessionID] = st

            guard days < 7 else { continue }
            s.tokens7d = s.tokens7d + sample.tokens
            s.models7d[model, default: 0] += sample.tokens.total
            s.daily[6 - days] += sample.tokens.total
            add(&s.cost7d, cost)
            s.activity7d[6 - days][cal.component(.hour, from: sample.timestamp)] += sample.tokens.total
            if sample.timestamp >= dayAgo { add(&s.cost24h, cost) }
            guard sample.timestamp >= dayAgo else { continue }
            s.tokens24h = s.tokens24h + sample.tokens
            let bucket = 23 - Int(now.timeIntervalSince(sample.timestamp) / 3600)
            if (0..<24).contains(bucket) { s.hourly[bucket] += sample.tokens.total }
        }
        for (id, set) in turns { s.sessionStats[id]?.turns = set.count }
        s.cacheHit24h = cacheHitRate(s.tokens24h)
        s.cacheHit7d = cacheHitRate(s.tokens7d)
        s.cacheHit30d = cacheHitRate(s.tokens30d)
        s.cost24hUSD = s.cost24h ?? reading.costUSD
        s.sessions = reading.sessions.filter { !$0.isSubagent && now.timeIntervalSince($0.lastActivity) < 24 * 3600 }
            .sorted { lhs, rhs in
                let order: [SessionStatus: Int] = [.waiting: 0, .working: 1, .idle: 2]
                let (l, r) = (order[lhs.status(now: now)]!, order[rhs.status(now: now)]!)
                return l != r ? l < r : lhs.lastActivity > rhs.lastActivity
            }
        let statuses = Set(s.sessions.map { $0.status(now: now) })
        s.status = statuses.contains(.waiting) ? .waiting : statuses.contains(.working) ? .working : .idle
        // A fresh remote reading beats the one cached in local logs; a failed one keeps the local numbers.
        // Either way, a window whose reset time has passed is full again even if the log has not caught up.
        if let remote = remoteQuota, remote.error == nil, var local = reading.localQuota {
            if remote.windows.isEmpty {
                local.extra = remote.extra ?? local.extra
                local.note = [remote.note, local.note].compactMap { $0 }.joined(separator: " · ")
                s.quota = local
            } else if remote.windows.allSatisfy({ $0.usedPercent < 0.5 }), !local.windows.isEmpty {
                var combined = remote
                combined.windows = Array((local.windows + remote.windows.prefix(1)).prefix(3))
                s.quota = combined
            } else {
                s.quota = remote
            }
        } else if let remote = remoteQuota, remote.error == nil || reading.localQuota == nil {
            s.quota = remote
        } else {
            s.quota = reading.localQuota ?? remoteQuota
        }
        if var q = s.quota {
            q.windows = q.windows.map { w in
                guard let reset = w.resetsAt, reset <= now else { return w }
                return QuotaWindow(label: w.label, usedPercent: 0, resetsAt: nil)
            }
            s.quota = q
        }
        return s
    }
}

public enum Format {
    public static func tokens(_ n: Int) -> String {
        switch n {
        case 1_000_000_000...: String(format: "%.1fB", Double(n) / 1e9)
        case 1_000_000...: String(format: "%.1fM", Double(n) / 1e6)
        case 1_000...: String(format: "%.1fK", Double(n) / 1e3)
        default: "\(n)"
        }
    }

    public static func until(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let s = Int(date.timeIntervalSince(now))
        if s <= 0 { return "已重置" }
        if s < 3600 { return "\(s / 60) 分後重置" }
        if s < 86400 { return "\(s / 3600) 小時後重置" }
        return "\(s / 86400) 天後重置"
    }

    public static func ago(_ date: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 60 { return "剛剛" }
        if s < 3600 { return "\(s / 60) 分鐘前" }
        return "\(s / 3600) 小時前"
    }
}

/// What hooks have told the app about a session, newer than anything in the logs.
public struct LiveSession: Equatable, Sendable {
    public var agent: AgentKind
    public var sessionID: String
    public var kind: HookKind
    public var since: Date
    public var cwd: String?
    public var terminal: TerminalLocation?
    /// An approval request is open in AgentStrip right now.
    public var pendingApproval = false

    public init(agent: AgentKind, sessionID: String, kind: HookKind, since: Date) {
        self.agent = agent
        self.sessionID = sessionID
        self.kind = kind
        self.since = since
    }

    static func merge(_ live: [LiveSession], into sessions: [SessionInfo], now: Date) -> [SessionInfo] {
        var byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for l in live {
            var s = byID[l.sessionID] ?? SessionInfo(id: l.sessionID, agent: l.agent, cwd: l.cwd, lastActivity: l.since)
            s.cwd = s.cwd ?? l.cwd
            s.terminal = l.terminal ?? s.terminal
            switch l.kind {
            case .working, .approval:
                s.turnOpen = true
                s.lastActivity = max(s.lastActivity, l.since)
            case .waiting:
                // The agent's own prompt is up until the session shows activity again.
                if s.lastActivity <= l.since.addingTimeInterval(2), now.timeIntervalSince(l.since) < 1800 { s.pendingApproval = true }
            case .idle, .finished:
                // The agent said its turn is over; trust that over a log file that was touched a moment ago.
                if l.since >= s.lastActivity.addingTimeInterval(-2) {
                    s.turnOpen = false
                    s.settled = true
                }
            case .sessionStart, .statusLine:
                s.lastActivity = max(s.lastActivity, l.since)
            }
            if l.pendingApproval { s.pendingApproval = true }
            byID[l.sessionID] = s
        }
        return Array(byID.values)
    }
}

/// Totals for one session over the kept history.
public struct SessionStats: Equatable, Sendable {
    public var tokens = TokenCounts()
    public var cost: Double?
    public var calls = 0
    public var turns = 0
    public var models: [String: Int] = [:]
    public var lastContext: Int?
    public var lastCallAt: Date?
    public var cacheHit: Double? { cacheHitRate(tokens) }

    public init() {}
}

extension Format {
    public static func usd(_ v: Double?) -> String {
        guard let v else { return "—" }
        return v >= 100 ? String(format: "≈ $%.0f", v) : v >= 1 ? String(format: "≈ $%.2f", v) : String(format: "≈ $%.3f", v)
    }

    public static func percent(_ v: Double?) -> String {
        guard let v else { return "—" }
        return String(format: "%.0f%%", v * 100)
    }
}
