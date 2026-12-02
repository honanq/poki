// The home page's suggestion rows: a row that goes by on its own, slowly and without an end, and that
// a finger stops, moves and flicks as it does any scroll view, because it is one (ESP-340, the owner:
// "it has to scroll, sideways, not too fast, but it must be smooth").
//
// Two things here follow nainamaharjan/MarqueeSwiftUI (commit 0b877e64, MarqueeSwiftUI/MarqueeView.swift,
// MIT License, Copyright (c) 2024 nainamaharjan; see THIRD_PARTY_NOTICES.md): the row moves by the
// time that really passed since the last frame, its speed easing toward where it should be
// (`velocity += (target - velocity) * delta * 3`), and the content is laid out several times over
// while the position wraps by one content's width, so there is no seam and no repeating animation
// that jumps where it starts again. That file was first carried over whole and measured in the
// simulator. By itself the row moved evenly; under a finger it followed for about a second and then
// stood still while the finger went on, inside the home page's own scroll view. So the touch is the
// system's here: a `UIScrollView` holds the pills, which gives the stop on touch, the following, the
// flick and the difference between a tap and a drag as every scroll view has them. Folding the
// position back by whole copies while it scrolls keeps the row endless.
//
// What moves the row on its own is a transform on the content, set once a display frame from a
// `CADisplayLink`: a transform is not rounded to whole pixels, so 18 points a second is an even
// glide and not a step every few frames. The scroll view's own position is left to the finger.
import SwiftUI
import UIKit

struct Marquee<Content: View>: View {
    @Environment(\.pokiGlassDeferred) private var glassDeferred
    /// Points a second: positive moves the row to the left, negative to the right.
    var speed: Double
    var spacing: CGFloat = 8
    /// How far along its content the row starts.
    var start: CGFloat = 0
    /// Points over which each end of the row fades out; 0 cuts it at its edges.
    var edgeFade: CGFloat = 0
    /// Goes by itself. False (Reduce Motion, Low Power Mode, the keyboard up) lets it come to rest; a
    /// finger still moves it.
    var running = true
    /// The page is in front. Otherwise the clock stops.
    var active = true
    /// Endless. False draws the content once, as a plain row that scrolls (VoiceOver reads each thing once).
    var loops = true
    /// Stands still at once, as under a finger, while something lifted from it is open (a pill's menu).
    var stopped = false
    /// Optional content key so unrelated SwiftUI updates do not recreate the hosted strip mid-scroll.
    var signature: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        // Always return AnyView here so SwiftUI on iOS 17 never synthesizes a deeply nested
        // `_ConditionalContent<ModernMarqueeRepresentable<Content>, LegacySwiftUIMarquee>`
        // generic metadata type inside HomePage/ChatView on launch.
        if #available(iOS 18, *) {
            return AnyView(ModernMarqueeRepresentable(
                speed: speed, spacing: spacing, start: start, edgeFade: edgeFade,
                running: running, active: active, loops: loops, stopped: stopped,
                signature: signature, glassDeferred: glassDeferred, content: content
            ))
        } else {
            return AnyView(LegacySwiftUIMarquee(
                speed: speed, spacing: spacing, start: start, edgeFade: edgeFade,
                running: running, active: active, loops: loops, stopped: stopped,
                content: AnyView(content)
            ))
        }
    }
}

/// Pure SwiftUI infinite marquee for iOS 17: avoids UIKit UIViewRepresentable + UIHostingController
/// sizing/gesture stalls on iOS 17 by measuring one strip via GeometryReader, repeating enough copies,
/// driving sub-pixel auto-scroll with an `@Observable` CADisplayLink driver (no state mutation inside
/// view body), and handling finger drag + momentum directly with high-priority DragGesture.
@MainActor
@Observable
final class LegacyMarqueeDriver {
    var offset: Double = 0
    var isDragging = false

