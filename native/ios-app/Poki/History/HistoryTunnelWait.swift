import Foundation

/// Polls the launcher's answer without keeping a cancelled caller on the main actor until timeout.
@MainActor
enum HistoryTunnelWait {
    static func answer<Value>(within seconds: TimeInterval, lookup: () -> Value?) async -> Value? {
        let asked = Date()
        while Date().timeIntervalSince(asked) < seconds {
            guard !Task.isCancelled else { return nil }
            if let value = lookup() { return value }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return nil
            }
        }
        guard !Task.isCancelled else { return nil }
        return lookup()
    }
}
