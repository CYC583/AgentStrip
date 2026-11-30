import Foundation

/// List prices per token, from the public LiteLLM price table (the same source ccusage uses).
/// Costs computed from it are estimates and are shown with "≈"; Grok's own recorded cost is used as is.
public struct PriceBook: Sendable {
    public struct Rates: Codable, Equatable, Sendable {
        public var input: Double
        public var output: Double
        public var cacheRead: Double?
        public var cacheWrite: Double?
    }

    public static let sourceURL = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    public static var localPath: String { Bridge.directory + "/prices.json" }

    private let rates: [String: Rates]
    public var isEmpty: Bool { rates.isEmpty }

    public init(rates: [String: Rates] = [:]) { self.rates = rates }

    /// Reads the LiteLLM JSON, keeping only the four rates per model.
    public init(litellmJSON data: Data) {
        var out: [String: Rates] = [:]
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (name, value) in obj {
                guard let m = value as? [String: Any],
                      let input = JSON.double(m["input_cost_per_token"]),
                      let output = JSON.double(m["output_cost_per_token"]) else { continue }
                out[name] = Rates(input: input, output: output,
                                  cacheRead: JSON.double(m["cache_read_input_token_cost"]),
                                  cacheWrite: JSON.double(m["cache_creation_input_token_cost"]))
            }
        }
        rates = out
    }

    public static func loadLocal() -> PriceBook {
        FileManager.default.contents(atPath: localPath).map(PriceBook.init(litellmJSON:)) ?? PriceBook()
    }

    /// Exact name first, then the provider-prefixed variants ("anthropic.x", "github_copilot/x"), shortest first.
    public func rates(for model: String) -> Rates? {
        if let r = rates[model] { return r }
        let candidates = rates.keys.filter { $0.hasSuffix("/" + model) || $0.hasSuffix("." + model) }
        if let best = candidates.min(by: { $0.count < $1.count }), let r = rates[best] { return r }
        let lower = model.lowercased()
        if lower.contains("gemini") {
            let fallback = lower.contains("flash") ? "gemini-2.5-flash" : "gemini-2.5-pro"
            if let r = rates[fallback] ?? rates["gemini/" + fallback] ?? rates["vertex_ai/" + fallback] { return r }
        }
        return nil
    }

    /// Reasoning tokens are billed as output. Cache reads/writes fall back to the input rate when not listed.
    public func cost(model: String?, tokens t: TokenCounts) -> Double? {
        guard let model, let r = rates(for: model) else { return nil }
        let cached = Double(t.cacheRead) * (r.cacheRead ?? r.input) + Double(t.cacheWrite) * (r.cacheWrite ?? r.input)
        return Double(t.input) * r.input + Double(t.output + t.reasoning) * r.output + cached
    }

    public func cost(of sample: TokenSample) -> Double? {
        sample.costUSD ?? cost(model: sample.model, tokens: sample.tokens)
    }

    /// Downloads a fresh table at most once a day. Returns true when a new table was saved.
    public static func refreshIfStale(maxAge: TimeInterval = 24 * 3600) async -> Bool {
        if let m = Files.mtime(localPath), Date().timeIntervalSince(m) < maxAge { return false }
        var req = URLRequest(url: sourceURL)
        req.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              !PriceBook(litellmJSON: data).isEmpty else { return false }
        try? FileManager.default.createDirectory(atPath: Bridge.directory, withIntermediateDirectories: true)
        return (try? data.write(to: URL(fileURLWithPath: localPath), options: .atomic)) != nil
    }
}

/// How much of the prompt was served from cache: cache reads over everything the model was given.
public func cacheHitRate(_ t: TokenCounts) -> Double? {
    let prompt = t.input + t.cacheRead + t.cacheWrite
    return prompt > 0 ? Double(t.cacheRead) / Double(prompt) : nil
}
