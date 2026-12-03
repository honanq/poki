// The sending path is ported from two Live Activity managers: the latest-wins coalescing worker, the
// ordered operation tail and the update policy from AgentLiveActivityManager.swift in
// Clarklevis1995/dsh-mobile (commit ebe19764, DeepSeekHarnessMobile/LiveActivity/), MIT License,
// Copyright (c) 2026 Chaofan Li; the token bucket from ios/IPhoneAgent/App/LiveActivity.swift in
// onehumanbeing/esp32-iphone-agent (commit cc966294), MIT License, Copyright (c) 2026 Henry Yuan.
// See THIRD_PARTY_NOTICES.md.
import ActivityKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Runs the one Live Activity: started when a session starts, updated from PokiCore's events, ended
/// when the session stops or Poki closes.
///
/// AppModel only describes the state (`update`, `record`); this class decides what deserves a pop-up.
/// It compares each new state with the last one and, for the moments that matter, sends the update with
/// an `AlertConfiguration`, which lights the screen, expands the Dynamic Island and plays a sound:
///
/// - approval asked (always, never throttled): the screen lights even when locked;
/// - a run finishes (quiet for `finishAfter`), a problem, a pairing code, paired.
///
/// In button-confirmation mode the chat also announces meaningful progress away from Poki.
/// These alerts are silent, coalesced and informational. A batch must stop sending input before
/// the island expands. All other modes retain the compact-only progress presentation.
///
/// Sending: a state that needs the person (an approval, its answer, a problem, a pairing code, the
/// end of a run) goes out at once, in order. At most one progress update waits for an in-flight
/// send and a budget token; it reads the latest cumulative progress when it can actually send.
@MainActor
final class ActivityController {
    private var activity: Activity<PokiActivityAttributes>?
    private(set) var state = PokiState(phase: .idle, headline: "Waiting for agent", thumbnailVersion: 0)
    private(set) var lastError: String?

    /// After this long without a new step, a run of steps counts as finished.
    var finishAfter: Duration = .seconds(15)
    /// How long the finished run stays before the activity folds back to Ready.
    var foldAfter: Duration = .seconds(30)

    /// How long an event tag stays on the Live Activity.
    private let eventLifetime: Duration = .seconds(6)
    /// Start, app switch and finish pop-ups are spaced this far apart.
    private let alertSpacing: TimeInterval = 6

    private var lastAlert = Date.distantPast
    private var budget = UpdateBudget()
    private var worker: Task<Void, Never>?
    private(set) var tail: Task<Void, Never>?
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var chatUpdatesEnabled: () -> Bool = { false }
    var outsidePoki: () -> Bool = { UIApplication.shared.applicationState == .background }
    /// AppModel knows the runner's exact input interval (including identical consecutive steps).
    var chatInputInFlight: (() -> Bool)?
    private var sendingInput: Bool { chatInputInFlight?() ?? inStep }
    var privatePreviewAvailable: () -> Bool = { UIApplication.shared.isProtectedDataAvailable }
    private var infoTimer: Task<Void, Never>?
    private var queuedInfo: UInt64?
    private var progressGeneration: UInt64 = 0
    private var progressQueued = false
    /// The snapshot the island last received. A progress update can be lost to a queue slot that
    /// never gave itself back, or to the system; the heartbeat compares against this and pushes the
    /// newest state again, so a run cannot stay on its first step.
    private var lastDelivered: PokiState?
    private var lastPushBack = Date.distantPast
    private var heartbeat: Task<Void, Never>?
    /// Identifies the progress worker, so a cancelled one cannot clear its successor's slot.
    private var workerTicket: UInt64 = 0
    private var lastTrace = [String: String]()
    private var handedOff = false
    private var submissionTask = UIBackgroundTaskIdentifier.invalid
    private var submissionLimit: Task<Void, Never>?
    private var submissionGeneration: UInt64 = 0
    private var previewExpiry: Task<Void, Never>?
    private var infoAlerts = ChatAlertWindow()
    private var lastChatPreview: String?
    private var foregroundQuestionID: String?

    private var canShowInfo: Bool {
        state.phase == .working && state.approval == nil && state.question == nil && state.handoff == nil && state.voice == nil
            && chatUpdatesEnabled() && outsidePoki()
    }
    private var finishTimer: Task<Void, Never>?
    private var chatOwnsCompletion = false
    private var foldTimer: Task<Void, Never>?
    private var eventTimer: Task<Void, Never>?
    private var inStep = false
    private var runAnnounced = false
    /// The plan on the activity belongs to a run that has finished: a new run starts without it.
    private var planFinished = false
    /// What this run's updates did, logged when it finishes: on the owner's phone the island kept a
    /// run's first step while the run went on (ESP-328, not seen on a simulator).
    private var tally = Tally()
    private struct Tally { var sent = 0, answered = 0, reported = 0, withoutActivity = 0, longestWait = 0.0 }
    private var contentObserver: Task<Void, Never>?
    private var stateObserver: Task<Void, Never>?

    isolated deinit {
        submissionLimit?.cancel()
        if submissionTask != .invalid { UIApplication.shared.endBackgroundTask(submissionTask) }
        infoTimer?.cancel()
        previewExpiry?.cancel()
        contentObserver?.cancel()
        stateObserver?.cancel()
    }

    private func clearActivity() {
        endSubmissionWindow()
        clearChatUpdates()
        foregroundQuestionID = nil
        foregroundApprovalID = nil
        worker?.cancel(); worker = nil
        workerTicket &+= 1
        heartbeat?.cancel(); heartbeat = nil
        lastDelivered = nil
        progressGeneration &+= 1; progressQueued = false
        activity = nil
        contentObserver?.cancel()
        contentObserver = nil
        stateObserver?.cancel()
        stateObserver = nil
        held = nil
    }

    private var foregroundApprovalID: String?

    /// The phase and step iOS last reported holding for the activity.
    private var held: (phase: PokiState.Phase, step: Int)?
    private static let runPhases: Set<PokiState.Phase> = [.working, .approval, .deciding, .handoff, .question]
    private var justRecorded = false
    /// Called whenever the Live Activity / Dynamic Island enters or leaves an active operating phase.
    var onOperationActiveChanged: (@MainActor (Bool) -> Void)?
    private var lastReportedOperationActive = false

    /// True while the Dynamic Island shows an ongoing screen operation.
    var isOperating: Bool { Self.runPhases.contains(state.phase) }