    @ObservationIgnored var period: Double = 0
    @ObservationIgnored var speed: Double = 0
    @ObservationIgnored var running = true { didSet { updateLink() } }
    @ObservationIgnored var active = true { didSet { updateLink() } }
    @ObservationIgnored var loops = true { didSet { updateLink() } }
    @ObservationIgnored var stopped = false

    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var lastTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var velocity: Double = 0
    @ObservationIgnored private var momentum: Double = 0
    @ObservationIgnored private var dragBaseOffset: Double?
    @ObservationIgnored private var resumeAt: CFTimeInterval = 0
    @ObservationIgnored private var initializedStart = false
    @ObservationIgnored private var attached = false

    private final class DisplayTarget: NSObject {
        weak var driver: LegacyMarqueeDriver?
        init(_ driver: LegacyMarqueeDriver) { self.driver = driver }
        @objc func tick(_ link: CADisplayLink) {
            MainActor.assumeIsolated { driver?.tick(link) }
        }
    }

    func attach() {
        attached = true
        guard link == nil else { updateLink(); return }
        let displayLink = CADisplayLink(target: DisplayTarget(self), selector: #selector(DisplayTarget.tick(_:)))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink.add(to: .main, forMode: .common)
        link = displayLink
        updateLink()
    }

    func detach() {
        attached = false
        link?.invalidate()
        link = nil
        lastTimestamp = 0
    }

    func setPeriod(_ newPeriod: Double, initialStart: Double) {
        guard newPeriod > 0 else { return }
        period = newPeriod
        if !initializedStart {
            initializedStart = true
            offset = wrapped(initialStart)
        } else {
            offset = wrapped(offset)
        }
        updateLink()
    }

    func dragChanged(translationWidth: CGFloat, translationHeight: CGFloat) {
        if dragBaseOffset == nil {
            guard abs(translationWidth) >= abs(translationHeight) * 0.7 else { return }
            dragBaseOffset = offset
            isDragging = true
            velocity = 0
            momentum = 0
            updateLink()
        }
        guard let base = dragBaseOffset else { return }
        offset = wrapped(base - Double(translationWidth))
    }

    func dragEnded(translationWidth: CGFloat, predictedEndWidth: CGFloat) {
        guard dragBaseOffset != nil else { return }
        dragBaseOffset = nil
        isDragging = false
        let extra = Double(predictedEndWidth - translationWidth)
        momentum = max(-1400, min(1400, -extra * 3.5))
        resumeAt = CACurrentMediaTime() + MarqueeScrollView.rest
        updateLink()
    }

    func wrapped(_ value: Double) -> Double {
        guard period > 0 else { return value }
        var x = value.truncatingRemainder(dividingBy: period)
        if x < 0 { x += period }
        return x
    }

    private func updateLink() {
        guard let link else { return }
        let needed = attached && active && loops && (running || abs(velocity) > 0.05 || abs(momentum) > 4 || isDragging)
        if link.isPaused != !needed {
            link.isPaused = !needed
            lastTimestamp = 0
        }
    }

    private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let dt = lastTimestamp > 0 ? min(max(0, now - lastTimestamp), 0.1) : 0
        lastTimestamp = now
        guard loops, period > 0, dt > 0 else { return }
        step(dt: dt, now: now)
    }

    func step(dt: Double, now: CFTimeInterval) {
        guard loops, period > 0, dt > 0 else { return }
        if isDragging || stopped {
            velocity = 0
            momentum = 0
            return
        }
        if abs(momentum) > 4 {
            offset = wrapped(offset + momentum * dt)
            momentum *= exp(-dt * 4.5)
            if abs(momentum) <= 4 {
                momentum = 0
                if !running { updateLink() }
            }
            return
        }
        let target = (running && now >= resumeAt) ? speed : 0
        velocity += (target - velocity) * dt * 3
        if target == 0, abs(velocity) <= 0.05 {
            velocity = 0
            if !running { updateLink() }
            return
        }
        offset = wrapped(offset + velocity * dt)
    }

    isolated deinit {
        link?.invalidate()
    }
}

struct LegacySwiftUIMarquee: View {
    var speed: Double
    var spacing: CGFloat
    var start: CGFloat
    var edgeFade: CGFloat
    var running: Bool
    var active: Bool
    var loops: Bool
    var stopped: Bool
    var content: AnyView

    @State private var driver = LegacyMarqueeDriver()
    @State private var singleWidth: CGFloat = 0
    @State private var stripHeight: CGFloat = 48

