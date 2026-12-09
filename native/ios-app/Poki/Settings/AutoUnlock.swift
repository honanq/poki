import Foundation
import Observation
import os
import PokiCore

@MainActor @Observable
final class AutoUnlock {
    enum SettingsError: Error { case invalidPasscode }
    enum Session { case current, temporary, beforeTask }

    private static let account = "device-unlock.passcode.v1"
    private static let enabledKey = "deviceUnlock.enabled"
    private static let retryKey = "deviceUnlock.needsPasscode"
    private static let deletionFailedKey = "deviceUnlock.deletionFailed"

    private(set) var enabled = UserDefaults.standard.bool(forKey: AutoUnlock.enabledKey)
    private(set) var needsPasscode = UserDefaults.standard.bool(forKey: AutoUnlock.retryKey)
    private(set) var deletionFailed = UserDefaults.standard.bool(forKey: AutoUnlock.deletionFailedKey) {
        didSet { UserDefaults.standard.set(deletionFailed, forKey: Self.deletionFailedKey) }
    }
    @ObservationIgnored private var attempt: OSAllocatedUnfairLock<Bool>?
    @ObservationIgnored private var configurationVersion: UInt64 = 0
    var isAttempting: Bool { attempt != nil }

    func cancelAttempt() { attempt?.withLock { $0 = false } }

    /// Any passcode iOS allows (the owner, Nov 21 2026): 4 or 6 digits, a custom numeric code of any
    /// length, or an alphanumeric one. Only line breaks and other control characters are refused, since
    /// Return submits the lock screen's field.
    static func accepts(_ passcode: String) -> Bool {
        (4...128).contains(passcode.count) && !passcode.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    func save(_ passcode: String) throws {
        guard Self.accepts(passcode) else { throw SettingsError.invalidPasscode }
        try Keychain.write(Data(passcode.utf8), account: Self.account)
        cancelAttempt()
        configurationVersion &+= 1
        resetAttempt()
        deletionFailed = false
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        enabled = true
    }

    func disable() throws {
        cancelAttempt()
        do {
            try Keychain.remove(Self.account)
        } catch {
            deletionFailed = true
            throw error
        }
        configurationVersion &+= 1
        enabled = false
        UserDefaults.standard.removeObject(forKey: Self.enabledKey)
        deletionFailed = false
        resetAttempt()
    }

    private func resetAttempt() {
        needsPasscode = false
        UserDefaults.standard.removeObject(forKey: Self.retryKey)
    }

    func unlock(using automation: InProcessAutomation, session: Session, timeout: TimeInterval) async -> AutoUnlockOutcome {
        guard enabled else { return skip("the setting is off") }
        guard !needsPasscode else { return fail("the owner needs to update the saved passcode") }
        guard !isAttempting, !PhoneOperationCancellation.stopped, timeout > 0 else {
            return fail("another attempt is in progress or the request ended")
        }
        guard let data = try? Keychain.read(Self.account),
              let passcode = String(data: data, encoding: .utf8), Self.accepts(passcode) else {
            return fail("the saved passcode is unavailable")
        }
        AppLog.shared.add("auto-unlock", "attempt started")
        let allowed = OSAllocatedUnfairLock(initialState: true)
        let stopped = PhoneOperationCancellation.stopCheck()
        let maySubmit: @Sendable () -> Bool = { !stopped() && allowed.withLock { $0 } }
        let version = configurationVersion
        attempt = allowed
        // Losing the app in the middle of entry must not cause another automatic attempt on launch.
        UserDefaults.standard.set(true, forKey: Self.retryKey)
        let result: PKUnlockResult = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let start = ProcessInfo.processInfo.systemUptime
                    let result: PKUnlockResult = {
                        guard maySubmit() else { return .unavailable }
                        var openedSession = false
                        var outcome: PKUnlockResult = .unavailable
                        defer {
                            if session == .temporary || (session == .beforeTask && openedSession && (outcome != .unlocked || !maySubmit())) {
                                _ = automation.close()
                            }
                        }
                        if session != .current {
                            let ready = InProcessWDA.openThroughGate { ["ok": automation.prepareForUnlock()] }
                            guard ready["ok"] as? Bool == true else { return .unavailable }
                            openedSession = true
                        }
                        let remaining = timeout - (ProcessInfo.processInfo.systemUptime - start)
                        guard remaining > 0 else { return .unavailable }
                        outcome = automation.submitUnlockPasscode(passcode, timeout: remaining, allowed: maySubmit)
                        return outcome
                    }()
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            allowed.withLock { $0 = false }
        }
        attempt = nil
        let resultMessage: String
        switch result {
        case .unlocked: resultMessage = "iOS confirmed the phone is unlocked"
        case .submissionUnconfirmed: resultMessage = "all lock-screen keypad touches were delivered, but iOS did not confirm unlock"
        case .submissionIncomplete: resultMessage = "lock-screen keypad entry stopped before all touches were confirmed"
        case .keypadUnavailable: resultMessage = "could not confirm an untouched SpringBoard passcode keypad"
        case .touchRejected: resultMessage = "iOS automation did not confirm delivery of the lock-screen gesture or touch"
        default: resultMessage = "the lock-screen session or display was unavailable"
        }
        AppLog.shared.add("auto-unlock", resultMessage)
        if configurationVersion == version {
            needsPasscode = result == .submissionUnconfirmed || result == .submissionIncomplete
            UserDefaults.standard.set(needsPasscode, forKey: Self.retryKey)
        }
        return result == .unlocked && !PhoneOperationCancellation.stopped ? .unlocked : .failed
    }

    private func skip(_ reason: String) -> AutoUnlockOutcome {
        AppLog.shared.add("auto-unlock", "attempt skipped: \(reason)")
        return .skipped
    }

    private func fail(_ reason: String) -> AutoUnlockOutcome {
        AppLog.shared.add("auto-unlock", "attempt not started: \(reason)")
        return .failed
    }
}
