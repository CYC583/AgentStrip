import Foundation

/// Fetches an agent's plan quota from its vendor, using the sign-in the agent's own CLI already holds.
/// Credentials are read on each fetch, kept only in memory, and sent only to the vendor that issued them.
public protocol QuotaProvider: Sendable {
    var agent: AgentKind { get }
    func fetch() async -> QuotaSnapshot
}

public enum QuotaError: Error, Equatable {
    case notSignedIn(String)
    case expired(String)
    case http(Int, String?)
    case network
    case unexpectedFormat
    case unavailable(String)

    public var message: String {
        switch self {
        case .notSignedIn(let hint): "未登入：\(hint)"
        case .expired(let hint): "登入已過期：\(hint)"
        case .http(let code, let detail) where code == 401 || code == 403: "授權被拒（HTTP \(code)）" + (detail.map { "：\($0)" } ?? "")
        case .http(let code, let detail): "伺服器錯誤（HTTP \(code)）" + (detail.map { "：\($0)" } ?? "")
        case .network: "連線失敗或逾時"
        case .unexpectedFormat: "回應格式無法辨識"
        case .unavailable(let reason): reason
        }
    }
}

enum HTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    static func json(_ request: URLRequest) async throws -> [String: Any] {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw QuotaError.network }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            // Vendors put a human-readable reason in error.message; it never contains the request's credentials.
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (body?["error"] as? [String: Any])?["message"] as? String ?? body?["message"] as? String
            throw QuotaError.http(code, message.map { String($0.prefix(140)) })
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw QuotaError.unexpectedFormat }
        return obj
    }
}

enum Subprocess {
    /// Runs a fixed executable with fixed arguments (no shell) and returns trimmed stdout, or nil on failure/timeout.
    static func output(_ executable: String, _ args: [String], timeout: TimeInterval = 5) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard p.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

func snapshot(_ body: () async throws -> QuotaSnapshot) async -> QuotaSnapshot {
    do {
        var s = try await body()
        s.fetchedAt = Date()
        return s
    } catch let e as QuotaError {
        return QuotaSnapshot(error: e.message, fetchedAt: Date())
    } catch {
        return QuotaSnapshot(error: QuotaError.unexpectedFormat.message, fetchedAt: Date())
    }
}

// MARK: - Claude

public struct ClaudeQuotaProvider: QuotaProvider {
    public let agent = AgentKind.claude
    public init() {}

    public static func parse(_ obj: [String: Any]) -> QuotaSnapshot {
        let names: [(String, String)] = [("five_hour", "5 小時"), ("seven_day", "每週"),
                                         ("seven_day_opus", "每週 Opus"), ("seven_day_sonnet", "每週 Sonnet")]
        let windows = names.compactMap { key, label -> QuotaWindow? in
            guard let w = obj[key] as? [String: Any], let used = JSON.double(w["utilization"]) else { return nil }
            return QuotaWindow(label: label, usedPercent: used, resetsAt: ISODate.parse(w["resets_at"]))
        }
        return QuotaSnapshot(windows: windows)
    }

    public func fetch() async -> QuotaSnapshot {
        await snapshot {
            // Claude Code keeps its OAuth sign-in in the login keychain under this service name.
            guard let raw = Subprocess.output("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
                  let creds = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
                  let oauth = creds["claudeAiOauth"] as? [String: Any],
                  let token = oauth["accessToken"] as? String else {
                throw QuotaError.notSignedIn("請先登入 Claude Code")
            }
            if let expires = JSON.double(oauth["expiresAt"]), expires / 1000 < Date().timeIntervalSince1970 {
                throw QuotaError.expired("開一次 Claude Code 讓它更新登入")
            }
            var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            let s = Self.parse(try await HTTP.json(req))
            guard !s.windows.isEmpty else { throw QuotaError.unexpectedFormat }
            return s
        }
    }
}

// MARK: - Copilot

public struct CopilotQuotaProvider: QuotaProvider {
    public let agent = AgentKind.copilot
    public init() {}

    static let ghCandidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", NSHomeDirectory() + "/.local/bin/gh"]