    private var period: Double {
        singleWidth > 0 ? Double(singleWidth + spacing) : 0
    }

    private var copyCount: Int {
        guard loops, period > 0 else { return 1 }
        let visible = max(Double(UIScreen.main.bounds.width), 390)
        return max(3, min(6, Int(((visible + Double(spacing)) / period).rounded(.up)) + 2))
    }

    var body: some View {
        if !loops {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: spacing) { content }
                    .padding(.horizontal, 20)
            }
            .frame(height: max(48, stripHeight))
        } else {
            // Keep the marquee's own layout width strictly bounded to its parent container width
            // (`Color.clear` fills only the proposed viewport width), and draw the wider repeated
            // strip inside an `.overlay(alignment: .leading)` so `.fixedSize()` can NEVER expand
            // the enclosing HomePage / ChatView ZStack width.
            // Reading `driver.offset` is isolated inside `LegacyMarqueeStrip` so 60Hz ticks do NOT
            // re-evaluate the parent view, probe GeometryReaders, or edgeMask every frame.
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: max(48, stripHeight))
                .overlay(alignment: .leading) {
                    LegacyMarqueeStrip(
                        driver: driver,
                        spacing: spacing,
                        start: start,
                        period: period,
                        copyCount: copyCount,
                        content: content,
                        onMeasure: recordSize
                    )
                }
                .contentShape(Rectangle())
                .clipped()
                .mask(edgeMask)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 8, coordinateSpace: .local)
                        .onChanged { value in
                            driver.dragChanged(translationWidth: value.translation.width, translationHeight: value.translation.height)
                        }
                        .onEnded { value in
                            driver.dragEnded(translationWidth: value.translation.width, predictedEndWidth: value.predictedEndTranslation.width)
                        }
                )
                .onAppear {
                    syncDriver()
                    driver.attach()
                }
                .onDisappear { driver.detach() }
                .onChange(of: speed) { _, _ in syncDriver() }
                .onChange(of: running) { _, _ in syncDriver() }
                .onChange(of: active) { _, _ in syncDriver() }
                .onChange(of: loops) { _, _ in syncDriver() }
                .onChange(of: stopped) { _, _ in syncDriver() }
        }
    }

    @ViewBuilder private var edgeMask: some View {
        if edgeFade > 0 {
            HStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: edgeFade)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: edgeFade)
            }
        } else {
            Color.black
        }
    }

    private func syncDriver() {
        driver.speed = speed
        driver.running = running
        driver.active = active
        driver.loops = loops
        driver.stopped = stopped
    }

    private func recordSize(_ size: CGSize) {
        let nextWidth = size.width > 0 && abs(size.width - singleWidth) > 0.5 ? size.width : nil
        let nextHeight = size.height > 0 && abs(size.height - stripHeight) > 0.5 ? size.height : nil
        guard nextWidth != nil || nextHeight != nil else { return }
        DispatchQueue.main.async {
            if let nextWidth {
                singleWidth = nextWidth
                driver.setPeriod(Double(nextWidth + spacing), initialStart: Double(start))
            }
            if let nextHeight {
                stripHeight = nextHeight
            }
        }
    }
}

private struct LegacySizeProbe: UIViewRepresentable {
    var onMeasure: (CGSize) -> Void

    final class ProbeView: UIView {
        var onMeasure: ((CGSize) -> Void)?
        private var lastReported: CGSize = .zero

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = bounds.size
            guard size.width > 0, size.height > 0,
                  abs(size.width - lastReported.width) > 0.5 || abs(size.height - lastReported.height) > 0.5 else { return }
            lastReported = size
            onMeasure?(size)
        }
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onMeasure = onMeasure
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onMeasure = onMeasure
    }
}

private struct LegacyMarqueeStrip: View {
    var driver: LegacyMarqueeDriver
    var spacing: CGFloat
    var start: CGFloat
    var period: Double
    var copyCount: Int
    var content: AnyView
    var onMeasure: (CGSize) -> Void