    private func reportOperationActive() {
        let active = isOperating
        guard active != lastReportedOperationActive else { return }
        lastReportedOperationActive = active
        onOperationActiveChanged?(active)
    }

    var enabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    /// True when the owner turned Ready off: no idle Live Activity. It starts when work begins while
    /// Poki is in front, and goes when the run has folded.
    /// No Ready Live Activity while Poki waits for work (the owner, Nov 21 2026: Show Ready is gone).
    var hidesWhenIdle: () -> Bool = { true }
    /// Ready is off unless the owner turned it on in Settings › Connection: no Live Activity while
    /// nothing happens.
    /// Poki is in front: iOS starts a Live Activity only then.
    var canStart: () -> Bool = { true }
    /// The device name `start` was last asked with: the activity is wanted, shown or not.
    private var wanted: String?
    /// Wanted but not shown because nothing is happening: not a fault.
    var waitsForWork: Bool { activity == nil && wanted != nil && state.isQuiet && hidesWhenIdle() }

    var isRunning: Bool { activity != nil }

    func showPairingCode(_ pin: String, postNotice: @MainActor (String) -> Void = { PairingNotice.post(pin: $0) }) {
        guard state.pin != pin else { return }
        update { $0.phase = .pairing; $0.pin = pin; $0.headline = "Pairing code" }
        if !isRunning { postNotice(pin) }
    }

    /// The sensor housing's smallest safe-area inset, in points of the screen's native size. iOS has no
    /// call that says whether the phone has a Dynamic Island, so this reads the window's top inset (59
    /// to 68 on the island phones) against the notch phones' (47 to 50). A phone this cannot read
    /// counts as having none, which keeps the banner.
    private static let dynamicIslandMinInset: CGFloat = 51

