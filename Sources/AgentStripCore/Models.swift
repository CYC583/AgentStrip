import Foundation

public enum AgentKind: String, CaseIterable, Codable, Sendable {
    case claude, codex, gemini, copilot, grok

    public var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .gemini: "Gemini"
        case .copilot: "Copilot"
        case .grok: "Grok"
        }
    }

    /// Monogram drawn inside the ring. Brand logos are deliberately not bundled.
    public var monogram: String {
        switch self {
        case .claude: "C"
        case .codex: "X"
        case .gemini: "G"
        case .copilot: "P"
        case .grok: "K"
        }
    }

    /// Accent colour as RGB in 0...1.
    public var rgb: (Double, Double, Double) {
        switch self {
        case .claude: (0.85, 0.47, 0.34)
        case .codex: (0.20, 0.72, 0.55)
        case .gemini: (0.33, 0.52, 0.98)
        case .copilot: (0.62, 0.45, 0.95)
        case .grok: (0.85, 0.85, 0.88)
        }
    }
}

public struct TokenCounts: Codable, Equatable, Sendable {
    public var input = 0
    public var output = 0
    public var cacheRead = 0
    public var cacheWrite = 0
    public var reasoning = 0

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, reasoning: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.reasoning = reasoning
    }

    public var total: Int { input + output + cacheRead + cacheWrite + reasoning }

    public static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: a.input + b.input, output: a.output + b.output,
                    cacheRead: a.cacheRead + b.cacheRead, cacheWrite: a.cacheWrite + b.cacheWrite,
                    reasoning: a.reasoning + b.reasoning)
    }
}

public struct TokenSample: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let sessionID: String
    public let model: String?
    public let tokens: TokenCounts
    /// What the agent itself recorded as the cost (Grok); otherwise the cost is estimated from list prices.
    public var costUSD: Double?
    /// The turn (one user prompt and everything the agent did for it) this call belongs to, when known.
    public var turnID: String?
    /// Prompt size the model saw on this call: new input plus cached context.
    public var context: Int?
    /// Tools the model asked for in this call.
    public var tools: [String]?

    public init(timestamp: Date, sessionID: String, model: String?, tokens: TokenCounts,
                costUSD: Double? = nil, turnID: String? = nil, context: Int? = nil, tools: [String]? = nil) {
        self.timestamp = timestamp
        self.sessionID = sessionID
        self.model = model
        self.tokens = tokens
        self.costUSD = costUSD
        self.turnID = turnID
        self.context = context
        self.tools = tools
    }
}

public enum SessionStatus: String, Codable, Sendable {
    case working, waiting, idle
}

public struct SessionInfo: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var agent: AgentKind
    public var cwd: String?
    public var title: String?
    public var lastActivity: Date
    public var pendingApproval = false
    public var turnOpen = false
    /// A hook reported the turn finished, so recent file activity is not "working".
    public var settled = false
    /// The agent's last reply when a turn finished, for the "done" card.
    public var lastMessage: String?
    /// A helper thread a session spawned (e.g. a Codex subagent); not something the user talks to directly.
    public var isSubagent = false
    /// Bundle id of the desktop app that runs this session, when it is not a terminal.
    public var app: String?
    /// Where the session's terminal lives, learned from hooks; used to jump back to it.
    public var terminal: TerminalLocation?

    public init(id: String, agent: AgentKind, cwd: String? = nil, title: String? = nil, lastActivity: Date) {
        self.id = id
        self.agent = agent
        self.cwd = cwd
        self.title = title
        self.lastActivity = lastActivity
    }

    public func status(now: Date = Date()) -> SessionStatus {
        if pendingApproval { return .waiting }
        if settled { return .idle }
        let age = now.timeIntervalSince(lastActivity)
        if age < 20 || (turnOpen && age < 120) { return .working }
        return .idle
    }

    public var projectName: String {
        guard let cwd, !cwd.isEmpty else { return "—" }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }
}

public struct QuotaWindow: Codable, Equatable, Sendable {
    public let label: String
    public let usedPercent: Double
    public let resetsAt: Date?

