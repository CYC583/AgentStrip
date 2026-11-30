import Foundation

/// Reads one agent's local session records. Readers keep state between scans
/// so each scan only parses what was appended since the previous one.
public protocol AgentReader: AnyObject {
    var agent: AgentKind { get }
    func scan(now: Date) -> AgentReading
    /// Everything needed to resume reading where the last scan stopped.
    func exportState() -> ReaderSnapshot
    func importState(_ snapshot: ReaderSnapshot)
}

/// How far back token history and sessions are kept.
public let retentionDays = 30
public let retention: TimeInterval = TimeInterval(retentionDays) * 24 * 3600

/// A reader's saved progress. Each reader uses the fields it needs.
public struct ReaderSnapshot: Codable {
    public static let currentVersion = 3
    public var version = ReaderSnapshot.currentVersion
    public var offsets: [String: UInt64] = [:]
    public var samples: [TokenSample] = []
    public var seen: [String: Date] = [:]
    public var sessions: [String: SessionInfo] = [:]
    public var lastTotals: [String: Int]?
    public var latestLimitsAt: Date?
    public var latestLimits: QuotaSnapshot?
    public var fileSession: [String: String]?
    public var fileModel: [String: String]?
    public var fileTurn: [String: String]?
    public var mtimes: [String: Date]?
    public var pending: [String: Set<String>]?
    public var costs: [String: [CostPoint]]?
    public var botQuota: QuotaSnapshot?

    public init() {}
}

public struct CostPoint: Codable, Equatable, Sendable {
    public var at: Date
    public var usd: Double
}

/// Shared bookkeeping: de-duplicated samples and per-session info.
final class ReaderState {
    var samples: [TokenSample] = []
    /// Keys of samples already counted, with when they happened, so pruning can forget old ones.
    var seen: [String: Date] = [:]
    var sessions: [String: SessionInfo] = [:]

    func add(_ sample: TokenSample, key: String) {
        guard seen[key] == nil else { return }
        seen[key] = sample.timestamp
        samples.append(sample)
    }

    func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-retention)
        samples.removeAll { $0.timestamp < cutoff }
        seen = seen.filter { $0.value >= cutoff }
        sessions = sessions.filter { $0.value.lastActivity >= cutoff }
    }

    func export(into s: inout ReaderSnapshot) {
        s.samples = samples
        s.seen = seen
        s.sessions = sessions
    }

    func load(_ s: ReaderSnapshot) {
        samples = s.samples
        seen = s.seen
        sessions = s.sessions
    }

    func reading(now: Date) -> AgentReading {
        prune(now: now)
        var r = AgentReading()
        r.samples = samples
        r.sessions = sessions.values.sorted { $0.lastActivity > $1.lastActivity }
        return r
    }
}

// MARK: - Claude Code

public final class ClaudeReader: AgentReader {
    public let agent = AgentKind.claude
    private let root: String
    private let tailer = JSONLTailer()
    private let state = ReaderState()

    public func exportState() -> ReaderSnapshot {
        var s = ReaderSnapshot()
        s.offsets = tailer.offsets
        state.export(into: &s)
        return s
    }

    public func importState(_ s: ReaderSnapshot) {
        tailer.offsets = s.offsets
        state.load(s)
    }

    public init(home: String = NSHomeDirectory()) { root = home + "/.claude/projects" }