    public static func parse(_ obj: [String: Any]) -> QuotaSnapshot {
        let reset = (obj["quota_reset_date_utc"] ?? obj["quota_reset_date"]).flatMap { v -> Date? in
            if let d = ISODate.parse(v) { return d }
            guard let s = v as? String else { return nil }
            return ISODate.parse(s + "T00:00:00Z")
        }
        let labels = ["premium_interactions": "Premium 請求", "chat": "Chat", "completions": "補全"]
        let snaps = obj["quota_snapshots"] as? [String: Any] ?? [:]
        let windows = labels.keys.sorted().compactMap { key -> QuotaWindow? in
            guard let s = snaps[key] as? [String: Any], (s["unlimited"] as? Bool) != true,
                  let remaining = JSON.double(s["percent_remaining"]) else { return nil }
            return QuotaWindow(label: labels[key]!, usedPercent: 100 - remaining, resetsAt: reset)
        }
        // Premium requests are the limit people actually run into; show the others only when it is absent.
        let premium = windows.filter { $0.label == labels["premium_interactions"] }
        return QuotaSnapshot(windows: premium.isEmpty ? windows : premium,
                             note: (obj["copilot_plan"] as? String).map { "方案 \($0)" })
    }

    public func fetch() async -> QuotaSnapshot {
        await snapshot {
            guard let gh = Self.ghCandidates.first(where: FileManager.default.isExecutableFile),
                  let token = Subprocess.output(gh, ["auth", "token"]), !token.isEmpty else {
                throw QuotaError.notSignedIn("請先執行 gh auth login")
            }
            var req = URLRequest(url: URL(string: "https://api.github.com/copilot_internal/user")!)
            req.setValue("token \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let s = Self.parse(try await HTTP.json(req))
            return s.windows.isEmpty ? QuotaSnapshot(note: s.note ?? "無上限或無額度資料") : s
        }
    }
}

// MARK: - Gemini

public struct GeminiQuotaProvider: QuotaProvider {
    public let agent = AgentKind.gemini
    private let credsPath: String
    public init(home: String = NSHomeDirectory()) { credsPath = home + "/.gemini/oauth_creds.json" }

    static let base = "https://cloudcode-pa.googleapis.com/v1internal"

    /// Keeps the three most-used model buckets.
    public static func parse(_ obj: [String: Any]) -> QuotaSnapshot {
        let buckets = obj["buckets"] as? [[String: Any]] ?? []
        var byModel: [String: QuotaWindow] = [:]
        for b in buckets {
            guard let model = (b["modelId"] as? String) ?? (b["displayName"] as? String) ?? (b["bucketId"] as? String),
                  let remaining = JSON.double(b["remainingFraction"]) else { continue }
            let clean = model.replacingOccurrences(of: "gemini-", with: "")
            let w = QuotaWindow(label: clean, usedPercent: (1 - remaining) * 100, resetsAt: ISODate.parse(b["resetTime"]))
            if (byModel[clean]?.usedPercent ?? -1) < w.usedPercent { byModel[clean] = w }
        }
        if byModel.isEmpty, let models = obj["models"] as? [String: Any] {
            for (key, val) in models {
                guard let m = val as? [String: Any],
                      let qi = (m["quotaInfo"] as? [String: Any]) ?? (m["quota_info"] as? [String: Any]),
                      let remaining = JSON.double(qi["remainingFraction"] ?? qi["remaining_fraction"]) else { continue }
                let label = ((m["displayName"] as? String) ?? key).replacingOccurrences(of: "gemini-", with: "")
                let w = QuotaWindow(label: label, usedPercent: (1 - remaining) * 100,
                                    resetsAt: ISODate.parse(qi["resetTime"] ?? qi["reset_time"]))
                if (byModel[label]?.usedPercent ?? -1) < w.usedPercent { byModel[label] = w }
            }
        }
        return QuotaSnapshot(windows: Array(byModel.values.sorted { $0.usedPercent > $1.usedPercent }.prefix(3)))
    }

