import UserNotifications
import XCTest
@testable import Poki

@MainActor final class QuestionNoticeTests: XCTestCase {
    private let center = UNUserNotificationCenter.current()
    private var saved: Set<UNNotificationCategory> = []

    override func setUp() async throws {
        await ApprovalNotice.registerActions().value
        saved = await center.notificationCategories()
    }

    override func tearDown() async throws {
        QuestionNotice.cancel()
        await ApprovalNotice.registerActions().value
        center.setNotificationCategories(saved)
    }

    private func request(_ category: UNNotificationCategory, _ token: String, id: String = QuestionNotice.id) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category.identifier
        content.userInfo = ["choiceToken": token]
        return UNNotificationRequest(identifier: id, content: content, trigger: nil)
    }

    func testChoiceActionsAuthenticateInBackgroundAndRejectStaleOrCrossedPayloads() throws {
        QuestionNotice.schedule(text: "交通方式？", choiceToken: "first", choices: ["公交车", "出租车"])
        let old = try XCTUnwrap(QuestionNotice.currentCategory)
        XCTAssertEqual(old.actions.map(\.title), ["公交车", "出租车"])
        let first = request(old, "first")
        XCTAssertEqual(QuestionNotice.selection(request: first, action: old.actions[0].identifier)?.token, "first")

        QuestionNotice.schedule(text: "交通方式？", choiceToken: "second", choices: ["巴士", "的士", "渡輪"])
        let current = try XCTUnwrap(QuestionNotice.currentCategory)
        XCTAssertNotEqual(current.identifier, old.identifier)
        XCTAssertEqual(current.actions.map(\.title), ["巴士", "的士", "渡輪"])
        XCTAssertTrue(current.options.isEmpty, "Do not override the owner's hidden previews setting")
        XCTAssertNil(QuestionNotice.selection(request: first, action: old.actions[0].identifier))
        let second = request(current, "second", id: QuestionNotice.immediateID)
        for (index, action) in current.actions.enumerated() {
            XCTAssertEqual(action.options, [.authenticationRequired])
            XCTAssertEqual(QuestionNotice.selection(request: second, action: action.identifier)?.index, index)
        }
        let action = current.actions[0].identifier
        XCTAssertNil(QuestionNotice.selection(request: second, action: "\(current.identifier).3"))
        XCTAssertNil(QuestionNotice.selection(request: second, action: old.actions[0].identifier))
        XCTAssertNil(QuestionNotice.selection(request: second, action: ApprovalNotice.allow))
        XCTAssertNil(QuestionNotice.selection(request: request(current, "first"), action: action))
        XCTAssertNil(QuestionNotice.selection(request: request(current, "second", id: "approval-id"), action: action))
        QuestionNotice.cancel()
        XCTAssertNil(QuestionNotice.selection(request: second, action: action))
    }

    func testRegistrationKeepsForeignAndApprovalCategoriesAndPrunesReplacedChoices() async throws {
        let other = UNNotificationCategory(identifier: "unrelated", actions: [], intentIdentifiers: [], options: [])
        center.setNotificationCategories(saved.union([other]))
        for n in 1...12 {
            QuestionNotice.schedule(text: "Pick", choiceToken: "t\(n)", choices: ["Train", "Ferry"])
        }
        let last = try XCTUnwrap(QuestionNotice.currentCategory)
        await ApprovalNotice.registerActions().value
        let registered = await center.notificationCategories().map(\.identifier)
        XCTAssertEqual(registered.filter { $0.hasPrefix(QuestionNotice.categoryPrefix) }, [last.identifier])
        XCTAssertTrue(Set([other.identifier, ApprovalNotice.category, ApprovalNotice.optionalCategory]).isSubset(of: Set(registered)))

        // A non-choice prompt invalidates the previous selection and has no notification buttons.
        QuestionNotice.schedule(text: "Open Poki")
        XCTAssertNil(QuestionNotice.currentCategory)
        await ApprovalNotice.registerActions().value
        let remaining = await center.notificationCategories()
        XCTAssertFalse(remaining.contains { $0.identifier.hasPrefix(QuestionNotice.categoryPrefix) })
        XCTAssertTrue(remaining.contains { $0.identifier == other.identifier })
    }
}
