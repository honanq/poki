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
