import UserNotifications
import XCTest
@testable import Poki

@MainActor
final class QuestionNoticeAsyncTests: XCTestCase {
    func testSlowRemindersLeaveTheMainThreadFreeAndKeepTheNewestQuestion() async {
        let center = SlowQuestionCenter()
        NoticeDelivery.$center.withValue({ center }) {
            let start = ContinuousClock.now
            QuestionNotice.schedule(text: "First question")
            QuestionNotice.cancel()
            QuestionNotice.schedule(text: "Second question")
            XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
            center.release.signal()
        }

        await fulfillment(of: [center.secondAdded], timeout: 5)
        XCTAssertEqual(center.history, ["remove pending", "remove delivered", "add First question",
                                        "remove pending", "remove delivered", "remove pending",
                                        "remove delivered", "add Second question"])
    }
}

private final class SlowQuestionCenter: NoticeCenter, @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    let removalStarted = XCTestExpectation(description: "Removing the pending question")
    private let timeout: TimeInterval
    init(timeout: TimeInterval = 2) { self.timeout = timeout }
    let secondAdded = XCTestExpectation(description: "The new question reaches the notification center")
    private let lock = NSLock()
    private var events: [String] = []

    var history: [String] { lock.withLock { events } }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        guard identifiers.contains(QuestionNotice.id) else { return }
        let first = lock.withLock {
            events.append("remove pending")
            return events.count == 1
        }
        if first {
            removalStarted.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + timeout), .success,
                           "The main thread must be free to release the blocked notification service")
        }
        XCTAssertFalse(Thread.isMainThread)
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        guard identifiers.contains(QuestionNotice.id) else { return }
        XCTAssertFalse(Thread.isMainThread)
        lock.withLock { events.append("remove delivered") }
    }

    func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable (Error?) -> Void)?) {
        defer { completionHandler?(nil) }
        guard request.identifier == QuestionNotice.id else { return }
        XCTAssertFalse(Thread.isMainThread)
        lock.withLock { events.append("add " + request.content.body) }
        if request.content.body == "Second question" { secondAdded.fulfill() }
    }
}
