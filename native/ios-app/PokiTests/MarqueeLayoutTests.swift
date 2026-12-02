import SwiftUI
import UIKit
import XCTest
@testable import Poki

@MainActor
final class MarqueeLayoutTests: XCTestCase {
    func testSuggestionRowSetsScrollGeometryAfterInitialLayout() async {
        let row = MarqueeScrollView(frame: CGRect(x: 0, y: 0, width: 375, height: 48))
        row.running = false
        row.configure(spacing: 8, loops: true) { copies in
            AnyView(HStack(spacing: 8) {
                ForEach(0..<copies, id: \.self) { _ in
                    Text("Open Settings").frame(width: 154.5, height: 48)
                }
            }.fixedSize())
        }

        row.layoutIfNeeded()
        XCTAssertEqual(row.contentSize, .zero, "UIKit must finish first layout before resizing the scrollable strip")
        XCTAssertEqual(row.contentOffset, .zero, "UIKit must finish first layout before placing the repeated strip")

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertTrue(row.contentSize.width.isFinite)
        XCTAssertGreaterThan(row.contentSize.height, 0, "The hosted pills must not have a zero-height scrollable area")
        XCTAssertEqual(row.contentSize.height, 48, accuracy: 0.5)
        XCTAssertTrue(row.alwaysBounceHorizontal, "A finger can always start a horizontal pan")
        XCTAssertGreaterThan(row.contentSize.width, row.bounds.width, "The row still scrolls sideways")
        XCTAssertGreaterThan(row.contentOffset.x, 0, "The row starts on a repeated copy so either direction can scroll")
        XCTAssertLessThan(row.contentOffset.x + row.bounds.width, row.contentSize.width)
    }

    func testManualScrollingStillWorksWhenAutomaticMotionIsOff() async {
        let row = makeRow(loops: false)
        row.running = false
        row.active = false
        row.layoutIfNeeded()
        await nextMainTurn()

        XCTAssertTrue(row.isScrollEnabled)
        XCTAssertTrue(row.panGestureRecognizer.isEnabled)
        XCTAssertTrue(row.canCancelContentTouches)
        XCTAssertTrue(row.touchesShouldCancel(in: UIButton()))
        XCTAssertGreaterThan(row.contentSize.width, row.bounds.width)
        XCTAssertGreaterThan(row.contentSize.height, 0)
        XCTAssertNotNil(row.hitTest(CGPoint(x: row.bounds.midX, y: row.bounds.midY), with: nil))
        row.setContentOffset(CGPoint(x: 40, y: 0), animated: false)
        XCTAssertEqual(row.contentOffset.x, 40, accuracy: 0.5)
    }

