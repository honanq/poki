import Network
import XCTest
@testable import Poki

@MainActor
final class HoldLifecycleTests: XCTestCase {
    func testReleasingActiveHoldInvalidatesItsRunLoopTimer() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var timer: Timer?
        defer { timer?.invalidate() }
        var hold: Hold? = Hold(file: file, makeConnection: { _ in nil }, makeHeartbeat: { block in
            let value = Timer.scheduledTimer(withTimeInterval: 1, repeats: true, block: block)
            timer = value
            return value
        })
        weak var released = hold
        hold?.start()
        XCTAssertTrue(try XCTUnwrap(timer).isValid)
        hold = nil
        XCTAssertNil(released)
        XCTAssertFalse(try XCTUnwrap(timer).isValid, "Leaving the hold owner must not leave an orphan repeating timer")
    }

    func testExplicitStopStillInvalidatesTheTimer() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var timer: Timer?
        defer { timer?.invalidate() }
        let hold = Hold(file: file, makeConnection: { _ in nil }, makeHeartbeat: { block in
            let value = Timer.scheduledTimer(withTimeInterval: 1, repeats: true, block: block)
            timer = value
            return value
        })
        hold.start()
        XCTAssertTrue(try XCTUnwrap(timer).isValid)
        hold.stop()
        XCTAssertFalse(try XCTUnwrap(timer).isValid)
        XCTAssertFalse(hold.holding)
    }
}
