// AutoUnlockOutcome enumeration for iOS 17.1.1 compatibility
import Foundation

/// Result of automatic unlock attempt
public enum AutoUnlockOutcome: Sendable, Equatable {
    /// Automatic Unlock is off or does not apply to this call
    case skipped
    /// iOS confirmed the iPhone is unlocked
    case unlocked
    /// Automatic Unlock was enabled but unlock could not be confirmed
    case failed
}

extension AutoUnlock {
    /// Session type for unlock attempt
    enum Session {
        case current
        case temporary
        case beforeTask
    }
    
    /// Unlock with outcome enumeration (iOS 17.1.1 compatible wrapper)
    func unlock(using automation: InProcessAutomation, session: Session, timeout: TimeInterval) async -> AutoUnlockOutcome {
        let opensSession = session != .current
        let success = await unlock(using: automation, opensSession: opensSession, timeout: timeout)
        return success ? .unlocked : (enabled ? .failed : .skipped)
    }
}
