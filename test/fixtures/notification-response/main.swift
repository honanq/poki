import Foundation
import UserNotifications

enum ApprovalNotice {
    static let category = "approval"
    static let optionalCategory = "approval.optional"
    static let allow = "approval.allow"
    static let deny = "approval.deny"
    static let stopAsking = "approval.stop"
}
struct ApprovalDecision {
    let approvalID: String
    let approved: Bool
    let stopAsking: Bool
    let waitForIslandCollapse: Bool
}
enum ApprovalIntentBridge {
    @MainActor static func submit(_ decision: ApprovalDecision) {
        precondition(Thread.isMainThread)
        precondition(decision.approvalID == "test-approval")
    }
}
enum QuestionNotice {
    static func selection(request: UNNotificationRequest, action: String) -> (token: String, index: Int)? {
        guard request.identifier == "poki-question", action == "test.choice" else { return nil }
        return ("test-token", 1)
    }
}
enum ChoiceIntentBridge {
    @MainActor static func submit(token: String, index: Int) async {
        precondition(Thread.isMainThread && token == "test-token" && index == 1)
        print("PASS: choice delivered to background bridge")
    }
}
checkNotificationResponses(ApprovalNoticeDelegate.shared)
RunLoop.main.run()
