import Darwin
import Foundation
import UIKit

/// Keeps the display awake while a screen operation is under way (including across app switches
/// and model-thinking gaps), and releases it as soon as the task ends, stops, or the Live Activity
/// capsule disappears.
@MainActor
final class ScreenWakeLock {
    static let shared = ScreenWakeLock()

    // Keep the non-input assertions during approval, but never tap outside a person's expanded card.
    var allowsTouchPulse: @MainActor () -> Bool = { false }

    private var allowed = false
    private var coreActive = false
    private var activityActive = false
    private(set) var isActive = false
    private var previousIdleTimerDisabled = false
    private var assertion: UInt32?
    private var keepAwakeTask: Task<Void, Never>?
    private let readIdleTimer: @MainActor () -> Bool
    private let writeIdleTimer: @MainActor (Bool) -> Void
    private let acquire: @MainActor () -> UInt32?
    private let release: @MainActor (UInt32) -> Void
    private let pulse: @Sendable () async -> Void
    private let pulseInterval: Duration

    init(readIdleTimer: @escaping @MainActor () -> Bool = { UIApplication.shared.isIdleTimerDisabled },
         writeIdleTimer: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 },
         acquire: @escaping @MainActor () -> UInt32? = { DisplaySleepAssertion.acquire() },
         release: @escaping @MainActor (UInt32) -> Void = { DisplaySleepAssertion.release($0) },
         pulse: @escaping @Sendable () async -> Void = { await RunnerKeepAwake.pulse() },
         pulseInterval: Duration = .seconds(20)) {
        self.readIdleTimer = readIdleTimer
        self.writeIdleTimer = writeIdleTimer
        self.acquire = acquire
        self.release = release
        self.pulse = pulse
        self.pulseInterval = pulseInterval
    }

    /// Turning Poki off rejects callbacks from an outstanding screen read.
    func setAllowed(_ on: Bool) {
        allowed = on
        if !on {
            coreActive = false
            activityActive = false
        }
        reconcile()
    }

    /// Driven by PokiCore's screen operation lifecycle (`look` / `do` / `finishTask`).
    func setActive(_ on: Bool) {
        if on, !allowed { return }
        coreActive = on
        reconcile()
    }

    /// Driven by the Live Activity / Dynamic Island active-operation phase.
    func setActivityActive(_ on: Bool) {
        activityActive = on
        reconcile()
    }

    /// Immediately clears both sources (e.g. user tapped Stop, runner paused or failed).
    func clear() {
        coreActive = false
        activityActive = false
        reconcile()
    }

    private func reconcile() {
        let wanted = (allowed && coreActive) || activityActive
        guard wanted != isActive else { return }
        isActive = wanted
        if wanted {
            previousIdleTimerDisabled = readIdleTimer()
            writeIdleTimer(true)
            assertion = acquire()
            startPulseLoop()
        } else {
            keepAwakeTask?.cancel()
            keepAwakeTask = nil
            if let assertion { release(assertion) }
            assertion = nil
            writeIdleTimer(previousIdleTimerDisabled)
        }
    }

    private func startPulseLoop() {
        keepAwakeTask?.cancel()
        let pulse = self.pulse
        let interval = self.pulseInterval
        keepAwakeTask = Task {
            await pulse()
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await pulse()
            }
        }
    }

    isolated deinit {
        keepAwakeTask?.cancel()
        if let assertion { release(assertion) }
        if isActive { writeIdleTimer(previousIdleTimerDisabled) }
    }
}

/// Resets iOS's system idle timer while Poki is in the background operating another app.
///
/// `UIApplication.isIdleTimerDisabled` only applies while Poki itself is the frontmost app, and
/// `IOPMAssertionCreateWithName` is often refused for non-entitled user apps. When the jailbreak
/// automation daemon (`pokiautod` on 127.0.0.1:8100) is active, sending a harmless 1ms pointer
/// hold at a neutral top-left corner or calling the daemon's keep-awake route resets BackBoard's
/// auto-dim timer without affecting the target app's UI.
private enum RunnerKeepAwake {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    static func pulse() async {
        guard PokiJailbreak.active else { return }
        // 1. Prefer an explicit keep-awake route if the installed daemon supports it.
        if await post("/poki/keep-awake", body: Data("{}".utf8)) { return }
        // 2. Fallback compatible with existing installed pokiautod (528384b) without requiring a
        //    deb reinstall: dispatch a tiny off-button touch-sequence at (1, 1) (top-left corner,
        //    away from interactive buttons and the status-bar scroll-to-top strip) via POST /actions
        //    -> icli screen touch-sequence, but skip when the screen is already locked.
        guard await !isScreenLocked() else { return }
        let payload: [String: Any] = [
            "actions": [[
                "type": "pointer",
                "id": "keep-awake",
                "actions": [
                    ["type": "pointerMove", "x": 1, "y": 1, "duration": 0],
                    ["type": "pointerDown"],
                    ["type": "pause", "duration": 5],
                    ["type": "pointerUp"]
                ]
            ]]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        guard !Task.isCancelled, await MainActor.run(body: { ScreenWakeLock.shared.allowsTouchPulse() }) else { return }
        _ = await post("/actions", body: data)
    }

    private static func isScreenLocked() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(PokiJailbreak.port)/wda/locked") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.httpMethod = "GET"
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let locked = json["value"] as? Bool else { return false }
        return locked
    }

    private static func post(_ path: String, body: Data) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(PokiJailbreak.port)\(path)") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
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
            AppLog.shared.add("screen-awake", "power assertion unavailable; using idle timer and keep-awake pulse")
            return nil
        }
        var id: UInt32 = 0
        let result = create("PreventUserIdleDisplaySleep" as CFString, 255,
                            "Poki screen operation" as CFString, &id)
        guard result == 0 else {
            AppLog.shared.add("screen-awake", "power assertion refused (\(result)); using idle timer and keep-awake pulse")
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