    /// One assistant line → a token sample plus its de-duplication key.
    public static func parse(_ obj: [String: Any], fallbackSession: String) -> (TokenSample, String)? {
        guard obj["type"] as? String == "assistant",
              let message = obj["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let ts = ISODate.parse(obj["timestamp"]) else { return nil }
        let tokens = TokenCounts(
            input: JSON.int(usage["input_tokens"]),
            output: JSON.int(usage["output_tokens"]),
            cacheRead: JSON.int(usage["cache_read_input_tokens"]),
            cacheWrite: JSON.int(usage["cache_creation_input_tokens"]))
        guard tokens.total > 0 else { return nil }
        let session = obj["sessionId"] as? String ?? fallbackSession
        // Streaming writes the same message several times; message id + request id is unique per call.
        let key = "\(message["id"] as? String ?? "")|\(obj["requestId"] as? String ?? ts.description)"
        let tools = (message["content"] as? [[String: Any]] ?? []).compactMap { c -> String? in
            c["type"] as? String == "tool_use" ? c["name"] as? String : nil
        }
        let sample = TokenSample(timestamp: ts, sessionID: session, model: message["model"] as? String, tokens: tokens,
                                 turnID: obj["promptId"] as? String,
                                 context: tokens.input + tokens.cacheRead + tokens.cacheWrite,
                                 tools: tools.isEmpty ? nil : tools)
        return (sample, key)
    }

    public func scan(now: Date) -> AgentReading {
        let cutoff = now.addingTimeInterval(-retention)
        for project in Files.children(root) where Files.isDirectory(project) {
            for file in Files.children(project) where file.hasSuffix(".jsonl") {
                guard let mtime = Files.mtime(file), mtime >= cutoff else { continue }
                let sessionID = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
                var info = state.sessions[sessionID] ?? SessionInfo(id: sessionID, agent: agent, lastActivity: mtime)
                info.lastActivity = mtime
                // Assistant lines carry cwd as well, so they are enough to name the project.
                let lines = tailer.newLines(at: file, containing: ["\"usage\"", "\"custom-title\""])
                for line in lines {
                    guard let obj = JSON.object(line) else { continue }
                    if info.cwd == nil, let cwd = obj["cwd"] as? String { info.cwd = cwd }
                    if obj["type"] as? String == "custom-title", let title = obj["customTitle"] as? String { info.title = title }
                    if let (sample, key) = Self.parse(obj, fallbackSession: sessionID) { state.add(sample, key: key) }
                }
                state.sessions[sessionID] = info
            }
        }
        return state.reading(now: now)
    }
}

// MARK: - Codex

public final class CodexReader: AgentReader {
    public let agent = AgentKind.codex
    private let root: String
    private let tailer = JSONLTailer()
    private let state = ReaderState()
    private var lastTotals: [String: Int] = [:]
    private var latestLimits: (Date, QuotaSnapshot)?
    private var fileSession: [String: String] = [:]
    private var fileModel: [String: String] = [:]
    private var fileTurn: [String: String] = [:]
    private var fileTools: [String: [String]] = [:]

    public func exportState() -> ReaderSnapshot {
        var s = ReaderSnapshot()
        s.offsets = tailer.offsets
        state.export(into: &s)
        s.lastTotals = lastTotals
        s.latestLimitsAt = latestLimits?.0
        s.latestLimits = latestLimits?.1
        s.fileSession = fileSession
        s.fileModel = fileModel
        s.fileTurn = fileTurn
        return s
    }

    public func importState(_ s: ReaderSnapshot) {
        tailer.offsets = s.offsets
        state.load(s)
        lastTotals = s.lastTotals ?? [:]
        if let at = s.latestLimitsAt, let q = s.latestLimits { latestLimits = (at, q) }
        fileSession = s.fileSession ?? [:]
        fileModel = s.fileModel ?? [:]
        fileTurn = s.fileTurn ?? [:]
    }

    public init(home: String = NSHomeDirectory()) { root = home + "/.codex/sessions" }

    public static func tokens(fromLastUsage u: [String: Any]) -> TokenCounts {
        // OpenAI counts cached input inside input, and reasoning inside output.
        let cached = JSON.int(u["cached_input_tokens"])
        let reasoning = JSON.int(u["reasoning_output_tokens"])
        return TokenCounts(
            input: max(0, JSON.int(u["input_tokens"]) - cached),
            output: max(0, JSON.int(u["output_tokens"]) - reasoning),
            cacheRead: cached,
            cacheWrite: JSON.int(u["cache_write_input_tokens"]),
            reasoning: reasoning)
    }

