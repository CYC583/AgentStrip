import Foundation

/// The hook program and the app talk over a Unix socket that only this user can open.
/// Each connection carries one JSON line from the hook; approval requests also get one JSON line back.
public enum Bridge {
    public static var directory: String { NSHomeDirectory() + "/.agentstrip" }
    public static var socketPath: String { directory + "/agentstrip.sock" }
    public static var hookBinaryPath: String { directory + "/bin/agentstrip-hook" }
    /// How long a hook waits for an answer before handing the decision back to the agent.
    public static let approvalTimeout: TimeInterval = 590
    public static let maxMessageBytes = 1 << 20
}

public enum HookKind: String, Codable, Sendable {
    case approval     // the agent is waiting for allow/deny
    case working      // a turn started
    case idle         // the session went quiet without finishing a turn (ended, failed)
    case finished     // a turn finished: the agent has replied
    case waiting      // the agent is showing its own permission prompt
    case sessionStart
    case statusLine   // Claude Code status line payload (carries rate limits)
}

public struct HookMessage: Codable, Equatable, Sendable {
    public var agent: AgentKind
    public var kind: HookKind
    public var sessionID: String
    public var cwd: String?
    public var toolName: String?
    /// A short human-readable description of what the tool is about to do.
    public var toolSummary: String?
    public var canAlwaysAllow = false
    public var terminal: TerminalLocation?
    public var quota: [QuotaWindowWire]?
    /// The agent's last reply, when a turn finished.
    public var lastMessage: String?
    /// Multiple-choice questions the agent is asking (Claude's AskUserQuestion).
    public var questions: [AgentQuestion]?
    /// Process ids from the hook up towards the agent; lets the app tell which session an MCP call comes from.
    public var ancestors: [Int32]?

    public init(agent: AgentKind, kind: HookKind, sessionID: String) {
        self.agent = agent
        self.kind = kind
        self.sessionID = sessionID
    }
}

public struct QuotaWindowWire: Codable, Equatable, Sendable {
    public var label: String
    public var usedPercent: Double
    public var resetsAt: Double?
}

public struct AgentQuestion: Codable, Equatable, Sendable {
    public struct Option: Codable, Equatable, Sendable {
        public var label: String
        public var description: String?
    }
    public var question: String
    public var header: String?
    public var options: [Option]
    public var multiSelect: Bool
}

public enum Decision: String, Codable, Sendable {
    case allow, alwaysAllow, deny
    /// Let the agent ask in its own window, as if AgentStrip were not there.
    case passThrough
}

public struct HookReply: Codable, Equatable, Sendable {
    public var decision: Decision
    /// Chosen answers for `questions`, keyed by question text. One entry per selected label (or free text).
    public var answers: [String: [String]]?
    public init(_ decision: Decision, answers: [String: [String]]? = nil) {
        self.decision = decision
        self.answers = answers
    }
}

/// Turns each agent's hook stdin into a `HookMessage`, and a `Decision` into the stdout that agent expects.
public enum HookTranslator {
    /// Events whose answer the agent waits for.
    public static func isApproval(agent: AgentKind, event: String) -> Bool {
        switch (agent, event) {
        case (.claude, "PermissionRequest"), (.codex, "PermissionRequest"),
             (.copilot, "permissionRequest"), (.gemini, "BeforeTool"), (.gemini, "PreToolUse"): true
        default: false
        }
    }

    public static func message(agent: AgentKind, event: String, input: [String: Any]) -> HookMessage? {
        func str(_ keys: String...) -> String? {
            for k in keys { if let v = input[k] as? String, !v.isEmpty { return v } }
            return nil
        }
        let session = str("session_id", "sessionId", "conversationId") ?? "unknown"
        let kind: HookKind
        if isApproval(agent: agent, event: event) {
            kind = .approval
        } else {
            switch event {
            case "SessionStart", "sessionStart": kind = .sessionStart
            case "UserPromptSubmit", "userPromptSubmit", "BeforeAgent", "PreInvocation": kind = .working
            case "Stop", "agentStop", "AfterAgent", "PostInvocation": kind = .finished
            case "SessionEnd", "sessionEnd", "StopFailure", "StopCancelled": kind = .idle
            case "Notification", "notification":
                let type = (str("notification_type", "notificationType") ?? "").lowercased()
                let text = (str("message") ?? "").lowercased()
                let asks = type.contains("permission") || type.contains("elicitation")
                    || text.contains("permission") || text.contains("approv")
                if asks { kind = .waiting } else if type.contains("idle") { kind = .idle } else { return nil }
            case "StatusLine": kind = .statusLine
            default: return nil
            }
        }
        var m = HookMessage(agent: agent, kind: kind, sessionID: session)
        m.cwd = str("cwd", "workspaceRoot") ?? (input["workspace"] as? [String: Any])?["current_dir"] as? String ?? (input["workspacePaths"] as? [String])?.first
        if kind == .approval {
            let tc = input["toolCall"] as? [String: Any]
            m.toolName = str("tool_name", "toolName") ?? (tc?["name"] as? String)
            m.toolSummary = summarize(tool: m.toolName, input: input["tool_input"] ?? input["toolInput"] ?? input["toolArgs"] ?? tc?["args"])
            m.canAlwaysAllow = agent == .claude && !((input["permission_suggestions"] as? [Any]) ?? []).isEmpty
            if agent == .claude, m.toolName == "AskUserQuestion" {
                m.questions = questions(from: input["tool_input"])
                m.canAlwaysAllow = false
            }
        }
        if kind == .finished, let text = str("last_assistant_message", "lastAssistantMessage", "last_agent_message") {
            m.lastMessage = String(text.prefix(400))
        }
        if kind == .statusLine { m.quota = claudeRateLimits(input["rate_limits"]) }
        return m
    }

