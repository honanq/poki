import Darwin
import Foundation
import UIKit

/// Keeps a screen task awake between tool calls, including while Poki drives another app.
@MainActor
final class ScreenWakeLock {
    static let shared = ScreenWakeLock()

    private var allowed = false
    private(set) var isActive = false
    private var previousIdleTimerDisabled = false
    private var assertion: UInt32?
    private let readIdleTimer: @MainActor () -> Bool
    private let writeIdleTimer: @MainActor (Bool) -> Void
    private let acquire: @MainActor () -> UInt32?
    private let release: @MainActor (UInt32) -> Void

    init(readIdleTimer: @escaping @MainActor () -> Bool = { UIApplication.shared.isIdleTimerDisabled },
         writeIdleTimer: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 },
         acquire: @escaping @MainActor () -> UInt32? = { DisplaySleepAssertion.acquire() },
         release: @escaping @MainActor (UInt32) -> Void = { DisplaySleepAssertion.release($0) }) {
        self.readIdleTimer = readIdleTimer
        self.writeIdleTimer = writeIdleTimer
        self.acquire = acquire
        self.release = release
    }

    /// Turning Poki off rejects callbacks from an outstanding screen read.
    func setAllowed(_ on: Bool) {
        allowed = on
        if !on { setActive(false) }
    }

    func setActive(_ on: Bool) {
        guard !on || allowed, on != isActive else { return }
        isActive = on
        if on {
            previousIdleTimerDisabled = readIdleTimer()
            writeIdleTimer(true)
            assertion = acquire()
        } else {
            if let assertion { release(assertion) }
            assertion = nil
            writeIdleTimer(previousIdleTimerDisabled)
        }
    }

    isolated deinit {
        if let assertion { release(assertion) }
        if isActive { writeIdleTimer(previousIdleTimerDisabled) }
    }
}

/// Requests a process-owned display assertion for app switches, when the OS permits it.
/// Loading at runtime keeps this compatible with SDKs that do not expose IOKit on iOS.
@MainActor
private enum DisplaySleepAssertion {
    private typealias Create = @convention(c) (CFString, UInt32, CFString, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias Release = @convention(c) (UInt32) -> Int32
    private static let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    private static let create: Create? = {
        guard let library, let symbol = dlsym(library, "IOPMAssertionCreateWithName") else { return nil }
        return unsafeBitCast(symbol, to: Create.self)
    }()
    private static let releaseAssertion: Release? = {
        guard let library, let symbol = dlsym(library, "IOPMAssertionRelease") else { return nil }
        return unsafeBitCast(symbol, to: Release.self)
    }()

    static func acquire() -> UInt32? {
        guard let create, releaseAssertion != nil else {
            AppLog.shared.add("screen-awake", "power assertion unavailable; foreground idle timer only")
            return nil
        }
        var id: UInt32 = 0
        let result = create("PreventUserIdleDisplaySleep" as CFString, 255,
                            "Poki screen operation" as CFString, &id)
        guard result == 0 else {
            AppLog.shared.add("screen-awake", "power assertion refused (\(result)); foreground idle timer only")
            return nil
        }
        AppLog.shared.add("screen-awake", "display idle assertion acquired")
        return id
    }

    static func release(_ id: UInt32) {
        if let releaseAssertion {
            let result = releaseAssertion(id)
            if result != 0 { AppLog.shared.add("screen-awake", "power assertion release failed (\(result))") }
        }
    }
}
