import AgentStripCore
import AppKit
import SwiftUI

/// Runs conversations between agents: asks the user once per conversation, delivers each message when the
/// receiving session is free, and hands the reply back to whoever is waiting for it.
@MainActor
final class MeshCoordinator: ObservableObject {
    @Published private(set) var threads: [MeshThread] = []
    /// Threads waiting for the user to allow them (new, or past the message limit), oldest first.
    @Published private(set) var approvals: [String] = []

    weak var hud: HUDStore?
    private let disk = MeshThreadStore()
    private var delivering: Set<String> = []
    private var waiters: [Waiter] = []
    private var timer: Timer?

    private struct Waiter {
        let threadID: String
        let reader: MeshEndpoint
        let afterCount: Int
        let deadline: Date
        let respond: (MeshResponse) -> Void
    }

    init() {
        threads = disk.loadAll()
        // Anything that was mid-delivery when the app quit is retried.
        for i in threads.indices {
            for j in threads[i].messages.indices where threads[i].messages[j].state == .delivering {
                threads[i].messages[j].state = .queued
            }
        }
        approvals = threads.filter { $0.messages.contains { $0.state == .awaitingApproval } && !$0.stopped }.map(\.id)
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func thread(_ id: String) -> MeshThread? { threads.first { $0.id == id } }

    // MARK: Requests from agents

    func handle(_ req: MeshRequest, respond: @escaping (MeshResponse) -> Void) {
        let caller = resolveCaller(req)
        switch req.mesh {
        case .listSessions:
            respond(MeshResponse(ok: true, text: sessionList(for: caller, cwd: req.cwd)))
        case .send:
            send(req, from: caller, respond: respond)
        case .inbox:
            respond(readInbox(for: caller))
        case .check:
            guard let id = req.threadID, let t = thread(id),
                  t.a.agent == caller.agent || t.b.agent == caller.agent else {
                return respond(MeshResponse(ok: false, text: "找不到這段對話（thread_id 不正確）。"))
            }
            let lastOwn = t.messages.lastIndex { $0.from.agent == caller.agent } ?? -1
            wait(threadID: id, reader: caller, afterCount: lastOwn + 1, seconds: req.waitSeconds ?? 50, respond: respond)
        }
    }

    /// Works out which session is calling: by process ancestry the hooks reported, else the thread this agent was
    /// started for, else its most recent session in the same folder.
    private func resolveCaller(_ req: MeshRequest) -> MeshEndpoint {
        if let hud, let id = hud.session(forAncestors: req.ancestors, agent: req.agent) {
            return MeshEndpoint(agent: req.agent, sessionID: id)
        }
        if let hint = req.threadHint, let t = thread(hint) {
            if t.b.agent == req.agent { return t.b }
            if t.a.agent == req.agent { return t.a }
        }
        let recent = hud?.summary(for: req.agent)?.sessions.first { $0.cwd == req.cwd }
        return MeshEndpoint(agent: req.agent, sessionID: recent?.id)
    }

    private func sessionList(for caller: MeshEndpoint, cwd: String?) -> String {
        let sessions = (hud?.summaries ?? []).filter { MCP.messageTargets.contains($0.agent) }
            .flatMap(\.sessions)
            .filter { !($0.agent == caller.agent && $0.id == caller.sessionID) }
            .sorted { ($0.cwd == cwd ? 0 : 1, -$0.lastActivity.timeIntervalSince1970) < ($1.cwd == cwd ? 0 : 1, -$1.lastActivity.timeIntervalSince1970) }
            .prefix(15)
        guard !sessions.isEmpty else { return "目前沒有其他代理的 session。用 agentstrip_send_message 不帶 to_session，會在這個專案開一個新的。" }
        return sessions.map { s in
            let status = switch s.status() { case .working: "工作中"; case .waiting: "等使用者"; case .idle: "閒置" }
            return "- \(s.agent.rawValue) · session \(s.id) · 專案 \(s.projectName)\(s.cwd == cwd ? "（同專案）" : "") · \(status) · \(Format.ago(s.lastActivity))"
        }.joined(separator: "\n")
    }

    private func send(_ req: MeshRequest, from caller: MeshEndpoint, respond: @escaping (MeshResponse) -> Void) {
        var req = req
        // `agentstrip reply <thread>`: the recipient is whoever is on the other side of that thread.
        if req.toAgent == nil, let hint = req.threadHint, let t = thread(hint) {
            let other = t.a.agent == caller.agent ? t.b : t.a
            req.toAgent = other.agent
            req.toSession = other.sessionID
        }
        guard let to = req.toAgent, let text = req.text else { return respond(MeshResponse(ok: false, text: "缺少收件代理或內容。")) }
        if to == caller.agent, req.toSession == nil || req.toSession == caller.sessionID {
            return respond(MeshResponse(ok: false, text: "不能傳訊息給自己。"))
        }
        if let s = req.toSession, !JumpBack.matches(s, #"^[A-Za-z0-9_-]{6,80}$"#) {
            return respond(MeshResponse(ok: false, text: "to_session 格式不正確。"))
        }
        var t = findThread(caller: caller, to: to, toSession: req.toSession, hint: req.threadHint)
            ?? MeshThread(cwd: req.cwd ?? hud?.summary(for: caller.agent)?.sessions.first { $0.id == caller.sessionID }?.cwd,
                          a: caller, b: MeshEndpoint(agent: to, sessionID: req.toSession))
        let ask = !t.mayDeliverWithoutAsking
        // Grok Bot answering mail: the asker is already waiting on agentstrip_send_message, so the answer is simply handed back.
        let answeringMail = caller.agent == .grok && t.messages.last.map { $0.from.agent != .grok && $0.state == .delivered } == true
        t.messages.append(MeshMessage(from: caller, text: text, state: answeringMail ? .delivered : ask ? .awaitingApproval : .queued))
        t.updated = Date()
        save(t)
        if answeringMail {
            tick()
        } else if ask {
            if !approvals.contains(t.id) { approvals.append(t.id) }
            hud?.announce(Bubble(agent: caller.agent, text: "想找 \(to.displayName) 對話", urgent: true))
        } else {
            deliverNext(t.id)
        }
        let waitFrom = t.messages.count
        let note = ask ? "等使用者同意這段對話後才會送出。" : "已送出。"
        let threadID = t.id
        wait(threadID: threadID, reader: caller, afterCount: waitFrom, seconds: req.waitSeconds ?? 50) { response in
            respond(response.text.isEmpty
                ? MeshResponse(ok: true, text: "\(note)thread_id=\(threadID)。對方還沒回覆，稍後用 agentstrip_check_replies 讀取。")
                : response)
        }
    }

    private func findThread(caller: MeshEndpoint, to: AgentKind, toSession: String?, hint: String?) -> MeshThread? {
        if let hint, let t = thread(hint), !t.stopped, Set([t.a.agent, t.b.agent]) == Set([caller.agent, to]) { return t }
        return threads.first { t in
            guard !t.stopped, Date().timeIntervalSince(t.updated) < 24 * 3600 else { return false }
            let forward = t.a == caller && t.b.agent == to && (toSession == nil || t.b.sessionID == toSession)
            let backward = t.b == caller && t.a.agent == to && (toSession == nil || t.a.sessionID == toSession)
            return forward || backward
        }
    }

    // MARK: Waiting for replies

    private func wait(threadID: String, reader: MeshEndpoint, afterCount: Int, seconds: Int,
                      respond: @escaping (MeshResponse) -> Void) {
        waiters.append(Waiter(threadID: threadID, reader: reader, afterCount: afterCount,
                              deadline: Date().addingTimeInterval(TimeInterval(seconds)), respond: respond))
        tick()
    }

    /// Answers waiters whose reply arrived (or whose time ran out) and starts any delivery that can go now.
    private func tick() {
        let now = Date()
        var remaining: [Waiter] = []
        for w in waiters {
            guard let t = thread(w.threadID) else { w.respond(MeshResponse(ok: false, text: "這段對話已被刪除。")); continue }
            let replies = t.messages.dropFirst(w.afterCount).filter { $0.from.agent != w.reader.agent && $0.state == .delivered }
            if !replies.isEmpty {
                let other = t.other(than: w.reader).agent.displayName
                let body = replies.map(\.text).joined(separator: "\n\n---\n\n")
                w.respond(MeshResponse(ok: true, text: "\(other) 的回覆（thread_id=\(t.id)）：\n\n\(body)"))
            } else if t.messages.last?.state == .refused {
                w.respond(MeshResponse(ok: false, text: "使用者沒有允許這段對話，訊息沒有送出。"))
            } else if t.messages.last?.state == .failed {
                w.respond(MeshResponse(ok: false, text: "送達失敗：\(t.messages.last?.detail ?? "未知原因")"))
            } else if now >= w.deadline {
                w.respond(MeshResponse(ok: true, text: ""))
            } else {
                remaining.append(w)
            }
        }
        waiters = remaining
        for t in threads where t.messages.contains(where: { $0.state == .queued }) { deliverNext(t.id) }
    }

    // MARK: Grok Bot mailbox

    var mailboxCount: Int { threads.reduce(0) { $0 + $1.messages.filter { $0.state == .inMailbox }.count } }

    private func readInbox(for caller: MeshEndpoint) -> MeshResponse {
        var out: [String] = []
        for var t in threads where t.a.agent == caller.agent || t.b.agent == caller.agent {
            var changed = false
            for i in t.messages.indices where t.messages[i].state == .inMailbox && t.messages[i].from.agent != caller.agent {
                let m = t.messages[i]
                out.append("thread_id=\(t.id) · 來自 \(m.from.agent.rawValue)（session \(m.from.sessionID ?? "—")）· 專案 \(t.project)\n\(m.text)")
                t.messages[i].state = .delivered
                changed = true
            }
            if changed { save(t) }
        }
        return MeshResponse(ok: true, text: out.isEmpty ? "no messages" : out.joined(separator: "\n\n---\n\n"))
    }

    // MARK: User decisions

    func approve(_ id: String) {
        guard var t = thread(id) else { return }
        t.approved = true
        t.stopped = false
        t.approvedAtCount = t.messages.filter { $0.state != .awaitingApproval }.count
        for i in t.messages.indices where t.messages[i].state == .awaitingApproval { t.messages[i].state = .queued }
        approvals.removeAll { $0 == id }
        save(t)
        deliverNext(id)
    }

    func refuse(_ id: String) {
        guard var t = thread(id) else { return }
        for i in t.messages.indices where t.messages[i].state == .awaitingApproval { t.messages[i].state = .refused }
        t.stopped = true
        approvals.removeAll { $0 == id }
        save(t)
        tick()
    }

    func stop(_ id: String) {
        guard var t = thread(id) else { return }
        t.stopped = true
        for i in t.messages.indices where [.queued, .awaitingApproval].contains(t.messages[i].state) { t.messages[i].state = .refused }
        approvals.removeAll { $0 == id }
        save(t)
        tick()
    }

    func delete(_ id: String) {
        stop(id)
        disk.delete(id)
        threads.removeAll { $0.id == id }
    }

    // MARK: Delivery

    /// Delivers the oldest queued message, one at a time per thread, once the receiving session is not busy.
    private func deliverNext(_ id: String) {
        guard !delivering.contains(id), var t = thread(id), t.approved, !t.stopped,
              let index = t.messages.firstIndex(where: { $0.state == .queued }) else { return }
        if t.sentSinceApproval > MeshThread.messageLimit {
            for i in t.messages.indices where t.messages[i].state == .queued { t.messages[i].state = .awaitingApproval }
            t.approved = false
            save(t)
            if !approvals.contains(id) { approvals.append(id) }
            hud?.announce(Bubble(agent: t.a.agent, text: "對話已來回 \(MeshThread.messageLimit) 則", urgent: true))
            return
        }
        let message = t.messages[index]
        let target = t.other(than: message.from)
        if target.agent == .grok {
            // Grok Bot cannot be started from outside: the message waits in its mailbox and its routine is woken.
            t.messages[index].state = .inMailbox
            save(t)
            hud?.announce(Bubble(agent: .grok, text: "Grok 有新訊息", urgent: false))
            GrokMailbox.wake(pending: mailboxCount)
            return
        }
        // A session in the middle of a turn is never interrupted; try again on the next tick.
        if let sid = target.sessionID, hud?.isBusy(agent: target.agent, sessionID: sid) == true { return }
        t.messages[index].state = .delivering
        save(t)
        delivering.insert(id)
        hud?.announce(Bubble(agent: message.from.agent, text: "→ \(target.agent.displayName)", urgent: false))

        let job = DeliveryJob(threadID: id, target: target, cwd: t.cwd,
                              prompt: MCP.envelope(from: message.from, project: t.project, text: message.text))
        Task.detached {
            let result = job.run()
            await MainActor.run { self.finish(id: id, messageID: message.id, target: target, result: result) }
        }
    }

    private func finish(id: String, messageID: UUID, target: MeshEndpoint, result: DeliveryJob.Result) {
        delivering.remove(id)
        guard var t = thread(id), let i = t.messages.firstIndex(where: { $0.id == messageID }) else { return }
        switch result {
        case .replied(let reply, let session):
            t.messages[i].state = .delivered
            var endpoint = target
            if endpoint.sessionID == nil, let session {
                endpoint.sessionID = session
                if t.b.agent == target.agent, t.b.sessionID == nil { t.b = endpoint } else if t.a.sessionID == nil { t.a = endpoint }
            }
            t.messages.append(MeshMessage(from: endpoint, text: reply, state: .delivered))
            hud?.announce(Bubble(agent: target.agent, text: "\(target.agent.displayName) 回覆了", urgent: false))
        case .failed(let why):
            t.messages[i].state = .failed
            t.messages[i].detail = why
        }
        t.updated = Date()
        save(t)
        tick()
    }

    private func save(_ t: MeshThread) {
        if let i = threads.firstIndex(where: { $0.id == t.id }) { threads[i] = t } else { threads.insert(t, at: 0) }
        threads.sort { $0.updated > $1.updated }
        try? disk.save(t)
    }
}

/// Runs the receiving agent once on the message, in the project folder, and collects its final reply.
/// The message is passed as a separate argument, never through the shell's parser.
struct DeliveryJob: Sendable {
    enum Result: Sendable { case replied(String, session: String?), failed(String) }