    public static func questions(from toolInput: Any?) -> [AgentQuestion]? {
        guard let raw = (toolInput as? [String: Any])?["questions"] as? [[String: Any]] else { return nil }
        let qs = raw.compactMap { q -> AgentQuestion? in
            guard let text = q["question"] as? String else { return nil }
            let options = (q["options"] as? [[String: Any]] ?? []).compactMap { o -> AgentQuestion.Option? in
                (o["label"] as? String).map { AgentQuestion.Option(label: $0, description: o["description"] as? String) }
            }
            return AgentQuestion(question: text, header: q["header"] as? String, options: options,
                                 multiSelect: q["multiSelect"] as? Bool ?? false)
        }
        return qs.isEmpty ? nil : qs
    }

    /// Picks the field that says what will actually happen: the command, the file, or the URL.
    public static func summarize(tool: String?, input: Any?) -> String? {
        var obj = input as? [String: Any]
        if obj == nil, let s = input as? String {
            obj = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
            if obj == nil { return String(s.prefix(300)) }
        }
        guard let obj else { return nil }
        for key in ["command", "CommandLine", "cmd", "file_path", "filePath", "path", "Path", "absolute_path", "url", "pattern", "query", "description", "toolSummary"] {
            if let v = obj[key] as? String, !v.isEmpty { return String(v.prefix(300)) }
            if let v = obj[key] as? [String] { return String(v.joined(separator: " ").prefix(300)) }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return nil }
        return String(String(decoding: data, as: UTF8.self).prefix(300))
    }

    /// Claude Code's status line input: rate_limits.{five_hour,seven_day}.{used_percentage,resets_at}.
    public static func claudeRateLimits(_ value: Any?) -> [QuotaWindowWire]? {
        guard let limits = value as? [String: Any] else { return nil }
        let names = [("five_hour", "5 小時"), ("seven_day", "每週"), ("seven_day_opus", "每週 Opus"), ("seven_day_sonnet", "每週 Sonnet")]
        let windows = names.compactMap { key, label -> QuotaWindowWire? in
            guard let w = limits[key] as? [String: Any],
                  let used = JSON.double(w["used_percentage"]) ?? JSON.double(w["utilization"]) else { return nil }
            let reset = JSON.double(w["resets_at"]) ?? ISODate.parse(w["resets_at"])?.timeIntervalSince1970
            return QuotaWindowWire(label: label, usedPercent: used, resetsAt: reset)
        }
        return windows.isEmpty ? nil : windows
    }

    /// The exact stdout each agent expects. nil means print nothing, which every agent treats as "no opinion".
    public static func output(agent: AgentKind, event: String, decision: Decision, input: [String: Any],
                              answers: [String: [String]]? = nil) -> String? {
        let reason = "使用者在 AgentStrip 拒絕了這個動作"
        var payload: [String: Any]
        switch (agent, decision) {
        case (_, .passThrough):
            return nil
        case (.claude, _), (.codex, _):
            var d: [String: Any] = ["behavior": decision == .deny ? "deny" : "allow"]
            if decision == .deny { d["message"] = reason }
            // Codex fails closed on updatedPermissions, so only Claude gets "always allow".
            if agent == .claude, decision == .alwaysAllow, let suggestions = input["permission_suggestions"] as? [Any], !suggestions.isEmpty {
                d["updatedPermissions"] = suggestions
            }
            // Answering AskUserQuestion: the original input plus `answers`, which Claude shows as the user's reply.
            if agent == .claude, decision != .deny, let answers, !answers.isEmpty,
               var toolInput = input["tool_input"] as? [String: Any] {
                let multi = Set((questions(from: toolInput) ?? []).filter(\.multiSelect).map(\.question))
                var out: [String: Any] = [:]
                for (q, picked) in answers where !picked.isEmpty {
                    out[q] = multi.contains(q) ? picked : picked.joined(separator: ", ")
                }
                toolInput["answers"] = out
                d["updatedInput"] = toolInput
            }
            payload = ["hookSpecificOutput": ["hookEventName": event, "decision": d]]
        case (.copilot, _):
            payload = ["behavior": decision == .deny ? "deny" : "allow"]
            if decision == .deny { payload["message"] = reason }
        case (.gemini, _):
            payload = ["decision": decision == .deny ? "deny" : "allow"]
            if decision == .deny { payload["reason"] = reason }
        case (.grok, _):
            return nil
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
