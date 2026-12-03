import Foundation

/// Free chat models SuperCLI exposes on the free tier, plus OpenRouter `:free`
/// slugs and no-key OpenAI-compatible hops. Inference never uses SuperCLI's
/// cloud keys — those stay on their servers. The phone talks to public
/// OpenAI-compatible endpoints and hops on 429/timeout.
public enum AIFreeModelCatalog {
    public struct Endpoint: Equatable {
        public let name: String
        public let baseURL: String
        public let model: String
        public let displayName: String
    }

    /// SuperCLI `STATIC_MODEL_CATALOG` free slugs + OpenRouter `:free` families
    /// they route in the CLI picker.
    public static let seedModels: [AIModelInfo] = [
        AIModelInfo(id: "deepseek-v4-flash", displayName: "SuperCLI · DeepSeek V4 Flash"),
        AIModelInfo(id: "deepseek/deepseek-v4-flash", displayName: "SuperCLI · DeepSeek V4 Flash"),
        AIModelInfo(id: "openai/gpt-oss-120b:free", displayName: "GPT-OSS 120B (free)"),
        AIModelInfo(id: "openai/gpt-oss-20b:free", displayName: "GPT-OSS 20B (free)"),
        AIModelInfo(id: "deepseek/deepseek-r1:free", displayName: "DeepSeek R1 (free)"),
        AIModelInfo(id: "deepseek/deepseek-chat-v3-0324:free", displayName: "DeepSeek Chat (free)"),
        AIModelInfo(id: "qwen/qwen3-32b:free", displayName: "Qwen3 32B (free)"),
        AIModelInfo(id: "qwen/qwen3-14b:free", displayName: "Qwen3 14B (free)"),
        AIModelInfo(id: "qwen/qwen3-8b:free", displayName: "Qwen3 8B (free)"),
        AIModelInfo(id: "meta-llama/llama-3.3-70b-instruct:free", displayName: "Llama 3.3 70B (free)"),
        AIModelInfo(id: "meta-llama/llama-4-maverick:free", displayName: "Llama 4 Maverick (free)"),
        AIModelInfo(id: "google/gemma-3-27b-it:free", displayName: "Gemma 3 27B (free)"),
        AIModelInfo(id: "mistralai/mistral-small-3.1-24b-instruct:free", displayName: "Mistral Small (free)"),
        AIModelInfo(id: "nvidia/llama-3.1-nemotron-ultra-253b-v1:free", displayName: "Nemotron Ultra (free)"),
        AIModelInfo(id: "moonshotai/kimi-k2:free", displayName: "Kimi K2 (free)"),
        AIModelInfo(id: "openai", displayName: "Pollinations · openai"),
        AIModelInfo(id: "openai-fast", displayName: "Pollinations · openai-fast")

    ]

    public static let defaultModelID = "openai-fast"

    public static let classicBase = "https://text.pollinations.ai/openai#"
    public static let pollinationsModels: [String] = ["openai-fast"]
    /// How long an anonymous Classic request may stay without output. Classic queues anonymous requests and answers in
    /// one piece (17-46 s measured 2026-12-03), so this is well above that.
    public static let classicFirstOutputSeconds = 120

    public static func isClassic(_ base: String) -> Bool {
        URLComponents(string: base)?.host?.lowercased() == "text.pollinations.ai"
    }

    public static func canonicalModel(_ model: String, base: String) -> String {
        isClassic(base) && model == "openai" ? "openai-fast" : model
    }

    public static var openRouterFreeModels: [String] {
        seedModels.map(\.id).filter { $0.contains("/") || $0.hasSuffix(":free") }
    }

    /// No-key OpenAI-compatible hops. Exact `#` URL so the client does not
    /// append `/chat/completions` twice.
    public static let noKeyEndpoints: [Endpoint] = [
        Endpoint(name: "Pollinations Classic", baseURL: classicBase, model: "openai-fast", displayName: "Pollinations Classic openai-fast")
    ]

    public static let openRouterBase = "https://openrouter.ai/api/v1"

    public static func isFreeSlug(_ id: String) -> Bool {
        let lower = id.lowercased()
        if lower.hasSuffix(":free") { return true }
        if pollinationsModels.contains(lower) || lower == "openai" { return true }
        if lower.contains("deepseek-v4-flash") { return true }
        return false
    }

    public static func mergeLive(_ live: [AIModelInfo]) -> [AIModelInfo] {
        var byID: [String: AIModelInfo] = [:]
        for m in seedModels { byID[m.id.lowercased()] = m }
        for m in live where isFreeSlug(m.id) {
            byID[m.id.lowercased()] = m
        }
        return Array(byID.values)
    }

    public static func filterOpenRouterFree(_ models: [AIModelInfo]) -> [AIModelInfo] {
        models.filter { $0.id.lowercased().hasSuffix(":free") }
    }
}
