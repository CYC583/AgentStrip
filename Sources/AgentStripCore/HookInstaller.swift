import Foundation

/// Adds AgentStrip's hooks to each agent's own configuration, next to whatever is already there,
/// and removes exactly those entries again. Every file it changes is backed up first.
public struct HookInstaller {
    public let home: String
    public let hookCommand: String
    static let marker = "agentstrip-hook"

    public init(home: String = NSHomeDirectory(), hookBinary: String = Bridge.hookBinaryPath) {
        self.home = home
        hookCommand = "'" + hookBinary.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public enum InstallError: Error, Equatable {
        case unreadable(String)
    }

    struct Plan {
        let file: String
        /// Claude-style `hooks.<Event>` lists in a settings file shared with other tools.
        let shared: Bool
        let events: [(name: String, timeout: Int, matcher: String?)]
        let timeoutKey: String
    }

    func plan(for agent: AgentKind) -> Plan {
        switch agent {
        case .claude:
            Plan(file: home + "/.claude/settings.json", shared: true,
                 events: [("PermissionRequest", 600, "*"), ("SessionStart", 5, nil), ("UserPromptSubmit", 5, nil),
                          ("Stop", 5, nil), ("Notification", 5, nil)], timeoutKey: "timeout")
        case .codex:
            Plan(file: home + "/.codex/hooks.json", shared: true,
                 events: [("PermissionRequest", 600, ""), ("SessionStart", 5, ""), ("UserPromptSubmit", 5, ""), ("Stop", 5, "")],
                 timeoutKey: "timeout")
        case .gemini:
            // Gemini has no permission-prompt hook that can answer, so it is asked before tools that change things.
            Plan(file: home + "/.gemini/settings.json", shared: true,
                 events: [("BeforeTool", 600_000, "run_shell_command|write_file|replace"), ("BeforeAgent", 5000, nil),
                          ("AfterAgent", 5000, nil), ("SessionStart", 5000, nil), ("Notification", 5000, nil)],
                 timeoutKey: "timeout")
        case .copilot:
            Plan(file: home + "/.copilot/hooks/agentstrip.json", shared: false,
                 events: [("permissionRequest", 600, nil), ("sessionStart", 5, nil), ("userPromptSubmit", 5, nil),
                          ("Stop", 5, nil), ("Notification", 5, nil)], timeoutKey: "timeoutSec")
        case .grok:
            Plan(file: home + "/.grok/hooks/agentstrip.json", shared: false,
                 events: [("SessionStart", 5, nil), ("UserPromptSubmit", 5, nil), ("Stop", 5, nil), ("Notification", 5, nil)],
                 timeoutKey: "timeout")
        }
    }

    func command(_ agent: AgentKind, _ event: String) -> String {
        "\(hookCommand) \(agent.rawValue) \(event)"
    }

    public func isInstalled(_ agent: AgentKind) -> Bool {
        let p = plan(for: agent)
        guard let text = try? String(contentsOfFile: p.file, encoding: .utf8) else { return false }
        return text.contains(Self.marker)
    }

    public func install(_ agent: AgentKind) throws {
        let p = plan(for: agent)
        if p.shared {
            var root = try load(p.file)
            var hooks = root["hooks"] as? [String: Any] ?? [:]
            for e in p.events {
                var groups = (hooks[e.name] as? [[String: Any]] ?? []).filter { !Self.isOurs($0) }
                var group: [String: Any] = ["hooks": [["type": "command", "command": command(agent, e.name), p.timeoutKey: e.timeout]]]
                if let m = e.matcher { group["matcher"] = m }
                groups.append(group)
                hooks[e.name] = groups
            }
            root["hooks"] = hooks
            if agent == .claude { chainStatusLine(&root) }
            try save(root, to: p.file)
        } else {
            var hooks: [String: Any] = [:]
            for e in p.events {
                if agent == .copilot {
                    hooks[e.name] = [["type": "command", "bash": command(agent, e.name), p.timeoutKey: e.timeout]]
                } else {
                    hooks[e.name] = [["hooks": [["type": "command", "command": command(agent, e.name), p.timeoutKey: e.timeout]]]]
                }
            }
            var root: [String: Any] = ["hooks": hooks]
            if agent == .copilot { root["version"] = 1 }
            try FileManager.default.createDirectory(atPath: (p.file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try save(root, to: p.file)
        }
    }

    public func uninstall(_ agent: AgentKind) throws {
        let p = plan(for: agent)
        guard FileManager.default.fileExists(atPath: p.file) else { return }
        guard p.shared else {
            // The whole file is AgentStrip's own; a backup left beside it would just be clutter in the hooks folder.
            try FileManager.default.removeItem(atPath: p.file)
            return
        }
        var root = try load(p.file)
        if var hooks = root["hooks"] as? [String: Any] {
            for (name, value) in hooks {
                guard let groups = value as? [[String: Any]] else { continue }
                let kept = groups.filter { !Self.isOurs($0) }
                hooks[name] = kept.isEmpty ? nil : kept
            }
            root["hooks"] = hooks
        }
        if agent == .claude { unchainStatusLine(&root) }
        try save(root, to: p.file)
    }

    static func isOurs(_ group: [String: Any]) -> Bool {
        let inner = group["hooks"] as? [[String: Any]] ?? []
        return inner.contains { ($0["command"] as? String)?.contains(marker) == true }
    }

    // MARK: Claude status line

    var previousStatusLinePath: String { home + "/.agentstrip/claude-statusline-previous.json" }

    /// Claude Code passes rate limits only to its status line, so AgentStrip sits in front of the
    /// existing status line command and hands the same input on to it.
    func chainStatusLine(_ root: inout [String: Any]) {
        let current = root["statusLine"] as? [String: Any]
        if let cmd = current?["command"] as? String, cmd.contains(Self.marker) { return }
        if let current, let data = try? JSONSerialization.data(withJSONObject: current) {
            try? FileManager.default.createDirectory(atPath: home + "/.agentstrip", withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: previousStatusLinePath, contents: data, attributes: [.posixPermissions: 0o600])
        }
        root["statusLine"] = ["type": "command", "command": command(.claude, "StatusLine")]
    }

    func unchainStatusLine(_ root: inout [String: Any]) {
        guard let cmd = (root["statusLine"] as? [String: Any])?["command"] as? String, cmd.contains(Self.marker) else { return }
        if let data = FileManager.default.contents(atPath: previousStatusLinePath),
           let previous = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            root["statusLine"] = previous
        } else {
            root["statusLine"] = nil
        }
        try? FileManager.default.removeItem(atPath: previousStatusLinePath)
    }

    // MARK: Files

    func load(_ path: String) throws -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else { return [:] }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // Never overwrite a file we cannot parse (it may hold comments or be mid-edit).
            throw InstallError.unreadable(path)
        }
        return obj
    }

    func backup(_ path: String) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return }
        let target = path + ".agentstrip-backup"
        if fm.fileExists(atPath: target) { try fm.removeItem(atPath: target) }
        try fm.copyItem(atPath: path, toPath: target)
    }

    func save(_ obj: [String: Any], to path: String) throws {
        try backup(path)
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
