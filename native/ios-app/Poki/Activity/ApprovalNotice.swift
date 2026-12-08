import Foundation
import UserNotifications

protocol NoticeCenter {
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable (Error?) -> Void)?)
}

extension UNUserNotificationCenter: NoticeCenter {}

enum NoticeDelivery {
    enum Removal { case pending, delivered, both }

    private static let queue = DispatchQueue(label: "poki.notifications", qos: .userInitiated)
    @TaskLocal static var center: @Sendable () -> any NoticeCenter = { UNUserNotificationCenter.current() }

    static func post(_ request: UNNotificationRequest, replacing: Removal? = nil, validUntil: Date? = nil) {
        enqueue { center in
            if let validUntil, validUntil <= Date() { return }
            if let replacing { remove([request.identifier], replacing, from: center) }
            // add returns before the system has registered the request. Hold subsequent edits until then.
            queue.suspend()
            center.add(request) { _ in queue.resume() }
        }
    }

    static func clear(_ id: String, _ removal: Removal) { clear([id], removal) }

    static func clear(_ ids: [String], _ removal: Removal) {
        enqueue { center in remove(ids, removal, from: center) }
    }

    private static func enqueue(_ work: @escaping @Sendable (any NoticeCenter) -> Void) {
        let makeCenter = center
        queue.async { work(makeCenter()) }
    }

    private static func remove(_ ids: [String], _ removal: Removal, from center: any NoticeCenter) {
        if removal != .delivered { center.removePendingNotificationRequests(withIdentifiers: ids) }
        if removal != .pending { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }
}

/// A time-sensitive notification that keeps an unanswered approval available after iOS collapses
/// the island. Without a Live Activity, the notification is the immediate prompt.
enum ApprovalNotice {
    static let islandReminderDelay: TimeInterval = 8
    static let category = "approval"
    /// The same buttons and Don't Ask Again, for a step the owner can stop being asked about.
    static let optionalCategory = "approval.optional"
    static let allow = "approval.allow"
    static let deny = "approval.deny"
    static let stopAsking = "approval.stop"

    @MainActor private static var registration: Task<Void, Never>?

    /// Allow and Don't Allow on the notification itself (touch and hold it, or pull it down), so an
    /// approval can be answered without opening Poki. Allow asks for Face ID or the passcode first.
    @discardableResult @MainActor static func registerActions() -> Task<Void, Never> {
        let center = UNUserNotificationCenter.current()
        center.delegate = ApprovalNoticeDelegate.shared
        if let registration { return registration }
        let task = Task { @MainActor in
            let existing = await center.notificationCategories()
            // Read the current question *after* the await: rapid replacements share this refresh.
            var categories = existing.filter {
                $0.identifier != category && $0.identifier != optionalCategory && !$0.identifier.hasPrefix(QuestionNotice.categoryPrefix)
            }
            categories.formUnion(approvalCategories())
            if let choice = QuestionNotice.currentCategory { categories.insert(choice) }
            center.setNotificationCategories(categories)
            registration = nil
        }
        registration = task
        return task
    }

    @MainActor private static func approvalCategories() -> [UNNotificationCategory] {
        let allowAction = UNNotificationAction(identifier: allow, title: AppLocalization.text(LocalizedStringResource("Allow")),
                                               options: [.authenticationRequired], icon: UNNotificationActionIcon(systemImageName: "checkmark"))
        let denyAction = UNNotificationAction(identifier: deny, title: AppLocalization.text(LocalizedStringResource("Don’t Allow")),
                                              options: [.destructive], icon: UNNotificationActionIcon(systemImageName: "xmark"))
        let stopAction = UNNotificationAction(identifier: stopAsking, title: AppLocalization.text(LocalizedStringResource("Don’t ask again")),
                                              options: [.authenticationRequired], icon: UNNotificationActionIcon(systemImageName: "bell.slash"))
        let approvals = UNNotificationCategory(identifier: category, actions: [allowAction, denyAction], intentIdentifiers: [],
                                               options: [.hiddenPreviewsShowTitle])
        let optional = UNNotificationCategory(identifier: optionalCategory, actions: [allowAction, denyAction, stopAction], intentIdentifiers: [],
                                              options: [.hiddenPreviewsShowTitle])
        return [approvals, optional]
    }

