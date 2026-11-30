import Foundation
import CommonCrypto

// MARK: - Grok (Grok Bot prepaid balance)

/// Reads the user's additional-usage (prepaid) balance from Grok Bot's billing server, using the login token
/// Grok Bot already stored on this Mac. The plan's weekly window comes from GrokReader's local cache; this
/// provider only fills in `extra` (the dollar balance left once the weekly limit is spent), which Summary then
/// merges onto the local quota — the same way Codex surfaces its purchased credits.
public struct GrokQuotaProvider: QuotaProvider {
    public let agent = AgentKind.grok
    private let secretsPath: String
    private let keychainService: String
    public init(home: String = NSHomeDirectory(),
                keychainService: String = "Grok Bot Safe Storage") {
        secretsPath = home + "/Library/Application Support/Grok Bot/sand-secrets.json"
        self.keychainService = keychainService
    }

    /// Base64URL-decodes a JWT payload and returns the WorkOS user id (the cookie needs it before the token).
    static func userId(fromToken jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sub = obj["sub"] as? String else { return nil }
        // sub looks like "grok|user_01…"; the cookie uses the part after the pipe.
        return sub.split(separator: "|").last.map(String.init) ?? sub
    }

    /// Decrypts the active account's access token out of Grok Bot's secrets file.
    func decryptedAccessToken() throws -> String {
        guard let secrets = JSON.object(file: secretsPath) else {
            throw QuotaError.notSignedIn("找不到 Grok Bot 登入資料")
        }
        // "cursor-accounts" is itself a JSON string.
        guard let accountsRaw = secrets["cursor-accounts"] as? String,
              let accounts = (try? JSONSerialization.jsonObject(with: Data(accountsRaw.utf8))) as? [String: Any],
              let active = accounts["active"] as? String,
              let account = (accounts["accounts"] as? [String: Any])?[active] as? [String: Any],
              let encrypted = account["cursor-access-token"] as? String else {
            throw QuotaError.notSignedIn("請先登入 Grok Bot")
        }
        guard let password = SafeStorage.keychainPassword(service: keychainService) else {
            throw QuotaError.notSignedIn("無法讀取 Grok Bot 鑰匙圈（Safe Storage）")
        }
        guard let token = SafeStorage.decrypt(base64Value: encrypted, password: password) else {
            throw QuotaError.expired("開一次 Grok Bot 讓它更新登入")
        }
        return token
    }

    public static func parse(_ obj: [String: Any]) -> QuotaSnapshot {
        guard let availableCents = JSON.double(obj["availableCents"]) else { return QuotaSnapshot() }
        let dollars = availableCents / 100
        let funded = JSON.double(obj["fundedCents"])
        let fraction = funded.flatMap { $0 > 0 ? availableCents / $0 : nil }
        let remaining = String(format: "$%.2f", dollars)
        let short = dollars >= 10 ? String(format: "$%.0f", dollars) : String(format: "$%.1f", dollars)
        let extra = ExtraCredit(label: "額外用量餘額", remaining: remaining, short: short, fraction: fraction)
        return QuotaSnapshot(windows: [], note: nil, fetchedAt: Date()).with(extra: extra)
    }

    public func fetch() async -> QuotaSnapshot {
        await snapshot {
            let token = try decryptedAccessToken()
            guard let userId = Self.userId(fromToken: token) else { throw QuotaError.unexpectedFormat }
            var req = URLRequest(url: URL(string: "https://cursor.com/api/dashboard/get-user-prepaid-billing")!)
            req.httpMethod = "POST"
            req.setValue("WorkosCursorSessionToken=\(userId)%3A%3A\(token)", forHTTPHeaderField: "Cookie")
            req.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(#"{"limit":1}"#.utf8)
            let obj = try await HTTP.json(req)
            let s = Self.parse(obj)
            guard s.extra != nil else { throw QuotaError.unexpectedFormat }
            return s
        }
    }
}

private extension QuotaSnapshot {
    func with(extra: ExtraCredit) -> QuotaSnapshot {
        var s = self
        s.extra = extra
        return s
    }
}
