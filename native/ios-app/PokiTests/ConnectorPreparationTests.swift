import XCTest
@testable import Poki

@MainActor
final class ConnectorPreparationTests: XCTestCase {
    func testSlowRefreshContinuesAfterPreparationDeadline() async {
        var finished = false
        let refresh = Task {
            try? await Task.sleep(for: .seconds(1))
            finished = true
        }

        await ConnectorTools.waitForPreparation(refresh, timeout: .milliseconds(20))

        XCTAssertFalse(finished, "A slow connector must not hold the message past its preparation deadline")
        await refresh.value
        XCTAssertTrue(finished, "The late result must remain available to the next message")
        XCTAssertFalse(refresh.isCancelled)
    }

    func testCancellationReleasesTheMessageWithoutCancellingRefresh() async {
        var finished = false
        let refresh = Task {
            try? await Task.sleep(for: .seconds(1))
            finished = true
        }
        let message = Task { await ConnectorTools.waitForPreparation(refresh, timeout: .seconds(30)) }
        message.cancel()
        await message.value

        XCTAssertFalse(finished, "Cancelling the message must release its preparation wait")
        await refresh.value
        XCTAssertTrue(finished)
        XCTAssertFalse(refresh.isCancelled)
    }

    func testCompletedRefreshDoesNotWaitForTheDeadline() async {
        let refresh = Task {}
        await refresh.value
        let clock = ContinuousClock()
        let start = clock.now

        await ConnectorTools.waitForPreparation(refresh, timeout: .seconds(2))

        XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))
    }
}
