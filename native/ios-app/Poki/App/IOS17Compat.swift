import AppIntents
import SwiftUI

// What Poki takes from iOS 18, with a fallback so the same app runs on iOS 17.1 and later.

/// The roles of `defaultScrollAnchor`: iOS 18 splits it by role, iOS 17 has one anchor.
enum PokiAnchorRole { case alignment, sizeChanges, initialOffset }

extension View {
    /// A sheet as wide as a page; before iOS 18 the system's own size.
    @ViewBuilder func pageSheetSizing() -> some View {
        if #available(iOS 18, *) { presentationSizing(.page) } else { self }
    }

    @ViewBuilder func fittedSheetSizing() -> some View {
        if #available(iOS 18, *) { presentationSizing(.fitted) } else { self }
    }

    /// The scroll view's content height as iOS 18 reports it; nothing before.
    @ViewBuilder func pokiScrollContentHeight(_ action: @escaping (CGFloat) -> Void) -> some View {
        if #available(iOS 18, *) {
            onScrollGeometryChange(for: CGFloat.self) { geometry in
                ceil(geometry.contentSize.height + geometry.contentInsets.top)
            } action: { _, height in action(height) }
        } else {
            self
        }
    }

    /// A role's anchor on iOS 18. Before it, the one anchor only where `plainOn17` says so (it would
    /// override the bottom anchor of a chat).
    @ViewBuilder func pokiScrollAnchor(_ anchor: UnitPoint?, _ role: PokiAnchorRole, plainOn17: Bool = false) -> some View {
        if #available(iOS 18, *) {
            switch role {
            case .alignment: defaultScrollAnchor(anchor, for: .alignment)
            case .sizeChanges: defaultScrollAnchor(anchor, for: .sizeChanges)
            case .initialOffset: defaultScrollAnchor(anchor, for: .initialOffset)
            }
        } else if plainOn17 {
            defaultScrollAnchor(anchor)
        } else {
            self
        }
    }
}

/// A shortcut starts the microphone in the background only as an AudioRecordingIntent (iOS 18). On
/// iOS 17 Talk Here cannot, and opens Poki to talk instead.
@available(iOS 18.0, *)
extension TalkHereIntent: AudioRecordingIntent {}
