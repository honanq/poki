import SwiftUI
import UIKit
import XCTest
@testable import Poki

@MainActor
final class IOS17CompatibilityTests: XCTestCase {
    func testGeometryUsesScrollViewsAdjustedInsetsAndVisibleSize() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        scroll.contentSize = CGSize(width: 390, height: 1800)
        scroll.contentInset = UIEdgeInsets(top: 20, left: 3, bottom: 80, right: 5)
        scroll.contentOffset = CGPoint(x: 0, y: 420)

        let geometry = PokiScrollGeometry(scroll)
        XCTAssertEqual(geometry.contentOffset, scroll.contentOffset)
        XCTAssertEqual(geometry.contentSize, scroll.contentSize)
        XCTAssertEqual(geometry.containerSize, scroll.bounds.size)
        XCTAssertEqual(geometry.contentInsets.top, scroll.adjustedContentInset.top)
        XCTAssertEqual(geometry.contentInsets.bottom, scroll.adjustedContentInset.bottom)
        XCTAssertEqual(geometry.contentInsets.leading, scroll.adjustedContentInset.left)
        XCTAssertEqual(geometry.contentInsets.trailing, scroll.adjustedContentInset.right)
    }

    func testCompatibilityGeometryRetainsChatFollowThreshold() {
        let geometry = PokiScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 1200),
            contentSize: CGSize(width: 390, height: 1800),
            contentInsets: EdgeInsets(top: 20, leading: 0, bottom: 80, trailing: 0),
            containerSize: CGSize(width: 390, height: 600)
        )
        let latest = ChatFollow.Frame(geometry)
        XCTAssertTrue(latest.atEnd)
        var earlier = geometry
        earlier.contentOffset.y = 600
        let reading = ChatFollow.Frame(earlier)
        XCTAssertFalse(reading.atEnd)
        XCTAssertEqual(ChatFollow.newest.after(latest, reading).follow, .reading)
    }
}
