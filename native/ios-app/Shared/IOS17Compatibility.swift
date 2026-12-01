import SwiftUI
import UIKit

// Preserve the native iOS 18 path; iOS 17 uses ScrollViewReader and observes its UIScrollView.
struct PokiScrollPosition {
    fileprivate var storage: Any?
    fileprivate var request = UUID()
    fileprivate var target: AnyHashable?
    fileprivate var anchor: UnitPoint?
    fileprivate var edge: Edge?

    init(edge: Edge? = nil) {
        self.edge = edge
        if #available(iOS 18, *) { storage = edge.map { ScrollPosition(edge: $0) } ?? ScrollPosition() }
    }
    init<ID: Hashable>(idType: ID.Type) {
        if #available(iOS 18, *) { storage = ScrollPosition(idType: idType) }
    }
    init<ID: Hashable>(id: ID, anchor: UnitPoint? = nil) {
        target = AnyHashable(id); self.anchor = anchor
        if #available(iOS 18, *) { storage = ScrollPosition(id: id, anchor: anchor) }
    }
    @available(iOS 18, *)
    fileprivate var native: ScrollPosition {
        get { storage as? ScrollPosition ?? ScrollPosition() }
        set { storage = newValue }
    }
    mutating func scrollTo(edge: Edge) {
        self.edge = edge; target = nil; request = UUID()
        if #available(iOS 18, *) { native.scrollTo(edge: edge) }
    }
    mutating func scrollTo<ID: Hashable>(id: ID, anchor: UnitPoint? = nil) {
        target = AnyHashable(id); self.anchor = anchor; edge = nil; request = UUID()
        if #available(iOS 18, *) { native.scrollTo(id: id, anchor: anchor) }
    }
}

struct PokiScrollGeometry {
    var contentOffset: CGPoint
    var contentSize: CGSize
    var containerSize: CGSize
    var contentInsets: EdgeInsets
    init(contentOffset: CGPoint, contentSize: CGSize, contentInsets: EdgeInsets, containerSize: CGSize) {
        self.contentOffset = contentOffset; self.contentSize = contentSize
        self.contentInsets = contentInsets; self.containerSize = containerSize
    }
    @MainActor init(_ view: UIScrollView) {
        contentOffset = view.contentOffset; contentSize = view.contentSize; containerSize = view.bounds.size
        let inset = view.adjustedContentInset
        contentInsets = EdgeInsets(top: inset.top, leading: inset.left, bottom: inset.bottom, trailing: inset.right)
    }
    @available(iOS 18, *)
    init(_ value: ScrollGeometry) {
        contentOffset = value.contentOffset; contentSize = value.contentSize
        containerSize = value.containerSize; contentInsets = value.contentInsets
    }
}

enum PokiScrollPhase: Equatable { case interacting, other }
struct PokiScrollContext { var geometry: PokiScrollGeometry }

enum PokiPresentationSizing { case page, fitted }
enum PokiScrollAnchorRole { case alignment, sizeChanges, initialOffset }

extension View {
    @ViewBuilder func pokiPresentationSizing(_ sizing: PokiPresentationSizing) -> some View {
        if #available(iOS 18, *) {
            switch sizing {
            case .page: presentationSizing(.page)
            case .fitted: presentationSizing(.fitted)
            }
        } else { self }
    }
    @ViewBuilder func pokiDefaultScrollAnchor(_ anchor: UnitPoint?, for role: PokiScrollAnchorRole) -> some View {
        if #available(iOS 18, *) {
            switch role {
            case .alignment: defaultScrollAnchor(anchor, for: .alignment)
            case .sizeChanges: defaultScrollAnchor(anchor, for: .sizeChanges)
            case .initialOffset: defaultScrollAnchor(anchor, for: .initialOffset)
            }
        } else {
            switch role {
            case .alignment, .initialOffset:
                if let anchor { defaultScrollAnchor(anchor) } else { self }
            case .sizeChanges:
                self // The iOS 17 chat follows content-size changes through the geometry bridge.
            }
        }
    }
    @ViewBuilder func pokiScrollPosition(_ position: Binding<PokiScrollPosition>) -> some View {
        if #available(iOS 18, *) {
            scrollPosition(Binding(get: { position.wrappedValue.native }, set: { position.wrappedValue.native = $0 }))
        } else {
            ScrollViewReader { proxy in
                self.background(PokiScrollObserver(position: position.wrappedValue))
                    .onAppear {
                        if let id = position.wrappedValue.target { proxy.scrollTo(id, anchor: position.wrappedValue.anchor) }
                    }
                    .onChange(of: position.wrappedValue.request) {
                        if let id = position.wrappedValue.target { proxy.scrollTo(id, anchor: position.wrappedValue.anchor) }
                    }
            }
        }
    }
    @ViewBuilder func pokiOnScrollGeometryChange<Value: Equatable>(for type: Value.Type, of transform: @escaping (PokiScrollGeometry) -> Value, action: @escaping (Value, Value) -> Void) -> some View {
        if #available(iOS 18, *) {
            onScrollGeometryChange(for: type, of: { transform(PokiScrollGeometry($0)) }, action: action)
        } else {
            modifier(PokiScrollGeometryModifier(transform: transform, action: action))
        }
    }
    @ViewBuilder func pokiOnScrollPhaseChange(_ action: @escaping (PokiScrollPhase, PokiScrollPhase, PokiScrollContext) -> Void) -> some View {
        if #available(iOS 18, *) {
            onScrollPhaseChange { old, new, context in
                action(old == .interacting ? .interacting : .other, new == .interacting ? .interacting : .other, PokiScrollContext(geometry: PokiScrollGeometry(context.geometry)))
            }
        } else {
            background(PokiScrollObserver(interacting: { action(.other, .interacting, PokiScrollContext(geometry: $0)) }))
        }
    }
}

