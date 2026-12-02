import Foundation
import XCTest
@testable import Poki

@MainActor
final class ActivityClockTests: XCTestCase {
    func testElapsedClockSurvivesStepReadinessAndApprovalSnapshots() throws {
        let controller = ActivityController()
        let start = Date().addingTimeInterval(-42)
        let stepStart = start.addingTimeInterval(12)
        let expiry = Date().addingTimeInterval(60)
        controller.update { $0.phase = .working; $0.since = start }
        controller.update { $0.headline = "Starting the runner"; $0.since = stepStart }
        XCTAssertEqual(controller.state.since, start)
        controller.update {
            $0.phase = .approval
            $0.approval = .init(id: "a", app: "Notes", summary: "Edit", reason: "Owner", expires: expiry)
        }
        let waiting = try XCTUnwrap(controller.content())
        XCTAssertEqual(waiting.state.since, start)
        XCTAssertEqual(waiting.state.approval?.expires, expiry)
        controller.update { $0.phase = .working; $0.approval = nil; $0.since = Date() }
        controller.record(step: "Look at the screen", ok: true)
        XCTAssertEqual(controller.content()?.state.since, start)
    }

    func testNewTaskDoesNotInheritPreviousTasksClock() throws {
        let controller = ActivityController()
        let previousStart = Date().addingTimeInterval(-300)
        controller.update { $0.phase = .working; $0.since = previousStart }
        _ = controller.finishNow(alert: false)
        XCTAssertEqual(controller.state.since, previousStart)
        let before = Date()
        controller.update { $0.phase = .working; $0.headline = "Thinking" }
        let start = try XCTUnwrap(controller.state.since)
        XCTAssertGreaterThanOrEqual(start, before)
        XCTAssertLessThanOrEqual(start, Date())
        XCTAssertNil(controller.state.endedAt)
    }
}
