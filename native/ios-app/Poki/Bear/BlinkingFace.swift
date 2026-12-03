import SwiftUI
import UIKit

/// The 10.8 s reading cycle the owner approved on 2026-12-03: three blinks, unevenly spaced, and a
/// gaze that rarely moves. Sampling either end of the cycle gives the same open, forward eyes, so a
/// face that reconnects never starts mid-blink.
enum FocusBeat {
    static let duration = 10.8
    static let starts = [1.12, 4.58, 7.55]
    static let close = 0.060, heldUntil = 0.083, end = 0.190

    static func smooth(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        return x * x * (3 - 2 * x)
    }

    static func blink(_ elapsed: Double) -> Double {
        guard elapsed > 0, elapsed < end else { return 0 }
        if elapsed < close { return smooth(elapsed / close) }
        return 1 - smooth((elapsed - heldUntil) / (end - heldUntil))
    }

    // (start, duration, target). Between marks the pupils stay put.
    static let glances: [(at: Double, span: Double, target: Double)] = [
        (0.54, 0.13, 0.8), (1.46, 0.16, 0.28), (2.40, 0.16, -0.46), (3.18, 0.14, 0),
        (5.30, 0.15, 1), (6.28, 0.15, 0.14), (7.15, 0.14, 0), (8.83, 0.15, -0.46), (9.61, 0.17, 0)
    ]

    static func sample(at time: Double) -> (closure: Double, gaze: Double) {
        let t = max(time, 0).truncatingRemainder(dividingBy: duration)
        var gaze = 0.0
        for mark in glances {
            if t < mark.at { break }
            gaze += (mark.target - gaze) * smooth((t - mark.at) / mark.span)
        }
        return (starts.reduce(0) { max($0, blink(t - $1)) }, gaze)
    }
}

/// The bear's face for Poki's state, alive: it blinks every few seconds, now and then twice, and
/// gives a small hop when its state changes (ESP-468). It fills the square it is given.
///
/// It is drawn from the bear's cutouts. Each face with open eyes has a copy with both eyes, white and
/// pupil, filled with the face's own colour (PokiBearLids-<face>.png, made by scripts/make-bear-blink.py),
/// and the eyes of the cutout are laid back over it, so the whole eye is squeezed shut. A shut eye is
/// a thin line on the face, as the sleeping face's, not a line across a white disc. When the
/// three-dimensional bear arrives (ESP-319), its rendering takes the place of this view: Poki's
/// picture in the top bar and in the flight from the home page draw nothing else.
/// With Reduce Motion it neither blinks nor hops.
struct BlinkingFace: View {
    var mood: PokiMood
    /// The square's side. Given, not measured: measured inside the flight to the top bar, the bear
    /// lagged a beat behind its circle.
    var side: CGFloat
    var chatPace = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.coveredByDrawer) private var drawerCovered
    @Environment(\.bearCovered) private var bearCovered
    @Environment(\.scenePhase) private var scenePhase
    @Environment(ChatModel.self) private var chat: ChatModel?
    @State private var hop = 0

    var body: some View {
        let pace = FacePace(chat: chatPace, mood: mood, answering: chatPace && mood == .thinking && chat?.waitingQuestion != nil)
        let face = pace == .waiting && mood == .thinking ? PokiMood.needsYou : mood
        let active = scenePhase == .active && !reduceMotion && !drawerCovered && !(chatPace && bearCovered)
        let canHop = active && (pace == .setup || pace == .chat)
        Group {
            if active {
                // Separate state storage: a cancelled blink cannot write into the next face.
                MovingEyes(mood: face, side: side, pace: pace).id(mood).id(pace)
            } else if let cutout = PokiMood.cutout(face, small: true) {
                Image(uiImage: cutout).resizable().interpolation(.high)
            }
        }
        .frame(width: side, height: side)
        .animation(nil, value: face)
        .keyframeAnimator(initialValue: 1.0, trigger: hop) { content, scale in
            content.scaleEffect(canHop ? scale : 1, anchor: .bottom)
        } keyframes: { _ in
            CubicKeyframe(chatPace ? 0.94 : 0.9, duration: chatPace ? 0.06 : 0.09)
            SpringKeyframe(1.0, duration: chatPace ? 0.18 : 0.4,
                           spring: .bouncy(duration: chatPace ? 0.18 : 0.4, extraBounce: chatPace ? 0.08 : 0.2))
        }
        .onChange(of: mood) { if canHop { hop += 1 } }
        .accessibilityHidden(true)
    }
}

