import SwiftUI

/// The preview's 10.8 s reading cycle. Sampling either end yields the same open, neutral eyes.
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

/// Never squeeze the body or move the phone. All moving pixels are inside two eye ellipses.
struct WorkingBearArtwork: View, Animatable {
    var open: String
    var lids: String
    var glancing: String
    var side: CGFloat
    var closure: Double
    var gaze: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(closure, gaze) }
        set { closure = newValue.first; gaze = newValue.second }
    }

    // The same normalized socket positions on all three sizes of the phone pose.
    private static let sockets = [CGRect(x: 0.2031, y: 0.3398, width: 0.2695, height: 0.2852),
                                  CGRect(x: 0.5195, y: 0.3672, width: 0.2578, height: 0.2891)]

    var body: some View {
        Image(open).resizable().interpolation(.high).frame(width: side, height: side)
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    ForEach(Self.sockets.indices, id: \.self) { i in
                        let r = Self.sockets[i]
                        let rect = CGRect(x: r.minX * side, y: r.minY * side, width: r.width * side, height: r.height * side)
                        let shut = min(1, max(0, closure))
                        let dark = max(0, (shut - 0.8) / 0.2)
                        ZStack {
                            patch(lids, rect)
                            patch(open, rect)
                                .overlay { patch(gaze < 0 ? glancing.replacingOccurrences(of: "Glance", with: "GlanceRight") : glancing, rect).opacity(min(1, abs(gaze))) }
                                .colorMultiply(Color(red: 1 - 0.74 * dark, green: 1 - 0.86 * dark, blue: 1 - 0.90 * dark))
                                .scaleEffect(x: 1, y: 1 - 0.93 * shut, anchor: UnitPoint(x: 0.5, y: 0.62))
                        }
                        .offset(x: rect.minX, y: rect.minY)
                    }
                }
                .frame(width: side, height: side, alignment: .topLeading)
            }
            .accessibilityHidden(true).allowsHitTesting(false)
    }

    private func patch(_ name: String, _ rect: CGRect) -> some View {
        Image(name).resizable().interpolation(.high)
            .frame(width: side, height: side)
            .offset(x: -rect.minX, y: -rect.minY)
            .frame(width: rect.width, height: rect.height, alignment: .topLeading)
            .clipShape(Ellipse())
    }
}