    func testVisibleRowAutomaticallyMovesAndResumesAfterReattachment() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 100))
        let controller = UIViewController()
        window.rootViewController = controller
        let row = makeRow(loops: true)
        row.speed = 18
        controller.view.addSubview(row)
        window.isHidden = false
        defer { window.isHidden = true; row.removeFromSuperview() }
        row.layoutIfNeeded()
        await nextMainTurn()
        let moving = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            row.subviews.contains { abs($0.transform.tx) > 0.05 }
        }, object: nil)
        await fulfillment(of: [moving], timeout: 3)

        row.removeFromSuperview()
        let stoppedTransform = row.subviews.first?.transform
        controller.view.addSubview(row)
        row.layoutIfNeeded()
        await nextMainTurn()
        let resumed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            row.subviews.first?.transform != stoppedTransform
        }, object: nil)
        await fulfillment(of: [resumed], timeout: 3)
        XCTAssertGreaterThan(row.contentSize.height, 0)
    }

    func testLegacyDriverAutoScrollsHandlesDragAndWrapsBothDirections() {
        var driver = LegacyMarqueeDriver()
        driver.setPeriod(500, initialStart: 64)
        XCTAssertEqual(driver.offset, 64, accuracy: 0.01)

        // Advance 1 second in 60Hz ticks: should move right-to-left seamlessly.
        var now: CFTimeInterval = 100
        for _ in 0..<60 {
            now += 1.0 / 60.0
            driver.step(dt: 1.0 / 60.0, now: now, speed: 20)
        }
        XCTAssertGreaterThan(driver.offset, 68, "Auto-scroll must advance offset smoothly")

        // User drags right by 100 pt (translationWidth = +100 -> offset decreases and wraps cleanly).
        let beforeDrag = driver.offset
        driver.dragChanged(translationWidth: 100, translationHeight: 4)
        XCTAssertTrue(driver.isDragging)
        XCTAssertEqual(driver.offset, driver.wrapped(beforeDrag - 100), accuracy: 0.01)

        // Release with leftward flick -> momentum glides then settles and auto-scroll resumes.
        driver.dragEnded(translationWidth: 100, predictedEndWidth: 20)
        XCTAssertFalse(driver.isDragging)
        let afterRelease = driver.offset
        driver.step(dt: 0.05, now: now + 0.05, speed: 20)
        XCTAssertNotEqual(driver.offset, afterRelease, "Flick momentum must keep gliding after release")
    }

    func testLowPowerAloneDoesNotDisableTheLegacyRows() throws {
        try XCTSkipIf(PerfSwitch.on(.pillsStill), "The performance override deliberately stops the rows")
        XCTAssertNotNil(HomeMotion.pillRestReason(reduceMotion: true, hot: false, lowPower: true))
        XCTAssertNotNil(HomeMotion.pillRestReason(reduceMotion: false, hot: true, lowPower: true))
        let lowPowerOnly = HomeMotion.pillRestReason(reduceMotion: false, hot: false, lowPower: true)
        if #available(iOS 18, *) { XCTAssertNotNil(lowPowerOnly) } else { XCTAssertNil(lowPowerOnly) }
    }

    func testLegacyVisiblePillMovesWithoutTouch() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        let row = LegacySwiftUIMarquee(speed: 20, spacing: 8, start: 64, edgeFade: 0,
                                        running: true, active: true, loops: true, stopped: false,
                                        content: AnyView(Button("Shortcut") {}.frame(width: 480, height: 48)
                                            .background(PositionMarker())))
        let host = UIHostingController(rootView: row)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        // Wait for the measured strip and its repeated copies, not just its initial placement.
        await assertEventually { Self.markers(in: window).count >= 3 }
        let pill = try XCTUnwrap(Self.markers(in: window).first {
            $0.convert($0.bounds, to: window).contains(CGPoint(x: window.bounds.midX, y: $0.convert($0.bounds, to: window).midY))
        })
        let start = pill.convert(.zero, to: window).x
        await assertEventually("The same rendered pill should move left while the actual window is active") {
            let distance = start - pill.convert(.zero, to: window).x
            return pill.window === window && distance > 3 && distance < 60
        }
    }

    func testLegacyRowInSceneLessWindowPausesAndResumesWithoutTouch() async throws {
        let previousPower = DeviceStrain.shared.lowPower
        DeviceStrain.shared.lowPower = true
        defer { DeviceStrain.shared.lowPower = previousPower }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 96))
        window.windowScene = nil
        let playback = Playback()
        let host = UIHostingController(rootView: PlaybackRow(playback: playback))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        XCTAssertNil(window.windowScene, "The previous display link detached in this configuration")
        await assertEventually { Self.markers(in: window).count >= 3 }
        let pill = try XCTUnwrap(Self.markers(in: window).first { $0.convert($0.bounds, to: window).midX > 0 })
        func x() -> CGFloat { pill.convert(.zero, to: window).x }

        let initial = x()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(x(), initial, accuracy: 0.5, "A row configured not to run must not move")
        playback.running = true
        await assertEventually("The bottom row must move right without a drag, even in Low Power Mode") { x() > initial + 3 }

        playback.stopped = true // Opening a shortcut menu must freeze the same pill in place.
        try await Task.sleep(for: .milliseconds(100))
        let paused = x()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(x(), paused, accuracy: 0.5)
        playback.stopped = false
        await assertEventually { x() > paused + 3 }
        XCTAssertTrue(pill.window === window, "Measure one rendered copy, not initial layout or replacement")
    }

    @Observable private final class Playback {
        var running = false
        var stopped = false
    }

    private struct PlaybackRow: View {
        let playback: Playback

        var body: some View {
            LegacySwiftUIMarquee(speed: -18, spacing: 8, start: 64, edgeFade: 32,
                                 running: playback.running, active: true, loops: true, stopped: playback.stopped,
                                 content: AnyView(Button("Shortcut") {}.frame(width: 480, height: 48)
                                    .background(PositionMarker())))
        }
    }

    func testLegacyInterruptedDragReleasesOffsetOnReturn() {
        var driver = LegacyMarqueeDriver()
        driver.setPeriod(500, initialStart: 64)
        driver.dragChanged(translationWidth: 12, translationHeight: 0)
        XCTAssertTrue(driver.isDragging)
        let held = driver.offset
        driver.step(dt: 0.1, now: 10, speed: 20)
        XCTAssertEqual(driver.offset, held, "Ticks must not fight a drag")
        driver.interrupt() // Losing the foreground need not deliver DragGesture.onEnded.
        XCTAssertFalse(driver.isDragging)
        driver.step(dt: 0.1, now: 11, speed: 20)
        XCTAssertGreaterThan(driver.offset, held)

        driver.dragChanged(translationWidth: 12, translationHeight: 0)
        let cancelled = driver.offset
        driver.cancelDrag()
        driver.step(dt: 0.1, now: 12, speed: 20)
        XCTAssertGreaterThan(driver.offset, cancelled)
    }

    private struct PositionMarker: UIViewRepresentable {
        final class Marker: UIView {}
        func makeUIView(context: Context) -> Marker { Marker() }
        func updateUIView(_ view: Marker, context: Context) {}
    }

    private static func markers(in view: UIView) -> [PositionMarker.Marker] {
        if let marker = view as? PositionMarker.Marker { return [marker] }
        return view.subviews.flatMap { markers(in: $0) }
    }

    private func assertEventually(_ message: String = "", file: StaticString = #filePath, line: UInt = #line,
                                  _ condition: () -> Bool) async {
        let deadline = CACurrentMediaTime() + 3
        while !condition(), CACurrentMediaTime() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    func testLegacySwiftUIMarqueeDoesNotExpandParentContainerWidth() {
        let host = UIHostingController(rootView: VStack {
            LegacySwiftUIMarquee(
                speed: 20, spacing: 8, start: 64, edgeFade: 32,
                running: true, active: true, loops: true, stopped: false,
                content: AnyView(ForEach(0..<4, id: \.self) { index in
                    Text("Suggestion \(index)").frame(width: 220, height: 48)
                })
            )
        })
        let fitted = host.sizeThatFits(in: CGSize(width: 390, height: 844))
        XCTAssertLessThanOrEqual(fitted.width, 390.5, "Marquee must never expand the parent HomePage/ChatView wider than the screen")
        XCTAssertEqual(fitted.height, 48, accuracy: 2)
    }

    private func makeRow(loops: Bool) -> MarqueeScrollView {
        let row = MarqueeScrollView(frame: CGRect(x: 0, y: 0, width: 375, height: 48))
        row.configure(spacing: 8, loops: loops) { copies in
            AnyView(HStack(spacing: 8) {
                ForEach(0..<(loops ? copies : 6), id: \.self) { index in
                    Button("Shortcut \(index)") {}.frame(width: 160, height: 48)
                }
            }.fixedSize())
        }
        return row
    }

    private func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
