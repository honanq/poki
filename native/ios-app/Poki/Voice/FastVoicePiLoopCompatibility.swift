import Foundation
import PiSwiftAgent
import PiSwiftAI

extension PiLoop {
    enum GoogleMediaResolution: String, Equatable, Sendable {
        case low = "MEDIA_RESOLUTION_LOW"
        case medium = "MEDIA_RESOLUTION_MEDIUM"
        case high = "MEDIA_RESOLUTION_HIGH"
    }

    struct RequestOptions: Equatable, Sendable {
        var thinkingLevel: PiSwiftAgent.ThinkingLevel = .low
        var maxToolResultImages: Int? = nil
        var googleMediaResolution: GoogleMediaResolution? = nil
        var includeThoughts = true
    }

    nonisolated static func routerFlashOptions(_ original: SimpleStreamOptions, provider: ModelProvider, id: String) -> SimpleStreamOptions {
        guard provider == .openrouter, id == "deepseek/deepseek-v4.1-flash" else { return original }
        var options = original
        options.reasoning = nil
        let previous = options.onPayload
        options.onPayload = { payload in
            let input = try await previous?(payload) ?? payload
            guard var body = try JSONSerialization.jsonObject(with: Data(input.json.utf8)) as? [String: Any] else { return input }
            body.removeValue(forKey: "reasoning_effort")
            body["reasoning"] = ["effort": "none", "exclude": true] as [String: Any]
            var routing = body["provider"] as? [String: Any] ?? [:]
            routing["sort"] = "latency"
            body["provider"] = routing
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            return PayloadSnapshot(json: String(decoding: data, as: UTF8.self))
        }
        return options
    }

    nonisolated static func openAITerraOffOptions(_ original: SimpleStreamOptions, provider: ModelProvider, model: Model, thinkingLevel: PiSwiftAgent.ThinkingLevel) -> SimpleStreamOptions {
        let lower = model.id.lowercased()
        let slug = lower.split(separator: "/").last.map(String.init) ?? lower
        guard thinkingLevel == .off,
              ["gpt-6.1-terra", "gpt-6-luna", "gpt-5-nano", "gpt-4o-mini"].contains(where: slug.hasPrefix),
              model.api == .openAIResponses || model.api == .openAICodexResponses else { return original }
        let eligible: Bool
        switch provider {
        case .openai, .chatgpt: eligible = true
        case .custom: eligible = URL(string: model.baseUrl)?.host?.lowercased() == "api.openai.com"
        case .anthropic, .deepseek, .gemini, .openrouter: eligible = false
        }
        guard eligible else { return original }
        var options = original
        options.reasoning = nil
        let previous = options.onPayload
        options.onPayload = { payload in
            let input = try await previous?(payload) ?? payload
            guard var body = try JSONSerialization.jsonObject(with: Data(input.json.utf8)) as? [String: Any] else { return input }
            body["reasoning"] = ["effort": "none"] as [String: Any]
            if var include = body["include"] as? [String] {
                include.removeAll { $0 == "reasoning.encrypted_content" }
                body["include"] = include.isEmpty ? nil : include
            }
            if var items = body["input"] as? [[String: Any]] {
                items.removeAll { item in
                    guard item["type"] as? String == "configuration_update",
                          let config = item["configuration"] as? [String: Any],
                          let reasoning = config["reasoning"] as? [String: Any] else { return false }
                    return reasoning["effort"] as? String == "none"
                }
                body["input"] = items
            }
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            return PayloadSnapshot(json: String(decoding: data, as: UTF8.self))
        }
        return options
    }

    nonisolated static func openRouterSessionHeaders(provider: ModelProvider, sessionID: String?, headers: ProviderHeaders?) -> ProviderHeaders? {
        guard provider == .openrouter, let sessionID, !sessionID.isEmpty else { return headers }
        var merged = headers ?? [:]
        merged["x-session-id"] = sessionID
        return merged
    }

    nonisolated static func applyGoogleRequestOptions(_ payload: PayloadSnapshot, options: RequestOptions) -> PayloadSnapshot {
        guard options.googleMediaResolution != nil || !options.includeThoughts,
              let data = payload.json.data(using: .utf8),
              var body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return payload }
        var config = body["generationConfig"] as? [String: Any] ?? [:]
        if let resolution = options.googleMediaResolution { config["mediaResolution"] = resolution.rawValue }
        if !options.includeThoughts, var thinking = config["thinkingConfig"] as? [String: Any] {
            thinking["includeThoughts"] = false
            config["thinkingConfig"] = thinking
        }
        body["generationConfig"] = config
        guard let encoded = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return payload }
        return PayloadSnapshot(json: String(decoding: encoded, as: UTF8.self))
    }
}