    let threadID: String
    let target: MeshEndpoint
    let cwd: String?
    let prompt: String

    static let timeout: TimeInterval = 25 * 60

    func run() -> Result {
        let dir = cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? NSHomeDirectory()
        let outFile = NSTemporaryDirectory() + "agentstrip-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: outFile) }
        let script: String
        var args: [String] = [dir, prompt]
        switch target.agent {
        case .claude:
            if let s = target.sessionID {
                script = #"cd "$1" && exec claude -p --output-format json --resume "$3" "$2""#
                args.append(s)
            } else {
                script = #"cd "$1" && exec claude -p --output-format json "$2""#
            }
        case .codex:
            if let s = target.sessionID {
                script = #"cd "$1" && exec codex exec --skip-git-repo-check --json -o "$4" resume "$3" "$2""#
                args += [s, outFile]
            } else {
                script = #"cd "$1" && exec codex exec --skip-git-repo-check --json -o "$4" "$2""#
                args += ["", outFile]
            }
        case .grok:
            if let s = target.sessionID {
                script = #"cd "$1" && exec grok -p "$2" --output-format json -r "$3""#
                args.append(s)
            } else {
                script = #"cd "$1" && exec grok -p "$2" --output-format json"#
            }
        default:
            return .failed("目前只能傳訊息給 Claude、Codex 和 Grok。")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", script, "agentstrip"] + args
        var env = ProcessInfo.processInfo.environment
        env["AGENTSTRIP_THREAD"] = threadID
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return .failed("無法啟動 \(target.agent.displayName)：\(error.localizedDescription)") }

        // Drain both pipes while it runs so a large output cannot fill a pipe and stall the agent.
        let group = DispatchGroup()
        var stdout = Data(), stderr = Data()
        DispatchQueue.global().async(group: group) { stdout = out.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: group) { stderr = err.fileHandleForReading.readDataToEndOfFile() }
        let deadline = Date().addingTimeInterval(Self.timeout)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        if p.isRunning { p.terminate(); return .failed("\(target.agent.displayName) 超過 25 分鐘沒有完成。") }
        group.wait()
        guard p.terminationStatus == 0 else {
            let tail = String(decoding: stderr.suffix(600), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed("\(target.agent.displayName) 結束時出錯（\(p.terminationStatus)）：\(tail)")
        }
        return parse(stdout: stdout, outFile: outFile)
    }

    func parse(stdout: Data, outFile: String) -> Result {
        switch target.agent {
        case .grok:
            guard let obj = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any],
                  let text = obj["text"] as? String else { return .failed("讀不懂 Grok 的輸出。") }
            return .replied(String(text.prefix(8000)), session: obj["sessionId"] as? String)
        case .claude:
            guard let obj = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any] else {
                return .failed("讀不懂 Claude 的輸出。")
            }
            if obj["is_error"] as? Bool == true { return .failed((obj["result"] as? String) ?? "Claude 回報錯誤。") }
            return .replied(String(((obj["result"] as? String) ?? "").prefix(8000)), session: obj["session_id"] as? String)
        default:
            var session = target.sessionID
            for line in String(decoding: stdout, as: UTF8.self).split(separator: "\n") where session == nil {
                if let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                   let id = obj["thread_id"] as? String { session = id }
            }
            let reply = (try? String(contentsOfFile: outFile, encoding: .utf8)) ?? ""
            return reply.isEmpty ? .failed("Codex 沒有留下回覆。") : .replied(String(reply.prefix(8000)), session: session)
        }
    }
}