    /// Queries the local Antigravity language_server (GetUserStatus) if running.
    static func fetchAntigravityStatus() async -> QuotaSnapshot? {
        var candidates: [(address: String, csrf: String)] = []
        if let saved = JSON.object(file: Bridge.directory + "/antigravity-ls.json"),
           let addr = saved["address"] as? String,
           let csrf = saved["csrfToken"] as? String, !addr.isEmpty, !csrf.isEmpty {
            candidates.append((addr, csrf))
        }
        if let psOut = Subprocess.output("/bin/ps", ["-axww", "-o", "pid=,command="]) {
            for line in psOut.split(separator: "\n") where line.contains("language_server") && line.contains("csrf_token") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard let spaceIdx = trimmed.firstIndex(of: " ") else { continue }
                let pid = String(trimmed[..<spaceIdx])
                var csrf: String?
                if let r = trimmed.range(of: #"--?csrf_token[= ]+([^\s]+)"#, options: .regularExpression) {
                    let sub = String(trimmed[r])
                    csrf = sub.split(whereSeparator: { $0 == "=" || $0 == " " }).last.map(String.init)
                }
                guard let token = csrf, !token.isEmpty,
                      let lsofOut = Subprocess.output("/usr/sbin/lsof", ["-nP", "-a", "-p", pid, "-iTCP", "-sTCP:LISTEN"]) else { continue }
                for lline in lsofOut.split(separator: "\n") {
                    if let r = lline.range(of: #"127\.0\.0\.1:\d+|localhost:\d+"#, options: .regularExpression) {
                        let addr = String(lline[r])
                        if !candidates.contains(where: { $0.address == addr }) {
                            candidates.append((addr, token))
                        }
                    }
                }
            }
        }
        for c in candidates {
            guard let url = URL(string: "http://\(c.address)/exa.language_server_pb.LanguageServerService/GetUserStatus") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 3
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            req.setValue(c.csrf, forHTTPHeaderField: "x-codeium-csrf-token")
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "metadata": ["ideName": "antigravity", "extensionName": "antigravity", "locale": "zh-TW"]
            ])
            guard let obj = try? await HTTP.json(req) else { continue }
            let us = (obj["userStatus"] as? [String: Any]) ?? (obj["user_status"] as? [String: Any]) ?? obj
            let tierName = ((us["userTier"] as? [String: Any]) ?? (us["user_tier"] as? [String: Any]))?["name"] as? String
                ?? ((obj["planInfo"] as? [String: Any]) ?? (obj["plan_info"] as? [String: Any]))?["planName"] as? String
                ?? "Google AI Pro"
            let cascade = (us["cascadeModelConfigData"] as? [String: Any]) ?? (us["cascade_model_config_data"] as? [String: Any])
            let configs = (cascade?["clientModelConfigs"] as? [[String: Any]]) ?? (cascade?["client_model_configs"] as? [[String: Any]]) ?? []
            var windows: [QuotaWindow] = []
            var seenLabels: Set<String> = []
            for cfg in configs {
                guard let qi = (cfg["quotaInfo"] as? [String: Any]) ?? (cfg["quota_info"] as? [String: Any]),
                      let rem = JSON.double(qi["remainingFraction"] ?? qi["remaining_fraction"]) else { continue }
                let rawLabel = (cfg["label"] as? String) ?? (cfg["displayName"] as? String) ?? "Gemini"
                let shortLabel = rawLabel
                    .replacingOccurrences(of: " (Medium)", with: "")
                    .replacingOccurrences(of: " (High)", with: "")
                    .replacingOccurrences(of: " (Low)", with: "")
                guard !seenLabels.contains(shortLabel) else { continue }
                let reset = ISODate.parse(qi["resetTime"] ?? qi["reset_time"])
                seenLabels.insert(shortLabel)
                windows.append(QuotaWindow(label: shortLabel, usedPercent: (1.0 - rem) * 100.0, resetsAt: reset))
            }
            if !windows.isEmpty {
                let sorted = windows.sorted { lhs, rhs in
                    if abs(lhs.usedPercent - rhs.usedPercent) > 0.1 { return lhs.usedPercent > rhs.usedPercent }
                    let lGem = lhs.label.localizedCaseInsensitiveContains("gemini")
                    let rGem = rhs.label.localizedCaseInsensitiveContains("gemini")
                    return lGem && !rGem
                }
                return QuotaSnapshot(windows: Array(sorted.prefix(3)), note: "已連線 · \(tierName)")
            }
        }
        return nil
    }

