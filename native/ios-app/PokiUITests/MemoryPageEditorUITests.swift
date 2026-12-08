import XCTest

final class MemoryPageEditorUITests: XCTestCase {
    func testConflictingSaveKeepsEditorDraft() {
        let app = XCUIApplication()
        app.launchArguments += ["-pokiScreen", "memory", "-pokiMemorySample", "NO",
                                "-pokiUITestMemoryPageConflict", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["memory.about.all"].waitForExistence(timeout: 20))
        app.buttons["memory.about.all"].tap()
        let edit = app.buttons["memory.editPage"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        if !edit.isHittable { app.swipeUp() }
        edit.tap()
        let field = app.textFields["memory.pageEditor"]
        let view = app.textViews["memory.pageEditor"]
        XCTAssertTrue(field.waitForExistence(timeout: 5) || view.waitForExistence(timeout: 5))
        let editor = field.exists ? field : view
        editor.tap()
        editor.typeText(" Owner draft")
        let fullDraft = editor.value as? String
        XCTAssertNotNil(fullDraft)
        XCTAssertTrue(fullDraft?.contains("Owner draft") == true)
        app.buttons["memory.fixture.write"].tap()
        let saved = app.staticTexts["memory.fixture.saved"]
        let landed = NSPredicate(format: "label == %@", "Updated synthetic memory")
        expectation(for: landed, evaluatedWith: saved)
        waitForExpectations(timeout: 5)
        app.buttons["memory.pageEditor.save"].tap()
        let alert = app.alerts["Memory Page Changed"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Memory page conflict preserves draft"
        attachment.lifetime = .keepAlways
        add(attachment)
        alert.buttons["OK"].tap()
        XCTAssertTrue(editor.exists)
        XCTAssertEqual(editor.value as? String, fullDraft, "A conflict must preserve the entire draft, not just its appended suffix")
        XCTAssertEqual(saved.label, "Updated synthetic memory")
        XCTAssertTrue(app.buttons["memory.pageEditor.save"].exists)
    }

    func testLockOnlySaveAfterDeletionKeepsEditorOpen() {
        let app = XCUIApplication()
        app.launchArguments = ["-pokiScreen", "memory", "-pokiMemorySample", "NO",
                               "-pokiUITestMemoryPageConflict", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["memory.about.all"].waitForExistence(timeout: 20))
        app.buttons["memory.about.all"].tap()
        let edit = app.buttons["memory.editPage"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        if !edit.isHittable { app.swipeUp() }
        edit.tap()
        let field = app.textFields["memory.pageEditor"]
        let view = app.textViews["memory.pageEditor"]
        XCTAssertTrue(field.waitForExistence(timeout: 5) || view.waitForExistence(timeout: 5))
        let editor = field.exists ? field : view
        let original = editor.value as? String
        let lock = app.switches["memory.pageEditor.lock"]
        let form = app.collectionViews.containing(.any, identifier: "memory.pageEditor").firstMatch
        form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .press(forDuration: 0.05, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Lock-only editor before interaction"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(lock.value as? String, "0")
        lock.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(lock.value as? String, "1")
        app.buttons["memory.fixture.delete"].tap()
        let saved = app.staticTexts["memory.fixture.saved"]
        XCTAssertTrue(!saved.exists || saved.label.isEmpty)
        XCTAssertEqual(lock.value as? String, "1")
        app.buttons["memory.pageEditor.save"].tap()
        let alert = app.alerts["Memory Page Changed"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["OK"].tap()
        XCTAssertTrue(editor.exists)
        XCTAssertEqual(editor.value as? String, original)
        XCTAssertEqual(lock.value as? String, "1")
        XCTAssertTrue(!saved.exists || saved.label.isEmpty)
    }

    func testSamplePageEditorOpensWithCurrentText() {
        let app = XCUIApplication()
        app.launchArguments += ["-pokiScreen", "memory", "-pokiMemorySample", "YES",
                                "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let all = app.buttons["memory.about.all"]
        XCTAssertTrue(all.waitForExistence(timeout: 20))
        all.tap()
        let edit = app.buttons["memory.editPage"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        edit.tap()
        let field = app.textFields["memory.pageEditor"]
        let view = app.textViews["memory.pageEditor"]
        XCTAssertTrue(field.waitForExistence(timeout: 5) || view.waitForExistence(timeout: 5))
        let editor = field.exists ? field : view
        XCTAssertTrue((editor.value as? String)?.contains("不吃香菜") == true)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Memory page editor"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(app.buttons["memory.pageEditor.save"].exists)
    }
}
