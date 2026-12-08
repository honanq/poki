import Foundation
import PiSwiftAI
import PokiCore

enum ScreenDecisionSpeed {
    static let key = "models.fastScreenDecisions"

    static func enabled(in storage: PokiStorage) -> Bool {
        storage.defaults.object(forKey: key) as? Bool ?? true
    }

    // This marker comes from the local runner. A tool's text or an image from another tool cannot set it.
    static func isObservation(_ tool: String, _ answer: PokiCore.ToolAnswer) -> Bool {
        (tool == "look" || tool == "do") && !answer.isError && !answer.waitingForOwner &&
            !answer.automationAuthorizationDeclined && !answer.splitViewNeedsRead && answer.readApp?.isEmpty == false && answer.screen?.isEmpty == false
    }

    static func followsObservation(_ messages: [PiSwiftAI.Message]) -> Bool {
        var sawScreen = false
        for message in messages.reversed() {
            switch message {
            case .system: continue // The SDK may append tool-list changes at this boundary.
            case .toolResult(let result):
                guard !result.isError else { return false }
                if result.toolName == "report_plan" { continue }
                guard result.toolName == "look" || result.toolName == "do",
                      result.details == AnyCodable(true) else { return false }
                sawScreen = true
            case .assistant: return sawScreen
            case .user: return false
            }
        }
        return false
    }

    enum Route: String { case standard, sdkOff, customFlash }

    static func route(provider: ModelProvider, model: Model) -> Route {
        if provider == .custom, model.api == .openAICompletions {
            let id = model.id.lowercased()
            let raw = id.hasPrefix("deepseek/") ? String(id.dropFirst("deepseek/".count)) : id
            if ["deepseek-flash", "deepseek-v4.1-flash", "deepseek-v4.1-flash-1017"].contains(raw) { return .customFlash }
        }
        guard provider != .custom, model.reasoning,
              let known = getModel(provider: model.provider, modelId: model.id),
              getSupportedThinkingLevels(known).contains(.off) else { return .standard }
        switch model.api {
        case .openAICompletions where model.compat?.thinkingFormat == .deepseek && provider == .deepseek: return .sdkOff
        case .openAICompletions where model.compat?.thinkingFormat == .openrouter && provider == .openrouter:
            return model.thinkingLevelMap?[.off] == .some("none") ? .sdkOff : .standard
        case .openAIResponses, .openAICodexResponses:
            return model.thinkingLevelMap?[.off] == .some("none") ? .sdkOff : .standard
        default: return .standard
        }
    }
}
