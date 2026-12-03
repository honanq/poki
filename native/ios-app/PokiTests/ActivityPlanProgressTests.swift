import XCTest
@testable import Poki

/// The card must follow the work that actually happened, not a plan the model reported once.
@MainActor
final class ActivityPlanProgressTests: XCTestCase {
    func testPlanStillOnItsFirstStepStopsNamingThatStep() throws {
        var state = PokiState(phase: .working, headline: "Swipe up", thumbnailVersion: 0)
        state.plan = .init(steps: ["Open Messages", "Find the thread", "Select it", "Delete it"], current: 1)
        state.stepCount = 1
        XCTAssertTrue(try XCTUnwrap(state.face.kicker).hasSuffix("1/4"))

        // Three real operations later the model still says step 1: the number would be a lie.
        state.stepCount = 4
        XCTAssertFalse((state.face.kicker ?? "").contains("/4"))
        XCTAssertNil(state.face.subtitle)

        // A report that moves keeps the fraction.
        state.plan?.current = 2
        XCTAssertTrue(try XCTUnwrap(state.face.kicker).hasSuffix("2/4"))
    }

    func testCompletedOperationsCountInTheTitle() {
        var state = PokiState(phase: .working, headline: "Swipe up", thumbnailVersion: 0)
        state.stepCount = 3
        state.failedCount = 1
        state.previous = "Tap"
        XCTAssertTrue(state.face.content.hasPrefix("✓ 2"))
    }
}
