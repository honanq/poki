// MacForwardSessionSnapshot stub for iOS 17.1.1 compatibility
import Foundation

enum MacForwardSessionSnapshot: Equatable, Sendable {
    case unpaired
    case ready(endpoint: String, tools: [String])
    case unavailable(endpoint: String, error: String)

    static let fallbackToolName = "mac_action"

    var isConfigured: Bool {
        switch self {
        case .unpaired: false
        case .ready, .unavailable: true
        }
    }

    var registeredToolNames: [String] {
        switch self {
        case .ready(_, let tools): tools
        case .unpaired, .unavailable: []
        }
    }
}
