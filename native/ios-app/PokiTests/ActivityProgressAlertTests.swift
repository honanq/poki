import ActivityKit
import Foundation
import XCTest
@testable import Poki

@MainActor
final class ActivityProgressAlertTests: XCTestCase {
    func testNewerEventWinsAndTheBurstHasAFixedDeadline() {
        var slot = ChatAlertWindow()
        slot.offer(at: 10)
        XCTAssertEqual(slot.delay(at: 10), 0, "The first safe callback does not have to wait for a timer")
        let old = slot.ticket
        slot.offer(at: 10.1)
        XCTAssertFalse(slot.take(old, at: 10.3))
        XCTAssertTrue(slot.take(slot.ticket, at: 10.3))
        XCTAssertFalse(slot.take(slot.ticket, at: 10.4))
        slot.offer(at: 11)
        let deadline = 11 + slot.delay(at: 11)
        slot.offer(at: 13)
        XCTAssertEqual(13 + slot.delay(at: 13), deadline, accuracy: 0.001)
        XCTAssertFalse(slot.take(slot.ticket, at: 16))
        XCTAssertTrue(slot.take(slot.ticket, at: 16.4))
        slot.offer(at: 20)
        XCTAssertFalse(slot.take(slot.ticket, at: 40), "Never replay after suspension")
        slot.offer(at: 41)
        slot.discard()
        XCTAssertFalse(slot.take(slot.ticket, at: 42), "A human prompt preempts an informational update")
    }

    func testOnlyCompletedStepPlanAndBatchBoundariesAreNews() throws {
        let old = PokiState(phase: .working, headline: "Thinking", thumbnailVersion: 1)
        var state = old
        state.since = Date()
        state.thumbnailVersion = 2
        state.headline = "Type my private words"
        XCTAssertNil(ActivityController.progressBoundary(state, after: old))
        state.stepCount = 1
        state.previous = "Type my private words"
        let step = try XCTUnwrap(ActivityController.progressBoundary(state, after: old))
        XCTAssertFalse(step.contains("private"))
        state = old
        state.plan = .init(steps: ["Private customer", "Private account"], current: 2)
        let plan = try XCTUnwrap(ActivityController.progressBoundary(state, after: old))
        XCTAssertFalse(plan.contains("Private"))
        XCTAssertNil(ActivityController.progressBoundary(state, after: state))
        state = old
        state.batchInput = .init(action: 1, total: 3, nestedStep: 1)
        XCTAssertNotNil(ActivityController.progressBoundary(state, after: old))
        let batch = state
        state.batchInput?.nestedStep = 2
        XCTAssertNil(ActivityController.progressBoundary(state, after: batch))
    }

    func testPreviewFiltersBlankDataAndLikelySecrets() throws {
        XCTAssertNil(ActivityController.previewLine("\n \t\r"))
        XCTAssertEqual(ActivityController.previewLine(" New\n\tmessage "), "New message")
        for text in ["Your passcode is 1234", "Bearer abc123", "data:image/png;base64,aaaa", "file:///tmp/receipt"] {
            XCTAssertEqual(ActivityController.previewLine(text), String(activity: "Open Poki"))
        }
        let huge = "e" + String(repeating: "\u{0301}", count: 10_000)
        XCTAssertLessThan(try XCTUnwrap(ActivityController.previewLine(huge)).utf8.count, 400)
    }

    func testActualActivityGetsOnlyCurrentBackgroundChat() throws {
        var background = false, enabled = true, unlocked = true
        let activity = ActivityController()
        activity.outsidePoki = { background }
        activity.chatUpdatesEnabled = { enabled }
        activity.privatePreviewAvailable = { unlocked }
        activity.update { $0.phase = .working }
        activity.start(deviceName: "Test")
        defer { activity.end(dismissalPolicy: .immediate) }
        guard activity.isRunning else { throw XCTSkip("Simulator Live Activities must be enabled") }
        activity.publishChatUpdate("Foreground")
        XCTAssertNil(activity.state.chatPreview)
        background = true
        activity.publishChatUpdate("New assistant message")
        XCTAssertEqual(activity.content()?.state.chatPreview, "New assistant message")
        activity.publishChatUpdate("  ")
        XCTAssertEqual(activity.content()?.state.chatPreview, "New assistant message")
        unlocked = false
        XCTAssertEqual(activity.content()?.state.chatPreview, String(activity: "Open Poki"))
        enabled = false
        activity.update { $0.thumbnailVersion += 1 }
        activity.publishChatUpdate("Mode off")
        XCTAssertNil(activity.state.chatPreview)
    }

    func testCallbackPublishesLatestStepWithoutReturningToForeground() async throws {
        let controller = ActivityController()
        var clock: TimeInterval = 100
        var background = false
        controller.uptime = { clock }; controller.outsidePoki = { background }
        controller.chatUpdatesEnabled = { true }
        controller.setChatOwnsCompletion(true)
        controller.update { $0.phase = .working; $0.headline = "Thinking" }
        let name = UUID().uuidString
        controller.start(deviceName: name)
        defer { controller.end(dismissalPolicy: .immediate) }
        guard let system = Activity<PokiActivityAttributes>.activities.first(where: { $0.attributes.deviceName == name }) else {
            throw XCTSkip("An enabled Live Activity on the test device is required")
        }
        background = true
        controller.refreshPresentation()
        controller.refreshPresentation()
        await controller.tail?.value
        for step in 1...3 {
            clock += 10
            controller.record(step: "Tap", ok: true)
            await controller.tail?.value
            XCTAssertEqual(system.content.state.stepCount, step)
        }
        controller.update { state in
            state.phase = .approval
            state.approval = .init(id: "checkpoint", app: "Poki", summary: "Delete", reason: "deleting", expires: .now.addingTimeInterval(60))
        }
        await controller.tail?.value
        XCTAssertEqual(system.content.state.approval?.id, "checkpoint")
    }

    func testChoiceFitterPreservesEntireOrderedSetOrFallsBackToChat() throws {
        let activity = ActivityController()
        for labels in [["Rail", "Road"], [String(repeating: "🚆", count: 1700), "Road"]] {
            activity.update { state in
                state.phase = .question
                state.question = .init(id: "qid", text: "How?", since: Date(), choiceToken: "token", choices: labels)
                state.plan = .init(steps: Array(repeating: "unrelated plan text", count: 500), current: 1)
            }
            let payload = try XCTUnwrap(activity.content()?.state)
            XCTAssertLessThanOrEqual(try JSONEncoder().encode(payload).count, 3_500)
            XCTAssertEqual(payload.question?.id, "qid")
            XCTAssertEqual(payload.question?.text, "How?")
            XCTAssertEqual(payload.question?.choices, labels[0] == "Rail" ? labels : nil)
            XCTAssertEqual(payload.question?.choiceToken, labels[0] == "Rail" ? "token" : nil)
            XCTAssertEqual(activity.state.question?.choices, labels)
        }
    }
}