    var body: some View {
        let displayed = driver.wrapped(driver.offset)
        HStack(spacing: spacing) {
            ForEach(0..<copyCount, id: \.self) { index in
                if index == 0 {
                    HStack(spacing: spacing) { content }
                        .background(LegacySizeProbe(onMeasure: onMeasure))
                } else {
                    HStack(spacing: spacing) { content }
                }
            }
        }
        .fixedSize()
        .offset(x: period > 0 ? -CGFloat(period + displayed) : -start)
    }
}

private struct ModernMarqueeRepresentable<Content: View>: UIViewRepresentable {
    var speed: Double
    var spacing: CGFloat
    var start: CGFloat
    var edgeFade: CGFloat
    var running: Bool
    var active: Bool
    var loops: Bool
    var stopped: Bool
    var signature: String?
    var glassDeferred: Bool
    var content: Content

    func makeUIView(context: Context) -> MarqueeScrollView {
        let view = MarqueeScrollView()
        view.start = start
        apply(to: view)
        return view
    }

    func updateUIView(_ view: MarqueeScrollView, context: Context) { apply(to: view) }

    private func apply(to view: MarqueeScrollView) {
        let content = content, spacing = spacing, loops = loops, glassDeferred = glassDeferred
        let deferMotion: Bool
        if #available(iOS 26.0, *) { deferMotion = glassDeferred } else { deferMotion = false }
        let effectiveSignature = signature.map { "\($0)|\(deferMotion)|\(loops)|\(spacing)" }
        view.configure(spacing: spacing, loops: loops, signature: effectiveSignature) { copies in
            AnyView(HStack(spacing: spacing) {
                ForEach(0..<copies, id: \.self) { _ in
                    HStack(spacing: spacing) { content }.glassGroupIf(PillLook.live, spacing: spacing)
                }
            }
            .padding(.horizontal, loops ? 0 : 20)
            .fixedSize()
            .environment(\.pokiGlassDeferred, glassDeferred))
        }
        view.speed = speed
        view.edgeFade = edgeFade
        view.running = running && !deferMotion
        view.active = active
        view.stopped = stopped
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MarqueeScrollView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 320
        return CGSize(width: width, height: uiView.stripHeight)
    }
}

/// The scroll view under `Marquee`. Its content is the row laid out `copies` times; the position is
/// kept inside the second copy by whole content widths, whoever moved it.
final class MarqueeScrollView: UIScrollView {
    var speed: Double = 0
    var running = true { didSet { if running != oldValue { wake() } } }
    var active = true { didSet { if active != oldValue { wake() } } }
    var stopped = false { didSet { if stopped != oldValue { wake() } } }
    var start: CGFloat = 0
    var edgeFade: CGFloat = 0 { didSet { if edgeFade != oldValue { setNeedsLayout() } } }
    private(set) var stripHeight: CGFloat = 48
    /// The ends' fade (ESP-474). A mask SwiftUI puts around the row fades the pills' words but not
    /// their glass, which stood cut off at the screen's edges; on this view's own layer it fades both.
    /// It is laid over the visible part, so it stays where it is while the row goes by under it.
    private let fade: CAGradientLayer = {
        let fade = CAGradientLayer()
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [UIColor.clear, .black, .black, .clear].map(\.cgColor)
        return fade
    }()

    /// How long after the finger has lifted and the row has come to rest it goes on by itself again.
    static let rest: CFTimeInterval = 2

