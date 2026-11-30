import AgentStripCore
import Darwin
import Foundation

// Usage (written into each agent's hook config by HookInstaller):
//   agentstrip-hook <agent> <event>    with the agent's hook JSON on stdin.
// Whatever happens here, the agent must never be left worse off than without AgentStrip:
// if the app is not running or anything fails, print nothing and exit 0 so the agent asks as usual.

let args = CommandLine.arguments

if let lsAddr = ProcessInfo.processInfo.environment["ANTIGRAVITY_LS_ADDRESS"],
   let lsToken = ProcessInfo.processInfo.environment["ANTIGRAVITY_CSRF_TOKEN"],
   !lsAddr.isEmpty, !lsToken.isEmpty {
    try? FileManager.default.createDirectory(atPath: Bridge.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    if let data = try? JSONSerialization.data(withJSONObject: ["address": lsAddr, "csrfToken": lsToken]) {
        try? data.write(to: URL(fileURLWithPath: Bridge.directory + "/antigravity-ls.json"), options: .atomic)
    }
}

if let lsAddr = ProcessInfo.processInfo.environment["ANTIGRAVITY_LS_ADDRESS"],
   let lsToken = ProcessInfo.processInfo.environment["ANTIGRAVITY_CSRF_TOKEN"],
   !lsAddr.isEmpty, !lsToken.isEmpty {
    try? FileManager.default.createDirectory(atPath: Bridge.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    if let data = try? JSONSerialization.data(withJSONObject: ["address": lsAddr, "csrfToken": lsToken]) {
        try? data.write(to: URL(fileURLWithPath: Bridge.directory + "/antigravity-ls.json"), options: .atomic)
    }
}

/// Process ids from this process's parent upwards (at most 8).
func ancestorPIDs() -> [Int32] {
    var pids: [Int32] = []
    var pid = getppid()
    while pid > 1, pids.count < 8 {
        pids.append(pid)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { break }
        pid = info.kp_eproc.e_ppid
    }
    return pids
}

// `agentstrip-hook cli …` (installed as `agentstrip`): the same mailbox and messaging as the MCP tools, as plain
// commands, for agents that can only run one-off shell commands on this Mac (Grok Bot via its 電腦 feature).
if args.count >= 2, args[1] == "cli" {
    var rest = Array(args.dropFirst(2))
    var agent = AgentKind.grok
    if let i = rest.firstIndex(of: "--as"), i + 1 < rest.count, let a = AgentKind(rawValue: rest[i + 1]) {
        agent = a
        rest.removeSubrange(i...(i + 1))
    }
    var req = MeshRequest(mesh: .inbox, agent: agent, ancestors: ancestorPIDs(), cwd: FileManager.default.currentDirectoryPath)
    let usage = """
    用法：
      agentstrip inbox                         讀取寄給你的信
      agentstrip send <claude|codex|grok> "訊息"  傳訊息並等回覆（最多 55 秒）
      agentstrip reply <thread_id> "回覆"       回覆一封信
      agentstrip check <thread_id>              再等一次回覆
      加上 --as <claude|codex|grok> 可指定自己是誰（預設 grok）
    """
    switch (rest.first, rest.count) {
    case ("inbox", _): req.mesh = .inbox
    case ("send", 3...):
        guard let to = AgentKind(rawValue: rest[1]) else { print(usage); exit(2) }
        req.mesh = .send; req.toAgent = to; req.text = rest[2...].joined(separator: " "); req.waitSeconds = 55
    case ("reply", 3...):
        req.mesh = .send; req.threadHint = rest[1]; req.text = rest[2...].joined(separator: " "); req.waitSeconds = 0
    case ("check", 2...):
        req.mesh = .check; req.threadID = rest[1]; req.waitSeconds = 55
    default:
        print(usage); exit(2)
    }
    guard let body = try? JSONEncoder().encode(req),
          let data = UnixSocket.request(body, waitForReply: true, timeout: TimeInterval((req.waitSeconds ?? 0) + 15)),
          let response = try? JSONDecoder().decode(MeshResponse.self, from: data) else {
        print("AgentStrip 沒有在執行，請先打開 AgentStrip。"); exit(1)
    }
    print(response.text.isEmpty ? "已送出，對方還沒回覆。稍後用：agentstrip check <thread_id>" : response.text)
    exit(response.ok ? 0 : 1)
}

// `agentstrip-hook mcp <agent>`: AgentStrip's MCP server over stdio, one JSON-RPC message per line.
if args.count >= 3, args[1] == "mcp", let agent = AgentKind(rawValue: args[2]) {
    var base = MeshRequest(mesh: .listSessions, agent: agent, ancestors: ancestorPIDs(),
                           cwd: FileManager.default.currentDirectoryPath)
    base.threadHint = ProcessInfo.processInfo.environment["AGENTSTRIP_THREAD"]
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
        let response = MCP.handle(message, base: base) { req in
            guard let body = try? JSONEncoder().encode(req) else { return nil }
            let wait = TimeInterval(req.waitSeconds ?? 0) + 15
            return UnixSocket.request(body, waitForReply: true, timeout: wait)
                .flatMap { try? JSONDecoder().decode(MeshResponse.self, from: $0) }
        }
        if let response, let out = try? JSONSerialization.data(withJSONObject: response) {
            FileHandle.standardOutput.write(out + Data([0x0A]))
        }
    }
    exit(0)
}

guard args.count >= 3, let agent = AgentKind(rawValue: args[1]) else { exit(0) }
let event = args[2]

let stdinData = FileHandle.standardInput.readDataToEndOfFile().prefix(Bridge.maxMessageBytes)
let input = (try? JSONSerialization.jsonObject(with: stdinData)) as? [String: Any] ?? [:]

/// Controlling terminal of the nearest ancestor that has one (the hook itself runs on pipes).
func ancestorTTY() -> String? {
    var pid = getppid()
    for _ in 0..<8 where pid > 1 {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let dev = info.kp_eproc.e_tdev
        if dev != -1, let name = devname(dev, S_IFCHR) {
            return "/dev/" + String(cString: name)
        }
        pid = info.kp_eproc.e_ppid
    }
    return nil
}

func terminalLocation() -> TerminalLocation {
    TerminalLocation(environment: ProcessInfo.processInfo.environment, tty: ancestorTTY())
}

/// Claude Code's status line: report the rate limits, then let the previous status line draw as before.
func runPreviousStatusLine() {
    let path = Bridge.directory + "/claude-statusline-previous.json"
    guard let data = FileManager.default.contents(atPath: path),
          let previous = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let command = previous["command"] as? String else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", command]
    let stdin = Pipe(), stdout = Pipe()
    p.standardInput = stdin
    p.standardOutput = stdout
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return }
    stdin.fileHandleForWriting.write(stdinData)
    try? stdin.fileHandleForWriting.close()
    let out = stdout.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    FileHandle.standardOutput.write(out)
}

guard var message = HookTranslator.message(agent: agent, event: event, input: input) else {
    if event == "StatusLine" { runPreviousStatusLine() }
    exit(0)
}
message.terminal = terminalLocation()
message.ancestors = ancestorPIDs()
guard let line = try? JSONEncoder().encode(message) else { exit(0) }

if message.kind == .approval {
    guard let replyData = UnixSocket.request(line, waitForReply: true, timeout: Bridge.approvalTimeout),
          let reply = try? JSONDecoder().decode(HookReply.self, from: replyData),
          let output = HookTranslator.output(agent: agent, event: event, decision: reply.decision, input: input,
                                                answers: reply.answers) else { exit(0) }
    FileHandle.standardOutput.write(Data((output + "\n").utf8))
} else {
    _ = UnixSocket.request(line, waitForReply: false, timeout: 1)
    if event == "StatusLine" { runPreviousStatusLine() }
}
exit(0)
