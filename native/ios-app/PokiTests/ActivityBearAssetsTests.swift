import UIKit
import XCTest
@testable import Poki

@MainActor
final class ActivityBearAssetsTests: XCTestCase {
    /// A Live Activity is a still picture: work must not try to animate it, and its bear has to be the
    /// ordinary phone pose at every size the system may draw.
    func testWorkingFaceKeepsTheStillPhonePose() {
        var state = PokiState(phase: .working, headline: "Thinking", thumbnailVersion: 0)
        XCTAssertEqual(state.face.bear, .phone)
        state.stepCount = 3
        state.failedCount = 1
        XCTAssertEqual(state.face.bear, .phone)
        state.since = Date(); state.headline = "Continuing"; state.thumbnailVersion = 2
        XCTAssertEqual(state.face.bear, .phone)
        state.phase = .approval
        state.approval = .init(id: "test", app: "Poki", summary: "", reason: "deleting", expires: Date().addingTimeInterval(60))
        XCTAssertEqual(state.face.bear, .needs)
        XCTAssertEqual(state.face.bottom, .approval(id: "test"))
    }

    /// The face the owner approved on 2026-12-03: three blinks in 10.8 s, closed for ~60 ms, open at
    /// both ends of the cycle, and eyes that settle back to the front.
    func testFocusLoopBlinksThreeTimesAndRestsOpenAtTheSeam() {
        let counts = (0...1080).map { FocusBeat.sample(at: Double($0) / 100).closure > 0.5 }
        XCTAssertEqual(zip(counts, counts.dropFirst()).filter { !$0.0 && $0.1 }.count, 3)
        for t in [0.0, 10.79, 10.8, 21.6] {
            let pose = FocusBeat.sample(at: t)
            XCTAssertEqual(pose.closure, 0); XCTAssertEqual(pose.gaze, 0)
        }
        for start in FocusBeat.starts {
            XCTAssertEqual(FocusBeat.sample(at: start + 0.074).closure, 1, accuracy: 0.001)
            XCTAssertEqual(FocusBeat.sample(at: start + 0.191).closure, 0)
        }
        XCTAssertGreaterThan(FocusBeat.sample(at: 0.8).gaze, 0)
    }
}
