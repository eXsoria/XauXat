import XCTest

final class HomeChatTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    }

    private var row: XCUIElement { app.buttons["xauxat.chat.@7"] }
    private var result: XCUIElement { app.staticTexts["delete.result"] }

    private func action(_ title: String) -> XCUIElement {
        let buttons = app.buttons.matching(identifier: title)
        return buttons.allElementsBoundByIndex.first(where: { $0.isHittable }) ?? buttons.firstMatch
    }

    private func waitUntil(_ condition: @escaping () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, file: file, line: line)
    }

    private func revealActions(for target: XCUIElement? = nil, expected: String = "Delete") {
        XCTAssertFalse(app.staticTexts["legacy.row"].exists, "Deleted contacts must use the ScrollView-compatible row")
        let row = target ?? self.row
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        waitUntil { row.isHittable }
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        let end = row.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end)
        waitUntil { self.action(expected).isHittable }
    }

    private func requestDeletion() {
        revealActions()
        action("Delete").tap()
        XCTAssertTrue(app.buttons["Delete chat"].waitForExistence(timeout: 3))
    }

    private func assertResult(_ expected: String) {
        XCTAssertTrue(app.staticTexts[expected].waitForExistence(timeout: 5))
        XCTAssertEqual(result.label, expected)
    }

    private func proof(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testRemoteDeletedContactCanBeCancelledRemovedAndStaysRemovedAfterRelaunch() {
        app.launch()
        requestDeletion()
        XCTAssertTrue(app.staticTexts["This contact and its conversation will be permanently deleted."].exists)
        proof("deleted-contact-confirmation")
        if app.buttons["Cancel"].exists {
            app.buttons["Cancel"].tap()
        } else {
            // iOS can present confirmationDialog as a popover: its system
            // dismissal region replaces the explicit Cancel button.
            let dismissRegion = app.otherElements["PopoverDismissRegion"]
            XCTAssertTrue(dismissRegion.waitForExistence(timeout: 3))
            dismissRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.9)).tap()
        }
        waitUntil { !self.app.buttons["Delete chat"].exists }
        XCTAssertTrue(row.exists)
        XCTAssertEqual(result.label, "No deletion")
        requestDeletion()
        app.buttons["Delete chat"].tap()
        assertResult("Full deletion notify=false")
        XCTAssertFalse(row.exists)
        proof("deleted-contact-removed")
        app.terminate()
        app.launchArguments.append("preserve-store")
        app.launch()
        XCTAssertFalse(row.exists)
    }

    func testGroupCanClearItsHistoryWithoutDeletingContactWithSameNumericID() {
        app.launchArguments.append("group-and-contact")
        app.launch()
        let group = app.buttons["xauxat.chat.#7"]
        revealActions(for: group, expected: "Clear")
        action("More").tap()
        XCTAssertTrue(app.buttons["Clear conversation"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Delete contact"].exists)
        app.buttons["Clear conversation"].tap()
        XCTAssertTrue(app.staticTexts["Clear conversation?"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["All messages will be deleted - this cannot be undone! The messages will be deleted ONLY for you."].exists)
        proof("clear-group-history-confirmation")
        action("Clear").doubleTap()
        assertResult("Cleared #7 1 time(s)")
        XCTAssertTrue(group.exists)
        XCTAssertTrue(row.exists)
    }

    func testContactOnlyDeletionRejectsGroupWithSameNumericID() {
        app.launchArguments.append("group-and-contact")
        app.launch()
        app.buttons["Check contact-only API"].tap()
        assertResult("Rejected group before 0 contact requests")
        XCTAssertTrue(app.buttons["xauxat.chat.#7"].exists)
        XCTAssertTrue(row.exists)
    }

    func testLocallyDeletedContactCanBeRemoved() {
        app.launchArguments.append("deleted-by-user")
        app.launch()
        requestDeletion()
        app.buttons["Delete chat"].tap()
        assertResult("Full deletion notify=false")
        XCTAssertFalse(row.exists)
    }

    func testFailedDeletionShowsErrorAndKeepsRowForRetry() {
        app.launchArguments.append("fail-once")
        app.launch()
        requestDeletion()
        app.buttons["Delete chat"].tap()
        XCTAssertTrue(app.alerts["Error deleting chat!"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Error: Local store unavailable"].exists)
        proof("deletion-error-retains-contact")
        app.alerts.buttons.firstMatch.tap()
        waitUntil { !self.app.alerts.firstMatch.exists }
        XCTAssertTrue(row.exists)
        XCTAssertEqual(result.label, "No deletion")
        requestDeletion()
        app.buttons["Delete chat"].tap()
        assertResult("Full deletion notify=false")
    }

    func testActiveConversationDeletionStillRetainsContact() {
        app.launchArguments.append("active")
        app.launch()
        requestDeletion()
        XCTAssertTrue(app.staticTexts["The conversation will be deleted. The contact will remain in Contacts."].exists)
        app.buttons["Delete chat"].tap()
        assertResult("Messages deleted; contact retained")
    }

    func testMoreMenuRemovesInactiveContactWithoutNotification() {
        app.launch()
        revealActions()
        action("More").tap()
        XCTAssertTrue(app.buttons["Delete contact"].waitForExistence(timeout: 3))
        app.buttons["Delete contact"].tap()
        XCTAssertTrue(app.staticTexts["This contact and its conversation will be permanently deleted."].waitForExistence(timeout: 5))
        app.buttons["Delete contact"].tap()
        assertResult("Full deletion notify=false")
    }

    func testMoreMenuDeletesActiveContactWithNotification() {
        app.launchArguments.append("active")
        app.launch()
        revealActions()
        action("More").tap()
        XCTAssertTrue(app.buttons["Delete contact"].waitForExistence(timeout: 3))
        app.buttons["Delete contact"].tap()
        XCTAssertTrue(app.staticTexts["This contact and its conversation will be permanently deleted."].waitForExistence(timeout: 5))
        app.buttons["Delete contact"].tap()
        assertResult("Full deletion notify=true")
    }

    func testReceivedDeletionKeepsSwipeAvailableWithoutDeletingAutomatically() {
        app.launchArguments.append("active")
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.buttons["Receive deletion event"].tap()
        XCTAssertEqual(result.label, "No deletion")
        requestDeletion()
        app.buttons["Delete chat"].tap()
        assertResult("Full deletion notify=false")
    }

    func testLongChatListScrollsBothWaysFromRowsAndStillRevealsSearch() {
        app.launchArguments.append("many-chats")
        app.launch()
        let first = app.buttons["xauxat.chat.@1"]
        let sixth = app.buttons["xauxat.chat.@6"]
        XCTAssertTrue(sixth.waitForExistence(timeout: 5))
        waitUntil { sixth.isHittable }
        let originalY = sixth.frame.minY
        let start = sixth.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -260)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        waitUntil { sixth.frame.minY < originalY - 150 && !first.isHittable }
        XCTAssertEqual(app.staticTexts["open.result"].label, "Opened 0")
        proof("long-chat-list-scrolled-down")

        let scrolledY = sixth.frame.minY
        let back = sixth.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        back.press(forDuration: 0.1, thenDragTo: back.withOffset(CGVector(dx: 0, dy: 300)),
                   withVelocity: .slow, thenHoldForDuration: 0.1)
        waitUntil { first.isHittable && sixth.frame.minY > scrolledY + 150 }
        XCTAssertTrue(app.textFields["Search conversations"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["open.result"].label, "Opened 0")
        proof("long-chat-list-scrolled-up-with-search")
        first.tap()
        XCTAssertEqual(app.staticTexts["open.result"].label, "Opened 1")
    }

    func testHorizontalActionsStillWorkAfterScrollingLongChatList() {
        app.launchArguments.append("many-chats")
        app.launch()
        let sixth = app.buttons["xauxat.chat.@6"]
        XCTAssertTrue(sixth.waitForExistence(timeout: 5))
        let originalY = sixth.frame.minY
        let start = sixth.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -260)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        waitUntil { sixth.frame.minY < originalY - 150 && sixth.isHittable }
        revealActions(for: sixth)
        XCTAssertEqual(app.staticTexts["open.result"].label, "Opened 0")
        action("More").tap()
        XCTAssertTrue(app.buttons["Delete contact"].waitForExistence(timeout: 3))
        proof("horizontal-actions-after-vertical-scroll")
    }
}

