import SwiftUI
import UIKit

// iOS 18's ScrollPosition, ScrollGeometry and scroll phase, with an iOS 17 fallback that reads and
// moves the UIScrollView under the SwiftUI ScrollView.

/// Where a scroll view stands or should go: `ScrollPosition` on iOS 18, a request the fallback carries out on iOS 17.
struct PokiScrollPosition {
    fileprivate var storage: Any?
    fileprivate var serial = 0
    fileprivate var edge: Edge?
    fileprivate var target: AnyHashable?
    fileprivate var anchor: UnitPoint?

    init(edge: Edge? = nil) {
        self.edge = edge
        if #available(iOS 18, *) { storage = edge.map { ScrollPosition(edge: $0) } ?? ScrollPosition() }
    }

    init<ID: Hashable>(idType: ID.Type) {
        if #available(iOS 18, *) { storage = ScrollPosition(idType: idType) }
    }

    init<ID: Hashable>(id: ID, anchor: UnitPoint? = nil) {
        target = AnyHashable(id)
        self.anchor = anchor
        if #available(iOS 18, *) { storage = ScrollPosition(id: id, anchor: anchor) }
    }

    @available(iOS 18, *)
    fileprivate var native: ScrollPosition {
        get { storage as? ScrollPosition ?? ScrollPosition() }
        set { storage = newValue }
    }

    /// Keep the transcript aligned while following new rows. The legacy scroll view calculates its own inset-adjusted end.
    mutating func scrollToBottom(y: CGFloat?) {
        if #available(iOS 18, *) {
            if let y { native.scrollTo(x: 0, y: y) }
        } else {
            scrollTo(edge: .bottom)
        }
    }

    mutating func scrollTo(edge: Edge) {
        self.edge = edge
        target = nil
        serial += 1
        if #available(iOS 18, *) { native.scrollTo(edge: edge) }
    }

    mutating func scrollTo<ID: Hashable>(id: ID, anchor: UnitPoint? = nil) {
        target = AnyHashable(id)
        self.anchor = anchor
        edge = nil
        serial += 1
        if #available(iOS 18, *) { native.scrollTo(id: id, anchor: anchor) }
    }
}

/// The scroll view's geometry as `ScrollGeometry` gives it, for iOS 17 too.
struct PokiScrollGeometry {
    var contentOffset: CGPoint
    var contentSize: CGSize
    var containerSize: CGSize
    var contentInsets: EdgeInsets

    @available(iOS 18, *)
    init(_ geometry: ScrollGeometry) {
        contentOffset = geometry.contentOffset
        contentSize = geometry.contentSize
        containerSize = geometry.containerSize
        contentInsets = geometry.contentInsets
    }

    /// The container is what is left inside the insets, as `ScrollGeometry` reports it.
    @MainActor
    fileprivate init(_ scroll: UIScrollView) {
        let inset = scroll.adjustedContentInset
        contentOffset = scroll.contentOffset
        contentSize = scroll.contentSize
        containerSize = CGSize(width: max(0, scroll.bounds.width - inset.left - inset.right),
                               height: max(0, scroll.bounds.height - inset.top - inset.bottom))
        contentInsets = EdgeInsets(top: inset.top, leading: inset.left, bottom: inset.bottom, trailing: inset.right)
    }
}

enum PokiScrollPhase: Equatable { case interacting, other }

struct PokiScrollContext { var geometry: PokiScrollGeometry }

extension View {
    /// iOS 18's scroll position; on iOS 17 a ScrollViewReader plus the UIScrollView under the scroll view.
    @ViewBuilder func pokiScrollPosition(_ position: Binding<PokiScrollPosition>) -> some View {
        if #available(iOS 18, *) {
            scrollPosition(Binding(get: { position.wrappedValue.native }, set: { position.wrappedValue.native = $0 }))
        } else {
            modifier(PokiLegacyScrollPosition(position: position))
        }
    }

    @ViewBuilder func pokiOnScrollGeometryChange<Value: Equatable>(
        for type: Value.Type,
        of transform: @escaping (PokiScrollGeometry) -> Value,
        action: @escaping (Value, Value) -> Void
    ) -> some View {
        if #available(iOS 18, *) {
            onScrollGeometryChange(for: type, of: { transform(PokiScrollGeometry($0)) }, action: action)
        } else {
            modifier(PokiLegacyScrollGeometry(transform: transform, action: action))
        }
    }

    @ViewBuilder func pokiOnScrollPhaseChange(_ action: @escaping (PokiScrollPhase, PokiScrollPhase, PokiScrollContext) -> Void) -> some View {
        if #available(iOS 18, *) {
            onScrollPhaseChange { old, new, context in
                action(old == .interacting ? .interacting : .other,
                       new == .interacting ? .interacting : .other,
                       PokiScrollContext(geometry: PokiScrollGeometry(context.geometry)))
            }
        } else {
            modifier(PokiLegacyScrollPhase(action: action))
        }
    }
}