    static func hasDynamicIsland() -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            let zoom = scene.screen.scale > 0 ? max(1, scene.screen.nativeScale / scene.screen.scale) : 1
            let visible = scene.windows.filter { !$0.isHidden }
            if let window = visible.first(where: \.isKeyWindow) ?? visible.first {
                let insets = window.safeAreaInsets
                let sensorInset = max(insets.top, max(insets.left, insets.right)) * zoom
                if sensorInset > 0 { return sensorInset >= dynamicIslandMinInset }
            }
            if let statusHeight = scene.statusBarManager?.statusBarFrame.height, statusHeight > 0 {
                return statusHeight * zoom >= dynamicIslandMinInset
            }
        }
        return false
    }

    /// Ends every Live Activity of Poki's: at launch, the ones a crashed or closed earlier run left
    /// behind (only this process updates its activity, so one it did not start is out of date); when
    /// Poki closes, its own, since nothing would update it after that. Detached, because Poki holds
    /// the main thread while it closes.
    nonisolated static func endAll() {
        let activities = Activity<PokiActivityAttributes>.activities
        guard !activities.isEmpty else { return }
        Task.detached { for old in activities { await old.end(nil, dismissalPolicy: .immediate) } }
    }

    /// Starts the Live Activity if it is not running. iOS only allows this while Poki is in front, so
    /// it is called when the person taps something (Start, Start pairing, a setup step), never later
    /// from the background. The one exception is `fromIntent`: an intent iOS runs for the person
    /// (Talk Here, a LiveActivityIntent) may start it with Poki in the background.
    func start(deviceName: String, fromIntent: Bool = false) {
        wanted = deviceName
        guard activity == nil else { return }
        // Keep it wanted for the next foreground update, without asking ActivityKit to start from
        // the background. Direct callers and update-driven restarts share the same restriction.
        guard fromIntent || canStart() else { return }
        if state.isQuiet, hidesWhenIdle() { lastError = nil; return }
        guard enabled else { lastError = "Live Activities are off for Poki (Settings > Poki > Live Activities)."; return }
        guard let content = content() else { return }
        trace("offered:request", content.state)
        // A Live Activity left from an earlier run of the app is replaced.
        for old in Activity<PokiActivityAttributes>.activities { Task { await old.end(nil, dismissalPolicy: .immediate) } }
        do {
            let started = try Activity.request(attributes: PokiActivityAttributes(deviceName: deviceName), content: content, pushType: nil)
            activity = started
            trace("delivered:request-returned", content.state)
            // Ending the previous ID keeps its own captured tail. It must not block this ID's updates.
            tail = nil
            budget = UpdateBudget()
            progressGeneration &+= 1
            progressQueued = false
            workerTicket &+= 1
            lastDelivered = content.state
            armHeartbeat()
            lastError = nil
            contentObserver = Task { [weak self] in
                for await content in started.contentUpdates {
                    guard !Task.isCancelled, let self, self.activity?.id == started.id else { return }
                    self.tally.reported += 1
                    self.held = (content.state.phase, content.state.stepCount)
                    self.trace("reported", content.state)
                    // The system is showing an older snapshot than the run has reached: hand it the
                    // newest one now instead of waiting for the next heartbeat.
                    if content.state.stepCount < self.state.stepCount, Date().timeIntervalSince(self.lastPushBack) > 3 {
                        self.lastPushBack = Date()
                        self.trace("reported:behind", content.state)
                        self.send(alert: nil, critical: true)
                    }
                }
            }
            // Dismissed by the person (swiped away) or ended by iOS: start again next time.
            stateObserver = Task { [weak self] in
                for await state in started.activityStateUpdates {
                    guard !Task.isCancelled, let self, self.activity?.id == started.id else { return }
                    if state == .dismissed || state == .ended {
                        self.clearActivity()
                        return
                    }
                }
            }
        } catch { lastError = AppLocalization.text(LocalizedStringResource("The Live Activity did not start. \(error.localizedDescription)")) }
    }

    /// Runner acknowledged input. One call can report several of these before it has an outcome.
    func reportBatchInput(action: Int, total: Int, nestedStep: Int?) {
        guard state.phase == .working, state.approval == nil, state.handoff == nil, state.question == nil,
              action > 0, action <= total, nestedStep.map({ $0 > 0 }) ?? true else { return }
        let input = PokiActivityAttributes.BatchInput(action: action, total: total, nestedStep: nestedStep)
        guard state.batchInput != input else { return }
        update { $0.batchInput = input }
    }

    /// Counts a finished step for the step line and the run's summary.
    func record(step text: String, ok: Bool) {
        update { state in
            state.batchInput = nil
            state.stepCount += 1
            if !ok {
                state.failedCount += 1
                // Under a plan, the step it went wrong in turns red.
                if let step = state.plan?.current, !(state.failedSteps ?? []).contains(step) { state.failedSteps = (state.failedSteps ?? []) + [step] }
            }
            // Never carry typed text or screen contents in the latest completed action.
            let category = PokiState.screenAction(text) ?? "Act on the screen"
            state.previous = category
            if state.phase == .working {
                state.headline = ok ? category : "Failed"
            }
        }
        justRecorded = true
    }

    /// Ends the Live Activity at once, after the updates already on their way, so nothing is left on
    /// the Lock Screen or in the island.
    @discardableResult
    func end(dismissalPolicy: ActivityUIDismissalPolicy? = nil) -> Task<Void, Never>? {
        wanted = nil
        chatOwnsCompletion = false
        finishTimer?.cancel(); foldTimer?.cancel(); eventTimer?.cancel()
        if Self.runPhases.contains(state.phase) { logRun("cut off by ending the Live Activity") }
        let ending = activity
        clearActivity()
        // A finished run or a problem stays on the Lock Screen with its final content for a while (HIG:
        // end at once, keep the outcome readable); anything else goes at once.
        let final: ActivityContent<PokiState>? = state.phase.isRunOutcome || state.phase == .problem
            ? Self.fittedState(state).map { ActivityContent(state: $0, staleDate: nil, relevanceScore: 0) } : nil
        let policy = dismissalPolicy ?? (final == nil ? .immediate : .after(.now.addingTimeInterval(15 * 60)))
        state.guide = nil; state.pin = nil; state.since = nil; state.event = nil; state.previous = nil; state.question = nil
        state.approval = nil; state.handoff = nil
        state.batchInput = nil
        state.stepCount = 0; state.failedCount = 0; state.failedSteps = nil; state.endedAt = nil; state.decision = nil; state.plan = nil
        if Self.runPhases.contains(state.phase) { state.phase = .idle }
        reportOperationActive()
        guard let activity = ending else { return tail }
        let previous = tail
        tail = Task { await previous?.value; await activity.end(final, dismissalPolicy: policy) }
        return tail
    }

    /// Nothing is happening and Ready is not wanted. A pop-up still on the activity (Paired, a
    /// pairing code) stays until it clears.
    private var hidesNow: Bool { activity != nil && state.isQuiet && state.event == nil && hidesWhenIdle() }

    /// Takes the activity off the screen but keeps it wanted: the next work brings it back.
    private func hide() {
        guard let activity else { return }
        clearActivity()
        let previous = tail
        tail = Task { await previous?.value; await activity.end(nil, dismissalPolicy: .immediate) }
    }

    /// Language is a presentation update, never an activity transition or a new automation session.
    func languageChanged() {
        state.uiLanguage = AppLocalization.language
        send(alert: nil, critical: true)
    }

    /// Only newly committed assistant prose enters here, never history, tool output or attachments.
    func publishChatUpdate(_ text: String) {
        guard canShowInfo, let line = Self.previewLine(text), line != lastChatPreview else { return }
        lastChatPreview = line
        announceChatUpdate(privatePreviewAvailable() ? line : String(activity: "Open Poki"))
        send(alert: nil, critical: false)
    }

    static func previewLine(_ text: String) -> String? {
        // Bound work as well as the wire size, even for a single giant combining Character.
        let prefix = String(decoding: text.utf8.prefix(384), as: UTF8.self)
        let words = prefix.components(separatedBy: .controlCharacters).joined(separator: " ")
        let line = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        // The widget marks this private too. Never forward an obvious credential or attachment URL.
        if DebugRedactor.redact(line) != line || line.range(of: #"(?i)data:|file://|https?://|password|passcode|verification code|one.time|密码|密碼|验证码|驗證碼|\b\d{4,}\b"#, options: .regularExpression) != nil {
            return String(activity: "Open Poki")
        }
        return String(line.prefix(120))
    }

    static func progressBoundary(_ state: PokiState, after old: PokiState) -> String? {
        if state.stepCount > old.stepCount {
            let label = state.failedCount > old.failedCount ? "Failed" : state.previous.flatMap(PokiState.screenAction) ?? "Act on the screen"
            return "\(state.stepCount) · \(ActivityWords.local(label))"
        }
        if let plan = state.plan, plan.current > 0, plan.current <= plan.total,
           plan.current != old.plan?.current || plan.steps != old.plan?.steps {
            return String(activity: "Step \(plan.current) of \(plan.total)")
        }
        if let batch = state.batchInput, batch.action != old.batchInput?.action || batch.total != old.batchInput?.total {
            return String(activity: "Step \(batch.action) of \(batch.total)")
        }
        return nil
    }

    private func offerChatUpdate(_ line: String) {
        guard isRunning else { return } // Do not replay an event after iOS starts another activity.
        state.chatPreview = line
        // A step boundary is not a notification. Turning each one into an alert replaced the plain
        // snapshot with an alert update, which iOS does not use to refresh the island's content, so
        // the card stayed on the step it had when Poki went to the background.
        notePreviewExpiry()
        send(alert: nil, critical: false)
    }

    /// Says a step moved on the card for a while, then puts the regular line back.
    private func notePreviewExpiry() {
        previewExpiry?.cancel()
        previewExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(14))
            guard !Task.isCancelled, let self else { return }
            self.state.chatPreview = nil
            self.send(alert: nil, critical: false)
        }
    }

    /// A newly committed assistant message: this one may pop up.
    private func announceChatUpdate(_ line: String) {
        guard isRunning else { return }
        state.chatPreview = line
        infoAlerts.offer(at: uptime())
        trace("offered:chat-alert", state)
        previewExpiry?.cancel()
        let ticket = infoAlerts.ticket
        previewExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(14))
            guard !Task.isCancelled, let self, self.infoAlerts.ticket == ticket else { return }
            self.infoAlerts.discard()
            self.state.chatPreview = nil
            self.send(alert: nil, critical: false)
        }
        armChatAlert()
    }

    private func clearChatUpdates() {
        infoTimer?.cancel(); infoTimer = nil
        queuedInfo = nil
        previewExpiry?.cancel(); previewExpiry = nil
        infoAlerts.discard()
        lastChatPreview = nil
        state.chatPreview = nil
    }

    private func armChatAlert() {
        guard queuedInfo == nil, infoAlerts.pending, canShowInfo else { return }
        guard !sendingInput, state.batchInput == nil else { trace("held:input", state); return }
        let delay = infoAlerts.delay(at: uptime())
        if delay > 0 {
            guard infoTimer == nil else { return }
            trace("held:alert-spacing", state)
            infoTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                self.infoTimer = nil
                self.armChatAlert()
            }
            return
        }
        // A completed tool/scene callback may run while a timer is still suspended. Use it now.
        infoTimer?.cancel(); infoTimer = nil
        guard let content = content(), isRunning else { infoAlerts.discard(); return }
        queuedInfo = infoAlerts.ticket
        let body = String(activity: "New chat update")
        let alert = AlertConfiguration(title: "Poki", body: "\(body)", sound: .named("PokiProgress.wav"))
        enqueue(content, alert: alert, infoTicket: infoAlerts.ticket)
    }

    func presentationBecameActive() {
        handedOff = false
        endSubmissionWindow()
        clearChatUpdates()
    }

    // Protect only the submission already in hand, never a run, future input or an alert cooldown.
    private func beginSubmissionWindow() {
        submissionGeneration &+= 1
        let generation = submissionGeneration
        submissionTask = UIApplication.shared.beginBackgroundTask(withName: "Poki activity handoff") { [weak self] in
            Task { @MainActor in
                guard let self, self.submissionGeneration == generation else { return }
                self.endSubmissionWindow()
            }
        }
        guard submissionTask != .invalid else { trace("held:no-background-time", state); return }
        submissionLimit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, self.submissionGeneration == generation else { return }
            self.endSubmissionWindow()
        }
    }

    private func endSubmissionWindow() {
        submissionLimit?.cancel(); submissionLimit = nil
        guard submissionTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(submissionTask)
        submissionTask = .invalid
    }

    /// Submit immediately on scene handoff. ActivityKit, not the app, controls presentation.
    func refreshPresentation() {
        guard !handedOff else { return }
        handedOff = true
        let deferred = foregroundApprovalID
        let deferredQuestion = foregroundQuestionID
        foregroundApprovalID = nil
        foregroundQuestionID = nil
        guard activity != nil, !state.isQuiet else { return }
        beginSubmissionWindow()
        if state.phase == .approval, let ask = state.approval, ask.id == deferred, ask.expires > Date() {
            send(alert: critical(ask.question, ask.lockScreenSummary), critical: true)
        } else if chatUpdatesEnabled(), state.phase == .question, let question = state.question, question.id == deferredQuestion {
            send(alert: critical(StatusWord.needsAnswer.text, String(activity: "Open Poki")), critical: true)
        } else {
            send(alert: nil, critical: true)
            armChatAlert()
        }
        if submissionTask != .invalid {
            let generation = submissionGeneration, submission = tail
            Task { [weak self] in
                await submission?.value
                guard let self, self.submissionGeneration == generation else { return }
                self.endSubmissionWindow()
            }
        }
    }

    func update(_ change: (inout PokiState) -> Void) {
        let old = state
        change(&state)
        ActivityUpdatePolicy.settle(&state, over: old)
        if state.phase != .working || old.phase != .working { state.batchInput = nil }
        let alert = transition(from: old)
        if !canShowInfo || old.phase != .working || alert != nil {
            clearChatUpdates()
        } else if let line = Self.progressBoundary(state, after: old) {
            offerChatUpdate(line)
        } else if infoAlerts.pending {
            armChatAlert()
        }
        if state.phase == .working, let app = state.app { keepIcon(app) }
        // No idle activity where iOS's background task stands in: it comes with the work and goes with it.
        let alreadyRunning = activity != nil
        if activity == nil, let wanted, !state.isQuiet, canStart() {
            start(deviceName: wanted)
        } else if hidesNow {
            hide()
        }
        // Something needs the person and there is no Live Activity to pop up: a banner instead (an
        // approval and a pairing code have their own).
        if let banner = attention, activity == nil, state.question?.choiceToken == nil {
            AttentionNotice.post(title: banner.title, body: banner.body)
        }
        attention = nil
        if state.handoff == nil, state.question == nil, state.phase != .problem, old.handoff != nil || old.question != nil || old.phase == .problem { AttentionNotice.clear() }
        reportOperationActive()
        // Activity.request already delivered this entire state. Don't spend a second update on
        // the same snapshot, or on a runner poll which changed nothing. An alert still has to fire.
        if alert == nil, (!alreadyRunning && activity != nil || state == old) { return }
        send(alert: alert, critical: Self.isCritical(state, after: old))
    }
    /// The hand-off or problem this change pops up for (`update` posts a banner when no activity runs).
    private var attention: (title: String, body: String)?

    /// Puts the icon of the app the run is in where the widget reads it, before the update that shows
    /// it goes out. An icon only the App Store has is fetched for the next update; none is sent for it.
    private func keepIcon(_ app: String) {
        guard let url = AppIconFile.url(app), !FileManager.default.fileExists(atPath: url.path) else { return }
        if let icon = AppIconStore.shared.icon(app) {
            AppIconFile.write(icon, for: app)
        } else {
            Task { await AppIconStore.shared.load(app) }
        }
    }

    /// Writes a thumbnail, at most about 160 points wide, to the App Group container for the widget.
    func setThumbnail(_ jpeg: Data?) {
        guard let jpeg else { clearThumbnail(); return }
        guard let url = SharedContainer.thumbnailURL, let small = Self.shrink(jpeg, maxPixels: 260) else { return }
        try? small.write(to: url, options: .atomic)
        update { $0.thumbnailVersion += 1 }
    }

    func clearThumbnail() {
        if let url = SharedContainer.thumbnailURL { try? FileManager.default.removeItem(at: url) }
        if state.thumbnailVersion != 0 {
            update { $0.thumbnailVersion = 0 }
        }
    }

    // MARK: Transitions

    /// Fills in what the app does not track (run counters, the event tag) and returns the pop-up this
    /// change deserves, if any.
    private func transition(from old: PokiState) -> AlertConfiguration? {
        var alert: AlertConfiguration?
        let now = Date()
        // A problem's own word goes with it.
        if state.phase != .problem { state.label = nil }

        // The chat publishes its plan just before its first step, so a plan set since the last run
        // finished is the next run's.
        if state.plan != nil, state.plan != old.plan { planFinished = false }
        // The red steps belong to their plan.
        if state.plan?.steps != old.plan?.steps { state.failedSteps = nil }
        // A new run of steps: from anything that is not already a run.
        let runPhases = Self.runPhases
        if runPhases.contains(state.phase) {
            if runPhases.contains(old.phase), let start = old.since {
                // A runner callback describes its step's start, not a new task clock.
                state.since = start
            } else if state.since == nil || state.since == old.since {
                // A previous outcome can still be on the island when the new run starts.
                state.since = now
            }
        }
        if state.phase == .working, !runPhases.contains(old.phase) {
            state.stepCount = 0; state.failedCount = 0; state.failedSteps = nil; state.endedAt = nil; state.previous = nil
            state.thumbnailVersion = 0
            if let url = SharedContainer.thumbnailURL { try? FileManager.default.removeItem(at: url) }
            // The app belongs to its run: a run that never reads the screen must not finish in the last run's app.
            if state.app == old.app { state.app = nil }
            tally = Tally()
            lastTrace.removeAll(keepingCapacity: true)
            if planFinished { state.plan = nil; planFinished = false }
            // What the last run came to belongs to it.
            state.result = nil; state.task = nil
            AppLog.shared.add("activity", "run started from \(old.phase.rawValue)\(activity == nil ? " with no Live Activity" : "")")
            // The runner's start and the agent's first step are one start.
            if !runAnnounced {
                runAnnounced = true
                setEvent(.started, "Started")
            }
        }
        if state.phase.isRunOutcome || state.phase == .idle && state.runnerPaused || state.phase == .pairing || state.phase == .setup {
            runAnnounced = false
        }
        if runPhases.contains(old.phase), !runPhases.contains(state.phase) { logRun("left for \(state.phase.rawValue)") }
        if !state.phase.isRunOutcome { foldTimer?.cancel() }
        // Into another app mid-run.
        if runPhases.contains(state.phase), let app = state.app, let before = old.app, app != before {
            setEvent(.app, app)
            // No pop-up: the runner is in the middle of acting.
        }
        // Your turn: the agent handed the screen to the person. Pops up and lights the screen; the
        // runner sends nothing while it waits, so the expanded island is safe. The run goes on after.
        if let handoff = state.handoff, handoff.id != old.handoff?.id {
            setEvent(.handoff, "Your turn")
            alert = critical(handoff.title, handoff.detail)
            attention = (handoff.title, handoff.detail)
        }
        if state.handoff == nil, old.handoff != nil, state.phase == .working {
            setEvent(.resumed, "Resumed")
        }
        // The chat's question: pops up and lights the screen once, as a hand-off does. The run waits
        // for the answer, which is given in the chat (the reminder is a notification, QuestionNotice).
        if state.question == nil { foregroundQuestionID = nil }
        if let question = state.question, state.phase == .question, state.approval == nil, state.handoff == nil,
           question.id != old.question?.id || old.phase != .question {
            if chatUpdatesEnabled() {
                let body = String(activity: "Open Poki")
                foregroundQuestionID = outsidePoki() ? nil : question.id
                if foregroundQuestionID == nil {
                    alert = critical(StatusWord.needsAnswer.text, body)
                    attention = (StatusWord.needsAnswer.text, body)
                }
            } else {
                alert = critical(StatusWord.needsAnswer.text, question.text)
                attention = (StatusWord.needsAnswer.text, question.text)
            }
        }
        // Approval: always pops up and lights the screen.
        if let approval = state.approval, approval.id != old.approval?.id {
            // An alert while Poki is foregrounded may not expand until the owner leaves the app.
            foregroundApprovalID = outsidePoki() ? nil : approval.id
            alert = critical(approval.question, approval.lockScreenSummary)
        }
        if state.approval == nil, let was = old.approval, state.phase != .stopped {
            state.decision = nil
            if state.headline != "Continuing" {
                let expired = was.expires <= now.addingTimeInterval(0.5)
                setEvent(expired ? .expired : .denied, expired ? "Timed out" : "Denied")
            }
        }
        if state.phase == .problem, old.phase != .problem {
            setEvent(.problem, state.label ?? "Problem")
            alert = critical(StatusWord.error.text, ActivityWords.local(state.headline))
            attention = (StatusWord.error.text, ActivityWords.local(state.headline))
        }
        if let pin = state.pin, pin != old.pin {
            setEvent(.code, "Code ready")
            alert = critical(String(activity: "Pairing code \(pin)"), String(activity: "Type it on the Pair with Poki screen in Settings"))
        }
        if old.phase == .pairing, state.phase == .idle, state.headline == "Paired" {
            setEvent(.paired, "Pairing complete")
            alert = critical(String(activity: "Poki’s paired"), String(activity: "Return to Poki to continue."))
        }

        // A step began (AppModel sets the headline to the step's words): shown, never popped up.
        if state.phase == .working, old.phase == .working, state.headline != old.headline, state.stepCount == old.stepCount {
            if justRecorded { justRecorded = false } else { inStep = true }
        }
        if state.stepCount != old.stepCount { inStep = false }
        // The finish timer: re-armed by every change during a run; never fires in the middle of a step.
        if quietEnds { armFinish() } else { finishTimer?.cancel() }
        return alert
    }

    /// Updates that change what the person must do or know go out at once, ahead of plain progress.
    private static func isCritical(_ state: PokiState, after old: PokiState) -> Bool {
        state.phase != old.phase || state.approval?.id != old.approval?.id || state.decision != old.decision || state.pin != old.pin || state.question?.id != old.question?.id || state.handoff?.id != old.handoff?.id
    }

    /// A run of steps counts as finished after `finishAfter` without a new one, for an agent that does
    /// not say when it is done. Not while the chat's task is under way, and not during a talk with Poki:
    /// both say when they are done (`finishNow`; the talk's TalkActivity at the end of its turn). Between
    /// two of their steps the model thinks or speaks, often longer than the wait, and the run read as
    /// finished while it went on (ESP-954).
    private var quietEnds: Bool {
        !chatOwnsCompletion && state.voice == nil && state.phase == .working && state.approval == nil && state.handoff == nil && state.question == nil && state.stepCount > 0
    }

    private func armFinish() {
        finishTimer?.cancel()
        let count = state.stepCount
        finishTimer = Task { [weak self, finishAfter] in
            try? await Task.sleep(for: finishAfter)
            guard !Task.isCancelled else { return }
            self?.finishRun(ifCount: count)
        }
    }

    /// The local chat can be waiting for its model after a phone step has finished.
    func setChatOwnsCompletion(_ ownsCompletion: Bool) {
        clearChatUpdates()
        chatOwnsCompletion = ownsCompletion
        // Handed back without a finish (a stopped task): the quiet wait finishes the run, as before.
        if quietEnds { armFinish() } else { finishTimer?.cancel() }
    }

    func stopRun() {
        guard chatOwnsCompletion || Self.runPhases.contains(state.phase) else { return }
        chatOwnsCompletion = false
        inStep = false
        planFinished = true
        eventTimer?.cancel()
        update { state in
            state.phase = .stopped
            state.headline = "Stopped"
            state.approval = nil
            state.decision = nil
            state.handoff = nil
            state.question = nil
            state.event = nil
            state.previous = nil
            state.since = nil
            state.thumbnailVersion = 0
            if let url = SharedContainer.thumbnailURL { try? FileManager.default.removeItem(at: url) }
        }
        armFold()
    }

    /// The chat's task ended: the run is finished now, not after the quiet wait. `alert` false when
    /// the chat tells the owner itself (its reply notification). True when the finish pop-up went to a
    /// Dynamic Island, so no banner is needed on top of it. `result` is finish_task's summary of a task
    /// that succeeded (or, in a talk, what Poki said at its end), `task` the task as the owner asked it:
    /// the finished run says what it came to.
    @discardableResult
    func finishNow(alert: Bool, result: String? = nil, task: String? = nil) -> Bool {
        finishTimer?.cancel()
        chatOwnsCompletion = false
        guard state.phase == .working, state.approval == nil, state.handoff == nil, state.question == nil else {
            if Self.runPhases.contains(state.phase) { AppLog.shared.add("activity", "the run was not marked finished: the activity shows \(state.phase.rawValue)") }
            return false
        }
        inStep = false
        state.result = result.map(Self.oneLine)
        state.task = task.map(Self.oneLine)
        return finish(alert: alert)
    }

    /// A chat-only turn has no tool counter or finish_task result. Keep its final reply on the island.
    func finishChatReply(_ line: String) -> Bool {
        guard canShowInfo, isRunning else { return false }
        let preview = privatePreviewAvailable() ? line : String(activity: "Open Poki")
        return finish(alert: true, finalChat: preview)
    }

    /// A line for the Live Activity: the first line, cut short. ActivityKit caps the whole state at 4 KB.
    private static func oneLine(_ text: String) -> String {
        String((text.split(whereSeparator: \.isNewline).first ?? "").prefix(80))
    }

    private func finishRun(ifCount count: Int) {
        guard quietEnds, !inStep, state.stepCount == count else { return }
        finish(alert: true)
    }

    /// True when the finish pop-up went to a Dynamic Island, which already tells the owner the run is over.
    @discardableResult
    private func finish(alert: Bool, finalChat: String? = nil) -> Bool {
        let finalPreview = finalChat ?? (canShowInfo && privatePreviewAvailable() ? lastChatPreview : nil)
        clearChatUpdates()
        state.phase = .done
        state.chatPreview = finalPreview
        reportOperationActive()
        planFinished = true
        logRun("finished")
        runAnnounced = false
        state.endedAt = Date()
        state.previous = nil
        state.batchInput = nil
        state.headline = "Finished"
        setEvent(.finished, "Run finished")
        let summary = state.doneLine ?? state.runTime ?? ""
        let popUp: AlertConfiguration? = !alert ? nil : (finalPreview == nil
            ? ordinary(StatusWord.done.text, summary)
            : AlertConfiguration(title: "Poki", body: "\(String(activity: "New chat update"))", sound: .named("PokiProgress.wav")))
        send(alert: popUp, critical: true)
        armFold()
        return popUp != nil && isRunning && Self.hasDynamicIsland()
    }

    /// Snapshot the diagnostics before a later run resets the counters.
    private func logRun(_ how: String) {
        let steps = state.stepCount
        let t = self.tally, held = self.held.map { "\($0.phase.rawValue) step \($0.step)" } ?? "nothing reported"
        AppLog.shared.add("activity", "run \(how) at step \(steps): \(t.sent) updates sent, \(t.answered) answered, iOS reported \(t.reported) and holds \(held); \(t.withoutActivity) with no Live Activity; longest wait for the update budget \(String(format: "%.1f", t.longestWait)) s; \(self.activity.map { "\($0.activityState)" } ?? "no activity"), \(Activity<PokiActivityAttributes>.activities.count) Poki activities")
    }

    /// The finished run stays a while, then the activity folds back to Ready: no old run is left
    /// on the Lock Screen.
    private func armFold() {
        foldTimer?.cancel()
        foldTimer = Task { [weak self, foldAfter] in
            try? await Task.sleep(for: foldAfter)
            guard !Task.isCancelled, let self, self.state.phase.isRunOutcome else { return }
            self.update { state in
                state.phase = .idle
                state.headline = "Waiting for agent"
                state.previous = nil; state.stepCount = 0; state.failedCount = 0; state.failedSteps = nil
                state.since = nil; state.endedAt = nil; state.event = nil; state.plan = nil
                state.result = nil; state.task = nil
            }
        }
    }

    private func setEvent(_ kind: PokiActivityAttributes.Event.Kind, _ text: String) {
        state.event = .init(kind: kind, text: text)
        eventTimer?.cancel()
        let shown = state.event
        eventTimer = Task { [weak self, eventLifetime] in
            try? await Task.sleep(for: eventLifetime)
            guard !Task.isCancelled, let self, self.state.event == shown else { return }
            self.state.event = nil
            if self.hidesNow { self.hide() } else { self.send(alert: nil, critical: false) }
        }
    }

    private func ordinary(_ title: String, _ body: String) -> AlertConfiguration? {
        let now = Date()
        guard now.timeIntervalSince(lastAlert) >= alertSpacing else { return nil }
        lastAlert = now
        return AlertConfiguration(title: "\(title)", body: "\(body)", sound: .default)
    }

    private func critical(_ title: String, _ body: String) -> AlertConfiguration {
        lastAlert = Date()
        return AlertConfiguration(title: "\(title)", body: "\(body)", sound: .default)
    }

    // MARK: Sending

    // Never record content, app/approval IDs, chat, question text, input, or screen data.
    private func trace(_ stage: String, _ snapshot: PokiState) {
        let context = "phase=\(snapshot.phase.rawValue) step=\(snapshot.stepCount) batch=\(snapshot.batchInput?.action ?? 0) foreground=\(!outsidePoki())"
        guard lastTrace[stage] != context else { return }
        lastTrace[stage] = context
        AppLog.shared.add("activity", "\(stage) \(context)")
    }

    private func send(alert: AlertConfiguration?, critical: Bool) {
        trace(alert != nil ? "offered:alert" : "offered:snapshot", state)
        guard let id = activity?.id else { tally.withoutActivity += 1; trace("held:no-activity", state); return }
        if critical || alert != nil {
            worker?.cancel(); worker = nil
            progressGeneration &+= 1; progressQueued = false
            budget.spend(at: uptime())
            enqueue(content(), alert: alert)
            return
        }
        guard !progressQueued else { trace("held:coalesced", state); return }
        // A background callback with a token can publish the latest snapshot even if its sleeper
        // hasn't resumed. One passive slot reads the latest state at the head of the ordered tail.
        if outsidePoki(), budget.wait(at: uptime()) == 0 {
            worker?.cancel(); worker = nil
            budget.spend(at: uptime())
            enqueue(content(), alert: nil, progress: progressGeneration)
            return
        }
        guard worker == nil else { return }
        // Incoming progress updates the state under this worker; it never restarts its deadline.
        // Keep it OUT of the ordered tail until it can send, so an approval can pass it at once.
        let previous = tail
        workerTicket &+= 1
        let ticket = workerTicket
        worker = Task { [weak self, ticket] in
            // Every way out hands the slot back. One dropped send used to freeze progress for the
            // rest of the run, until a critical update happened to pass it.
            defer { if let self, self.workerTicket == ticket { self.worker = nil } }
            await previous?.value
            guard let self, !Task.isCancelled, self.activity?.id == id else { return }
            let wait = self.budget.wait(at: self.uptime())
            self.tally.longestWait = max(self.tally.longestWait, wait)
            if wait > 0 {
                self.trace("held:budget", self.state)
                try? await Task.sleep(for: .seconds(wait))
            }
            guard !Task.isCancelled else { return }
            self.budget.spend(at: self.uptime())
            self.enqueue(self.content(), alert: nil, progress: self.progressGeneration)
        }
    }

    /// A run keeps changing while Poki is not in front. Whenever the newest snapshot differs from the
    /// one the island received, push it again: a coalesced or dropped update can then never leave the
    /// card showing the first step until the person opens the chat.
    private func armHeartbeat() {
        guard heartbeat == nil else { return }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled, self.activity != nil else { return }
                self.beat()
            }
        }
    }

    private func beat() {
        guard outsidePoki(), Self.runPhases.contains(state.phase) else { return }
        guard let content = content(), content.state != lastDelivered else { return }
        trace("retry:heartbeat", state)
        send(alert: nil, critical: true)
    }

    /// Updates go out one after another, so an alert is never overtaken by an older update.
    private func enqueue(_ content: ActivityContent<PokiState>?, alert: AlertConfiguration?, infoTicket: UInt64? = nil, progress: UInt64? = nil) {
        guard let content, let activity else { return }
        if progress != nil { progressQueued = true }
        let previous = tail
        let queued = Date()
        tail = Task {
            await previous?.value
            guard self.activity?.id == activity.id else {
                // The activity was replaced: give the slot back so this ID's successor is not blocked.
                if progress != nil, progress == self.progressGeneration { self.progressQueued = false }
                return
            }
            var content = content
            if let progress {
                guard progress == self.progressGeneration else { return }
                self.progressQueued = false
                guard let latest = self.content() else { return }
                content = latest
            }
            defer {
                if let infoTicket, self.queuedInfo == infoTicket {
                    self.queuedInfo = nil
                    self.armChatAlert()
                }
            }
            if let infoTicket {
                let now = self.uptime(), newest = self.infoAlerts.ticket
                guard self.queuedInfo == infoTicket, self.canShowInfo, !self.sendingInput, self.state.batchInput == nil,
                      self.infoAlerts.take(newest, at: now), let latest = self.content() else { return }
                self.budget.spend(at: now)
                content = latest
            } else if content.state.chatPreview != nil {
                // A passive update too may have been queued unlocked before the phone was locked.
                let done = content.state.phase == .done && self.state.phase == .done && content.state.endedAt == self.state.endedAt
                guard (self.canShowInfo || done), let latest = self.content() else { return }
                content = latest
            }
            if content.state.phase == .question,
               self.state.phase != .question || self.state.question?.id != content.state.question?.id ||
               (content.state.question?.choiceToken != nil && self.state.question?.choiceToken != content.state.question?.choiceToken) { return }
            if content.state.phase == .approval,
               self.state.phase != .approval || self.state.approval?.id != content.state.approval?.id ||
               (content.state.approval?.expires ?? .distantPast) <= Date() {
                return
            }
            self.tally.sent += 1
            let began = Date()
            if let alert { await activity.update(content, alertConfiguration: alert) } else { await activity.update(content) }
            self.lastDelivered = content.state
            if self.activity?.id == activity.id { self.tally.answered += 1 }
            self.trace(alert == nil ? "delivered:snapshot-returned" : "delivered:alert-returned", content.state)
            let seconds = Date().timeIntervalSince(began)
            if alert != nil {
                // For the Activity Log: iOS opens the island for an alert, but not while Poki itself is in
                // front, and late if the update waited behind others.
                let state = switch UIApplication.shared.applicationState { case .active: "active"; case .inactive: "inactive"; default: "background" }
                AppLog.shared.add("activity", "alert sent with \(content.state.phase.rawValue) \(String(format: "%.1f", Date().timeIntervalSince(queued))) s after it was queued; \(activity.activityState); Poki \(state)")
            }
            guard seconds > 2 else { return }
            AppLog.shared.add("activity", "the update to \(content.state.phase.rawValue) step \(content.state.stepCount) took \(String(format: "%.1f", seconds)) s; \(activity.activityState)")
        }
    }

    /// ActivityKit refuses a state over 4 KB. Ours is far smaller, but long texts from an agent are cut
    /// so an update is never lost to size.
    private static func fittedState(_ original: PokiState) -> PokiState? {
        var state = original
        // Do not show choices for a shortened question; its missing qualification could change the answer.
        // If all original words and labels fit, the buttons keep their exact original indices.
        if state.question?.choices == nil || state.question?.choiceToken == nil {
            state.question?.choices = nil
            state.question?.choiceToken = nil
        }
        if state.phase == .working || state.phase.holdsApproval {
            state.headline = state.operationHeadline
        }
        if let approval = state.approval {
            state.approval?.summary = approval.lockScreenSummary
        }
        // The classifier uses these fields in the app; ActivityKit only needs the display data.
        state.approval?.session = nil
        state.approval?.intent = nil
        let encoder = JSONEncoder()
        func fits() -> Bool { (try? encoder.encode(state).count).map { $0 <= 3_500 } ?? false }
        if !fits() {
            // Leave room for ActivityKit's envelope. Limit UTF-8 bytes instead of Characters:
            // one extended grapheme can carry an arbitrary number of combining marks.
            func shortened(_ text: String, to limit: Int) -> String {
                var end = text.startIndex
                var remaining = limit
                while end < text.endIndex {
                    let next = text.index(after: end)
                    let length = text[end..<next].utf8.count
                    guard length <= remaining else { break }
                    remaining -= length
                    end = next
                }
                return String(text[..<end])
            }
            state.headline = shortened(state.headline, to: 160)
            state.result = state.result.map { shortened($0, to: 160) }
            state.task = state.task.map { shortened($0, to: 160) }
            if var plan = state.plan {
                plan.title = plan.title.map { shortened($0, to: 120) }
                plan.to = plan.to.map { shortened($0, to: 80) }
                plan.steps = plan.steps.map { shortened($0, to: 80) }
                state.plan = plan
            }
            if var approval = state.approval {
                approval.summary = shortened(approval.summary, to: 160)
                approval.reason = shortened(approval.reason, to: 120)
                approval.app = shortened(approval.app, to: 80)
                state.approval = approval
            }
            if var handoff = state.handoff {
                handoff.text = handoff.text.map { shortened($0, to: 160) }
                handoff.app = handoff.app.map { shortened($0, to: 80) }
                state.handoff = handoff
            }
            // A question with buttons stays intact until nonessential rich data has been removed.
            if state.question?.choices == nil, let text = state.question?.text { state.question?.text = shortened(text, to: 160) }
            if !fits() {
                // Keep the phase, timing and action identities if rich display data is too large.
                state.approval?.sourceSession = nil
                state.plan = nil
                state.failedSteps = nil
                state.event = nil
                state.app = nil
                state.caller = nil
                state.label = nil
                state.guide = nil
                state.result = nil
                state.task = nil
            }
        }
        if !fits(), state.question?.choices != nil {
            // A label is its exact answer at its original index. Never shorten, filter or reorder
            // choices to squeeze in buttons. Fall back to answering the unmodified question in chat.
            state.question?.choices = nil
            state.question?.choiceToken = nil
            if let text = state.question?.text { state.question?.text = Self.oneLine(text) }
        }
        if !fits() {
            // Escaping can expand even the shortened strings. Keep actionable identifiers intact.
            state.headline = ""
            state.approval?.app = ""
            state.approval?.summary = ""
            state.approval?.reason = ""
            state.handoff?.text = nil
            state.handoff?.app = nil
            state.question?.text = ""
        }
        return fits() ? state : nil
    }

    static let workingStaleInterval: TimeInterval = 600
    static let questionStaleInterval: TimeInterval = 1800

    func content() -> ActivityContent<PokiState>? {
        var snapshot = state
        if snapshot.chatPreview != nil {
            snapshot.thumbnailVersion = 0
            if !privatePreviewAvailable() {
                snapshot.chatPreview = String(activity: "Open Poki")
                snapshot.plan = nil
                snapshot.result = nil; snapshot.task = nil
            }
        }
        guard let state = Self.fittedState(snapshot) else {
            AppLog.shared.add("activity", "Live Activity state exceeds the payload budget")
            return nil
        }
        // An approval goes stale when it expires. A run goes stale after ten minutes without an
        // update, and a waiting question goes stale after thirty minutes if Poki was closed or
        // suspended so the Lock Screen does not keep showing an active question forever.
        let stale: Date?
        if let expires = state.approval?.expires {
            stale = expires
        } else if state.phase == .working {
            stale = Date.now.addingTimeInterval(Self.workingStaleInterval)
        } else if state.phase == .question {
            stale = Date.now.addingTimeInterval(Self.questionStaleInterval)
        } else {
            stale = nil
        }
        return ActivityContent(state: state, staleDate: stale, relevanceScore: state.approval == nil && state.handoff == nil && state.question == nil ? 50 : 100)
    }

    private static func shrink(_ data: Data, maxPixels: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}

