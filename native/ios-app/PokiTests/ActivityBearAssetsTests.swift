import UIKit
import XCTest
@testable import Poki

@MainActor
final class ActivityBearAssetsTests: XCTestCase {
    func testOnlySuccessfulWorkAdvancesTheBearBeat() {
        var state = PokiState(phase: .working, headline: "Thinking", thumbnailVersion: 0)
        let first = state.face.focusBeat
        XCTAssertEqual(first, 0)
        state.stepCount = 1
        let second = state.face.focusBeat
        XCTAssertNotEqual(second, first)
        state.since = Date(); state.headline = "Continuing"; state.thumbnailVersion = 2
        XCTAssertEqual(state.face.focusBeat, second)
        state.stepCount += 1; state.failedCount += 1
        XCTAssertEqual(state.face.focusBeat, second)
        state.stepCount += 1
        XCTAssertEqual(state.face.focusBeat, first)
        state.phase = .approval
        state.approval = .init(id: "test", app: "Poki", summary: "", reason: "deleting", expires: Date().addingTimeInterval(60))
        XCTAssertNil(state.face.focusBeat)
        XCTAssertEqual(state.face.bear, .needs)
        XCTAssertEqual(state.face.bottom, .approval(id: "test"))
        state.phase = .working; state.approval = nil
        XCTAssertNil(state.face(stale: true).focusBeat)
    }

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
        XCTAssertLessThan(FocusBeat.sample(at: 2.9).gaze, 0)
        XCTAssertEqual(FocusBeat.blink(0), 0); XCTAssertEqual(FocusBeat.blink(FocusBeat.end), 0)
    }

    func testFocusLayersExistAtEveryActivitySize() throws {
        for variant in ["FocusBearLids", "FocusBearGlance", "FocusBearGlanceRight"] {
            for (suffix, side) in [("", CGFloat(136)), ("Compact", ActivityMetrics.compactBear), ("Small", ActivityMetrics.circleBear)] {
                let image = try XCTUnwrap(UIImage(named: variant + suffix))
                XCTAssertEqual(image.size.width, side, accuracy: 0.01)
                XCTAssertEqual(image.size.height, side, accuracy: 0.01)
            }
        }
    }

    func testEveryPoseHasPresentationSizedAssets() throws {
        let poses: [ActivityBear] = [.phone, .needs, .turn, .done, .tripped, .ready, .paused, .thinking, .checking]
        for pose in poses {
            for (name, side) in [(pose.image, CGFloat(136)),
                                 (pose.compactImage, ActivityMetrics.compactBear),
                                 (pose.smallImage, ActivityMetrics.circleBear)] {
                let image = try XCTUnwrap(UIImage(named: name), "Missing asset: \(name)")
                XCTAssertEqual(image.size.width, side, accuracy: 0.01, name)
                XCTAssertEqual(image.size.height, side, accuracy: 0.01, name)
            }
        }
    }
}