private struct PokiScrollGeometryModifier<Value: Equatable>: ViewModifier {
    var transform: (PokiScrollGeometry) -> Value
    var action: (Value, Value) -> Void
    @State private var previous: Value?
    func body(content: Content) -> some View {
        content.background(PokiScrollObserver(changed: { geometry in
            let next = transform(geometry)
            let old = previous ?? next
            guard previous == nil || old != next else { return }
            previous = next; action(old, next)
        }))
    }
}

private struct PokiScrollObserver: UIViewRepresentable {
    var position: PokiScrollPosition? = nil
    var changed: ((PokiScrollGeometry) -> Void)? = nil
    var interacting: ((PokiScrollGeometry) -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView { UIView(frame: .zero) }
    func updateUIView(_ view: UIView, context: Context) {
        let owner = context.coordinator
        owner.changed = changed; owner.interacting = interacting
        DispatchQueue.main.async { [weak view] in
            guard let view else { return }
            owner.pendingPosition = position
            owner.attach(from: view)
            owner.applyPosition()
        }
    }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.detach() }
    @MainActor final class Coordinator: NSObject {
        weak var scroll: UIScrollView?
        var request: UUID?
        var pendingPosition: PokiScrollPosition?
        var changed: ((PokiScrollGeometry) -> Void)?
        var interacting: ((PokiScrollGeometry) -> Void)?
        var observations: [NSKeyValueObservation] = []
        func attach(from view: UIView) {
            guard scroll == nil else { return }
            func descendant(_ view: UIView) -> UIScrollView? {
                if let scroll = view as? UIScrollView { return scroll }
                for child in view.subviews { if let found = descendant(child) { return found } }
                return nil
            }
            var ancestor = view.superview
            while let candidate = ancestor {
                if let found = candidate as? UIScrollView { observe(found); return }
                ancestor = candidate.superview
            }
            var parent = view.superview
            while let candidate = parent {
                if let found = descendant(candidate) {
                    observe(found)
                    return
                }
                parent = candidate.superview
            }
        }
        private func observe(_ found: UIScrollView) {
            scroll = found
            observations = [found.observe(\.contentOffset, options: [.initial, .new]) { [weak self] _, _ in self?.emit() },
                            found.observe(\.contentSize, options: [.new]) { [weak self] _, _ in self?.emit() },
                            found.observe(\.bounds, options: [.new]) { [weak self] _, _ in self?.emit() }]
            found.panGestureRecognizer.addTarget(self, action: #selector(pan(_:)))
        }
        func applyPosition() {
            guard let position = pendingPosition, request != position.request, let scroll,
                  scroll.bounds.height > 0, scroll.contentSize.height > 0 else { return }
            request = position.request
            if let edge = position.edge {
                let y = edge == .bottom ? max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom) : -scroll.adjustedContentInset.top
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
            }
        }
        nonisolated func emit() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let scroll else { return }
                applyPosition()
                changed?(PokiScrollGeometry(scroll))
            }
        }
        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began || gesture.state == .changed, let scroll { interacting?(PokiScrollGeometry(scroll)) }
        }
        func detach() {
            scroll?.panGestureRecognizer.removeTarget(self, action: #selector(pan(_:)))
            observations.removeAll(); scroll = nil
        }
    }
}
