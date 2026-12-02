import XCTest
@testable import Poki

@MainActor
final class ScreenWakeLockTests: XCTestCase {
    func testTaskHoldsOneAssertionAndRestoresIdleTimerWhenFinished() {
        var idleDisabled = false
        var acquisitions = 0
        var released: [UInt32] = []
        let lock = ScreenWakeLock(readIdleTimer: { idleDisabled }, writeIdleTimer: { idleDisabled = $0 },
                                  acquire: { acquisitions += 1; return 42 }, release: { released.append($0) },
                                  pulse: {})
        lock.setAllowed(true)
        lock.setActive(true)
        lock.setActive(true) // the next look/do in the same task
        XCTAssertTrue(idleDisabled)
        XCTAssertTrue(lock.isActive)
        XCTAssertEqual(acquisitions, 1)
        XCTAssertTrue(released.isEmpty)

        lock.setActive(false)
        lock.setActive(false)
        XCTAssertFalse(idleDisabled)
        XCTAssertFalse(lock.isActive)
        XCTAssertEqual(released, [42])
    }

    func testStopReleasesAndRejectsLateToolCompletion() {
        var idleDisabled = false
        var released: [UInt32] = []
        let lock = ScreenWakeLock(readIdleTimer: { idleDisabled }, writeIdleTimer: { idleDisabled = $0 },
                                  acquire: { 17 }, release: { released.append($0) },
                                  pulse: {})
        lock.setAllowed(true)
        lock.setActive(true)
        lock.setAllowed(false)
        lock.setActive(true) // an outstanding call finishes after Stop
        XCTAssertFalse(lock.isActive)
        XCTAssertFalse(idleDisabled)
        XCTAssertEqual(released, [17])

        lock.setAllowed(true)
        XCTAssertFalse(lock.isActive, "turning Poki on is not itself a screen task")
        lock.setActive(true)
        XCTAssertTrue(lock.isActive)
        lock.setActive(false)
        XCTAssertEqual(released, [17, 17])
    }

    func testRestoresPreviouslyDisabledIdleTimerEvenWithoutPowerAssertion() {
        var idleDisabled = true
        let lock = ScreenWakeLock(readIdleTimer: { idleDisabled }, writeIdleTimer: { idleDisabled = $0 },
                                  acquire: { nil }, release: { _ in XCTFail("No assertion was acquired") },
                                  pulse: {})
        lock.setAllowed(true)
        lock.setActive(true)
        lock.setActive(false)
        XCTAssertTrue(idleDisabled)
    }

    func testActivityPhaseHoldsWakeLockAndPulsesUntilDynamicIslandEnds() async {
        var idleDisabled = false
        let pulses = PulseCounter()
        let lock = ScreenWakeLock(readIdleTimer: { idleDisabled }, writeIdleTimer: { idleDisabled = $0 },
                                  acquire: { nil }, release: { _ in },
                                  pulse: { await pulses.record() },
                                  pulseInterval: .milliseconds(25))
        lock.setActivityActive(true)
        XCTAssertTrue(lock.isActive)
        XCTAssertTrue(idleDisabled)
        try? await Task.sleep(for: .milliseconds(70))
        let countWhileActive = await pulses.count
        XCTAssertGreaterThanOrEqual(countWhileActive, 2)

        lock.setActivityActive(false)
        XCTAssertFalse(lock.isActive)
        XCTAssertFalse(idleDisabled)
        let countAtStop = await pulses.count
        try? await Task.sleep(for: .milliseconds(70))
        let countAfterStop = await pulses.count
        XCTAssertEqual(countAfterStop, countAtStop)
    }

    func testClearReleasesBothCoreAndActivityHolds() {
        var idleDisabled = false
        let lock = ScreenWakeLock(readIdleTimer: { idleDisabled }, writeIdleTimer: { idleDisabled = $0 },
                                  acquire: { nil }, release: { _ in },
                                  pulse: {})
        lock.setAllowed(true)
        lock.setActive(true)
        lock.setActivityActive(true)
        XCTAssertTrue(lock.isActive)
        lock.clear()
        XCTAssertFalse(lock.isActive)
        XCTAssertFalse(idleDisabled)
    }

    func testDeinitReleasesAnUnfinishedTask() {
        var idleDisabled = false
        var released: [UInt32] = []
        var lock: ScreenWakeLock? = ScreenWakeLock(readIdleTimer: { idleDisabled }, writeIdleTimer: { idleDisabled = $0 },
                                                 acquire: { 23 }, release: { released.append($0) },
                                                 pulse: {})
        lock?.setAllowed(true)
        lock?.setActive(true)
        lock = nil
        XCTAssertFalse(idleDisabled)
        XCTAssertEqual(released, [23])
    }
}

private actor PulseCounter {
    private(set) var count = 0
    func record() { count += 1 }
}