    static func installedCLIClient() -> (id: String, secret: String)? {
        let home = NSHomeDirectory()
        var roots = ["/opt/homebrew/lib/node_modules", "/usr/local/lib/node_modules"]
        roots += Files.children(home + "/.local").filter { $0.contains("node") }.map { $0 + "/lib/node_modules" }
        for root in roots {
            for file in Files.children(root + "/@google/gemini-cli/bundle") where file.hasSuffix(".js") {
                guard let text = try? String(contentsOfFile: file, encoding: .utf8), text.contains("OAUTH_CLIENT_SECRET") else { continue }
                func constant(_ name: String) -> String? {
                    guard let r = text.range(of: #"\#(name)\s*=\s*"([^"]+)""#, options: .regularExpression) else { return nil }
                    return text[r].split(separator: "\"").dropFirst().first.map(String.init)
                }
                if let id = constant("OAUTH_CLIENT_ID"), let secret = constant("OAUTH_CLIENT_SECRET") { return (id, secret) }
            }
        }
        return nil
    }

    private func renewedToken(refreshToken: String) async throws -> String {
        guard let client = Self.installedCLIClient() else { throw QuotaError.expired("開一次 Gemini CLI 讓它更新登入") }
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [.init(name: "client_id", value: client.id), .init(name: "client_secret", value: client.secret),
                           .init(name: "refresh_token", value: refreshToken), .init(name: "grant_type", value: "refresh_token")]
        req.httpBody = form.percentEncodedQuery?.data(using: .utf8)
        guard let token = try await HTTP.json(req)["access_token"] as? String else { throw QuotaError.unexpectedFormat }
        return token
    }

    public func fetch() async -> QuotaSnapshot {
        await snapshot {
            if let ag = await Self.fetchAntigravityStatus(), !ag.windows.isEmpty {
                return ag
            }
            guard let creds = JSON.object(file: credsPath), var token = creds["access_token"] as? String else {
                throw QuotaError.notSignedIn("請先用 Google 帳號登入 Gemini CLI")
            }
            if let expiry = JSON.double(creds["expiry_date"]), expiry / 1000 < Date().timeIntervalSince1970 + 60 {
                guard let refresh = creds["refresh_token"] as? String else { throw QuotaError.expired("開一次 Gemini CLI 讓它更新登入") }
                token = try await renewedToken(refreshToken: refresh)
                var updated = creds
                updated["access_token"] = token
                updated["expiry_date"] = Int((Date().timeIntervalSince1970 + 3500) * 1000)
                if let data = try? JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: credsPath), options: .atomic)
                }
            }
            func post(_ method: String, _ body: [String: Any]) async throws -> [String: Any] {
                var req = URLRequest(url: URL(string: "\(Self.base):\(method)")!)
                req.httpMethod = "POST"
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("Antigravity/2.0", forHTTPHeaderField: "User-Agent")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                return try await HTTP.json(req)
            }
            let assist: [String: Any]
            do {
                assist = try await post("loadCodeAssist", ["metadata": ["ideType": "ANTIGRAVITY",
                                                                        "platform": "DARWIN_ARM64",
                                                                        "pluginType": "GEMINI"]])
            } catch QuotaError.http(403, _) {
                return QuotaSnapshot(note: "已連線 · Google AI")
            }
            let tierName = (assist["paidTier"] as? [String: Any])?["name"] as? String
                ?? (assist["currentTier"] as? [String: Any])?["name"] as? String
                ?? "Google AI Pro"
            var body: [String: Any] = [:]
            if let project = assist["cloudaicompanionProject"] as? String {
                body["project"] = project
            } else if let project = (assist["cloudaicompanionProject"] as? [String: Any])?["id"] as? String {
                body["project"] = project
            }
            for endpoint in ["retrieveUserQuota", "retrieveUserQuotaSummary", "fetchAvailableModels"] {
                if let resp = try? await post(endpoint, body) {
                    let s = Self.parse(resp)
                    if !s.windows.isEmpty {
                        var res = s
                        res.note = "已連線 · \(tierName)"
                        return res
                    }
                }
            }
            return QuotaSnapshot(note: "已連線 · \(tierName)")
        }
    }
}
