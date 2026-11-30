@testable import AgentStripCore
import XCTest

final class TranslatorTests: XCTestCase {
    private func json(_ s: String?) -> [String: Any]? {
        s.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    func testClaudePermissionRequestRoundTrip() throws {
        let input: [String: Any] = [
            "session_id": "s1", "cwd": "/tmp/p", "hook_event_name": "PermissionRequest",
            "tool_name": "Bash", "tool_input": ["command": "npm test", "description": "run tests"],
            "permission_suggestions": [["type": "addRules", "behavior": "allow", "destination": "localSettings"]],
        ]
        let m = try XCTUnwrap(HookTranslator.message(agent: .claude, event: "PermissionRequest", input: input))
        XCTAssertEqual(m.kind, .approval)
        XCTAssertEqual(m.toolSummary, "npm test")
        XCTAssertTrue(m.canAlwaysAllow)

        let allow = try XCTUnwrap(json(HookTranslator.output(agent: .claude, event: "PermissionRequest", decision: .allow, input: input)))
        let d = (allow["hookSpecificOutput"] as? [String: Any])?["decision"] as? [String: Any]
        XCTAssertEqual(d?["behavior"] as? String, "allow")
        XCTAssertNil(d?["updatedPermissions"])

        let always = try XCTUnwrap(json(HookTranslator.output(agent: .claude, event: "PermissionRequest", decision: .alwaysAllow, input: input)))
        XCTAssertNotNil(((always["hookSpecificOutput"] as? [String: Any])?["decision"] as? [String: Any])?["updatedPermissions"])

        let deny = try XCTUnwrap(json(HookTranslator.output(agent: .claude, event: "PermissionRequest", decision: .deny, input: input)))
        XCTAssertEqual(((deny["hookSpecificOutput"] as? [String: Any])?["decision"] as? [String: Any])?["behavior"] as? String, "deny")
        XCTAssertNil(HookTranslator.output(agent: .claude, event: "PermissionRequest", decision: .passThrough, input: input))
    }

    func testCodexNeverGetsUpdatedPermissions() throws {
        let input: [String: Any] = ["session_id": "t", "tool_name": "shell", "tool_input": ["command": ["ls", "-la"]],
                                    "permission_suggestions": [["x": 1]]]
        let m = try XCTUnwrap(HookTranslator.message(agent: .codex, event: "PermissionRequest", input: input))
        XCTAssertFalse(m.canAlwaysAllow)
        XCTAssertEqual(m.toolSummary, "ls -la")
        let out = try XCTUnwrap(json(HookTranslator.output(agent: .codex, event: "PermissionRequest", decision: .alwaysAllow, input: input)))
        let d = (out["hookSpecificOutput"] as? [String: Any])?["decision"] as? [String: Any]
        XCTAssertEqual(d?["behavior"] as? String, "allow")
        XCTAssertNil(d?["updatedPermissions"], "Codex fails closed on this field")
    }

    func testCopilotAndGeminiShapes() throws {
        let copilot = try XCTUnwrap(json(HookTranslator.output(agent: .copilot, event: "permissionRequest", decision: .deny, input: [:])))
        XCTAssertEqual(copilot["behavior"] as? String, "deny")
        XCTAssertNotNil(copilot["message"])
        let gemini = try XCTUnwrap(json(HookTranslator.output(agent: .gemini, event: "BeforeTool", decision: .allow, input: [:])))
        XCTAssertEqual(gemini["decision"] as? String, "allow")
        XCTAssertNil(HookTranslator.output(agent: .grok, event: "PreToolUse", decision: .allow, input: [:]))
    }

    func testStatusEventsAndNotifications() {
        XCTAssertEqual(HookTranslator.message(agent: .claude, event: "UserPromptSubmit", input: ["session_id": "a"])?.kind, .working)
        XCTAssertEqual(HookTranslator.message(agent: .gemini, event: "AfterAgent", input: ["session_id": "a"])?.kind, .finished)
        XCTAssertEqual(HookTranslator.message(agent: .copilot, event: "Notification",
                                              input: ["sessionId": "a", "notification_type": "permission_prompt"])?.kind, .waiting)
        XCTAssertEqual(HookTranslator.message(agent: .gemini, event: "Notification",
                                              input: ["session_id": "a", "notification_type": "ToolPermission"])?.kind, .waiting)
        XCTAssertNil(HookTranslator.message(agent: .claude, event: "Notification", input: ["session_id": "a", "notification_type": "auth_success"]))
        XCTAssertNil(HookTranslator.message(agent: .claude, event: "PostToolUse", input: [:]))
    }

    func testAskUserQuestionAnswersGoBackAsUpdatedInput() throws {
        let toolInput: [String: Any] = ["questions": [
            ["question": "要複製到應用程式嗎？", "header": "安裝", "multiSelect": false,
             "options": [["label": "好", "description": "複製過去"], ["label": "先不要"]]],
            ["question": "要開哪些代理？", "multiSelect": true, "options": [["label": "Claude"], ["label": "Codex"]]],
        ]]
        let input: [String: Any] = ["session_id": "s", "tool_name": "AskUserQuestion", "tool_input": toolInput]
        let m = try XCTUnwrap(HookTranslator.message(agent: .claude, event: "PermissionRequest", input: input))
        XCTAssertEqual(m.questions?.count, 2)
        XCTAssertEqual(m.questions?.first?.options.map(\.label), ["好", "先不要"])
        XCTAssertFalse(m.canAlwaysAllow)

        let raw = HookTranslator.output(agent: .claude, event: "PermissionRequest", decision: .allow, input: input,
                                        answers: ["要複製到應用程式嗎？": ["好"], "要開哪些代理？": ["Claude", "Codex"]])
        let out = try XCTUnwrap(raw.flatMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] })
        let d = (out["hookSpecificOutput"] as? [String: Any])?["decision"] as? [String: Any]
        XCTAssertEqual(d?["behavior"] as? String, "allow")
        let updated = d?["updatedInput"] as? [String: Any]
        XCTAssertNotNil(updated?["questions"], "the shown questions must be passed back unchanged")
        let answers = updated?["answers"] as? [String: Any]
        XCTAssertEqual(answers?["要複製到應用程式嗎？"] as? String, "好")
        XCTAssertEqual(answers?["要開哪些代理？"] as? [String], ["Claude", "Codex"])
    }

    func testStopCarriesLastReply() {
        let m = HookTranslator.message(agent: .claude, event: "Stop", input: ["session_id": "s", "last_assistant_message": "測試都過了"])
        XCTAssertEqual(m?.kind, .finished)
        XCTAssertEqual(m?.lastMessage, "測試都過了")
        XCTAssertEqual(HookTranslator.message(agent: .claude, event: "SessionEnd", input: ["session_id": "s"])?.kind, .idle)
    }

    func testStatusLineRateLimits() throws {
        let m = try XCTUnwrap(HookTranslator.message(agent: .claude, event: "StatusLine", input: [
            "session_id": "s", "workspace": ["current_dir": "/tmp/w"],
            "rate_limits": ["five_hour": ["used_percentage": 23.5, "resets_at": 1793800000], "seven_day": ["used_percentage": 61]],
        ]))
        XCTAssertEqual(m.kind, .statusLine)
        XCTAssertEqual(m.cwd, "/tmp/w")
        XCTAssertEqual(m.quota?.map(\.label), ["5 小時", "每週"])
        XCTAssertEqual(m.quota?.first?.resetsAt, 1793800000)
    }
}

