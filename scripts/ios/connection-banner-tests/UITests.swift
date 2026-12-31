import XCTest

final class ConnectionBannerTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    private var banner: XCUIElement { app.otherElements["xauxat.connection.banner"] }
    private var status: XCUIElement { app.staticTexts["xauxat.connection.status"] }
    private var retry: XCUIElement { app.buttons["xauxat.connection.retry"] }
    private var header: XCUIElement { app.otherElements["home.header"] }
    private var next: XCUIElement { app.buttons["fixture.next"] }

    /// The header paints its background up to the top of the screen when nothing is above it,
    /// and its frame includes that. Its bottom edge and the height it lays out give where it starts.
    private var headerTop: CGFloat { header.frame.maxY - CGFloat(number("headerHeight")) }

    /// The system tab bar exposes its items by position; the earlier floating bar by identifier.
    private func tab(_ name: String, _ index: Int) -> XCUIElement {
        let item = app.buttons["xauxat.tab.\(name)"]
        return item.exists ? item : app.tabBars.buttons.element(boundBy: index)
    }

    private func number(_ name: String) -> Int { Int(app.staticTexts["fixture.\(name)"].label) ?? -1 }

    private func launch(_ arguments: [String]) {
        app.launchArguments = arguments
        app.launch()
        XCTAssertTrue(header.waitForExistence(timeout: 20), "The home header must be on screen")
        XCTAssertGreaterThanOrEqual(number("safeTop"), 20, "The fixture must know where the status bar ends")
        XCTAssertGreaterThanOrEqual(number("headerHeight"), 44, "The fixture must know how tall the header is")
        XCTAssertLessThan(number("headerHeight"), 80, "The header's height must not include the status bar")
    }

    private func snapshot(_ name: String) {
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = name
        proof.lifetime = .keepAlways
        add(proof)
    }

    private func waitForStatus(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let shown = NSPredicate(format: "label == %@", text)
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: shown, object: status)], timeout: 20)
        XCTAssertEqual(result, .completed, "Expected the status '\(text)', found '\(status.exists ? status.label : "none")'", file: file, line: line)
    }

    /// The row has its own space: below the status bar, above the whole header, inside the screen.
    private func assertHeaderIsClear(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let row = banner.frame
        XCTAssertGreaterThanOrEqual(status.frame.minY, CGFloat(number("safeTop")), "\(name): the text is under the status bar", file: file, line: line)
        XCTAssertGreaterThanOrEqual(row.minY, CGFloat(number("safeTop")), "\(name): the row is under the status bar", file: file, line: line)
        XCTAssertLessThanOrEqual(row.maxY, headerTop + 0.5, "\(name): the row covers the header", file: file, line: line)
        XCTAssertTrue(app.windows.firstMatch.frame.insetBy(dx: -0.5, dy: -0.5).contains(row), "\(name): the row leaves the screen", file: file, line: line)
        XCTAssertEqual(header.buttons.count, 2, "\(name): the header lost a button", file: file, line: line)
        for index in 0..<2 {
            let button = header.buttons.element(boundBy: index)
            XCTAssertTrue(button.isHittable, "\(name): header button \(index) cannot be tapped", file: file, line: line)
            XCTAssertLessThanOrEqual(row.maxY, button.frame.minY + 0.5, "\(name): the row covers header button \(index)", file: file, line: line)
        }
    }

    private func assertRetryWorks(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(retry.isHittable, "\(name): retry cannot be tapped", file: file, line: line)
        // Frames come back as fractions of a point.
        XCTAssertGreaterThanOrEqual(retry.frame.width, 43.9, "\(name): retry is narrower than 44 pt", file: file, line: line)
        XCTAssertGreaterThanOrEqual(retry.frame.height, 43.9, "\(name): retry is shorter than 44 pt", file: file, line: line)
        XCTAssertTrue(banner.frame.insetBy(dx: -0.5, dy: -0.5).contains(retry.frame), "\(name): retry leaves the row", file: file, line: line)
        let before = number("retries")
        retry.tap()
        XCTAssertEqual(number("retries"), before + 1, "\(name): retry did not run", file: file, line: line)
    }

    func testEveryStatusLeavesTheHeaderVisibleAndUsable() {
        launch(["connecting", "failed", "offline", "relaunch", "connected", "connecting"])
        let original = headerTop

        waitForStatus("Connecting to Tor")
        assertHeaderIsClear("connecting")
        assertRetryWorks("connecting")
        header.buttons.element(boundBy: 0).tap()
        header.buttons.element(boundBy: 1).tap()
        XCTAssertEqual(number("scans"), 1, "The QR button must still work under the row")
        XCTAssertEqual(number("newChats"), 1, "The new conversation button must still work under the row")
        snapshot("connecting")

        next.tap()
        waitForStatus("Private connection unavailable")
        assertHeaderIsClear("unavailable")
        assertRetryWorks("unavailable")
        snapshot("unavailable")

        next.tap()
        waitForStatus("Offline")
        assertHeaderIsClear("offline")
        XCTAssertFalse(retry.exists, "Retry cannot help without a network")
        snapshot("offline")

        next.tap()
        waitForStatus("The embedded Tor process stopped. Close XauXat completely and reopen it.")
        assertHeaderIsClear("relaunch")
        XCTAssertFalse(retry.exists, "Retry cannot help once the Tor process has stopped")
        snapshot("relaunch")

        // Connected: the row leaves and the header returns to the top of the safe area.
        next.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: banner)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 20), .completed, "The row must leave when connected")
        snapshot("connected")
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            abs(headerTop - CGFloat(number("safeTop"))) <= 0.5
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 20), .completed,
                       "Without a row the header sits at the top of the safe area, found \(headerTop)")
        // The buttons are centred in the header.
        let button = header.buttons.element(boundBy: 0).frame
        XCTAssertEqual(button.minY, CGFloat(number("safeTop")) + (CGFloat(number("headerHeight")) - button.height) / 2, accuracy: 0.5)
        XCTAssertTrue(header.buttons.element(boundBy: 0).isHittable)

        // And it comes back to the same place as the first time.
        next.tap()
        waitForStatus("Connecting to Tor")
        let again = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            abs(headerTop - original) <= 0.5
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [again], timeout: 20), .completed, "The layout must be the same every time the row appears")
        assertHeaderIsClear("connecting again")
    }

    func testRetryCannotBeRepeatedWhileOneIsRunning() {
        // A retry of a failed route is shown as an attempt, as the app shows it.
        launch(["failed", "retrying"])
        waitForStatus("Connecting to Tor")
        XCTAssertTrue(retry.exists)
        XCTAssertFalse(retry.isEnabled, "A second retry must not start while one is running")
        retry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertEqual(number("retries"), 0)
        assertHeaderIsClear("retrying")
    }

    func testPortugueseTextAtTheLargestSizesStaysClearOfTheHeader() {
        launch(["failed", "relaunch", "idle", "-AppleLanguages", "(pt-PT)",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        waitForStatus("Ligação privada indisponível")
        assertHeaderIsClear("large unavailable")
        assertRetryWorks("large unavailable")
        snapshot("portuguese-accessibility-text-unavailable")

        next.tap()
        waitForStatus("O Tor parou. Fecha completamente o XauXat e volta a abri-lo.")
        assertHeaderIsClear("large relaunch")
        snapshot("portuguese-accessibility-text-relaunch")

        next.tap()
        waitForStatus("A ligar ao Tor…")
        assertHeaderIsClear("large connecting")
        assertRetryWorks("large connecting")
    }

    func testLightAppearanceAndScrolling() {
        launch(["connecting", "light", "-AppleLanguages", "(pt-PT)"])
        waitForStatus("A ligar ao Tor…")
        assertHeaderIsClear("light")
        snapshot("portuguese-light-connecting")
        let before = (banner.frame, headerTop)
        app.swipeUp()
        app.swipeDown()
        XCTAssertEqual(banner.frame, before.0, "Scrolling the list must not move the row")
        XCTAssertEqual(headerTop, before.1, accuracy: 0.5, "Scrolling the list must not move the header")
        assertHeaderIsClear("after scrolling")
        // The other tabs keep the same header position.
        tab("contacts", 2).tap()
        assertHeaderIsClear("contacts tab")
        XCTAssertEqual(headerTop, before.1, accuracy: 0.5, "Every tab keeps the header in the same place")
        tab("chats", 0).tap()
        assertHeaderIsClear("chats tab")
    }

    func testAnOpenConversationStaysBelowTheStatus() {
        launch(["connecting"])
        app.buttons["fixture.open"].tap()
        let bar = app.navigationBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        XCTAssertTrue(banner.exists, "The status stays visible over an open conversation")
        XCTAssertLessThanOrEqual(banner.frame.maxY, bar.frame.minY + 0.5, "The row covers the conversation's navigation bar")
        let back = bar.buttons.firstMatch
        XCTAssertTrue(back.isHittable, "The back button must stay usable")
        snapshot("open-conversation")
        back.tap()
        XCTAssertTrue(header.waitForExistence(timeout: 20))
        assertHeaderIsClear("back from a conversation")
    }
}