    public static func quota(fromRateLimits rl: [String: Any], fetchedAt: Date) -> QuotaSnapshot {
        var windows: [QuotaWindow] = []
        for key in ["primary", "secondary"] {
            guard let w = rl[key] as? [String: Any], let used = JSON.double(w["used_percent"]) else { continue }
            let minutes = JSON.int(w["window_minutes"])
            let reset = JSON.double(w["resets_at"]).map { Date(timeIntervalSince1970: $0) }
            windows.append(QuotaWindow(label: windowLabel(minutes: minutes), usedPercent: used, resetsAt: reset))
        }
        var extra: ExtraCredit?
        if let credits = rl["credits"] as? [String: Any], (credits["unlimited"] as? Bool) != true,
           let balance = JSON.double(credits["balance"]), balance > 0 {
            extra = ExtraCredit(label: "加購 credits", remaining: String(format: "%.1f credits", balance),
                                short: Format.tokens(Int(balance.rounded())), fraction: nil)
        }
        var q = QuotaSnapshot(windows: windows, fetchedAt: fetchedAt)
        q.extra = extra
        return q
    }

    static func windowLabel(minutes: Int) -> String {
        switch minutes {
        case 300: "5 小時"
        case 10080: "每週"
        case 0: "額度"
        default: minutes % 1440 == 0 ? "\(minutes / 1440) 天" : "\(minutes / 60) 小時"
        }
    }

    private func dayDirectories(now: Date) -> [String] {
        let cal = Calendar(identifier: .gregorian)
        return (0...retentionDays).compactMap { offset in
            guard let day = cal.date(byAdding: .day, value: -offset, to: now) else { return nil }
            let c = cal.dateComponents([.year, .month, .day], from: day)
            return String(format: "%@/%04d/%02d/%02d", root, c.year!, c.month!, c.day!)
        }
    }

    public func scan(now: Date) -> AgentReading {
        for dir in dayDirectories(now: now) {
            for file in Files.children(dir) where file.hasSuffix(".jsonl") {
                guard let mtime = Files.mtime(file) else { continue }
                let lines = tailer.newLines(at: file, containing: ["\"type\":\"token_count\"", "\"type\":\"session_meta\"", "\"type\":\"turn_context\"",
                                                                   "\"type\":\"task_started\"", "\"type\":\"task_complete\"",
                                                                   "\"type\":\"turn_aborted\"",
                                                                   "\"type\":\"function_call\"", "\"type\":\"custom_tool_call\""])
                var sessionID = fileSession[file] ?? URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
                var info = state.sessions[sessionID] ?? SessionInfo(id: sessionID, agent: agent, lastActivity: mtime)
                for line in lines {
                    guard let obj = JSON.object(line), let payload = obj["payload"] as? [String: Any] else { continue }
                    let ts = ISODate.parse(obj["timestamp"]) ?? mtime
                    if obj["type"] as? String == "turn_context", let model = payload["model"] as? String {
                        fileModel[file] = model
                        continue
                    }
                    if obj["type"] as? String == "session_meta", fileSession[file] == nil {
                        // A forked thread repeats its parent's meta later in the file; the first one is this file's.
                        if let id = payload["id"] as? String {
                            state.sessions[sessionID] = nil
                            sessionID = id
                            fileSession[file] = id
                            info.id = id
                        }
                        info.cwd = payload["cwd"] as? String ?? info.cwd
                        if (payload["originator"] as? String)?.localizedCaseInsensitiveContains("desktop") == true {
                            info.app = "com.openai.codex"
                        }
                        info.isSubagent = payload["thread_source"] as? String == "subagent"
                            || (payload["source"] as? [String: Any])?["subagent"] != nil
                        continue
                    }
                    switch payload["type"] as? String {
                    case "task_started":
                        info.turnOpen = true
                        if let turn = payload["turn_id"] as? String { fileTurn[file] = turn }
                    case "function_call", "custom_tool_call":
                        if let name = payload["name"] as? String { fileTools[file, default: []].append(name) }
                    case "task_complete", "turn_aborted":
                        info.turnOpen = false
                        if let message = payload["last_agent_message"] as? String, !message.isEmpty {
                            info.lastMessage = String(message.prefix(400))
                        }
                    case "token_count":
                        if let rl = payload["rate_limits"] as? [String: Any], latestLimits.map({ ts >= $0.0 }) ?? true {
                            latestLimits = (ts, Self.quota(fromRateLimits: rl, fetchedAt: ts))
                        }
                        guard let infoObj = payload["info"] as? [String: Any],
                              let last = infoObj["last_token_usage"] as? [String: Any] else { break }
                        // Codex repeats token_count when only rate limits change; count a call only when the running total grows.
                        let total = JSON.int((infoObj["total_token_usage"] as? [String: Any])?["total_tokens"])
                        if total > 0 {
                            if let prev = lastTotals[sessionID], total <= prev { break }
                            lastTotals[sessionID] = total
                        }
                        let tokens = Self.tokens(fromLastUsage: last)
                        let tools = fileTools.removeValue(forKey: file)
                        state.add(TokenSample(timestamp: ts, sessionID: sessionID, model: fileModel[file], tokens: tokens,
                                              turnID: fileTurn[file], context: JSON.int(last["input_tokens"]), tools: tools),
                                  key: "\(sessionID)|\(total)|\(ts.timeIntervalSince1970)")
                    default: break
                    }
                }
                info.lastActivity = mtime
                state.sessions[sessionID] = info
            }
        }
        var r = state.reading(now: now)
        r.localQuota = latestLimits?.1
        return r
    }
}

// MARK: - Gemini CLI

public final class GeminiReader: AgentReader {
    public let agent = AgentKind.gemini
    private let root: String
    private let antigravityRoot: String
    private let tailer = JSONLTailer()
    private let state = ReaderState()
    private var jsonMtimes: [String: Date] = [:]
    private var fileModel: [String: String] = [:]
    private var fileTurn: [String: String] = [:]

