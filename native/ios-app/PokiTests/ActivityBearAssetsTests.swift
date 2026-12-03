import UIKit
import XCTest
@testable import Poki

@MainActor
final class ActivityBearAssetsTests: XCTestCase {
    func testOnlySuccessfulWorkAdvancesTheBearBeat() {
        var state = PokiState(phase: .working, headline: "Thinking", thumbnailVersion: 0)
        let first = state.face.bearTilt
        state.stepCount = 1
        let second = state.face.bearTilt
        XCTAssertNotEqual(second, first)
        state.since = Date(); state.headline = "Continuing"; state.thumbnailVersion = 2
        XCTAssertEqual(state.face.bearTilt, second)
        state.stepCount += 1; state.failedCount += 1
        XCTAssertEqual(state.face.bearTilt, second)
        state.stepCount += 1
        XCTAssertEqual(state.face.bearTilt, first)
        state.phase = .approval
        state.approval = .init(id: "test", app: "Poki", summary: "", reason: "deleting", expires: Date().addingTimeInterval(60))
        XCTAssertNotEqual(state.face.bearTilt, first)
        XCTAssertEqual(state.face.bottom, .approval(id: "test"))
        state.phase = .working; state.approval = nil
        XCTAssertEqual(state.face(stale: true).bearTilt, 0)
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
