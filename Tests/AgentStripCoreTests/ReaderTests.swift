@testable import AgentStripCore
import XCTest

final class ReaderTests: XCTestCase {
    private var home: String!

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "agentstrip-tests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: home)
    }

    private func write(_ relative: String, _ lines: [String]) throws {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func append(_ relative: String, _ line: String) throws {
        let h = try XCTUnwrap(FileHandle(forWritingAtPath: home + "/" + relative))
        h.seekToEndOfFile()
        h.write(Data((line + "\n").utf8))
        try h.close()
    }

    private func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }

    func testISODateAcceptsMicrosecondsAndOffsets() {
        XCTAssertNotNil(ISODate.parse("2026-10-26T11:02:07.812323+00:00"))
        XCTAssertNotNil(ISODate.parse("2026-10-30T09:07:45.194Z"))
        XCTAssertNotNil(ISODate.parse("2026-10-30T09:07:45Z"))
        XCTAssertNil(ISODate.parse("not a date"))
    }

    func testClaudeDeduplicatesStreamedMessagesAndReadsAppendedLines() throws {
        let now = Date()
        let line = """
        {"type":"assistant","sessionId":"s1","cwd":"/tmp/proj","requestId":"r1","timestamp":"\(iso(now))","message":{"id":"m1","model":"claude-x","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":30,"cache_creation_input_tokens":40}}}
        """
        try write(".claude/projects/p/s1.jsonl", [line, line, #"{"type":"custom-title","customTitle":"My task","sessionId":"s1"}"#])
        let reader = ClaudeReader(home: home)
        var r = reader.scan(now: now)
        XCTAssertEqual(r.samples.count, 1)
        XCTAssertEqual(r.samples[0].tokens, TokenCounts(input: 10, output: 20, cacheRead: 30, cacheWrite: 40))
        XCTAssertEqual(r.sessions.first?.title, "My task")
        XCTAssertEqual(r.sessions.first?.cwd, "/tmp/proj")

        try append(".claude/projects/p/s1.jsonl", line.replacingOccurrences(of: "\"r1\"", with: "\"r2\""))
        r = reader.scan(now: now)
        XCTAssertEqual(r.samples.count, 2, "only the appended call is new")
    }

    func testCodexCountsOnlyGrowingTotalsAndReadsRateLimits() throws {
        let now = Date()
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: now)
        let dir = String(format: ".codex/sessions/%04d/%02d/%02d", c.year!, c.month!, c.day!)
        func tokenCount(total: Int) -> String {
            """
            {"timestamp":"\(iso(now))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\(total)},"last_token_usage":{"input_tokens":100,"cached_input_tokens":60,"output_tokens":50,"reasoning_output_tokens":20}},"rate_limits":{"primary":{"used_percent":74.0,"window_minutes":10080,"resets_at":\(Int(now.timeIntervalSince1970) + 3600)},"secondary":null,"credits":{"balance":"12.5"}}}}
            """
        }
        try write("\(dir)/rollout-a.jsonl", [
            #"{"timestamp":"\#(iso(now))","type":"session_meta","payload":{"id":"thread-1","cwd":"/tmp/codex"}}"#,
            #"{"timestamp":"\#(iso(now))","type":"event_msg","payload":{"type":"task_started"}}"#,
            tokenCount(total: 150),
            tokenCount(total: 150), // repeated when only rate limits change
            tokenCount(total: 300),
        ])
        let r = CodexReader(home: home).scan(now: now)
        XCTAssertEqual(r.samples.count, 2)
        XCTAssertEqual(r.samples[0].tokens, TokenCounts(input: 40, output: 30, cacheRead: 60, reasoning: 20))
        XCTAssertEqual(r.sessions.first?.id, "thread-1")
        XCTAssertEqual(r.sessions.first?.turnOpen, true)
        XCTAssertEqual(r.localQuota?.windows.first?.label, "每週")
        XCTAssertEqual(r.localQuota?.windows.first?.usedPercent, 74)
        XCTAssertEqual(r.localQuota?.extra?.remaining, "12.5 credits")
        XCTAssertNil(r.localQuota?.extra?.fraction, "Codex does not say how many credits were bought")
    }

    func testGeminiSubtractsCachedFromInput() throws {
        let now = Date()
        try write(".gemini/tmp/proj/chats/session-1.jsonl", [
            #"{"sessionId":"g1","projectHash":"x","startTime":"\#(iso(now))","lastUpdated":"\#(iso(now))","kind":"main"}"#,
            #"{"id":"m1","type":"gemini","timestamp":"\#(iso(now))","model":"gemini-3","tokens":{"input":100,"output":5,"cached":40,"thoughts":7,"tool":2,"total":114}}"#,
        ])
        let r = GeminiReader(home: home).scan(now: now)
        XCTAssertEqual(r.samples.first?.tokens, TokenCounts(input: 62, output: 5, cacheRead: 40, reasoning: 7))
        XCTAssertEqual(r.sessions.first?.id, "g1")
    }

    func testCopilotTracksPendingPermission() throws {
        let now = Date()
        let file = ".copilot/session-state/c1/events.jsonl"
        try write(file, [
            #"{"type":"session.usage_record","id":"u1","timestamp":"\#(iso(now))","data":{"usage":{"model":"m","inputTokens":100,"outputTokens":30,"cacheReadTokens":20,"cacheWriteTokens":50,"reasoningTokens":10}}}"#,
            #"{"type":"permission.requested","id":"p1","timestamp":"\#(iso(now))","data":{"requestId":"req-1"}}"#,
        ])
        let reader = CopilotReader(home: home)
        var r = reader.scan(now: now)
        XCTAssertEqual(r.samples.first?.tokens, TokenCounts(input: 30, output: 20, cacheRead: 20, cacheWrite: 50, reasoning: 10))
        XCTAssertEqual(r.sessions.first?.status(now: now), .waiting)

        try append(file, #"{"type":"permission.completed","id":"p2","timestamp":"\#(iso(now))","data":{"requestId":"req-1"}}"#)
        r = reader.scan(now: now)
        XCTAssertNotEqual(r.sessions.first?.status(now: now), .waiting)
    }

    func testGrokReadsTurnsAndCost() throws {
        let now = Date()
        let usage = """
        {"sessionId":"k1","session":{"primaryModelId":"grok-4"},"turns":[{"turnNumber":1,"endedAt":"\(iso(now))","inputTokens":1000,"outputTokens":50,"cachedReadTokens":400,"cacheCreationTokens":0,"reasoningTokens":10,"costUsdTicks":884040000}]}
        """
        try write(".grok/sessions/%2Ftmp%2Fgrokproj/k1/usage.json", [usage])
        let r = GrokReader(home: home).scan(now: now)
        XCTAssertEqual(r.samples.first?.tokens, TokenCounts(input: 600, output: 40, cacheRead: 400, reasoning: 10))
        XCTAssertEqual(r.costUSD ?? 0, 0.088404, accuracy: 1e-6)
        XCTAssertEqual(r.sessions.first?.cwd, "/tmp/grokproj")
    }

    func testTailerHoldsBackIncompleteLine() throws {
        let path = home + "/partial.jsonl"
        try (#"{"a":1}"# + "\n" + #"{"a":"#).write(toFile: path, atomically: true, encoding: .utf8)
        let tailer = JSONLTailer()
        XCTAssertEqual(tailer.newLines(at: path, containing: ["\"a\""]).count, 1)
        let h = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        h.seekToEndOfFile()
        h.write(Data("2}\n".utf8))
        try h.close()
        XCTAssertEqual(tailer.newLines(at: path, containing: ["\"a\""]), [#"{"a":2}"#])
    }
}

final class QuotaParsingTests: XCTestCase {
    func testClaudeUsage() {
        let s = ClaudeQuotaProvider.parse([
            "five_hour": ["utilization": 42.0, "resets_at": "2026-10-31T10:00:00.000000+00:00"],
            "seven_day": ["utilization": 91, "resets_at": NSNull()],
            "seven_day_opus": NSNull(),
        ])
        XCTAssertEqual(s.windows.map(\.label), ["5 小時", "每週"])
        XCTAssertEqual(s.maxUsed, 91)
        XCTAssertNotNil(s.windows[0].resetsAt)
    }

    func testCopilotSkipsUnlimitedBuckets() {
        let s = CopilotQuotaProvider.parse([
            "copilot_plan": "individual",
            "quota_reset_date": "2026-11-01",
            "quota_snapshots": [
                "chat": ["unlimited": true, "percent_remaining": 100],
                "premium_interactions": ["unlimited": false, "percent_remaining": 35.5],
            ],
        ])
        XCTAssertEqual(s.windows.count, 1)
        XCTAssertEqual(s.windows[0].usedPercent, 64.5, accuracy: 0.001)
        XCTAssertNotNil(s.windows[0].resetsAt)
    }

    func testGeminiKeepsMostUsedPerModel() {
        let s = GeminiQuotaProvider.parse(["buckets": [
            ["modelId": "gemini-3-pro", "remainingFraction": 0.2, "resetTime": "2026-11-01T00:00:00Z"],
            ["modelId": "gemini-3-pro", "remainingFraction": 0.9],
            ["modelId": "gemini-3-flash", "remainingFraction": 1.0],
        ]])
        XCTAssertEqual(s.windows.first?.label, "3-pro")
        XCTAssertEqual(s.windows.first?.usedPercent ?? 0, 80, accuracy: 0.001)
        XCTAssertEqual(s.windows.count, 2)
    }

    func testSummaryPrefersFreshRemoteOverLocal() {
        var reading = AgentReading()
        reading.localQuota = QuotaSnapshot(windows: [QuotaWindow(label: "local", usedPercent: 10, resetsAt: nil)])
        let failed = QuotaSnapshot(error: "x")
        XCTAssertEqual(AgentSummary.build(agent: .codex, reading: reading, remoteQuota: failed, now: Date()).quota?.windows.first?.label, "local")
        let fresh = QuotaSnapshot(windows: [QuotaWindow(label: "remote", usedPercent: 50, resetsAt: nil)])
        XCTAssertEqual(AgentSummary.build(agent: .codex, reading: reading, remoteQuota: fresh, now: Date()).quota?.windows.first?.label, "remote")
    }

    func testGrokRemoteExtraMergesOntoLocalWindows() {
        var reading = AgentReading()
        reading.localQuota = QuotaSnapshot(windows: [QuotaWindow(label: "Grok Bot 每週", usedPercent: 100, resetsAt: nil)],
                                           note: "Grok Bot Plan")
        var remote = QuotaSnapshot()
        remote.extra = ExtraCredit(label: "額外用量餘額", remaining: "$3.74", short: "$3.7", fraction: 0.1)
        let q = AgentSummary.build(agent: .grok, reading: reading, remoteQuota: remote, now: Date()).quota
        XCTAssertEqual(q?.windows.first?.label, "Grok Bot 每週")
        XCTAssertEqual(q?.windows.first?.usedPercent, 100)
        XCTAssertEqual(q?.extra?.remaining, "$3.74")
    }

}

final class SnapTests: XCTestCase {
    private let area = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private func size(_ e: StripEdge) -> CGSize { e.isVertical ? CGSize(width: 96, height: 300) : CGSize(width: 300, height: 86) }

    func testDropNearEachEdgePicksThatEdge() {
        XCTAssertEqual(Snap.settle(center: CGPoint(x: 30, y: 400), area: area, size: size).edge, .left)
        XCTAssertEqual(Snap.settle(center: CGPoint(x: 970, y: 400), area: area, size: size).edge, .right)
        XCTAssertEqual(Snap.settle(center: CGPoint(x: 500, y: 780), area: area, size: size).edge, .top)
        XCTAssertEqual(Snap.settle(center: CGPoint(x: 500, y: 20), area: area, size: size).edge, .bottom)
    }

    func testAlongIsMeasuredFromTopOrLeftAndClamped() {
        // Vertical strip centred on the screen sits halfway down.
        XCTAssertEqual(Snap.settle(center: CGPoint(x: 10, y: 400), area: area, size: size).along, 0.5, accuracy: 0.001)
        // Dropped above the top of the travel range clamps to 0.
        XCTAssertEqual(Snap.settle(center: CGPoint(x: 2, y: 795), area: area, size: size).along, 0, accuracy: 0.001)
        XCTAssertEqual(Snap.settle(center: CGPoint(x: 150, y: 10), area: area, size: size).along, 0, accuracy: 0.001)
        XCTAssertEqual(Snap.settle(center: CGPoint(x: 990, y: 10), area: area, size: size).along, 1, accuracy: 0.001)
    }

    func testSecondDisplayOffsetIsRespected() {
        let second = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        let r = Snap.settle(center: CGPoint(x: 1015, y: 400), area: second, size: size)
        XCTAssertEqual(r.edge, .left)
        XCTAssertEqual(r.along, 0.5, accuracy: 0.001)
    }
}
