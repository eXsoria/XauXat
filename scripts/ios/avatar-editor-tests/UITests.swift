import XCTest

final class AvatarEditorTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    }

    private func openCamera() {
        app.buttons["profile.camera"].tap()
        XCTAssertTrue(app.buttons["source.use"].waitForExistence(timeout: 5))
        app.buttons["source.use"].tap()
        assertControls()
    }

    private func assertControls(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.buttons["avatar.confirm"].waitForExistence(timeout: 8), file: file, line: line)
        XCTAssertTrue(app.buttons["avatar.confirm"].isHittable, file: file, line: line)
        XCTAssertTrue(app.buttons["avatar.cancel"].isHittable, file: file, line: line)
        XCTAssertFalse(app.buttons["source.use"].exists, "The source picker must be gone", file: file, line: line)
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCameraCanConfirmBeforeAnyDrag() {
        app.launch()
        openCamera()
        snapshot("camera-editor-before-drag")
        app.buttons["avatar.confirm"].tap()
        XCTAssertTrue(app.staticTexts["Saved 1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.images["profile.avatar"].exists)
        snapshot("saved-camera-avatar")
        app.buttons["profile.camera"].tap()
        app.buttons["source.cancel"].tap()
        XCTAssertTrue(app.staticTexts["Saved 1"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["avatar.confirm"].exists)
    }

    func testDraggingAndZoomingCannotCoverExitControls() {
        app.launch()
        for _ in 0..<2 {
            openCamera()
            let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
            let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
            middle.press(forDuration: 0.1, thenDragTo: top)
            app.pinch(withScale: 3, velocity: 1)
            assertControls()
            snapshot("dragged-and-zoomed-editor")
            app.buttons["avatar.cancel"].tap()
            XCTAssertTrue(app.buttons["profile.camera"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["Saved 0"].exists)
        }
    }

    private func openSticker() {
        app.buttons["Edit sticker"].tap()
        assertControls()
        XCTAssertEqual(app.buttons["avatar.confirm"].label, "Save sticker")
        // The buttons must stay clear of the Dynamic Island.
        XCTAssertGreaterThan(app.buttons["avatar.confirm"].frame.minY, app.frame.height * 0.75)
        XCTAssertGreaterThan(app.buttons["avatar.cancel"].frame.minY, app.frame.height * 0.75)
    }

    private func saveSticker() -> String {
        app.buttons["avatar.confirm"].tap()
        let result = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sticker '")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        return String(result.label.dropFirst("Sticker ".count))
    }

    private func size(_ sticker: String) -> (width: Int, height: Int) {
        let sides = sticker.split(separator: " ")[0].split(separator: "x").compactMap { Int($0) }
        return (sides[0], sides[1])
    }

    private func dragHandle(_ x: CGFloat, _ y: CGFloat, by vector: CGVector) {
        let handle = app.otherElements["sticker.area"].coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
        handle.press(forDuration: 0.1, thenDragTo: handle.withOffset(vector))
    }

    func testStickerAreaTakesTheChosenShapeAndSize() {
        app.launch()
        openSticker()
        let initial = app.otherElements["sticker.area"].frame
        dragHandle(0.5, 1, by: CGVector(dx: 0, dy: -initial.height * 0.4))
        let flat = app.otherElements["sticker.area"].frame
        XCTAssertLessThan(flat.height, initial.height * 0.75)
        XCTAssertEqual(flat.width, initial.width, accuracy: 2)
        dragHandle(0.5, 0.5, by: CGVector(dx: 0, dy: 40))
        let moved = app.otherElements["sticker.area"].frame
        XCTAssertEqual(moved.height, flat.height, accuracy: 2)
        XCTAssertGreaterThan(moved.minY, flat.minY + 20)
        snapshot("sticker-free-shape")
        var saved = size(saveSticker())
        XCTAssertGreaterThan(Double(saved.width), Double(saved.height) * 1.25)

        openSticker()
        app.buttons["Square"].tap()
        dragHandle(1, 1, by: CGVector(dx: -60, dy: -20))
        saved = size(saveSticker())
        XCTAssertEqual(saved.width, saved.height)

        openSticker()
        app.buttons["Circle"].tap()
        snapshot("sticker-circle")
        XCTAssertTrue(saveSticker().hasSuffix(" round"))
    }

    func testStickerCanBeCancelled() {
        app.launch()
        openSticker()
        // The area cannot leave the picture or reach the buttons.
        dragHandle(1, 1, by: CGVector(dx: 300, dy: 600))
        assertControls()
        app.buttons["avatar.cancel"].tap()
        XCTAssertTrue(app.staticTexts["Sticker 0"].waitForExistence(timeout: 5))
    }

    func testLibraryAndPasteCanConfirm() {
        app.launch()
        app.buttons["profile.library"].tap()
        app.buttons["source.use"].tap()
        assertControls()
        app.buttons["avatar.confirm"].tap()
        XCTAssertTrue(app.staticTexts["Saved 1"].waitForExistence(timeout: 5))
        app.buttons["profile.paste"].tap()
        assertControls()
        app.buttons["avatar.confirm"].tap()
        XCTAssertTrue(app.staticTexts["Saved 2"].waitForExistence(timeout: 5))
        app.buttons["profile.library"].tap()
        app.buttons["source.cancel"].tap()
        XCTAssertTrue(app.buttons["profile.library"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["avatar.confirm"].exists)
    }

    func testImageDeliveredAfterLibraryDismissal() {
        app.launch()
        app.buttons["profile.library"].tap()
        app.buttons["source.late"].tap()
        assertControls()
        app.buttons["avatar.cancel"].tap()
        XCTAssertTrue(app.staticTexts["Saved 0"].waitForExistence(timeout: 5))
    }

    func testExitControlsWithAccessibilityText() {
        app.launchArguments.append("large-text")
        app.launch()
        XCTAssertGreaterThan(app.buttons["profile.camera"].frame.height, 55,
                             "The fixture must use the larger UIKit content size category")
        openCamera()
        XCTAssertGreaterThan(app.buttons["avatar.cancel"].frame.height, 55,
                             "The presented editor must actually use accessibility text")
        snapshot("accessibility-text-editor")
        app.buttons["avatar.cancel"].tap()
        XCTAssertTrue(app.staticTexts["Saved 0"].waitForExistence(timeout: 5))
    }
}