/// Wakes Grok Bot's webhook-triggered routine when mail arrives. The URL is the user's own, kept only on this Mac.
enum GrokMailbox {
    static var webhookURL: String {
        get { UserDefaults.standard.string(forKey: "grokWebhookURL") ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "grokWebhookURL") }
    }

    /// Header that carries the routine's send key, as named on Grok Bot's routine panel.
    static var keyHeader: String {
        get { UserDefaults.standard.string(forKey: "grokWebhookKeyHeader") ?? "Authorization" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "grokWebhookKeyHeader") }
    }

    /// The send key lives in the login keychain, never in a plain file.
    static var key: String {
        get {
            var item: CFTypeRef?
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "AgentStrip Grok webhook",
                                    kSecReturnData as String: true]
            guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let d = item as? Data else { return "" }
            return String(decoding: d, as: UTF8.self)
        }
        set {
            let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "AgentStrip Grok webhook"]
            SecItemDelete(base as CFDictionary)
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty else { return }
            var add = base
            add[kSecValueData as String] = Data(v.utf8)
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    /// Returns a short status for the settings page; failures are shown, never swallowed.
    @discardableResult
    static func wake(pending: Int) -> Task<String, Never> {
        Task {
            guard let url = URL(string: webhookURL), url.scheme == "https" else { return "尚未設定 webhook 網址（需為 https）" }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let k = key, h = keyHeader
            if !k.isEmpty, !h.isEmpty {
                // "Authorization" gets the usual Bearer form; any other header carries the key as is.
                req.setValue(h.caseInsensitiveCompare("Authorization") == .orderedSame && !k.hasPrefix("Bearer ") ? "Bearer \(k)" : k,
                             forHTTPHeaderField: h)
            }
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["source": "agentstrip", "pending": pending])
            do {
                let (_, response) = try await URLSession.shared.data(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                return (200..<300).contains(code) ? "已叫醒 Grok（HTTP \(code)）" : "webhook 回應 HTTP \(code)"
            } catch {
                return "無法連到 webhook：\(error.localizedDescription)"
            }
        }
    }
}
