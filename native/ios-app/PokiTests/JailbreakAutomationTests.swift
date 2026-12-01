#if POKI_JAILBREAK
import XCTest
import UIKit
@testable import Poki

/// Pure conversion and disabled-owner contract checks. No API capability or
/// physical-device compatibility is inferred from these tests.
final class JailbreakAutomationTests: XCTestCase {
    func testXMLAttributeEscapingAndInvalidScalars() {
        XCTAssertEqual(PKJailbreakInProcess.escape("<&\"'\t\n\r>\u{0}\u{1}中😀"),
                       "&lt;&amp;&quot;&apos;&#9;&#10;&#13;&gt;中😀")
    }

    func testAXButtonPreservesAttributesWithoutInventingFocus() {
        let xml = PKJailbreakInProcess.node([
            "traits": NSNumber(value: UIAccessibilityTraits.button.rawValue),
            "label": "A < B & \"C\"", "identifier": "button-id", "value": "v",
            "enabled": true, "visible": true,
            "frame": ["x": 0.25, "y": -1.5, "width": 44.5, "height": 32.0]
        ], index: 3)
        XCTAssertTrue(xml.hasPrefix("<XCUIElementTypeButton "))
        XCTAssertTrue(xml.contains("label=\"A &lt; B &amp; &quot;C&quot;\""))
        XCTAssertTrue(xml.contains("name=\"button-id\""))
        XCTAssertTrue(xml.contains("x=\"0.25\""))
        XCTAssertTrue(xml.contains("value=\"v\""))
        XCTAssertFalse(xml.contains("focused="))
        XCTAssertFalse(xml.contains("placeholderValue="))
        XCTAssertFalse(xml.contains("TextField"))
    }

    func testUnknownTraitNeverBecomesAnEditableField() {
        let xml = PKJailbreakInProcess.node(["label": "Email", "role": "element", "traits": 0], index: 0)
        XCTAssertTrue(xml.hasPrefix("<XCUIElementTypeOther "))
        XCTAssertFalse(xml.contains("enabled="))
        XCTAssertFalse(xml.contains("value="))
        XCTAssertFalse(xml.contains("focused="))
    }

    func testInvalidFrameNumbersAreNotSerialized() {
        let xml = PKJailbreakInProcess.node(["traits": 0, "frame": ["x": Double.nan, "width": Double.infinity]], index: 0)
        XCTAssertFalse(xml.contains("nan"))
        XCTAssertFalse(xml.contains("inf"))
        XCTAssertFalse(xml.contains(" x="))
        XCTAssertFalse(xml.contains(" width="))
    }

    func testDisabledOwnerCannotPrepareOrDispatch() {
        let backend = PKJailbreakInProcess()
        XCTAssertEqual(backend.prepare()["ok"] as? Bool, false)
        XCTAssertEqual(backend.prepare()["code"] as? String, "owner_enable_required")
        XCTAssertEqual(backend.type("x", timeout: 1).delivery, .notSent)
        XCTAssertEqual(backend.touch([], timeout: 1, geometry: PKDisplayGeometry()).delivery, .notSent)
        XCTAssertEqual(backend.press("home"), "owner_enable_required")
        XCTAssertEqual(backend.app("com.apple.Preferences", action: "launch"), "owner_enable_required")
        var code: NSString?
        XCTAssertNil(backend.sourceXML(nil, code: &code))
        XCTAssertEqual(code as String?, "owner_enable_required")
        XCTAssertNil(backend.screenshot(&code))
        XCTAssertEqual(code as String?, "owner_enable_required")
    }

    func testUnsupportedPanesAndTrialsDoNotFallThroughToXCTest() {
        let backend = PKJailbreakInProcess()
        var code: NSString?
        XCTAssertNotNil(backend.selectPane("auto", code: &code))
        XCTAssertNil(code)
        XCTAssertNil(backend.selectPane("left", code: &code))
        XCTAssertEqual(code as String?, "jailbreak_panes_unsupported")
        XCTAssertFalse(backend.hasSelectedPane)
        XCTAssertFalse(backend.hasDuoCompanionTask)
        XCTAssertEqual(backend.separateSessionTrial(at: .zero, hold: 0)["ok"] as? Bool, false)
        XCTAssertEqual(backend.quietReadTrial()["ok"] as? Bool, false)
        XCTAssertFalse(backend.prepareForUnlock())
        XCTAssertEqual(backend.unlockPhone(withPasscode: "", timeout: 0, allowed: { false }), .unavailable)
    }
}
#endif
