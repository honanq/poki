#if POKI_JAILBREAK
import Foundation
import UIKit
import IcliKit
import IcliLaunch
import IcliSystem

// Uses the Apelin/icli integration pattern; icli is pinned to
// bd25a1d08ce951e10ac4ee572f432550525bd353 (1.0.0).
// Copyright (c) 2026 OwnGoal Studio
// MIT License
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

/// Jailbreak-only backend. AppModel MUST call setOwnerEnabled(true) only after
/// the owner turns Poki on, and false on Stop/Turn Off. prepare never grants it.
/// No XCTest, injection, root service, keybag access or automatic retry.
@objc(PKJailbreakInProcess)
final class PKJailbreakInProcess: PKInProcess {
    private let mutex = NSRecursiveLock()
    private let ownerGate = NSLock()
    private var ownerFlag = false
    private var ownerEnabled: Bool {
        get { ownerGate.lock(); defer { ownerGate.unlock() }; return ownerFlag }
        set { ownerGate.lock(); ownerFlag = newValue; ownerGate.unlock() }
    }
    private var ready = false
    private var epoch: UInt64 = 0
    private var observed: (bundle: String, pid: Int)?
    private var geometrySignature = ""
    private var geometryRevision: UInt64 = 0

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        mutex.lock(); defer { mutex.unlock() }; return try body()
    }
    @objc(setOwnerEnabled:)
    func setOwnerEnabled(_ enabled: Bool) {
        // Never wait for an input lane on the main-thread Stop path. AppModel
        // asynchronously calls close() to clear readiness and restore AX switches.
        ownerEnabled = enabled
    }
    private struct Refusal: Error { let code: String }
    private func message(_ error: Error) -> String {
        if let refusal = error as? Refusal { return refusal.code }
        return "jailbreak_api_or_entitlement_unavailable: \(error)"
    }
    private func now() -> Double { ProcessInfo.processInfo.systemUptime }
    private func wait(until deadline: Double) throws {
        while now() < deadline {
            guard ownerEnabled else { throw Refusal(code: "owner_enable_required") }
            Thread.sleep(forTimeInterval: min(0.02, max(0, deadline - now())))
        }
    }
    private func identity() throws -> (bundle: String, pid: Int, raw: [String: Any]) {
        let state = IcliLaunch.lockState()
        guard state["locked"] as? Bool == false, state["screen_off"] as? Bool == false else {
            throw Refusal(code: "device_locked_or_screen_off")
        }
        let app = IcliLaunch.frontmostApp()
        guard app["verified"] as? Bool == true,
              let bundle = app["bundle_id"] as? String, !bundle.isEmpty else {
            throw Refusal(code: "foreground_unverified_check_no_sandbox_entitlement")
        }
        // frontmostApp has no pid in icli 1.0.0. Resolve its verified bundle
        // against the live executable path; never guess a pid or query AX for
        // every typed character. The full tree's pid is checked separately.
        let processes = try IcliSystem.listProcesses(filter: nil)["processes"] as? [[String: Any]] ?? []
        let matches: [[String: Any]]
        if bundle == IcliSystem.SystemShell.bundleID {
            matches = processes.filter { $0["name"] as? String == IcliSystem.SystemShell.processName }
        } else {
            let apps = try IcliSystem.listApps()["apps"] as? [[String: Any]] ?? []
            guard let metadata = apps.first(where: { $0["bundle_id"] as? String == bundle }),
                  let path = metadata["bundle_path"] as? String,
                  let executable = Bundle(path: path)?.executableURL?.resolvingSymlinksInPath().path else {
                throw Refusal(code: "foreground_app_bundle_unreadable_check_storage_entitlements")
            }
            matches = processes.filter {
                guard let path = $0["executable"] as? String, !path.isEmpty else { return false }
                return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == executable
            }
        }
        guard matches.count == 1, let pid = (matches.first?["pid"] as? NSNumber)?.intValue, pid > 0 else {
            throw Refusal(code: "foreground_pid_unverified_check_proc_info_entitlement")
        }
        let after = IcliLaunch.frontmostApp()
        guard after["verified"] as? Bool == true, after["bundle_id"] as? String == bundle else {
            throw Refusal(code: "foreground_changed")
        }
        return (bundle, pid, app)
    }
    private func actionTarget(allowOwn: Bool = false, requireObservation: Bool = true) throws {
        guard ownerEnabled, ready else { throw Refusal(code: "owner_enable_required") }
        let app = try identity()
        guard allowOwn || app.bundle != Bundle.main.bundleIdentifier else { throw Refusal(code: "poki_in_foreground") }
        if requireObservation {
            guard let seen = observed, app.bundle == seen.bundle, app.pid == seen.pid else {
                throw Refusal(code: "foreground_changed_read_screen_again")
            }
        }
        guard ownerEnabled else { throw Refusal(code: "owner_enable_required") }
    }
    override func developerFrameworksAvailable() -> Bool { true }
    override class func canUseDuoSplitView() -> Bool { false }
    override func generation() -> UInt64 { locked { epoch } }
    override func authorizationWaitSeconds() -> Double { 0 }
    override func prepare() -> [String: Any] {
        locked {
            let started = now()
            do {
                guard ownerEnabled else { throw Refusal(code: "owner_enable_required") }
                let front = try identity()
                let tree = try IcliKit.uiElements(maxElements: 2000, visibleOnly: false)
                guard (tree["pid"] as? NSNumber)?.intValue == front.pid,
                      tree["error"] == nil, tree["elements"] is [[String: Any]] else {
                    throw Refusal(code: "ax_read_unavailable_check_accessibility_entitlements")
                }
                let after = try identity()
                guard ownerEnabled else { throw Refusal(code: "owner_enable_required") }
                guard after.bundle == front.bundle, after.pid == front.pid else { throw Refusal(code: "foreground_changed") }
                let reused = ready
                if !ready { epoch &+= 1 }
                ready = true; observed = (front.bundle, front.pid)
                return ["ok": true, "generation": epoch, "reused": reused, "seconds": now() - started]
            } catch {
                ready = false; observed = nil
                return ["ok": false, "code": message(error), "detail": String(describing: error), "generation": epoch, "seconds": now() - started]
            }
        }
    }
    override func close() -> [String: Any] {
        locked {
            let was = ready; ready = false; observed = nil
            IcliKit.restoreAccessibilitySwitches()
            return ["closed": was, "generation": epoch, "seconds": 0.0]
        }
    }
    override func pauseAutomation() -> [String: Any] {
        _ = close(); return ["paused": true, "how": "jailbreak-input-disabled", "selectors": [String]()]
    }
    override func screenLocked() -> Bool {
        let state = IcliLaunch.lockState()
        return state["locked"] as? Bool != false || state["screen_off"] as? Bool != false
    }
    override func frontApp() -> [String: Any] {
        locked {
            do {
                let front = try identity()
                return ["bundleId": front.bundle, "pid": front.pid, "name": front.raw["name"] as? String ?? "", "verified": true]
            } catch { observed = nil; return ["bundleId": "", "pid": 0, "name": "", "verified": false, "error": message(error)] }
        }
    }
    override var hasSelectedPane: Bool { false }
    override var hasDuoCompanion: Bool { false }
    override var hasDuoCompanionTask: Bool { false }
    override var viewport: CGRect { .null }
    override var otherWorkspacePane: CGRect { .null }
    override func duoPlacement() -> String? { nil }
    override func beginDuoCompanionTask() -> Bool { false }
    override func bindDuoCompanionTarget() -> Bool { false }
    override func endDuoCompanionTask() {}
    override func selectPane(_ side: String, code: AutoreleasingUnsafeMutablePointer<NSString?>?) -> [String: Any]? {
        if side == "auto" { code?.pointee = nil; return [:] } // clearing no selection is a real no-op
        code?.pointee = "jailbreak_panes_unsupported"; return nil
    }
    override func openWorkspaceLauncherItem(_ labels: [String], menu: Bool) -> PKOutcome? {
        PKOutcome.jailbreak(delivery: .notSent, code: "jailbreak_panes_unsupported", detail: nil, seconds: 0, generation: generation())
    }
    override func unanswered() -> [String: Any]? { nil }
    override func prepareForUnlock() -> Bool { false }
    override func separateSessionTrial(at point: CGPoint, hold: Double) -> [String: Any] {
        ["ok": false, "code": "jailbreak_xctest_trials_unsupported"]
    }
    override func quietReadTrial() -> [String: Any] {
        ["ok": false, "code": "jailbreak_xctest_trials_unsupported"]
    }
    override func unlockPhone(withPasscode passcode: String, timeout: Double, allowed: @escaping () -> Bool) -> PKUnlockResult { .unavailable }

    override func readDisplayGeometry() -> PKDisplayGeometry {
        locked {
            let info = IcliKit.screenInfo()
            let width = (info["width"] as? NSNumber)?.doubleValue ?? 0
            let height = (info["height"] as? NSNumber)?.doubleValue ?? 0
            let scale = (info["scale"] as? NSNumber)?.doubleValue ?? 0
            let degrees = (info["orientation"] as? NSNumber)?.intValue ?? -1
            let orientation: Int = [0: 1, 180: 2, 90: 3, 270: 4][degrees] ?? 0
            let signature = "\(width):\(height):\(scale):\(degrees)"
            if geometrySignature != signature { geometrySignature = signature; geometryRevision &+= 1 }
            var result = PKDisplayGeometry()
            result.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            result.peer = .null
            result.nativeSize = CGSize(width: min(width, height) * scale, height: max(width, height) * scale)
            result.orientation = orientation
            result.toFixed = .identity
            result.panePlacementKnown = false
            // Also asks InProcessWDA to compare the last observed display before input.
            result.routesDisplay = true
            result.orientationRevision = geometryRevision
            if !width.isFinite || !height.isFinite || !scale.isFinite || width <= 0 || height <= 0 || scale <= 0 ||
                !PKDuoFixedBasis(result.bounds.size, orientation, &result.toFixed) {
                result.bounds = .zero; result.nativeSize = .zero; result.orientation = 0
            }
            return result
        }
    }
    override func displayGeometry() -> PKDisplayGeometry { readDisplayGeometry() }
    override func screenshot(_ code: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Data? {
        screenshot(code, refreshViewport: true)
    }
    override func screenshot(_ code: AutoreleasingUnsafeMutablePointer<NSString?>?, refreshViewport: Bool) -> Data? {
        screenshot(code, refreshViewport: refreshViewport, observation: nil)
    }
    override func screenshot(_ code: AutoreleasingUnsafeMutablePointer<NSString?>?, refreshViewport: Bool,
                             observation: AutoreleasingUnsafeMutablePointer<NSDictionary?>?) -> Data? {
        locked {
            code?.pointee = nil; observation?.pointee = nil
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("poki-screen-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: path) }
            do {
                guard ownerEnabled, ready else { throw Refusal(code: "owner_enable_required") }
                let front = try identity()
                let before = readDisplayGeometry()
                guard !before.bounds.isEmpty else { throw Refusal(code: "display_geometry_unavailable") }
                _ = try IcliKit.takeScreenshot(path: path.path, base64: false, nativeResolution: true)
                let image = try Data(contentsOf: path)
                let after = try identity()
                let geometry = readDisplayGeometry()
                guard front.bundle == after.bundle, front.pid == after.pid,
                      geometry.orientationRevision == before.orientationRevision,
                      let decoded = UIImage(data: image)?.cgImage,
                      abs(Double(decoded.width) / Double(decoded.height) - before.bounds.width / before.bounds.height) < 0.03 else {
                    throw Refusal(code: "screen_changed_or_capture_geometry_mismatch")
                }
                // Only sourceXML binds the action target: a concurrent screenshot
                // must not silently retarget actions based on an older tree.
                return image
            } catch { code?.pointee = message(error) as NSString; return nil }
        }
    }
    /// icli's AX output is FLAT. Do not invent ancestry, text-field traits,
    /// keyboard focus, placeholder values or an element ID that AX did not supply.
    override func sourceXML(_ focused: AutoreleasingUnsafeMutablePointer<NSDictionary?>?,
                            code: AutoreleasingUnsafeMutablePointer<NSString?>?) -> String? {
        sourceXML(focused, maxDepth: 0, maxChildren: 0, code: code)
    }
    override func sourceXML(_ focused: AutoreleasingUnsafeMutablePointer<NSDictionary?>?, maxDepth: Int,
                            maxChildren: Int, code: AutoreleasingUnsafeMutablePointer<NSString?>?) -> String? {
        locked {
            focused?.pointee = nil; code?.pointee = nil
            do {
                guard ownerEnabled, ready else { throw Refusal(code: "owner_enable_required") }
                let front = try identity()
                let geometry = readDisplayGeometry()
                guard !geometry.bounds.isEmpty else { throw Refusal(code: "display_geometry_unavailable") }
                let cap = maxChildren > 0 ? min(maxChildren, 2000) : 2000
                let result = try IcliKit.uiElements(maxElements: cap, visibleOnly: false)
                guard result["error"] == nil, (result["pid"] as? NSNumber)?.intValue == front.pid,
                      let rows = result["elements"] as? [[String: Any]] else { throw Refusal(code: "ax_tree_unavailable") }
                let after = try identity()
                guard after.bundle == front.bundle, after.pid == front.pid,
                      geometry.orientationRevision == readDisplayGeometry().orientationRevision else {
                    throw Refusal(code: "foreground_or_geometry_changed")
                }
                observed = (front.bundle, front.pid)
                // Bounds come from the actual display; this container is synthetic.
                let root = "type=\"XCUIElementTypeApplication\" name=\"\(Self.escape(front.bundle))\" label=\"\(Self.escape(front.bundle))\" enabled=\"true\" visible=\"true\" x=\"0\" y=\"0\" width=\"\(geometry.bounds.width)\" height=\"\(geometry.bounds.height)\""
                let children = maxDepth > 0 && maxDepth < 2 ? "" : rows.enumerated().map { index, row in Self.node(row, index: index) }.joined()
                let truncated = result["truncated"] as? Bool == true || (maxDepth > 0 && maxDepth < 2 && !rows.isEmpty)
                return "<?xml version=\"1.0\" encoding=\"UTF-8\"?><AppiumAUT><XCUIElementTypeApplication \(root) pokiFlatAX=\"true\" pokiTruncated=\"\(truncated)\">\(children)</XCUIElementTypeApplication></AppiumAUT>"
            } catch { code?.pointee = message(error) as NSString; return nil }
        }
    }
    static func escape(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter { s in
            s.value == 9 || s.value == 10 || s.value == 13 || (32...0xD7FF).contains(s.value) ||
                (0xE000...0xFFFD).contains(s.value) || (0x10000...0x10FFFF).contains(s.value)
        }
        return String(String.UnicodeScalarView(scalars)).replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: "\n", with: "&#10;").replacingOccurrences(of: "\r", with: "&#13;")
            .replacingOccurrences(of: "\t", with: "&#9;")
    }
    static func node(_ row: [String: Any], index: Int) -> String {
        let traits = (row["traits"] as? NSNumber)?.uint64Value ?? 0
        let type: String
        if traits & UIAccessibilityTraits.button.rawValue != 0 { type = "XCUIElementTypeButton" }
        else if traits & UIAccessibilityTraits.link.rawValue != 0 { type = "XCUIElementTypeLink" }
        else if traits & UIAccessibilityTraits.staticText.rawValue != 0 { type = "XCUIElementTypeStaticText" }
        else if traits & UIAccessibilityTraits.image.rawValue != 0 { type = "XCUIElementTypeImage" }
        else { type = "XCUIElementTypeOther" }
        var attributes: [String: String] = ["type": type, "index": String(index), "pokiTraits": String(traits)]
        let identifier = row["identifier"] as? String ?? ""
        let label = row["label"] as? String ?? ""
        attributes["name"] = identifier.isEmpty ? label : identifier
        attributes["label"] = label
        attributes["identifier"] = identifier
        if let value = row["value"] as? String { attributes["value"] = value }
        else if let value = row["value"] as? NSNumber { attributes["value"] = value.stringValue }
        for name in ["enabled", "visible"] { if let value = row[name] as? Bool { attributes[name] = value ? "true" : "false" } }
        if let frame = row["frame"] as? [String: Any] {
            for name in ["x", "y", "width", "height"] { if let value = frame[name] as? NSNumber, value.doubleValue.isFinite { attributes[name] = value.stringValue } }
        }
        // A missing focused attribute is UNKNOWN, never "false" or guessed true.
        let body = attributes.keys.sorted().map { "\($0)=\"\(escape(attributes[$0]!))\"" }.joined(separator: " ")
        return "<\(type) \(body)/>"
    }

    private func outcome(_ delivery: PKDelivery, _ code: String? = nil, since: Double) -> PKOutcome {
        PKOutcome.jailbreak(delivery: delivery, code: code, detail: code, seconds: now() - since, generation: epoch)
    }
    override func touch(_ fingers: [[PKTouchPoint]], timeout: Double) -> PKOutcome {
        touch(fingers, timeout: timeout, geometry: displayGeometry())
    }
    override func touch(_ fingers: [[PKTouchPoint]], timeout: Double, geometry: PKDisplayGeometry) -> PKOutcome {
        locked {
            let started = now()
            var dispatched = false
            var lastPoint: CGPoint?
            do {
                try actionTarget()
                guard timeout.isFinite, timeout > 0, fingers.count == 1,
                      let path = fingers.first, (2...1000).contains(path.count),
                      let end = path.last, end.offset.isFinite, end.offset >= 0, end.offset < timeout else {
                    throw Refusal(code: "unsupported_multi_touch_or_invalid_path")
                }
                let current = readDisplayGeometry()
                guard !current.bounds.isEmpty, current.orientationRevision == geometry.orientationRevision,
                      current.bounds == geometry.bounds else { throw Refusal(code: "display_changed_read_again") }
                var previous = 0.0
                for point in path {
                    guard point.offset.isFinite, point.offset >= previous, point.offset <= 30,
                          point.point.x.isFinite, point.point.y.isFinite,
                          point.point.x >= 0, point.point.y >= 0,
                          point.point.x < current.bounds.width, point.point.y < current.bounds.height else {
                        throw Refusal(code: "invalid_touch_coordinates_or_timing")
                    }
                    previous = point.offset
                }
                let origin = now()
                for (index, point) in path.enumerated() {
                    try wait(until: origin + point.offset)
                    try actionTarget()
                    guard now() - started < timeout, readDisplayGeometry().orientationRevision == geometry.orientationRevision else {
                        throw Refusal(code: "touch_deadline_or_orientation_changed")
                    }
                    let phase: IcliKit.TouchPhase = index == 0 ? .down : (index == path.count - 1 ? .up : .move)
                    let fixed = point.point.applying(current.toFixed)
                    lastPoint = CGPoint(x: fixed.x / min(current.bounds.width, current.bounds.height),
                                        y: fixed.y / max(current.bounds.width, current.bounds.height))
                    dispatched = true
                    _ = try IcliKit.touchSequence([IcliKit.TouchEvent(phase: phase, x: point.point.x, y: point.point.y)])
                }
                return outcome(.sent, since: started)
            } catch {
                if dispatched, let point = lastPoint {
                    // Release only: NEVER retry a down, move, tap or text after uncertain delivery.
                    _ = try? IcliKit.touch(.up, x: point.x, y: point.y, normalized: true)
                }
                return outcome(dispatched ? .unknown : .notSent, message(error), since: started)
            }
        }
    }
    override func type(_ text: String, timeout: Double) -> PKOutcome {
        type(text, typingSpeed: 120, timeout: timeout)
    }
    override func type(_ text: String, typingSpeed speed: UInt, timeout: Double) -> PKOutcome {
        locked {
            let started = now(); var dispatched = false
            do {
                try actionTarget()
                guard timeout.isFinite, timeout > 0, (1...240).contains(speed),
                      !text.isEmpty, text.utf8.count <= 65536 else { throw Refusal(code: "invalid_text_or_deadline") }
                // WDA uses these private-use characters for return and backspace.
                let acceptedSpecial: Set<UInt32> = [0xE003, 0xE006, 0xE007]
                guard !text.unicodeScalars.contains(where: { (0xE000...0xF8FF).contains($0.value) && !acceptedSpecial.contains($0.value) }) else {
                    throw Refusal(code: "unsupported_webdriver_special_key")
                }
                guard Double(text.count) / Double(speed) < timeout else { throw Refusal(code: "text_deadline_too_short") }
                for character in text {
                    try actionTarget()
                    guard now() - started < timeout else { throw Refusal(code: "text_deadline") }
                    dispatched = true
                    switch String(character) {
                    case "\u{E003}", "\u{8}", "\u{7F}": _ = try IcliKit.pressKey("delete")
                    case "\u{E006}", "\u{E007}", "\n", "\r", "\r\n": _ = try IcliKit.pressKey("return")
                    case "\t": _ = try IcliKit.pressKey("tab")
                    default: _ = try IcliKit.typeText(String(character), delayMS: 0)
                    }
                    try wait(until: now() + 1 / Double(speed))
                }
                return outcome(.sent, since: started)
            } catch { return outcome(dispatched ? .unknown : .notSent, message(error), since: started) }
        }
    }
    override func press(_ name: String) -> String? {
        locked {
            do {
                try actionTarget(allowOwn: name == "home", requireObservation: name != "home")
                let names = ["home": "home", "lock": "lock", "volumeUp": "volume-up", "volumeDown": "volume-down"]
                guard let button = names[name] else { throw Refusal(code: "unsupported_button") }
                do { _ = try IcliKit.pressButton(button) }
                // InProcessWDA.done only treats its exact sentinel as unknown delivery.
                catch { return "no_reply" }
                observed = nil
                return nil
            } catch { return message(error) }
        }
    }
    override func app(_ bundle: String, action: String) -> String? {
        locked {
            do {
                try actionTarget(allowOwn: action != "terminate", requireObservation: action == "terminate")
                guard !bundle.isEmpty, bundle != Bundle.main.bundleIdentifier,
                      !bundle.contains("\0"), ["launch", "activate", "terminate"].contains(action) else {
                    throw Refusal(code: "invalid_app_action")
                }
                // launchApp activates an existing process as well as starting a stopped app.
                do {
                    if action == "terminate" { _ = try IcliKit.killApp(bundle, force: true) }
                    else { _ = try IcliLaunch.launchApp(bundle) }
                } catch { observed = nil; return "no_reply" } // dispatch may have happened; never replay
                observed = nil
                return nil
            } catch { return message(error) }
        }
    }
    override func readProbe() -> [String: Any] {
        var code: NSString?
        let started = now()
        let front = frontApp()
        let frontTime = now() - started
        let treeStarted = now()
        let xml = sourceXML(nil, code: &code)
        let treeTime = now() - treeStarted
        let treeError = code.map { $0 as String } ?? ""
        let captureStarted = now()
        let image = screenshot(&code)
        return ["front_ok": front["verified"] as? Bool == true, "front_seconds": frontTime,
                "tree_ok": xml != nil, "tree_seconds": treeTime, "tree_error": treeError,
                "screenshot_ok": image != nil, "screenshot_seconds": now() - captureStarted,
                "screenshot_error": code.map { $0 as String } ?? ""]
    }
}
#endif