/// A step from the agent never replaces an approval that is still waiting or being answered: the
/// phase stays until the approval itself ends. (dsh-mobile's AgentLiveActivityUpdatePolicy.)
enum ActivityUpdatePolicy {
    static func settle(_ incoming: inout PokiState, over current: PokiState) {
        if incoming.phase == .working, incoming.approval == nil, incoming.handoff == nil, incoming.question != nil {
            incoming.phase = .question
            return
        }
        guard current.phase.holdsApproval, incoming.phase == .working,
              let approval = incoming.approval, approval.id == current.approval?.id else { return }
        incoming.phase = current.phase
        incoming.decision = current.decision
    }
}

/// One slot for the newest event. A delayed ActivityKit operation, a foreground refresh or a
/// question can invalidate a ticket before it reaches the front of the ordered send queue.
struct ChatAlertWindow {
    private(set) var ticket: UInt64 = 0
    private var newest: TimeInterval?
    private var lastSent = -TimeInterval.infinity
    var pending: Bool { newest != nil }

    mutating func offer(at now: TimeInterval) {
        ticket &+= 1
        newest = now
    }

    func delay(at now: TimeInterval) -> TimeInterval {
        max(0, lastSent + 6 - now)
    }

    mutating func discard() { newest = nil }

    mutating func take(_ candidate: UInt64, at now: TimeInterval) -> Bool {
        guard let newest, candidate == ticket else { return false }
        guard now - newest <= 12 else { discard(); return false }
        guard now - lastSent >= 6 else { return false }
        discard()
        lastSent = now
        return true
    }
}

/// The update budget, a token bucket: two updates at once, then one a second. Critical updates
/// spend from it without waiting, so the plain ones after them wait their turn.
/// (esp32-iphone-agent's LiveActivityController rate limit.)
struct UpdateBudget {
    static let perSecond = 1.0
    static let burst = 2.0
    private var tokens = burst
    private var refilled: TimeInterval?

    /// Seconds from `now` until the next update may go out; 0 when one may go now.
    mutating func wait(at now: TimeInterval) -> TimeInterval {
        refill(at: now)
        return tokens >= 1 ? 0 : (1 - tokens) / Self.perSecond
    }

    mutating func spend(at now: TimeInterval) {
        refill(at: now)
        tokens = max(0, tokens - 1)
    }

    private mutating func refill(at now: TimeInterval) {
        if let refilled { tokens = min(Self.burst, tokens + (now - refilled) * Self.perSecond) }
        refilled = now
    }
}