    public func exportState() -> ReaderSnapshot {
        var s = ReaderSnapshot()
        s.offsets = tailer.offsets
        state.export(into: &s)
        s.mtimes = jsonMtimes
        s.fileModel = fileModel
        s.fileTurn = fileTurn
        return s
    }

    public func importState(_ s: ReaderSnapshot) {
        tailer.offsets = s.offsets
        state.load(s)
        jsonMtimes = s.mtimes ?? [:]
        fileModel = s.fileModel ?? [:]
        fileTurn = s.fileTurn ?? [:]
    }

    public init(home: String = NSHomeDirectory()) {
        root = home + "/.gemini/tmp"
        antigravityRoot = home + "/.gemini/antigravity/brain"
    }

    public static func parse(_ m: [String: Any], session: String) -> (TokenSample, String)? {
        guard let t = m["tokens"] as? [String: Any], let ts = ISODate.parse(m["timestamp"]) else { return nil }
        // Gemini counts cached tokens inside input.
        let cached = JSON.int(t["cached"])
        let tokens = TokenCounts(
            input: max(0, JSON.int(t["input"]) - cached) + JSON.int(t["tool"]),
            output: JSON.int(t["output"]),
            cacheRead: cached,
            reasoning: JSON.int(t["thoughts"]))
        guard tokens.total > 0 else { return nil }
        let key = "\(session)|\(m["id"] as? String ?? ts.description)"
        return (TokenSample(timestamp: ts, sessionID: session, model: m["model"] as? String, tokens: tokens), key)
    }