    static func requestPermission() {
        Task { @MainActor in _ = registerActions() }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            Task { @MainActor in AppLog.shared.add("notice", granted ? "notifications allowed" : "notifications not allowed") }
        }
    }

    static func post(_ approval: PendingApproval, after delay: TimeInterval = 0) {
        guard approval.expires.timeIntervalSinceNow > delay else { return }
        let content = UNMutableNotificationContent()
        // The one question, as on the card: from the rules' kind, never the agent's words.
        content.title = approval.question
        content.body = String(approval.lockScreenSummary.prefix(160))
        content.categoryIdentifier = approval.offersStopAsking ? optionalCategory : category
        content.userInfo = ["approval": approval.id]
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "approvals"
        let trigger = delay > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false) : nil
        let request = UNNotificationRequest(identifier: "approval-\(approval.id)", content: content, trigger: trigger)
        NoticeDelivery.post(request, validUntil: approval.expires.addingTimeInterval(-delay))
    }

    static func clear(_ id: String) {
        NoticeDelivery.clear("approval-\(id)", .both)
    }
}

/// Notification buttons submit through the same question or approval bridge as the Live Activity.
final class ApprovalNoticeDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = ApprovalNoticeDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let request = response.notification.request
        let action = response.actionIdentifier
        Task { @MainActor in
            defer { completionHandler() }
            if let pick = QuestionNotice.selection(request: request, action: action) {
                await ChoiceIntentBridge.submit(token: pick.token, index: pick.index)
            } else if let id = request.content.userInfo["approval"] as? String,
                      request.identifier == "approval-\(id)",
                      [ApprovalNotice.category, ApprovalNotice.optionalCategory].contains(request.content.categoryIdentifier),
                      [ApprovalNotice.allow, ApprovalNotice.deny, ApprovalNotice.stopAsking].contains(action) {
                await ApprovalIntentBridge.submit(ApprovalDecision(approvalID: id, approved: action != ApprovalNotice.deny,
                                                                  stopAsking: action == ApprovalNotice.stopAsking,
                                                                  waitForIslandCollapse: false))
            }
        }
    }

    /// While Poki is open the banner still shows, so the buttons are there too.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}

/// The notification for a sign-in from a client outside the relay's known list. A tap opens Poki,
/// where the owner answers (Allow asks for Face ID or the passcode on the alert's own button).
enum ConnectionNotice {
    @MainActor static func post(_ ask: AppModel.ConnectionAsk) {
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.text(LocalizedStringResource("Allow \(ask.client) to connect?"))
        content.body = AppLocalization.text(LocalizedStringResource("A client (\(ask.callback)) is signing in with \(ask.connector). Open Poki to allow or deny it."))
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "connections"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "connection-\(ask.id)", content: content, trigger: nil))
    }

    @MainActor static func clear(_ ask: AppModel.ConnectionAsk) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["connection-\(ask.id)"])
    }
}

/// The pairing code as a time-sensitive banner, so it shows over Settings' Pair with Poki screen.
enum PairingNotice {
    static let id = "pairing-code"
    @MainActor static func post(pin: String) {
        let content = UNMutableNotificationContent()
        let shown = pin.count == 6 ? "\(pin.prefix(3)) \(pin.suffix(3))" : pin
        content.title = AppLocalization.text(LocalizedStringResource("Pairing code \(shown)"))
        content.body = AppLocalization.text(LocalizedStringResource("Type it on the Pair with Poki screen in Settings."))
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
    @MainActor static func clear() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }
}

