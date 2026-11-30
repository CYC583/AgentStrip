import AgentStripCore
import AppKit
import SwiftUI

/// What "連線" does for each agent: fix it in the background when possible,
/// otherwise open Terminal already running the right sign-in command.
@MainActor
enum Connect {
    static func run(_ agent: AgentKind, store: HUDStore) {
        let home = NSHomeDirectory()
        switch agent {
        case .claude:
            // Any Claude Code command renews an expired sign-in; try quietly first.
            Task {
                await shell("claude auth status", timeout: 25)
                store.refreshQuotas()
                try? await Task.sleep(for: .seconds(6))
                if store.summary(for: .claude)?.quota?.error != nil {
                    openTerminal(agent, command: "claude auth login", note: "登入 Claude 後關掉這個視窗，AgentStrip 會自動更新額度。")
                }
            }
        case .codex:
            if !FileManager.default.fileExists(atPath: home + "/.codex/auth.json") {
                openTerminal(agent, command: "codex login", note: "登入 Codex。")
            } else {
                openTerminal(agent, command: "codex",
                             note: "Codex 已登入。要讓核准功能生效：在 Codex 輸入 /hooks，信任 AgentStrip 的 hooks，然後離開。")
            }
        case .copilot:
            Task {
                let signedIn = await shell("gh auth token", timeout: 10)
                if signedIn { store.refreshQuotas() } else {
                    openTerminal(agent, command: "gh auth login", note: "用 GitHub 帳號登入，Copilot 額度才查得到。")
                }
            }
        case .grok:
            // Grok Bot refreshes its weekly-usage cache whenever it opens.
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anysphere.sand") {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                Task {
                    try? await Task.sleep(for: .seconds(12))
                    store.refreshQuotas()
                }
            } else {
                openTerminal(agent, command: "grok", note: "登入 Grok。")
            }
        case .gemini:
            Task {
                store.refreshQuotas()
                try? await Task.sleep(for: .seconds(3))
                if store.summary(for: .gemini)?.quota?.error != nil {
                    openTerminal(agent, command: "gemini", note: "在 Gemini CLI 裡用 Google 帳號登入。")
                }
            }
        }
    }

    /// Runs a fixed command in the user's login shell (so their PATH is set up). Returns true on exit 0.
    @discardableResult
    static func shell(_ command: String, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-lc", command]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                p.standardInput = FileHandle.nullDevice
                guard (try? p.run()) != nil else { return continuation.resume(returning: false) }
                let deadline = Date().addingTimeInterval(timeout)
                while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
                if p.isRunning { p.terminate(); return continuation.resume(returning: false) }
                continuation.resume(returning: p.terminationStatus == 0)
            }
        }
    }

    /// Opens Terminal on a small script with a fixed command; nothing user-typed goes into it.
    static func openTerminal(_ agent: AgentKind, command: String, note: String) {
        let path = Bridge.directory + "/connect-\(agent.rawValue).command"
        let script = """
        #!/bin/zsh -l
        clear
        echo "AgentStrip：\(note)"
        echo
        \(command)
        """
        try? FileManager.default.createDirectory(atPath: Bridge.directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard FileManager.default.createFile(atPath: path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}

/// The "連線與設定" window: one row per agent with its state and the buttons to fix it.
struct ConnectView: View {
    @ObservedObject var store: HUDStore
    @State private var installed: [AgentKind: Bool] = [:]
    @State private var mcpInstalled: [AgentKind: Bool] = [:]
    @State private var working: Set<AgentKind> = []
    @State private var error: String?
    private let installer = HookInstaller()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("連線與設定").font(.title3.weight(.semibold))
                Spacer()
                Button {
                    store.refreshQuotas()
                } label: {
                    Label(store.refreshingQuota ? "更新中…" : "全部重新整理", systemImage: "arrow.clockwise")
                }
                .disabled(store.refreshingQuota)
            }
            .padding(16)
            Divider()
            ForEach(AgentKind.allCases, id: \.self) { agent in
                row(agent)
                Divider()
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).padding(12)
            }
            Text("「連線」會先在背景更新登入；需要你登入時會直接開好終端機。hooks 開關只動 AgentStrip 自己的項目，修改前會備份。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
        }
        .frame(width: 640)
        .onAppear(perform: reloadInstalled)
    }

    private func row(_ agent: AgentKind) -> some View {
        let visible = !store.hiddenAgents.contains(agent)
        let summary = store.summary(for: agent)
        return HStack(alignment: .center, spacing: 12) {
            AgentIcon(agent: agent, size: 30).opacity(visible ? 1 : 0.4)
            VStack(alignment: .leading, spacing: 3) {
                Text(agent.displayName).font(.headline)
                Text(quotaLine(agent, summary, visible: visible))
                    .font(.caption).foregroundStyle(quotaOK(summary) ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Text(hookLine(agent)).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("顯示", isOn: Binding(
                get: { visible },
                set: { on in if on { store.hiddenAgents.remove(agent) } else { store.hiddenAgents.insert(agent) } }))
                .toggleStyle(.checkbox)
            Toggle("hooks", isOn: Binding(get: { installed[agent] ?? false }, set: { setHooks(agent, $0) }))
                .toggleStyle(.switch).controlSize(.small)
                .help("在 HUD 上核准、回答問題、完成通知")
            if MCPInstaller.supported.contains(agent) {
                Toggle("對話", isOn: Binding(get: { mcpInstalled[agent] ?? false }, set: { setMCP(agent, $0) }))
                    .toggleStyle(.switch).controlSize(.small)
                    .help("讓這個代理可以傳訊息給其他代理（AgentStrip MCP）")
            } else {
                Toggle("對話", isOn: .constant(false)).toggleStyle(.switch).controlSize(.small).disabled(true)
                    .help("這個代理還不能加入對話")
            }
            Button {
                working.insert(agent)
                Connect.run(agent, store: store)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { working.remove(agent) }
            } label: {
                Text(working.contains(agent) ? "處理中…" : "連線").frame(minWidth: 48)
            }
            .disabled(working.contains(agent))
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func quotaOK(_ s: AgentSummary?) -> Bool { s?.quota?.error == nil }

    private func quotaLine(_ agent: AgentKind, _ s: AgentSummary?, visible: Bool) -> String {
        guard visible else { return "已隱藏" }
        guard let q = s?.quota else { return "還沒有額度資料" }
        if let e = q.error { return e }
        if q.windows.isEmpty { return q.note ?? "沒有額度資料" }
        let parts = q.windows.map { "\($0.label) 剩 \(Int((100 - $0.usedPercent).rounded()))%" }
        return "已連線 · " + parts.joined(separator: "，")
    }

    private func hookLine(_ agent: AgentKind) -> String {
        guard installed[agent] == true else { return "hooks 未安裝：不能在 HUD 上核准、狀態較慢" }
        if let last = store.lastHookEvent[agent] { return "hooks 運作中（最近 \(Format.ago(last))）" }
        switch agent {
        case .codex: return "hooks 已安裝，尚未收到事件：在 Codex 輸入 /hooks 信任後才會生效（按「連線」）"
        case .grok: return "hooks 已安裝（Grok 只回報狀態，不能在 HUD 上核准）"
        default: return "hooks 已安裝，下次使用時生效"
        }
    }

    private func reloadInstalled() {
        installed = Dictionary(uniqueKeysWithValues: AgentKind.allCases.map { ($0, installer.isInstalled($0)) })
        mcpInstalled = Dictionary(uniqueKeysWithValues: AgentKind.allCases.map { ($0, MCPInstaller.isInstalled($0)) })
    }

    private func setMCP(_ agent: AgentKind, _ on: Bool) {
        Task {
            if on { try? HookBinary.install() }
            let ok = on ? await MCPInstaller.install(agent) : await MCPInstaller.uninstall(agent)
            error = ok ? nil : "\(agent.displayName) 對話功能\(on ? "開啟" : "關閉")失敗（找不到 \(agent.rawValue) 指令？）"
            reloadInstalled()
        }
    }

    private func setHooks(_ agent: AgentKind, _ on: Bool) {
        do {
            if on {
                try HookBinary.install()
                try installer.install(agent)
            } else {
                try installer.uninstall(agent)
            }
            error = nil
        } catch {
            self.error = "\(agent.displayName) hooks \(on ? "安裝" : "移除")失敗：\(error.localizedDescription)"
        }
        reloadInstalled()
    }
}

/// Copies the hook program that ships inside the app to the stable path the agents' configs point at.
enum HookBinary {
    static func install() throws {
        let dir = Bundle.main.executableURL!.deletingLastPathComponent().path
        guard let source = ["agentstrip-hook", "AgentStripHook"].map({ dir + "/" + $0 })
            .first(where: FileManager.default.isExecutableFile) else { throw CocoaError(.fileNoSuchFile) }
        let target = Bridge.hookBinaryPath
        try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: target) { try FileManager.default.removeItem(atPath: target) }
        try FileManager.default.copyItem(atPath: source, toPath: target)
        chmod(target, 0o755)
    }
}

/// Registers AgentStrip's MCP server with each agent through the agent's own `mcp add` command,
/// so their config files are only ever written by their own tools.
enum MCPInstaller {
    static let supported: [AgentKind] = MCP.messageTargets + [.gemini]

    static func isInstalled(_ agent: AgentKind) -> Bool {
        let home = NSHomeDirectory()
        switch agent {
        case .claude:
            guard let data = FileManager.default.contents(atPath: home + "/.claude.json"),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            return (obj["mcpServers"] as? [String: Any])?[MCP.serverName] != nil
        case .codex, .grok:
            let file = agent == .codex ? "/.codex/config.toml" : "/.grok/config.toml"
            let text = (try? String(contentsOfFile: home + file, encoding: .utf8)) ?? ""
            return text.contains("[mcp_servers.\(MCP.serverName)]")
        case .gemini:
            guard let data = FileManager.default.contents(atPath: home + "/.gemini/config/mcp_config.json"),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            return (obj["mcpServers"] as? [String: Any])?[MCP.serverName] != nil
        default:
            return false
        }
    }

    /// The hook binary path is passed as an argument, never spliced into the shell text.
    static func install(_ agent: AgentKind) async -> Bool {
        switch agent {
        case .claude:
            await run(#"claude mcp remove -s user agentstrip >/dev/null 2>&1; claude mcp add -s user agentstrip -- "$1" mcp claude"#)
        case .codex:
            await run(#"codex mcp remove agentstrip >/dev/null 2>&1; codex mcp add agentstrip -- "$1" mcp codex"#)
        case .grok:
            await run(#"grok mcp remove agentstrip >/dev/null 2>&1; grok mcp add agentstrip -- "$1" mcp grok"#)
        case .gemini:
            installGeminiMCP(true)
        default:
            false
        }
    }

    static func uninstall(_ agent: AgentKind) async -> Bool {
        switch agent {
        case .claude: await run("claude mcp remove -s user agentstrip")
        case .codex: await run("codex mcp remove agentstrip")
        case .grok: await run("grok mcp remove agentstrip")
        case .gemini: installGeminiMCP(false)
        default: false
        }
    }

    private static func installGeminiMCP(_ on: Bool) -> Bool {
        let path = NSHomeDirectory() + "/.gemini/config/mcp_config.json"
        var root: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: path),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            root = obj
        }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        if on {
            servers[MCP.serverName] = ["command": Bridge.hookBinaryPath, "args": ["mcp", "gemini"]]
        } else {
            servers[MCP.serverName] = nil
        }
        root["mcpServers"] = servers
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return false }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        return (try? out.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }

    private static func run(_ script: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-lc", script, "agentstrip", Bridge.hookBinaryPath]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                p.standardInput = FileHandle.nullDevice
                guard (try? p.run()) != nil else { return continuation.resume(returning: false) }
                p.waitUntilExit()
                continuation.resume(returning: p.terminationStatus == 0)
            }
        }
    }
}
