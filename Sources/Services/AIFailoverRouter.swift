import Foundation

/// Client-side fallover matching FreeLLMAPI's router: 429 / 5xx / timeout
/// hops to the next chat model, then the next saved provider, without
/// dropping the user turn. Partial text is handed to the next hop.
public enum AIFailoverRouter {
    public struct Hop: Equatable {
        public let profileID: UUID
        public let profileName: String
        public let format: AIAPIFormat
        public let baseURL: String
        public let apiKey: String
        public let model: String
        public let temperature: Double?
        public let maxOutputTokens: Int
        public let customConfig: AICustomPostConfig?
    }

    /// A provider refused the request on content grounds: never route the same request around that refusal.
    public static func isPolicyRefusal(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("usage guidelines") || text.contains("usage policy") || text.contains("content policy")
            || text.contains("request blocked") || text.contains("safety reasons")
    }

    public static func isRetryable(_ error: Error, producedText: Bool) -> Bool {
        if error is CancellationError { return false }
        if isPolicyRefusal(error) { return false }
        // Errors of the CLI agents (Cursor / Copilot / Claude Code): another model only helps when this one is not
        // on the plan; login, project or install errors are the same for every model (and each run takes minutes).
        if let ns = error as NSError?, ["Cursor", "Copilot", "ClaudeCode"].contains(ns.domain) {
            let text = ns.localizedDescription.lowercased()
            return !producedText && text.contains("model")
                && (text.contains("unavailable") || text.contains("not available") || text.contains("switch to")
                    || text.contains("not supported") || text.contains("upgrade"))
        }
        if let url = error as? URLError {
            switch url.code {
            case .cancelled: return false
            case .timedOut, .cannotConnectToHost, .cannotFindHost,
                 .networkConnectionLost, .notConnectedToInternet,
                 .dnsLookupFailed, .httpTooManyRedirects:
                return true
            default:
                break
            }
        }
        guard let code = (error as? AIProviderError)?.statusCode else {
            return !producedText
        }
        switch code {
        case 401, 403, 404, 408, 409, 413, 429, 500, 502, 503, 504, 529:
            return true
        default:
            return code >= 500
        }
    }

    public static func queue(
        primary: AIProviderProfile,
        primaryKey: String,
        profiles: [AIProviderProfile],
        keyFor: (AIProviderProfile) -> String
    ) -> [Hop] {
        var hops: [Hop] = []
        var seen = Set<String>()

        func push(_ profile: AIProviderProfile, key: String, model: String) {
            let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !m.isEmpty || profile.format == .customPost else { return }
            let token = "\(profile.id.uuidString)|\(m.lowercased())"
            guard seen.insert(token).inserted else { return }
            hops.append(Hop(
                profileID: profile.id,
                profileName: profile.name,
                format: profile.format,
                baseURL: profile.baseURL,
                apiKey: key,
                model: m,
                temperature: profile.useCustomTemperature ? profile.temperature : nil,
                maxOutputTokens: profile.maxOutputTokens,
                customConfig: profile.customPostConfig
            ))
        }

        func models(for profile: AIProviderProfile) -> [String] {
            var ids: [String] = []
            let resolved = profile.resolvedModelID
            if profile.presetID == "freellmapi" {
                ids.append("auto")
            }
            if profile.presetID == "agent-free" {
                ids.append(contentsOf: AIFreeModelCatalog.pollinationsModels)
                return ids
            }
            if !resolved.isEmpty { ids.append(resolved) }
            // CLI agents: one run takes minutes, so do not walk the whole catalogue: the chosen model, then the
            // plan's own default ("auto" for Cursor, the account default for Copilot).
            if profile.format == .cursorCLI { return resolved == "auto" ? ids : ids + ["auto"] }
            if profile.format == .copilotCLI { return resolved == "default" ? ids : ids + ["default"] }
            if profile.format.isAgentHosted { return ids }
            let ranked = AIModelRanker.rankedCandidates(
                from: profile.cachedModels,
                presetID: profile.presetID,
                filter: profile.modelFilter,
                format: profile.format
            )
            ids.append(contentsOf: ranked.map(\.id))
            return ids
        }

        let useNoKeyFirst = primary.presetID == "agent-free"
            || (primary.requiresAPIKey && primaryKey.isEmpty)
        func appendPollinations() {
            for ep in AIFreeModelCatalog.noKeyEndpoints {
                let token = "nokey|\(ep.baseURL)|\(ep.model.lowercased())"
                guard seen.insert(token).inserted else { continue }
                hops.append(Hop(
                    profileID: primary.id,
                    profileName: ep.name,
                    format: .openAICompatible,
                    baseURL: ep.baseURL,
                    apiKey: "",
                    model: ep.model,
                    temperature: nil,
                    maxOutputTokens: primary.maxOutputTokens,
                    customConfig: nil
                ))
            }
        }
        if useNoKeyFirst { appendPollinations() }

        let openRouterKey = profiles.first(where: { $0.presetID == "openrouter" }).map { keyFor($0) } ?? ""
        let attachOpenRouter = primary.presetID == "agent-free" || primary.format == .copilotCLI
        if attachOpenRouter, !openRouterKey.isEmpty {
            for m in AIFreeModelCatalog.openRouterFreeModels {
                let token = "openrouter|\(m.lowercased())"
                guard seen.insert(token).inserted else { continue }
                hops.append(Hop(
                    profileID: primary.id,
                    profileName: "OpenRouter",
                    format: .openAICompatible,
                    baseURL: AIFreeModelCatalog.openRouterBase,
                    apiKey: openRouterKey,
                    model: m,
                    temperature: nil,
                    maxOutputTokens: primary.maxOutputTokens,
                    customConfig: nil
                ))
            }
        }

        if !(primary.requiresAPIKey && primaryKey.isEmpty) {
            for m in models(for: primary) {
                push(primary, key: primaryKey, model: m)
            }
        }
        if primary.format == .copilotCLI || primary.format == .cursorCLI {
            appendPollinations()
        }

        for profile in profiles where profile.id != primary.id {
            if profile.format.isAgentHosted { continue }
            let key = keyFor(profile)
            if profile.requiresAPIKey && key.isEmpty { continue }
            for m in models(for: profile).prefix(4) {
                push(profile, key: key, model: m)
            }
        }
                return Array(hops.prefix(16))
    }

    public static func switchNote(from previous: String, to hop: Hop, error: Error? = nil) -> String {
        let reason = error.map { String($0.localizedDescription.prefix(500)) } ?? "provider unavailable"
        return "_(Failover: \(previous) → \(hop.profileName) · \(hop.model) — \(reason))_\n\n"
    }

    public static func continueHistory(_ history: [AIChatTurn], draft: String) -> [AIChatTurn] {
        let clip = String(draft.suffix(1600))
        guard !clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let latest = history.lastIndex(where: { $0.role == .user }) else { return history }
        var continued = history
        // Keep the actual latest request byte-for-byte intact. The draft is
        // expendable history, so a small endpoint can drop it before the request.
        let note = "Previous provider's incomplete draft (continue only if relevant):\n" + clip
        if latest > 0, continued[latest - 1].role == .assistant {
            continued[latest - 1] = AIChatTurn(role: .assistant, text: note)
        } else {
            continued.insert(AIChatTurn(role: .assistant, text: note), at: latest)
        }
        return continued
    }
}