    private let strip = UIView()
    private let host = UIHostingController(rootView: AnyView(EmptyView()))
    private var make: ((Int) -> AnyView)?
    private var spacing: CGFloat = 8
    private var loops = true
    private var copies = 4
    /// One content's width and the space after it: the distance after which the row looks the same.
    private var period: CGFloat = 0
    private var stale = true
    private var placed = false
    private var laidWidth: CGFloat = 0
    private var geometryUpdatePending = false
    /// Avoids clobbering the host view tree on unrelated SwiftUI updates while a drag or glide runs.
    private var contentSignature: String?

    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var velocity: Double = 0
    /// How far the row has gone by itself, kept within one period: the strip container's transform.
    private var drift: Double = 0
    private var held = false
    private var resumeAt: CFTimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = true
        alwaysBounceVertical = false
        isDirectionalLockEnabled = true
        canCancelContentTouches = true
        delaysContentTouches = false
        scrollsToTop = false
        // The pills' glass and its shadow reach past the row, as `scrollClipDisabled` allowed before.
        clipsToBounds = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        strip.backgroundColor = .clear
        strip.clipsToBounds = false
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        strip.addSubview(host.view)
        addSubview(strip)
        panGestureRecognizer.cancelsTouchesInView = true
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: MarqueeScrollView, _: UITraitCollection) in
            view.stale = true
            view.setNeedsLayout()
        }
    }

    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            let v = panGestureRecognizer.velocity(in: self)
            // Claim horizontal drags decisively even if the finger started on a pill button.
            if abs(v.x) >= abs(v.y) { return true }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(spacing: CGFloat, loops: Bool, signature: String? = nil, make: @escaping (Int) -> AnyView) {
        let loopsChanged = loops != self.loops
        if loopsChanged {
            placed = false
            drift = 0
            strip.transform = .identity
        }
        self.spacing = spacing
        self.loops = loops
        self.make = make
        if let signature, !loopsChanged, signature == contentSignature, period > 0 {
            wake()
            return
        }
        contentSignature = signature
        host.rootView = make(loops ? copies : 1)
        stale = true
        setNeedsLayout()
        wake()
    }

    /// Sizes the content, and lays out as many copies as fill the row with one to spare on each side
    /// of the copy the position is kept in, plus one period for the drift.
    private func measure() {
        stale = false
        laidWidth = bounds.width
        // Measure with an unbounded proposal (both dimensions) so UIHostingController reports the
        // full multi-copy strip width on iOS 17 as well as iOS 26.
        let open = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let fitted = host.sizeThatFits(in: open)
        let natural = host.view.intrinsicContentSize
        let width = fitted.width.isFinite && fitted.width > 0 ? fitted.width : (natural.width.isFinite && natural.width > 0 ? natural.width : 0)
        let height = fitted.height.isFinite && fitted.height > 0 ? fitted.height : (natural.height.isFinite && natural.height > 0 ? natural.height : stripHeight)
        var size = CGSize(width: width, height: height)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            stale = true
            return
        }
        if loops, size.width > 0 {
            let one = (size.width + spacing) / CGFloat(copies)
            let needed = max(4, Int(((bounds.width + spacing) / one).rounded(.up)) + 3)
            if needed != copies, let make {
                copies = needed
                host.rootView = make(copies)
                let resized = host.sizeThatFits(in: open)
                guard resized.width.isFinite, resized.height.isFinite, resized.width > 0, resized.height > 0 else {
                    stale = true
                    return
                }
                size = resized
            }
            period = (size.width + spacing) / CGFloat(copies)
        } else {
            period = 0
        }
        strip.bounds = CGRect(origin: .zero, size: size)
        strip.center = CGPoint(x: size.width / 2, y: size.height / 2)
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        contentSize = CGSize(width: size.width, height: size.height)
        if abs(size.height - stripHeight) > 0.5, size.height > 0 {
            stripHeight = size.height
            invalidateIntrinsicContentSize()
        }
        if loops, !placed, period > 0, bounds.width > 0 {
            placed = true
            bounds.origin.x = period + start
        }
        wake()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeFade()
        let x = bounds.origin.x
        let needsWrap = loops && period > 0 && (x < period || x >= 2 * period)
        guard !geometryUpdatePending, stale || laidWidth != bounds.width || needsWrap else { return }

        // UIKit adjusts the offset while setting the frame. Wait until its layout has returned
        // before changing the content size or moving the strip to another copy.
        geometryUpdatePending = true
        DispatchQueue.main.async { [weak self] in self?.updateScrollGeometry() }
    }

    private func updateScrollGeometry() {
        geometryUpdatePending = false
        if stale || laidWidth != bounds.width { measure() }
        guard loops, period > 0 else { return }
        var x = bounds.origin.x
        while x >= 2 * period { x -= period }
        while x < period { x += period }
        if x != bounds.origin.x { bounds.origin.x = x }
    }

    /// Over the visible part, and past it above and below for the glass's shadow.
    private func placeFade() {
        guard edgeFade > 0, bounds.width > 2 * edgeFade else { layer.mask = nil; return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let end = Double(edgeFade / bounds.width)
        fade.locations = [0, end, 1 - end, 1].map { NSNumber(value: $0) }
        fade.frame = bounds.insetBy(dx: 0, dy: -24)
        CATransaction.commit()
        if layer.mask !== fade { layer.mask = fade }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate()
        link = nil
        last = 0
        guard window != nil else { return }
        stale = true
        setNeedsLayout()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        // 60 frames a second. At 18 to 20 points a second that is a third of a point, one pixel on a
        // 3x screen, a frame: as even a glide as 120 gives, and the page is not drawn twice as often
        // for it. Other motion (the drawer, scrolling) still gets 120 where the display has it.
        link.preferredFrameRateRange = PerfSwitch.on(.old120)
            ? CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            : CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
        wake()
    }

    /// The clock runs while the row has something to do: it is in front, and it goes by itself or
    /// is still coming to rest.
    private func wake() {
        let needed = active && loops && (running || abs(velocity) > 0.05)
        guard let link else { return }
        if link.isPaused != !needed {
            link.isPaused = !needed
            last = 0
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let delta = last > 0 ? min(max(0, now - last), 0.1) : 0
        last = now
        guard loops, period > 0 else {
            if stale, !geometryUpdatePending, bounds.width > 0 {
                geometryUpdatePending = true
                DispatchQueue.main.async { [weak self] in self?.updateScrollGeometry() }
            }
            return
        }
        if isTracking || isDragging || isDecelerating || stopped {
            // A finger is on the row, the row still glides from its flick, or a pill's menu is open:
            // it stops going by itself at once and is the scroll view's to move.
            held = true
            velocity = 0
            MarqueeLog.note(self, now, "held")
            return
        }
        if held {
            held = false
            resumeAt = now + Self.rest
        }
        let target = running && now >= resumeAt ? speed : 0
        velocity += (target - velocity) * delta * 3
        if target == 0, abs(velocity) <= 0.05 {
            // At rest the content sits on whole pixels, so its text is sharp.
            velocity = 0
            let scale = max(traitCollection.displayScale, 1)
            drift = (drift * scale).rounded() / scale
            applyDrift()
            MarqueeLog.note(self, now, "rest")
            // Keep the display link ticking while waiting out the post-drag rest delay; otherwise
            // `running == true` still keeps it running, and only pause when auto-scroll is off.
            if !running { wake() }
            return
        }
        drift = (drift + velocity * delta).truncatingRemainder(dividingBy: period)
        if drift < 0 { drift += period }
        applyDrift()
        MarqueeLog.note(self, now, "auto")
    }

    private func applyDrift() {
        strip.transform = CGAffineTransform(translationX: -drift, y: 0)
    }

    /// Where the row is, as the scroll view's position plus what it went by itself.
    fileprivate var shown: Double { Double(bounds.origin.x) + drift }
    fileprivate var finger: CGFloat { panGestureRecognizer.location(in: nil).x }
    fileprivate var pace: Double { velocity }
}

/// `-pokiMarqueeLog YES` writes what a row did, frame by frame, to Caches/marquee.log: for checking
/// in the simulator that a row follows the finger and when it goes on again. Debug builds only.
enum MarqueeLog {
    #if DEBUG
    private static let on = UserDefaults.standard.bool(forKey: "pokiMarqueeLog")
    private static var lines: [String] = []
    private static var flushed: CFTimeInterval = 0
    static func note(_ view: MarqueeScrollView, _ now: CFTimeInterval, _ what: String) {
        guard on else { return }
        lines.append(String(format: "%.4f %@ %@ shown %.2f finger %.1f pace %.2f", now, String(UInt(bitPattern: ObjectIdentifier(view).hashValue) % 1000), what, view.shown, view.finger, view.pace))
        guard now - flushed > 0.5, let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        flushed = now
        try? lines.joined(separator: "\n").write(to: folder.appendingPathComponent("marquee.log"), atomically: true, encoding: .utf8)
    }
    #else
    @inline(__always) static func note(_ view: MarqueeScrollView, _ now: CFTimeInterval, _ what: String) {}
    #endif
}