final class InstallerTests: XCTestCase {
    private var home: String!

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "agentstrip-install-" + UUID().uuidString
        for dir in [".claude", ".codex", ".gemini", ".copilot/hooks", ".grok/hooks"] {
            try FileManager.default.createDirectory(atPath: home + "/" + dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: home) }

    private func read(_ rel: String) throws -> [String: Any] {
        let data = try XCTUnwrap(FileManager.default.contents(atPath: home + "/" + rel))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func write(_ rel: String, _ obj: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: obj).write(to: URL(fileURLWithPath: home + "/" + rel))
    }

    func testClaudeInstallKeepsOtherHooksAndChainsStatusLine() throws {
        let orca: [String: Any] = ["matcher": "*", "hooks": [["type": "command", "command": "orca-hook.sh"]]]
        let original: [String: Any] = ["theme": "dark", "hooks": ["PermissionRequest": [orca]],
                                       "statusLine": ["type": "command", "command": "orca-statusline.sh"]]
        try write(".claude/settings.json", original)
        let installer = HookInstaller(home: home, hookBinary: "/x/agentstrip-hook")

        try installer.install(.claude)
        try installer.install(.claude) // installing twice must not duplicate entries
        XCTAssertTrue(installer.isInstalled(.claude))
        var root = try read(".claude/settings.json")
        XCTAssertEqual(root["theme"] as? String, "dark")
        let groups = (root["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]] ?? []
        XCTAssertEqual(groups.count, 2, "Orca's group plus ours")
        let ours = (groups.last?["hooks"] as? [[String: Any]])?.first
        XCTAssertEqual(ours?["command"] as? String, "'/x/agentstrip-hook' claude PermissionRequest")
        XCTAssertEqual(ours?["timeout"] as? Int, 600)
        XCTAssertTrue(((root["statusLine"] as? [String: Any])?["command"] as? String)?.contains("StatusLine") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home + "/.claude/settings.json.agentstrip-backup"))

        try installer.uninstall(.claude)
        root = try read(".claude/settings.json")
        XCTAssertFalse(installer.isInstalled(.claude))
        XCTAssertEqual(((root["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]])?.count, 1)
        XCTAssertNil((root["hooks"] as? [String: Any])?["Stop"], "events we added alone are removed entirely")
        XCTAssertEqual((root["statusLine"] as? [String: Any])?["command"] as? String, "orca-statusline.sh")
    }

    func testSeparateFilesForCopilotAndGrok() throws {
        let installer = HookInstaller(home: home, hookBinary: "/x/agentstrip-hook")
        try installer.install(.copilot)
        let copilot = try read(".copilot/hooks/agentstrip.json")
        XCTAssertEqual(copilot["version"] as? Int, 1)
        let perm = ((copilot["hooks"] as? [String: Any])?["permissionRequest"] as? [[String: Any]])?.first
        XCTAssertEqual(perm?["bash"] as? String, "'/x/agentstrip-hook' copilot permissionRequest")
        XCTAssertEqual(perm?["timeoutSec"] as? Int, 600)

        try installer.install(.grok)
        XCTAssertTrue(installer.isInstalled(.grok))
        try installer.uninstall(.grok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/.grok/hooks/agentstrip.json"))
    }

    func testGeminiUsesMillisecondsAndMatcher() throws {
        try write(".gemini/settings.json", ["security": ["auth": "oauth"]])
        let installer = HookInstaller(home: home, hookBinary: "/x/agentstrip-hook")
        try installer.install(.gemini)
        let root = try read(".gemini/settings.json")
        XCTAssertNotNil(root["security"])
        let before = ((root["hooks"] as? [String: Any])?["BeforeTool"] as? [[String: Any]])?.first
        XCTAssertEqual(before?["matcher"] as? String, "run_shell_command|write_file|replace")
        XCTAssertEqual((before?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int, 600_000)
    }

    func testRefusesToOverwriteUnparseableSettings() throws {
        try "{ // comment\n}".write(toFile: home + "/.codex/hooks.json", atomically: true, encoding: .utf8)
        let installer = HookInstaller(home: home, hookBinary: "/x/agentstrip-hook")
        XCTAssertThrowsError(try installer.install(.codex))
        XCTAssertEqual(try String(contentsOfFile: home + "/.codex/hooks.json", encoding: .utf8), "{ // comment\n}")
    }
}

final class LiveMergeTests: XCTestCase {
    func testHookStatesOverrideLogHeuristics() {
        let now = Date()
        let session = SessionInfo(id: "s", agent: .claude, cwd: "/p", lastActivity: now.addingTimeInterval(-5))
        var reading = AgentReading()
        reading.sessions = [session]

        var idle = LiveSession(agent: .claude, sessionID: "s", kind: .idle, since: now)
        idle.terminal = TerminalLocation(tty: "/dev/ttys001", termProgram: "Apple_Terminal")
        var s = AgentSummary.build(agent: .claude, reading: reading, remoteQuota: nil, now: now, live: [idle])
        XCTAssertEqual(s.status, .idle, "a finished turn is idle even though the log was just written")
        XCTAssertEqual(s.sessions.first?.terminal?.tty, "/dev/ttys001")

        var pending = LiveSession(agent: .claude, sessionID: "s", kind: .approval, since: now)
        pending.pendingApproval = true
        s = AgentSummary.build(agent: .claude, reading: reading, remoteQuota: nil, now: now, live: [pending])
        XCTAssertEqual(s.status, .waiting)

        let unknown = LiveSession(agent: .claude, sessionID: "new", kind: .working, since: now)
        s = AgentSummary.build(agent: .claude, reading: reading, remoteQuota: nil, now: now, live: [unknown])
        XCTAssertEqual(s.sessions.count, 2, "a session only hooks know about still shows")
    }

    func testGrokBotUsageCache() throws {
        let now = Date()
        let obj: [String: Any] = ["value": ["reading": [
            "usage": ["percentUsed": 100, "nextResetMs": (now.timeIntervalSince1970 + 3600) * 1000,
                      "onDemand": ["usedCents": 250, "limitCents": 3000], "grokPlanLabel": "Grok Bot Plan"],
            "readAtMs": now.timeIntervalSince1970 * 1000]]]
        let q = try XCTUnwrap(GrokReader.parseBotUsage(obj, now: now))
        XCTAssertEqual(q.maxUsed, 100)
        XCTAssertEqual(q.note, "Grok Bot Plan")
        XCTAssertNil(q.extra, "the cached onDemand block is not the prepaid balance, so no balance is invented from it")

        let stale: [String: Any] = ["value": ["reading": ["usage": ["percentUsed": 100, "nextResetMs": (now.timeIntervalSince1970 - 60) * 1000]]]]
        XCTAssertEqual(GrokReader.parseBotUsage(stale, now: now)?.maxUsed, 0, "a passed reset means the quota is fresh again")
        XCTAssertEqual(GrokReader.decodeSliceName("onqw4zbomnwgszlooqxhg3djmnss4ztjojzxillsovxc4zdfozuwgzjnn5xge33bojsgkza.blob"),
                       "sand.client.slice.first-run.device-onboarded")
    }

    func testSocketRoundTrip() throws {
        let path = NSTemporaryDirectory() + "as-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(path) }
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = try XCTUnwrap(UnixSocket.address(path))
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        XCTAssertEqual(bound, 0)
        listen(server, 1)
        DispatchQueue.global().async {
            let fd = accept(server, nil, nil)
            let line = UnixSocket.readLine(fd, limit: 1 << 20)
            XCTAssertEqual(line.map { String(decoding: $0, as: UTF8.self) }, "ping")
            _ = UnixSocket.writeAll(fd, Data("pong\n".utf8))
            close(fd)
        }
        let reply = UnixSocket.request(Data("ping".utf8), path: path, waitForReply: true, timeout: 3)
        XCTAssertEqual(reply.map { String(decoding: $0, as: UTF8.self) }, "pong")
        close(server)
        XCTAssertNil(UnixSocket.request(Data("x".utf8), path: path + ".missing", waitForReply: true, timeout: 1),
                     "no app running means no answer, and the agent asks as usual")
    }
}

final class MCPTests: XCTestCase {
    private let base = MeshRequest(mesh: .listSessions, agent: .claude, ancestors: [42], cwd: "/tmp/p")

    func testInitializeAndToolList() throws {
        let initReply = try XCTUnwrap(MCP.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                                  "params": ["protocolVersion": "2025-06-18"]], base: base) { _ in nil })
        let result = initReply["result"] as? [String: Any]
        XCTAssertEqual(result?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((result?["serverInfo"] as? [String: Any])?["name"] as? String, "agentstrip")
        XCTAssertNil(MCP.handle(["jsonrpc": "2.0", "method": "notifications/initialized"], base: base) { _ in nil },
                     "notifications get no reply")
        let list = try XCTUnwrap(MCP.handle(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], base: base) { _ in nil })
        let names = ((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["agentstrip_list_sessions", "agentstrip_send_message", "agentstrip_inbox", "agentstrip_check_replies"])
    }

    func testSendForwardsAndReturnsReply() throws {
        var forwarded: MeshRequest?
        let reply = try XCTUnwrap(MCP.handle([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": ["name": "agentstrip_send_message",
                       "arguments": ["to_agent": "codex", "message": "請審查 login.swift", "wait_seconds": 999]],
        ], base: base) { req in
            forwarded = req
            return MeshResponse(ok: true, text: "Codex 的回覆：OK")
        })
        XCTAssertEqual(forwarded?.mesh, .send)
        XCTAssertEqual(forwarded?.toAgent, .codex)
        XCTAssertEqual(forwarded?.waitSeconds, 55, "waits are capped below the tool-call timeout")
        XCTAssertEqual(forwarded?.ancestors, [42])
        let result = reply["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, false)
        XCTAssertEqual(((result?["content"] as? [[String: Any]])?.first?["text"]) as? String, "Codex 的回覆：OK")
    }

    func testRejectsBadTargetsAndReportsMissingApp() throws {
        let bad = try XCTUnwrap(MCP.handle(["jsonrpc": "2.0", "id": 4, "method": "tools/call",
                                            "params": ["name": "agentstrip_send_message", "arguments": ["to_agent": "gemini", "message": "hi"]]],
                                           base: base) { _ in XCTFail("must not forward"); return nil })
        XCTAssertEqual((bad["result"] as? [String: Any])?["isError"] as? Bool, true)
        let offline = try XCTUnwrap(MCP.handle(["jsonrpc": "2.0", "id": 5, "method": "tools/call",
                                                "params": ["name": "agentstrip_list_sessions", "arguments": [:]]],
                                               base: base) { _ in nil })
        XCTAssertEqual((offline["result"] as? [String: Any])?["isError"] as? Bool, true)
    }

    func testEnvelopeMarksAgentOrigin() {
        let text = MCP.envelope(from: MeshEndpoint(agent: .claude, sessionID: "s"), project: "Calipr", text: "看一下")
        XCTAssertTrue(text.contains("不是使用者本人的指示"))
        XCTAssertTrue(text.hasSuffix("看一下"))
    }

    func testThreadLimitAndOtherSide() {
        var t = MeshThread(cwd: "/p", a: MeshEndpoint(agent: .claude, sessionID: "a"), b: MeshEndpoint(agent: .codex, sessionID: nil))
        XCTAssertFalse(t.mayDeliverWithoutAsking, "a new conversation always asks first")
        t.approved = true
        t.approvedAtCount = 0
        XCTAssertTrue(t.mayDeliverWithoutAsking)
        for _ in 0..<MeshThread.messageLimit { t.messages.append(MeshMessage(from: t.a, text: "x", state: .delivered)) }
        XCTAssertFalse(t.mayDeliverWithoutAsking, "past the limit the user is asked again")
        XCTAssertEqual(t.other(than: t.a).agent, .codex)
        XCTAssertEqual(t.other(than: MeshEndpoint(agent: .codex, sessionID: "new")).agent, .claude)
    }
}

final class PricingTests: XCTestCase {
    private let table = """
    {"claude-opus-5-5":{"input_cost_per_token":4e-06,"output_cost_per_token":2e-05,"cache_read_input_token_cost":2e-07,"cache_creation_input_token_cost":5e-06},
     "github_copilot/mai-code-1.1-flash":{"input_cost_per_token":1e-06,"output_cost_per_token":2e-06},
     "sample_spec":{"max_tokens":"n/a"}}
    """

    func testCostUsesEachRateAndPrefixedNames() throws {
        let book = PriceBook(litellmJSON: Data(table.utf8))
        let t = TokenCounts(input: 1_000_000, output: 100_000, cacheRead: 10_000_000, cacheWrite: 200_000, reasoning: 0)
        // 1M×4 + 0.1M×20 + 10M×0.2 + 0.2M×5 (per million) = 4 + 2 + 2 + 1
        XCTAssertEqual(try XCTUnwrap(book.cost(model: "claude-opus-5-5", tokens: t)), 9.0, accuracy: 1e-9)
        // No cache rates listed: cache tokens fall back to the input rate; reasoning is billed as output.
        let c = try XCTUnwrap(book.cost(model: "mai-code-1.1-flash", tokens: TokenCounts(input: 1000, output: 10, cacheRead: 100, reasoning: 5)))
        XCTAssertEqual(c, 1100 * 1e-6 + 15 * 2e-6, accuracy: 1e-12)
        XCTAssertNil(book.cost(model: "grok-4.7-build", tokens: t), "unknown models are not guessed")
    }

    func testRecordedCostWinsAndSummaryTotals() {
        let book = PriceBook(litellmJSON: Data(table.utf8))
        let now = Date()
        var reading = AgentReading()
        reading.samples = [
            TokenSample(timestamp: now, sessionID: "a", model: "claude-opus-5-5",
                        tokens: TokenCounts(input: 1_000_000), turnID: "t1", context: 1_000_000, tools: ["Bash"]),
            TokenSample(timestamp: now.addingTimeInterval(-10 * 86400), sessionID: "a", model: "grok-4.7-build",
                        tokens: TokenCounts(input: 10, cacheRead: 30), costUSD: 0.5, turnID: "t2"),
            TokenSample(timestamp: now.addingTimeInterval(-40 * 86400), sessionID: "old", model: "claude-opus-5-5",
                        tokens: TokenCounts(input: 999)),
        ]
        let s = AgentSummary.build(agent: .claude, reading: reading, remoteQuota: nil, now: now, prices: book)
        XCTAssertEqual(s.cost24h ?? 0, 4.0, accuracy: 1e-9)
        XCTAssertEqual(s.cost7d ?? 0, 4.0, accuracy: 1e-9)
        XCTAssertEqual(s.cost30d ?? 0, 4.5, accuracy: 1e-9, "Grok's recorded cost is used as is; 40-day-old calls are outside 30 days")
        XCTAssertEqual(s.tokens30d.total, 1_000_040)
        XCTAssertEqual(s.sessionStats["a"]?.turns, 2)
        XCTAssertEqual(s.sessionStats["a"]?.calls, 2)
        XCTAssertEqual(s.sessionStats["a"]?.lastContext, 1_000_000)
        XCTAssertNil(s.sessionStats["old"])
        XCTAssertEqual(cacheHitRate(TokenCounts(input: 10, cacheRead: 30)) ?? 0, 0.75, accuracy: 1e-9)
    }

    func testReaderStateRoundTrip() throws {
        var snap = ReaderSnapshot()
        snap.offsets = ["/x.jsonl": 42]
        snap.samples = [TokenSample(timestamp: Date(timeIntervalSince1970: 1_800_000_000), sessionID: "s", model: "m",
                                    tokens: TokenCounts(input: 1), costUSD: 0.1, turnID: "t", context: 5, tools: ["Read"])]
        snap.seen = ["k": Date(timeIntervalSince1970: 1_800_000_000)]
        let dir = NSTemporaryDirectory() + "agentstrip-cache-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let cache = ReaderCache(directory: dir)
        try cache.save(snap, for: .codex)
        let back = try XCTUnwrap(cache.load(.codex))
        XCTAssertEqual(back.offsets, snap.offsets)
        XCTAssertEqual(back.samples, snap.samples)
        XCTAssertNil(cache.load(.claude))
    }
}

final class JumpPlanTests: XCTestCase {
    func testVSCodeTerminalOpensTheProjectWindow() {
        var t = TerminalLocation(environment: ["TERM_PROGRAM": "vscode", "__CFBundleIdentifier": "com.microsoft.VSCode"], tty: "/dev/ttys004")
        t.tty = "/dev/ttys004"
        let steps = JumpPlan.steps(agent: .claude, sessionID: "s", terminal: t, cwd: "/Users/u/proj", app: nil)
        XCTAssertEqual(steps.first, .openFolder(bundleID: "com.microsoft.VSCode", path: "/Users/u/proj"))
        XCTAssertFalse(steps.contains(.activate(bundleID: "com.anthropic.claudefordesktop")), "a terminal session never jumps to the desktop app")
    }

    func testDesktopCodexOpensTheThread() {
        let steps = JumpPlan.steps(agent: .codex, sessionID: "01a18c4a-520e-7933-9ab6-9f0bdd499fd4", terminal: nil, cwd: "/p", app: "com.openai.codex")
        XCTAssertEqual(steps.first, .openURL("codex://threads/01a18c4a-520e-7933-9ab6-9f0bdd499fd4"))
        XCTAssertEqual(steps.last, .terminalAtFolder(path: "/p"), "opening Terminal is only the last resort")
    }

    func testMultiplexersAndTerminalTabs() {
        let env = ["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "12", "TMUX": "/private/tmp/tmux-501/default,123,0", "TMUX_PANE": "%7"]
        let steps = JumpPlan.steps(agent: .claude, sessionID: "s", terminal: TerminalLocation(environment: env, tty: "/dev/ttys001"), cwd: nil, app: nil)
        XCTAssertEqual(steps[0], .cli(tool: "tmux", args: ["-S", "/private/tmp/tmux-501/default", "switch-client", "-t", "%7", ";",
                                                         "select-window", "-t", "%7", ";", "select-pane", "-t", "%7"]))
        XCTAssertEqual(steps[1], .cli(tool: "wezterm", args: ["cli", "activate-pane", "--pane-id", "12"]))
        XCTAssertTrue(steps.contains(.activate(bundleID: "com.github.wez.wezterm")))

        let term = TerminalLocation(environment: ["TERM_PROGRAM": "Apple_Terminal"], tty: "/dev/ttys009")
        XCTAssertEqual(JumpPlan.steps(agent: .grok, sessionID: nil, terminal: term, cwd: nil, app: nil).first, .terminalTab(tty: "/dev/ttys009"))
    }

    func testRejectsValuesThatCouldInjectCommands() {
        let env = ["TERM_PROGRAM": "Apple_Terminal", "TMUX_PANE": "%1; rm -rf ~", "WEZTERM_PANE": "1 && x", "ITERM_SESSION_ID": "w0t0p0:\"; do shell script \"x"]
        let steps = JumpPlan.steps(agent: .claude, sessionID: "s", terminal: TerminalLocation(environment: env, tty: "/dev/ttys1; x"), cwd: nil, app: nil)
        XCTAssertFalse(steps.contains { if case .cli = $0 { return true }; return false })
        XCTAssertFalse(steps.contains { if case .itermSession = $0 { return true }; if case .terminalTab = $0 { return true }; return false })
    }
}
