import XCTest
@testable import PokiCore

final class ScreenActivityTests: XCTestCase {
    func testScreenTaskStaysAwakeBetweenCallsUntilExplicitFinish() async {
        let active = LockedBox(false)
        let (core, _, _) = makeCore { config in config.screenActivity = { active.value = $0 } }
        let first = await core.call("look", [:])
        XCTAssertFalse(first.isError, first.text)
        XCTAssertTrue(active.value, "model thinking time between screen calls remains part of the task")
        _ = await core.call("status", [:])
        XCTAssertTrue(active.value)
        let finished = await core.call("do", ["actions": [], "finish": true])
        XCTAssertFalse(finished.isError, finished.text)
        XCTAssertFalse(active.value)
    }

    func testReturningToOriginRemainsAwakeUntilActivationFinishes() async {
        let active = LockedBox(false)
        let (core, wda, _) = makeCore { config in config.screenActivity = { active.value = $0 } }
        let front = LockedBox("com.apple.mobilesafari")
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": .string(front.value), "name": .string(front.value)]])
        }
        wda.set("POST /wda/apps/activate") { body in
            XCTAssertTrue(active.value, "returning the phone is still screen operation")
            front.value = body?["bundleId"]?.string ?? front.value
            return (200, ["value": .null])
        }
        _ = await core.call("look", [:])
        front.value = "com.apple.weather"
        _ = await core.finishTask()
        XCTAssertEqual(front.value, "com.apple.mobilesafari")
        XCTAssertFalse(active.value)
    }

    func testStoppingWithoutSwitchingAlsoReleasesTask() async {
        let active = LockedBox(false)
        let (core, _, _) = makeCore { config in config.screenActivity = { active.value = $0 } }
        _ = await core.call("look", [:])
        XCTAssertTrue(active.value)
        _ = await core.finishTask(switching: false)
        XCTAssertFalse(active.value)
    }

    func testFailureBeforeTaskStartsDoesNotLeaveScreenAwake() async {
        let active = LockedBox(false)
        let (core, _, host) = makeCore { config in
            config.runnerWait = 0
            config.screenActivity = { active.value = $0 }
        }
        host.state.value = .failed("test runner unavailable", fix: nil)
        let result = await core.call("look", [:])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertFalse(active.value)
    }

    func testToolCompletionDoesNotReassertAStoppedWakeLock() async {
        let calls = LockedBox([Bool]())
        let (core, _, _) = makeCore { config in config.screenActivity = { on in calls.update { $0.append(on) } } }
        _ = await core.call("look", [:])
        XCTAssertEqual(calls.value, [true], "only a new operation, not its completion, acquires the lock")
        calls.value = []
        _ = await core.finishTask(switching: false)
        XCTAssertEqual(calls.value, [false], "Stop's cleanup must not acquire another assertion")
    }

    func testCancelledQueuedToolDoesNotAcquireWakeLockOrSendInput() async {
        let calls = LockedBox([Bool]())
        let (core, wda, _) = makeCore { config in config.screenActivity = { on in calls.update { $0.append(on) } } }
        let pending = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await core.call("look", [:])
        }
        let result = await pending.value
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(calls.value.isEmpty)
        XCTAssertTrue(wda.sent.isEmpty)
    }

    func testNonScreenToolsDoNotAcquireWakeLock() async {
        let calls = LockedBox([Bool]())
        let (core, _, _) = makeCore { config in config.screenActivity = { on in calls.update { $0.append(on) } } }
        _ = await core.call("status", [:])
        _ = await core.call("do", ["actions": "invalid"])
        XCTAssertTrue(calls.value.isEmpty)
    }
}