/// What the Live Activity would pop up for (the agent's hand-off, a problem) when there is no Live
/// Activity to pop up: dismissed, off in Settings, or Poki turned on from the background, where iOS does
/// not let an app start one. A time-sensitive banner instead.
enum AttentionNotice {
    static let id = "poki-attention"
    @MainActor static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        NoticeDelivery.post(UNNotificationRequest(identifier: id, content: content, trigger: nil), replacing: .delivered)
    }
    @MainActor static func clear() {
        NoticeDelivery.clear(id, .delivered)
    }
}

/// A reminder after ten minutes, plus an immediate banner when the caller needs a fallback.
enum QuestionNotice {
    static let id = "poki-question"
    static let immediateID = "poki-question-now"
    static let after: TimeInterval = 600

    static let categoryPrefix = "poki.question.choice."
    @MainActor private static var choice: (token: String, category: UNNotificationCategory)?
    @MainActor static var currentCategory: UNNotificationCategory? { choice?.category }

    @MainActor static func schedule(text: String, immediate: Bool = false,
                                    choiceToken: String? = nil, choices: [String]? = nil, fallbackDelay: TimeInterval = 0) {
        let replacingChoice = choice != nil
        choice = nil
        clearNotices()
        let content = UNMutableNotificationContent()
        content.title = StatusWord.needsAnswer.text
        content.body = String(text.prefix(160))
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        if let token = choiceToken, !token.isEmpty, let choices, let category = makeCategory(choices) {
            choice = (token, category)
            content.categoryIdentifier = category.identifier
            // Keep the opaque token and option labels out of the banner body.
            content.userInfo = ["choiceToken": token]
            let registration = ApprovalNotice.registerActions()
            Task { @MainActor in
                await registration.value
                guard currentCategory?.identifier == category.identifier else { return }
                post(content, immediate: immediate, fallbackDelay: fallbackDelay)
            }
        } else {
            if replacingChoice { ApprovalNotice.registerActions() }
            post(content, immediate: immediate)
        }
    }

    private static func makeCategory(_ labels: [String]) -> UNNotificationCategory? {
        guard (2...3).contains(labels.count) else { return nil }
        let titles = labels.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard titles.allSatisfy({ !$0.isEmpty }), Set(titles).count == titles.count else { return nil }
        // Even a delivered banner from the previous question must never acquire the new buttons.
        let identifier = categoryPrefix + UUID().uuidString
        let actions = titles.enumerated().map { index, title in
            UNNotificationAction(identifier: "\(identifier).\(index)", title: title, options: [.authenticationRequired])
        }
        return UNNotificationCategory(identifier: identifier, actions: actions, intentIdentifiers: [], options: [])
    }

    @MainActor static func selection(request: UNNotificationRequest, action: String) -> (token: String, index: Int)? {
        guard request.identifier == id || request.identifier == immediateID,
              let choice, request.content.categoryIdentifier == choice.category.identifier,
              request.content.userInfo["choiceToken"] as? String == choice.token,
              let index = choice.category.actions.firstIndex(where: { $0.identifier == action }) else { return nil }
        return (choice.token, index)
    }

    @MainActor private static func post(_ content: UNMutableNotificationContent, immediate: Bool, fallbackDelay: TimeInterval = 0) {
        NoticeDelivery.post(UNNotificationRequest(identifier: id, content: content,
                                         trigger: UNTimeIntervalNotificationTrigger(timeInterval: after, repeats: false)))
        if immediate {
            let later = fallbackDelay > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: fallbackDelay, repeats: false) : nil
            NoticeDelivery.post(UNNotificationRequest(identifier: immediateID, content: content, trigger: later))
        }
    }

    @MainActor static func cancel() {
        if choice != nil {
            choice = nil
            ApprovalNotice.registerActions()
        }
        clearNotices()
    }

    private static func clearNotices() {
        NoticeDelivery.clear([id, immediateID], .both)
    }
}