    public init(label: String, usedPercent: Double, resetsAt: Date?) {
        self.label = label
        self.usedPercent = max(0, min(100, usedPercent))
        self.resetsAt = resetsAt
    }
}

public struct QuotaSnapshot: Codable, Equatable, Sendable {
    public var windows: [QuotaWindow] = []
    /// Credits bought on top of the plan; what keeps the agent going once the plan is used up.
    public var extra: ExtraCredit?
    public var note: String?
    public var error: String?
    public var fetchedAt: Date?

    public init(windows: [QuotaWindow] = [], note: String? = nil, error: String? = nil, fetchedAt: Date? = nil) {
        self.windows = windows
        self.note = note
        self.error = error
        self.fetchedAt = fetchedAt
    }

    /// The most-used window decides the ring colour.
    public var maxUsed: Double? { windows.map(\.usedPercent).max() }
}

public struct ExtraCredit: Codable, Equatable, Sendable {
    public let label: String
    /// Ready to show, e.g. "$27.50" or "1,200.6 credits".
    public let remaining: String
    /// Compact form for the ring badge, e.g. "$27" or "1.2K".
    public let short: String
    /// Share of the purchase still left, when the total is known.
    public let fraction: Double?

    public init(label: String, remaining: String, short: String, fraction: Double?) {
        self.label = label
        self.remaining = remaining
        self.short = short
        self.fraction = fraction.map { max(0, min(1, $0)) }
    }
}

/// What one reader currently knows about its agent.
public struct AgentReading: Sendable {
    public var samples: [TokenSample] = []
    public var sessions: [SessionInfo] = []
    public var localQuota: QuotaSnapshot?
    public var costUSD: Double?

    public init() {}
}

/// Enough about a terminal to bring the exact tab or pane back to the front.
public struct TerminalLocation: Codable, Equatable, Sendable {
    public var tty: String?
    public var termProgram: String?
    public var itermSessionID: String?
    public var hostBundleID: String?
    public var weztermPane: String?
    public var kittyWindow: String?
    public var tmuxPane: String?
    public var tmuxSocket: String?
    public var zellijSession: String?
    public var zellijPane: String?
    /// e.g. "JetBrains-JediTerm" inside a JetBrains IDE's terminal.
    public var terminalEmulator: String?

    public init(tty: String? = nil, termProgram: String? = nil, itermSessionID: String? = nil, hostBundleID: String? = nil) {
        self.tty = tty
        self.termProgram = termProgram
        self.itermSessionID = itermSessionID
        self.hostBundleID = hostBundleID
    }

    /// Reads everything useful from a hook's environment.
    public init(environment env: [String: String], tty: String?) {
        self.init(tty: tty, termProgram: env["TERM_PROGRAM"],
                  itermSessionID: env["ITERM_SESSION_ID"].flatMap { $0.split(separator: ":").last.map(String.init) },
                  hostBundleID: env["__CFBundleIdentifier"])
        weztermPane = env["WEZTERM_PANE"]
        kittyWindow = env["KITTY_WINDOW_ID"]
        tmuxPane = env["TMUX_PANE"]
        tmuxSocket = env["TMUX"].flatMap { $0.split(separator: ",").first.map(String.init) }
        zellijSession = env["ZELLIJ_SESSION_NAME"]
        zellijPane = env["ZELLIJ_PANE_ID"]
        terminalEmulator = env["TERMINAL_EMULATOR"]
    }
}

/// One way of bringing a session back to the front. `JumpPlan.steps` lists them best first;
/// the app tries each until one works.
public enum JumpStep: Equatable, Sendable {
    case openURL(String)
    case terminalTab(tty: String)
    case itermSession(id: String)
    /// A terminal's own CLI selects the pane; afterwards the host app is brought forward.
    case cli(tool: String, args: [String])
    /// Opening the project folder with this app focuses its existing window for that folder (VS Code, Cursor, Zed, JetBrains).
    case openFolder(bundleID: String, path: String)
    case activate(bundleID: String)
    case terminalAtFolder(path: String)
}