    public func scan(now: Date) -> AgentReading {
        let cutoff = now.addingTimeInterval(-retention)
        for project in Files.children(root) where Files.isDirectory(project) {
            let cwd = (try? String(contentsOfFile: project + "/.project_root", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            for file in Files.children(project + "/chats") {
                guard let mtime = Files.mtime(file), mtime >= cutoff else { continue }
                var session = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
                var messages: [[String: Any]] = []
                if file.hasSuffix(".jsonl") {
                    for line in tailer.newLines(at: file, containing: ["\"tokens\"", "\"sessionId\""]) {
                        guard let obj = JSON.object(line) else { continue }
                        if let id = obj["sessionId"] as? String, obj["tokens"] == nil { session = id }
                        messages.append(obj)
                    }
                } else if file.hasSuffix(".json"), jsonMtimes[file] != mtime {
                    jsonMtimes[file] = mtime
                    if let obj = JSON.object(file: file) {
                        session = obj["sessionId"] as? String ?? session
                        messages = obj["messages"] as? [[String: Any]] ?? []
                    }
                }
                var added = false
                for m in messages {
                    if let (sample, key) = Self.parse(m, session: session) {
                        state.add(sample, key: key)
                        added = true
                    }
                }
                if added || state.sessions[session] != nil {
                    var info = state.sessions[session] ?? SessionInfo(id: session, agent: agent, cwd: cwd, lastActivity: mtime)
                    info.lastActivity = max(info.lastActivity, mtime)
                    state.sessions[session] = info
                }
            }
        }
        for dir in Files.children(antigravityRoot) where Files.isDirectory(dir) {
            let session = URL(fileURLWithPath: dir).lastPathComponent
            guard session != "tempmediaStorage" else { continue }
            let file = dir + "/.system_generated/logs/transcript.jsonl"
            guard let mtime = Files.mtime(file), mtime >= cutoff else { continue }
            var info = state.sessions[session] ?? SessionInfo(id: session, agent: agent, lastActivity: mtime)
            info.app = "com.google.antigravity"
            let lines = tailer.newLines(at: file, containing: ["\"PLANNER_RESPONSE\"", "\"USER_INPUT\""])
            for line in lines {
                guard let obj = JSON.object(line) else { continue }
                let type = obj["type"] as? String
                if type == "USER_INPUT" {
                    let step = JSON.int(obj["step_index"])
                    fileTurn[file] = "\(session)#\(step)"
                    if let content = obj["content"] as? String {
                        if info.title == nil,
                           let r1 = content.range(of: "<USER_REQUEST>"),
                           let r2 = content.range(of: "</USER_REQUEST>"), r1.upperBound < r2.lowerBound {
                            let req = content[r1.upperBound..<r2.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                            if !req.isEmpty { info.title = String(req.prefix(60)) }
                        }
                        if let r1 = content.range(of: "Model Selection` from "),
                           let r2 = content.range(of: " to ", range: r1.upperBound..<content.endIndex),
                           let r3 = content.range(of: ".", range: r2.upperBound..<content.endIndex) {
                            let rawModel = content[r2.upperBound..<r3.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                            if !rawModel.isEmpty, rawModel.count < 60 { fileModel[file] = rawModel }
                        }
                    }
                    continue
                }
                guard type == "PLANNER_RESPONSE",
                      let ts = ISODate.parse(obj["created_at"]) else { continue }
                let input = JSON.int(obj["input_tokens"])
                let cached = JSON.int(obj["cache_read_tokens"])
                let output = JSON.int(obj["output_tokens"])
                let tokens = TokenCounts(input: input, output: output, cacheRead: cached)
                guard tokens.total > 0 else { continue }
                let tools = (obj["tool_calls"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                let step = JSON.int(obj["step_index"])
                let model = (obj["model"] as? String) ?? fileModel[file] ?? "gemini-2.5-pro"
                let sample = TokenSample(timestamp: ts, sessionID: session, model: model, tokens: tokens,
                                         turnID: fileTurn[file], context: input + cached,
                                         tools: tools.isEmpty ? nil : tools)
                state.add(sample, key: "\(session)|\(step)|\(ts.timeIntervalSince1970)")
                if let text = obj["content"] as? String, !text.isEmpty {
                    info.lastMessage = String(text.prefix(400))
                }
            }
            info.lastActivity = max(info.lastActivity, mtime)
            state.sessions[session] = info
        }
        var r = state.reading(now: now)
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)
        let nextMidnight = cal.date(byAdding: .day, value: 1, to: todayStart)
        let fiveHoursAgo = now.addingTimeInterval(-5 * 3600)
        let fiveHourSamples = r.samples.filter { $0.timestamp >= fiveHoursAgo }
        let todaySamples = r.samples.filter { $0.timestamp >= todayStart }
        let fiveHourReset = fiveHourSamples.map(\.timestamp).min()?.addingTimeInterval(5 * 3600)
        let used5h = min(100.0, Double(fiveHourSamples.count) / 300.0 * 100.0)
        let usedDay = min(100.0, Double(todaySamples.count) / 1500.0 * 100.0)
        r.localQuota = QuotaSnapshot(
            windows: [
                QuotaWindow(label: "5 小時", usedPercent: used5h, resetsAt: fiveHourReset),
                QuotaWindow(label: "每日額度", usedPercent: usedDay, resetsAt: nextMidnight)
            ],
            fetchedAt: now
        )
        return r
    }
}

// MARK: - GitHub Copilot CLI

public final class CopilotReader: AgentReader {
    public let agent = AgentKind.copilot
    private let root: String
    private let tailer = JSONLTailer()
    private let state = ReaderState()
    private var pending: [String: Set<String>] = [:]

    public func exportState() -> ReaderSnapshot {
        var s = ReaderSnapshot()
        s.offsets = tailer.offsets
        state.export(into: &s)
        s.pending = pending
        return s
    }

    public func importState(_ s: ReaderSnapshot) {
        tailer.offsets = s.offsets
        state.load(s)
        pending = s.pending ?? [:]
    }

    public init(home: String = NSHomeDirectory()) { root = home + "/.copilot/session-state" }

    public static func parse(_ obj: [String: Any], session: String) -> (TokenSample, String)? {
        guard obj["type"] as? String == "session.usage_record",
              let usage = (obj["data"] as? [String: Any])?["usage"] as? [String: Any],
              let ts = ISODate.parse(obj["timestamp"]) else { return nil }
        // Copilot reports cache reads and writes inside inputTokens.
        let cacheRead = JSON.int(usage["cacheReadTokens"])
        let cacheWrite = JSON.int(usage["cacheWriteTokens"])
        let reasoning = JSON.int(usage["reasoningTokens"])
        let tokens = TokenCounts(
            input: max(0, JSON.int(usage["inputTokens"]) - cacheRead - cacheWrite),
            output: max(0, JSON.int(usage["outputTokens"]) - reasoning),
            cacheRead: cacheRead, cacheWrite: cacheWrite, reasoning: reasoning)
        let key = obj["id"] as? String ?? "\(session)|\(ts.timeIntervalSince1970)"
        return (TokenSample(timestamp: ts, sessionID: session, model: usage["model"] as? String, tokens: tokens), key)
    }

    /// Reads `cwd:` and the first line of `name:` from workspace.yaml without a YAML parser.
    static func workspace(_ path: String) -> (cwd: String?, name: String?) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return (nil, nil) }
        var cwd: String?, name: String?
        for line in text.split(separator: "\n") {
            if cwd == nil, line.hasPrefix("cwd:") { cwd = line.dropFirst(4).trimmingCharacters(in: .whitespaces) }
            if name == nil, line.hasPrefix("name:") {
                let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty, value != "|", value != ">" { name = String(value.prefix(60)) }
            }
        }
        return (cwd, name)
    }

    public func scan(now: Date) -> AgentReading {
        let cutoff = now.addingTimeInterval(-retention)
        for dir in Files.children(root) where Files.isDirectory(dir) {
            let file = dir + "/events.jsonl"
            guard let mtime = Files.mtime(file), mtime >= cutoff else { continue }
            let session = URL(fileURLWithPath: dir).lastPathComponent
            var info = state.sessions[session] ?? {
                let ws = Self.workspace(dir + "/workspace.yaml")
                return SessionInfo(id: session, agent: agent, cwd: ws.cwd, title: ws.name, lastActivity: mtime)
            }()
            let lines = tailer.newLines(at: file, containing: ["\"type\":\"session.usage_record\"", "\"type\":\"permission.",
                                                               "\"type\":\"assistant.turn_"])
            for line in lines {
                guard let obj = JSON.object(line) else { continue }
                let data = obj["data"] as? [String: Any]
                switch obj["type"] as? String {
                case "permission.requested":
                    if let id = data?["requestId"] as? String { pending[session, default: []].insert(id) }
                case "permission.completed":
                    if let id = data?["requestId"] as? String { pending[session]?.remove(id) }
                case "assistant.turn_start": info.turnOpen = true
                case "assistant.turn_end": info.turnOpen = false
                default:
                    if let (sample, key) = Self.parse(obj, session: session) { state.add(sample, key: key) }
                }
            }
            info.lastActivity = mtime
            // A request left open by a crashed session should not keep the HUD asking forever.
            info.pendingApproval = !(pending[session]?.isEmpty ?? true) && now.timeIntervalSince(mtime) < 600
            state.sessions[session] = info
        }
        return state.reading(now: now)
    }
}

// MARK: - Grok CLI

public final class GrokReader: AgentReader {
    public let agent = AgentKind.grok
    private let root: String
    private let state = ReaderState()
    private var costs: [String: [CostPoint]] = [:]
    private var mtimes: [String: Date] = [:]

    private let home: String

    public func exportState() -> ReaderSnapshot {
        var s = ReaderSnapshot()
        state.export(into: &s)
        s.costs = costs
        s.mtimes = mtimes
        s.botQuota = botQuota
        return s
    }

    public func importState(_ s: ReaderSnapshot) {
        state.load(s)
        costs = s.costs ?? [:]
        mtimes = s.mtimes ?? [:]
        botQuota = s.botQuota
    }

    public init(home: String = NSHomeDirectory()) {
        self.home = home
        root = home + "/.grok/sessions"
    }

    /// xAI reports cost in ticks of 1e-10 USD.
    public static let ticksPerUSD = 1e10

    public static func parseTurns(_ usage: [String: Any], session: String) -> [(TokenSample, Double, String)] {
        let model = (usage["session"] as? [String: Any])?["primaryModelId"] as? String
        return (usage["turns"] as? [[String: Any]] ?? []).compactMap { t in
            guard let ts = ISODate.parse(t["endedAt"]) else { return nil }
            // Grok counts cache reads inside input and reasoning inside output.
            let cached = JSON.int(t["cachedReadTokens"])
            let reasoning = JSON.int(t["reasoningTokens"])
            let tokens = TokenCounts(
                input: max(0, JSON.int(t["inputTokens"]) - cached),
                output: max(0, JSON.int(t["outputTokens"]) - reasoning),
                cacheRead: cached, cacheWrite: JSON.int(t["cacheCreationTokens"]), reasoning: reasoning)
            let cost = (JSON.double(t["costUsdTicks"]) ?? 0) / ticksPerUSD
            let key = "\(session)|\(JSON.int(t["turnNumber"]))"
            let sample = TokenSample(timestamp: ts, sessionID: session, model: t["primaryModelId"] as? String ?? model,
                                     tokens: tokens, costUSD: cost, turnID: "\(session)#\(JSON.int(t["turnNumber"]))",
                                     context: JSON.int(t["inputTokens"]))
            return (sample, cost, key)
        }
    }

    public func scan(now: Date) -> AgentReading {
        let cutoff = now.addingTimeInterval(-retention)
        for project in Files.children(root) where Files.isDirectory(project) {
            let cwd = URL(fileURLWithPath: project).lastPathComponent.removingPercentEncoding
            for dir in Files.children(project) where Files.isDirectory(dir) {
                let usagePath = dir + "/usage.json"
                guard let mtime = Files.mtime(usagePath) ?? Files.mtime(dir), mtime >= cutoff else { continue }
                let session = URL(fileURLWithPath: dir).lastPathComponent
                if mtimes[usagePath] != mtime, let usage = JSON.object(file: usagePath) {
                    mtimes[usagePath] = mtime
                    var sessionCosts: [CostPoint] = []
                    for (sample, cost, key) in Self.parseTurns(usage, session: session) {
                        state.add(sample, key: key)
                        sessionCosts.append(CostPoint(at: sample.timestamp, usd: cost))
                    }
                    costs[session] = sessionCosts
                }
                let active = [dir + "/events.jsonl", dir + "/updates.jsonl"].compactMap(Files.mtime).max() ?? mtime
                var info = state.sessions[session] ?? SessionInfo(id: session, agent: agent, cwd: cwd, lastActivity: active)
                info.lastActivity = max(active, mtime)
                state.sessions[session] = info
            }
        }
        scanBot(now: now, cutoff: cutoff)
        var r = state.reading(now: now)
        let dayAgo = now.addingTimeInterval(-24 * 3600)
        r.costUSD = costs.values.joined().filter { $0.at >= dayAgo }.map(\.usd).reduce(0, +)
        r.localQuota = botQuota
        return r
    }

    // MARK: Grok Bot desktop app

    private var botQuota: QuotaSnapshot?
    private var botRoot: String { home + "/Library/Application Support/Grok Bot/sand-client-persistence" }

    /// Grok Bot names each persisted slice by its key in unpadded lowercase base32.
    static func decodeSliceName(_ file: String) -> String? {
        guard file.hasSuffix(".blob") else { return nil }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var bits = 0, value = 0
        var bytes: [UInt8] = []
        for ch in file.dropLast(5) {
            guard let index = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | index
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((value >> bits) & 0xFF))
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// The weekly quota the Grok Bot app caches after it last asked its server.
    public static func parseBotUsage(_ obj: [String: Any], now: Date) -> QuotaSnapshot? {
        guard let reading = (obj["value"] as? [String: Any])?["reading"] as? [String: Any],
              let usage = reading["usage"] as? [String: Any],
              let used = JSON.double(usage["percentUsed"]) else { return nil }
        let reset = JSON.double(usage["nextResetMs"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        var notes: [String] = []
        if let plan = usage["grokPlanLabel"] as? String { notes.append(plan) }
        // The cache's `onDemand` block is not the prepaid balance shown under 用量與帳單 (it reported $0 used of $30
        // while $26.32 had been spent), so it is not turned into a balance. Grok Bot keeps that balance server-side only.
        let extra: ExtraCredit? = nil
        let readAt = JSON.double(reading["readAtMs"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        if let readAt, now.timeIntervalSince(readAt) > 3600 {
            notes.append("Grok Bot 於 \(Format.ago(readAt, now: now))更新")
        }
        // A reset that has already passed means the cached percentage is stale.
        let effective = (reset.map { $0 < now } ?? false) ? 0 : used
        var q = QuotaSnapshot(windows: [QuotaWindow(label: "Grok Bot 每週", usedPercent: effective, resetsAt: reset)],
                              note: notes.isEmpty ? nil : notes.joined(separator: " · "), fetchedAt: readAt)
        q.extra = extra
        return q
    }

    private func scanBot(now: Date, cutoff: Date) {
        for file in Files.children(botRoot) {
            let name = URL(fileURLWithPath: file).lastPathComponent
            guard let key = Self.decodeSliceName(name) else { continue }
            if key.hasSuffix(".weekly-usage.cache") {
                guard let data = FileManager.default.contents(atPath: file),
                      let start = data.firstIndex(of: UInt8(ascii: "{")),
                      let obj = (try? JSONSerialization.jsonObject(with: data[start...])) as? [String: Any] else { continue }
                botQuota = Self.parseBotUsage(obj, now: now)
            } else if let range = key.range(of: ".transcript.replicas.") {
                guard let mtime = Files.mtime(file), mtime >= cutoff else { continue }
                let id = String(key[range.upperBound...])
                var info = state.sessions[id] ?? SessionInfo(id: id, agent: agent, title: "Grok Bot 對話", lastActivity: mtime)
                info.lastActivity = mtime
                info.app = "com.anysphere.sand"
                state.sessions[id] = info
            }
        }
    }
}

/// Saves each reader's progress so a relaunch picks up where the last run stopped instead of re-reading everything.
public struct ReaderCache {
    public let directory: String

    public init(directory: String = Bridge.directory + "/cache") { self.directory = directory }

    private func path(_ agent: AgentKind) -> String { directory + "/\(agent.rawValue).plist" }

    public func load(_ agent: AgentKind) -> ReaderSnapshot? {
        guard let data = FileManager.default.contents(atPath: path(agent)),
              let s = try? PropertyListDecoder().decode(ReaderSnapshot.self, from: data),
              s.version == ReaderSnapshot.currentVersion else { return nil }
        return s
    }

    public func save(_ snapshot: ReaderSnapshot, for agent: AgentKind) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(snapshot).write(to: URL(fileURLWithPath: path(agent)), options: .atomic)
        chmod(path(agent), 0o600)
    }

    public func clear() { try? FileManager.default.removeItem(atPath: directory) }
}