enum FacePace: Hashable {
    case setup, chat, working, waiting

    init(chat: Bool, mood: PokiMood, answering: Bool) {
        if !chat { self = .setup }
        else if mood == .onYourPhone { self = .working }
        else if mood == .needsYou || mood == .yourTurn || (mood == .thinking && answering) { self = .waiting }
        else { self = .chat }
    }
}

private struct MovingEyes: View {
    let mood: PokiMood
    let side: CGFloat
    let pace: FacePace
    @State private var shut = 0.0
    @State private var gaze = 0.0

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let eyes = BearEyes.table[mood], let lids = BearEyes.lids(mood), let face = PokiMood.cutout(mood, small: true) {
                Image(uiImage: lids).resizable().interpolation(.high)
                ForEach(eyes.indices, id: \.self) { i in
                    let eye = eyes[i]
                    // Working looks down at the phone, and now and then across it. The socket keeps
                    // its place; only the face inside it drifts, by the 1.4% the owner approved.
                    let drift = pace == .working
                        ? CGSize(width: gaze * side * 0.014, height: max(0, gaze) * side * 0.006)
                        : .zero
                    ZStack(alignment: .topLeading) {
                        Image(uiImage: face).resizable().interpolation(.high)
                            .frame(width: side, height: side)
                            .offset(x: drift.width, y: drift.height)
                    }
                    .frame(width: side, height: side, alignment: .topLeading)
                    .mask(alignment: .topLeading) {
                        Ellipse().frame(width: eye.width * side, height: eye.height * side)
                            .offset(x: eye.minX * side, y: eye.minY * side)
                    }
                    // The lids close toward the lower part of the eye, as the sleeping face's do.
                    .modifier(EyeShut(shut: shut, anchor: UnitPoint(x: eye.midX, y: eye.minY + eye.height * 0.62)))
                }
            } else if let face = PokiMood.cutout(mood, small: true) {
                Image(uiImage: face).resizable().interpolation(.high)
            }
        }
        .frame(width: side, height: side)
        .task { await animateEyes() }
    }

    @MainActor private func animateEyes() async {
        guard !Task.isCancelled, BearEyes.table[mood] != nil else { return }
        withAnimation(nil) { shut = 0; gaze = 0 }
        do {
            switch pace {
            case .working, .waiting: try await playFocus()
            case .chat, .setup: try await idleBlink()
            }
        } catch { /* The face disappeared or was replaced. */ }
    }

    @MainActor private func playFocus() async throws {
        let clock = ContinuousClock()
        var start = clock.now
        let beats = pace == .waiting ? ChatEyes.attend : ChatEyes.read
        repeat {
            for beat in beats {
                let deadline = start + .milliseconds(beat.at)
                try await clock.sleep(until: deadline, tolerance: .milliseconds(1))
                try Task.checkCancellation()
                let remaining = clock.now.duration(to: deadline + .milliseconds(beat.span)) / .seconds(1)
                // Cubic smoothstep, as in the motion study. Never stretch a late event into the next one.
                let curve: Animation? = remaining > 0 ? .timingCurve(1.0 / 3, 0, 2.0 / 3, 1, duration: remaining) : nil
                withAnimation(curve) {
                    switch beat.target {
                    case .lid(let value): shut = value
                    case .gaze(let value): gaze = value
                    }
                }
            }
            // Don't replay missed cycles after a long stall on the main thread.
            start = max(start + ChatEyes.period, clock.now)
        } while pace == .working
    }

    @MainActor private func idleBlink() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(Double.random(in: pace == .chat ? 2.2...4.4 : 2.5...5.5)))
            for _ in 0..<(Int.random(in: 0..<4) == 0 ? 2 : 1) {
                try Task.checkCancellation()
                withAnimation(.easeIn(duration: 0.07)) { shut = 1 }
                try await Task.sleep(for: .milliseconds(90))
                try Task.checkCancellation()
                withAnimation(.easeOut(duration: 0.13)) { shut = 0 }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}

enum ChatEyes {
    enum Target: Equatable { case lid(Double), gaze(Double) }
    typealias Beat = (at: Int, span: Int, target: Target)
    static let period = Duration.seconds(FocusBeat.duration)