public enum JumpPlan {
    public static let agentApps: [AgentKind: String] = [.claude: "com.anthropic.claudefordesktop", .codex: "com.openai.codex",
                                                        .grok: "com.anysphere.sand", .gemini: "com.google.GeminiMacOS"]

    /// Editors and IDEs whose integrated terminal lives inside a project window.
    public static let editors: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf",
        "com.trae.app", "dev.zed.Zed", "com.vscodium",
    ]

    public static let terminalApps: [String: String] = [
        "Apple_Terminal": "com.apple.Terminal", "iTerm.app": "com.googlecode.iterm2", "ghostty": "com.mitchellh.ghostty",
        "WezTerm": "com.github.wez.wezterm", "WarpTerminal": "dev.warp.Warp-Stable", "kitty": "net.kovidgoyal.kitty",
        "vscode": "com.microsoft.VSCode", "zed": "dev.zed.Zed",
    ]

    static func valid(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }

    public static func steps(agent: AgentKind, sessionID: String?, terminal t: TerminalLocation?, cwd: String?, app: String?) -> [JumpStep] {
        var steps: [JumpStep] = []
        let host = t?.hostBundleID ?? t?.termProgram.flatMap { terminalApps[$0] }
        let jetbrains = t?.terminalEmulator?.hasPrefix("JetBrains") == true || (host?.hasPrefix("com.jetbrains.") ?? false)
        let inTerminal = t.map { $0.tty != nil || $0.tmuxPane != nil || $0.weztermPane != nil || $0.kittyWindow != nil } ?? false

        // A session that lives in a desktop app goes back to that app (Codex straight to the thread).
        if !inTerminal, let a = app ?? (host.map { editors.contains($0) || jetbrains ? nil : $0 } ?? nil) ?? agentApps[agent] {
            if a == "com.openai.codex", let id = sessionID, valid(id, #"^[0-9a-fA-F-]{8,64}$"#) { steps.append(.openURL("codex://threads/\(id)")) }
            steps.append(.activate(bundleID: a))
        }
        if let t {
            // Multiplexers first: they choose the pane, then the terminal around them is raised.
            if let pane = t.tmuxPane, valid(pane, #"^%[0-9]{1,6}$"#) {
                var base: [String] = []
                if let sock = t.tmuxSocket, valid(sock, #"^/[A-Za-z0-9._/-]{1,200}$"#) { base = ["-S", sock] }
                steps.append(.cli(tool: "tmux", args: base + ["switch-client", "-t", pane, ";", "select-window", "-t", pane, ";", "select-pane", "-t", pane]))
            }
            if let s = t.zellijSession, valid(s, #"^[A-Za-z0-9._-]{1,80}$"#), let p = t.zellijPane, valid(p, #"^[0-9]{1,6}$"#) {
                steps.append(.cli(tool: "zellij", args: ["--session", s, "action", "focus-pane-with-id", p]))
            }
            if let pane = t.weztermPane, valid(pane, #"^[0-9]{1,8}$"#) {
                steps.append(.cli(tool: "wezterm", args: ["cli", "activate-pane", "--pane-id", pane]))
            }
            if let w = t.kittyWindow, valid(w, #"^[0-9]{1,8}$"#) {
                steps.append(.cli(tool: "kitten", args: ["@", "focus-window", "--match", "id:\(w)"]))
            }
            if let id = t.itermSessionID, valid(id, #"^[A-Za-z0-9-]{8,64}$"#) { steps.append(.itermSession(id: id)) }
            if t.termProgram == "Apple_Terminal", let tty = t.tty, valid(tty, #"^/dev/ttys[0-9]{1,4}$"#) { steps.append(.terminalTab(tty: tty)) }
            // Editors and IDEs: reopening the folder with the same app focuses that project's window.
            if let h = host, editors.contains(h) || jetbrains, let cwd { steps.append(.openFolder(bundleID: h, path: cwd)) }
            if let h = host { steps.append(.activate(bundleID: h)) }
        }
        if let cwd { steps.append(.terminalAtFolder(path: cwd)) }
        return steps
    }
}