/// Finds the UIScrollView under a SwiftUI ScrollView, reports its geometry and moves it (iOS 17 only).
@MainActor
private final class PokiScrollHandle: NSObject {
    var geometry: ((PokiScrollGeometry) -> Void)?
    var interacting: ((PokiScrollGeometry) -> Void)?
    private weak var scroll: UIScrollView?
    private var observations: [NSKeyValueObservation] = []
    private var pending: Edge?
    private var scheduled = false
    private var retrying = false

    func attach(from view: UIView) {
        guard scroll == nil else { return }
        guard let found = Self.scrollView(under: view) else { retry(view); return }
        scroll = found
        func watch<Value>(_ path: KeyPath<UIScrollView, Value>) -> NSKeyValueObservation {
            found.observe(path) { [weak self] _, _ in Task { @MainActor in self?.schedule() } }
        }
        observations = [watch(\.contentOffset), watch(\.contentSize), watch(\.bounds), watch(\.contentInset)]
        found.panGestureRecognizer.addTarget(self, action: #selector(pan(_:)))
        report()
    }

    /// The hierarchy may not be laid out yet: look again a few times.
    private func retry(_ view: UIView) {
        guard !retrying else { return }
        retrying = true
        Task { @MainActor [weak self, weak view] in
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, let view else { return }
                if self.scroll != nil { break }
                self.attach(from: view)
                if self.scroll != nil { break }
            }
            self?.retrying = false
        }
    }

    @objc private func pan(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began, let scroll else { return }
        interacting?(PokiScrollGeometry(scroll))
    }

    func go(_ edge: Edge) {
        pending = edge
        flush()
    }

    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            self?.scheduled = false
            self?.report()
        }
    }

    private func report() {
        guard let scroll else { return }
        flush()
        geometry?(PokiScrollGeometry(scroll))
    }

    /// A scroll to an edge waits until the scroll view has a size and content.
    private func flush() {
        guard let edge = pending, let scroll, scroll.bounds.height > 0, scroll.contentSize.height > 0 else { return }
        pending = nil
        let inset = scroll.adjustedContentInset
        let top = -inset.top
        let y: CGFloat
        switch edge {
        case .top: y = top
        case .bottom: y = max(top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
        default: return
        }
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
    }

    /// The probe sits in the scroll view's background, so the scroll view is the biggest one that fits
    /// inside the probe's frame; SwiftUI keeps every UIKit view of a page near each other.
    private static func scrollView(under probe: UIView) -> UIScrollView? {
        guard probe.window != nil else { return nil }
        let area = probe.convert(probe.bounds, to: nil).insetBy(dx: -2, dy: -2)
        func collect(_ view: UIView, into list: inout [UIScrollView]) {
            if let scroll = view as? UIScrollView { list.append(scroll) }
            for child in view.subviews { collect(child, into: &list) }
        }
        var level = probe.superview
        while let current = level {
            var found: [UIScrollView] = []
            collect(current, into: &found)
            let inside = found.filter { $0.window != nil && area.contains($0.convert($0.bounds, to: nil)) }
            if let best = inside.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) { return best }
            level = current.superview
        }
        return nil
    }
}

private struct PokiScrollProbe: UIViewRepresentable {
    let handle: PokiScrollHandle
    var geometry: ((PokiScrollGeometry) -> Void)? = nil
    var interacting: ((PokiScrollGeometry) -> Void)? = nil

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        handle.geometry = geometry
        handle.interacting = interacting
        handle.attach(from: view)
    }
}

private struct PokiLegacyScrollPosition: ViewModifier {
    @Binding var position: PokiScrollPosition
    @State private var handle = PokiScrollHandle()

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .background(PokiScrollProbe(handle: handle))
                // The starting place by id; the bottom a chat opens at is the scroll anchor's.
                .onAppear { if position.serial == 0 { move(proxy) } }
                .onChange(of: position.serial) { move(proxy) }
        }
    }

    private func move(_ proxy: ScrollViewProxy) {
        if let target = position.target {
            proxy.scrollTo(target, anchor: position.anchor)
        } else if let edge = position.edge, position.serial > 0 {
            handle.go(edge)
        }
    }
}

private struct PokiLegacyScrollGeometry<Value: Equatable>: ViewModifier {
    var transform: (PokiScrollGeometry) -> Value
    var action: (Value, Value) -> Void
    @State private var handle = PokiScrollHandle()
    @State private var last: Value?

    func body(content: Content) -> some View {
        content.background(PokiScrollProbe(handle: handle, geometry: { geometry in
            let next = transform(geometry)
            // The first reading only sets the starting point, as iOS 18 calls back on changes.
            guard let old = last else { last = next; return }
            guard old != next else { return }
            last = next
            action(old, next)
        }))
    }
}

private struct PokiLegacyScrollPhase: ViewModifier {
    var action: (PokiScrollPhase, PokiScrollPhase, PokiScrollContext) -> Void
    @State private var handle = PokiScrollHandle()

    func body(content: Content) -> some View {
        content.background(PokiScrollProbe(handle: handle, interacting: { geometry in
            action(.other, .interacting, PokiScrollContext(geometry: geometry))
        }))
    }
}