    private static func blink(at start: Int) -> [Beat] {
        [(start, Int((FocusBeat.close * 1000).rounded()), .lid(1)),
         (start + Int((FocusBeat.heldUntil * 1000).rounded()), Int(((FocusBeat.end - FocusBeat.heldUntil) * 1000).rounded()), .lid(0))]
    }

    static let attend = blink(at: 60)
    // The chat wakes only for a gaze change or a lid transition, never to redraw a fixation.
    static let read: [Beat] = {
        let glances: [Beat] = FocusBeat.glances.map { (Int(($0.at * 1000).rounded()), Int(($0.span * 1000).rounded()), .gaze($0.target)) }
        let lids = FocusBeat.starts.flatMap { blink(at: Int(($0 * 1000).rounded())) }
        return (glances + lids).sorted { $0.at < $1.at }
    }()
}

/// One eye closing: squeezed toward its anchor, and over the last few frames darkened to the brown
/// of the sleeping face's line, so the shut eye is a brown line, not a white sliver with the pupil in it.
/// Animatable, so the colour follows each frame of the blink.
private struct EyeShut: ViewModifier, Animatable {
    var shut: Double
    var anchor: UnitPoint
    var animatableData: Double {
        get { shut }
        set { shut = newValue }
    }

    func body(content: Content) -> some View {
        // The pupils' and the sleeping line's brown: rgb(65, 34, 25).
        let dark = max(0, (shut - 0.85) / 0.15)
        content
            .colorMultiply(Color(red: 1 - 0.745 * dark, green: 1 - 0.867 * dark, blue: 1 - 0.902 * dark))
            .scaleEffect(x: 1, y: 1 - 0.92 * shut, anchor: anchor)
    }
}

/// Where the eyes are on each face with open eyes, as fractions of the cutout's side (the rectangle of
/// the ellipse that holds each eye's white and pupil), and the pictures with them filled. The table is
/// printed by scripts/make-bear-blink.py.
enum BearEyes {
    static func lids(_ mood: PokiMood) -> UIImage? { UIImage(named: "PokiBearLids-\(mood.rawValue)") }

    static let table: [PokiMood: [CGRect]] = [
        .hello: [CGRect(x: 0.1562, y: 0.3555, width: 0.2734, height: 0.2852), CGRect(x: 0.4648, y: 0.3281, width: 0.2617, height: 0.2852)],
        .ready: [CGRect(x: 0.1875, y: 0.3398, width: 0.2852, height: 0.3008), CGRect(x: 0.5195, y: 0.3438, width: 0.2812, height: 0.3047)],
        .thinking: [CGRect(x: 0.2031, y: 0.2734, width: 0.2734, height: 0.2852), CGRect(x: 0.5195, y: 0.3672, width: 0.2656, height: 0.2773)],
        .onYourPhone: [CGRect(x: 0.2031, y: 0.3398, width: 0.2695, height: 0.2852), CGRect(x: 0.5195, y: 0.3672, width: 0.2578, height: 0.2891)],
        .checking: [CGRect(x: 0.1953, y: 0.3438, width: 0.3086, height: 0.3242), CGRect(x: 0.5273, y: 0.4180, width: 0.2539, height: 0.2852)],
        .needsYou: [CGRect(x: 0.1641, y: 0.3750, width: 0.2578, height: 0.2734), CGRect(x: 0.4609, y: 0.3828, width: 0.2461, height: 0.2695)],
        .tripped: [CGRect(x: 0.2227, y: 0.4023, width: 0.2695, height: 0.2695), CGRect(x: 0.5078, y: 0.4336, width: 0.2422, height: 0.2539)],
        .cantReach: [CGRect(x: 0.2383, y: 0.4453, width: 0.2695, height: 0.2461), CGRect(x: 0.5078, y: 0.3945, width: 0.2500, height: 0.2539)],
        .listening: [CGRect(x: 0.1562, y: 0.3086, width: 0.2539, height: 0.2539), CGRect(x: 0.4258, y: 0.3828, width: 0.2500, height: 0.2656)],
        .speaking: [CGRect(x: 0.1758, y: 0.3281, width: 0.2812, height: 0.2930), CGRect(x: 0.4883, y: 0.3398, width: 0.2578, height: 0.2852)],
    ]
}
