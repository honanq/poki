import XCTest
@testable import PokiCore

final class CollapsedNodesTests: XCTestCase {
    private func element(_ type: String, _ node: Int, end: Int? = nil, label: String? = nil,
                         value: String? = nil, height: Double = 60, fromPicture: Bool = false) -> Element {
        Element(type: type, label: label, value: value, identifier: nil,
                frame: Rect(x: 0, y: 80, width: 390, height: height), depth: 1,
                node: node, end: end ?? node, fromPicture: fromPicture)
    }

    func testMixedFeedReadsTheVisibleSubtreesInOnePass() {
        let message = String(repeating: "a", count: 64)
        var tree: [Element] = [], visible: [Element] = []
        for row in 0..<512 {
            let node = 2 + 3 * row
            let cell = element("Cell", node, end: node + 2, label: "Message \(row): \(message)")
            tree += [cell, element("Other", node + 1), element("Button", node + 2, label: row.isMultiple(of: 2) ? nil : "Reply")]
            if row < 12 { visible.append(cell) }
        }
        var visited = 0
        let counted = tree.lazy.map { element in
            visited += 1
            return element
        }
        XCTAssertEqual(collapsedNodes(visible, in: counted), [2, 8, 14, 20, 26, 32])
        // At most the three nodes of each visible row and one lookahead into the next row.
        XCTAssertLessThanOrEqual(visited, visible.count * 3 + 1)
    }

    func testFlatJailbreakSourceNeedsNoDescendantSearch() {
        let label = String(repeating: "读", count: 64)
        let tree = (1...400).map { element("Other", $0, label: label) }
        var visits = 0
        let counted = tree.lazy.map { element in
            visits += 1
            return element
        }
        XCTAssertEqual(collapsedNodes(tree, in: counted), Set(1...400))
        XCTAssertLessThanOrEqual(visits, 1)
    }

    func testNestedCandidatesInspectTheSameUnlistedTextDescendant() {
        let tree = [element("WebView", 1, end: 10), element("WebView", 2, end: 6),
                    element("Other", 4), element("StaticText", 6, value: "content"),
                    element("WebView", 8, end: 9), element("Other", 9), element("Button", 10, label: "Next")]
        let shown = tree.filter { $0.type == "WebView" }
        XCTAssertEqual(collapsedNodes(shown, in: tree), [8])
    }

    func testEligibilityUsesDisplayedTextLengthTypeSourceAndHeight() {
        let short = String(repeating: "👩🏽‍💻", count: 59)
        let long = short + "字"
        let tree = [element("Cell", 1, label: short), element("Cell", 2, value: long),
                    element("Cell", 3, label: long, height: 39), element("WebView", 4, height: 40),
                    element("TextField", 5, value: long), element("SecureTextField", 6, value: long),
                    element("StaticText", 7, label: long), element("TextView", 8, value: long),
                    element("Keyboard", 9, label: long), element("Cell", 10, label: long, fromPicture: true),
                    element("Cell", 11, label: short, value: "x")]
        XCTAssertEqual(collapsedNodes(tree, in: tree), [2, 4, 11])
    }
}
