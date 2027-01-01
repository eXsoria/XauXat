import XCTest

final class HomeChatTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    }

    override func tearDownWithError() throws {
        // A failed assertion must not leave the previous scene alive for the next fixture.
        if app.state != .notRunning { app.terminate() }
        app = nil
    }

    private var row: XCUIElement { app.buttons["xauxat.chat.@7"] }
    private var result: XCUIElement { app.staticTexts["delete.result"] }

    /// On a busy runner the first tap can land before the field takes the
    /// keyboard, and typing then fails.
    private func focus(_ field: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0..<2 {
            field.tap()
            let wait = expectation(for: focused, evaluatedWith: field)
            if XCTWaiter.wait(for: [wait], timeout: 5) == .completed { return }
        }
        XCTFail("The field did not take the keyboard", file: file, line: line)
    }

    func testArchivePINSettings() {
        for (flags, button, expected) in [
            (["archive-options"], "xauxat.archive.useAppPIN", "app"),
            (["archive-options", "dark", "linked"], "xauxat.archive.manualPIN", "manual"),
            (["archive-options", "no-app-pin"], "xauxat.settings.back", "close")
        ] {
            app.launchArguments += flags
            app.launch()
            let appPIN = app.buttons["xauxat.archive.useAppPIN"]
            let manual = app.buttons["xauxat.archive.manualPIN"]
            XCTAssertTrue(appPIN.waitForExistence(timeout: 5))
            XCTAssertTrue(manual.exists)
            XCTAssertTrue(app.navigationBars["Hidden groups PIN"].exists)
            XCTAssertEqual(appPIN.isEnabled, expected == "app")
            XCTAssertTrue(manual.isEnabled)
            XCTAssertEqual(appPIN.frame.minX, manual.frame.minX, accuracy: 1)
            XCTAssertEqual(appPIN.frame.maxY, manual.frame.minY, accuracy: 2)
            XCTAssertGreaterThanOrEqual(appPIN.frame.height, 58)
            // Capture the full simulator display without another app element lookup.
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = flags.joined(separator: "-")
            shot.lifetime = .keepAlways
            add(shot)
            app.buttons[button].tap()
            XCTAssertTrue(app.staticTexts["archive.result"].waitForExistence(timeout: 5))
            XCTAssertEqual(app.staticTexts["archive.result"].label, expected)
            app.terminate()
            app.launchArguments.removeLast(flags.count)
        }
    }

    private func swipeAction(_ action: String, on chatID: String = "@7") -> XCUIElement {
        app.buttons["xauxat.chatAction.\(action).\(chatID)"]
    }

    private func waitUntil(_ condition: @escaping () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, file: file, line: line)
    }

    private func revealActions(for chatID: String = "@7") {
        XCTAssertFalse(app.staticTexts["legacy.row"].exists, "Deleted contacts must use the ScrollView-compatible row")
        let row = app.buttons["xauxat.chat.\(chatID)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        waitUntil { row.isHittable }
        // The row moves under the finger. Anchor both points to the window.
        let frame = row.frame
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.minX + 0.9 * frame.width, dy: frame.midY))
        let end = start.withOffset(CGVector(dx: -0.8 * frame.width, dy: 0))
        // This row also has a long-press context menu. Start moving promptly
        // and lift at the end of the drag, as for a normal horizontal swipe.
        start.press(forDuration: 0.05, thenDragTo: end)
        let action = swipeAction("destructive", on: chatID)
        let revealed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            action.exists && action.isHittable
        }, object: nil)
        if XCTWaiter.wait(for: [revealed], timeout: 10) != .completed {
            proof("actions-not-revealed")
            XCTFail("No accessible destructive action after swiping chat \(chatID) from \(frame)")
        }
    }

    private func requestDeletion() {
        revealActions()
        swipeAction("destructive").tap()
        XCTAssertTrue(app.alerts["Delete chat?"].waitForExistence(timeout: 5))
    }

    private func assertResult(_ expected: String) {
        waitUntil { self.result.label == expected }
        XCTAssertEqual(result.label, expected)
    }

    private func proof(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// On a slow simulator the menu can still be closing and take the first tap.
    private func selectAllAndDelete() {
        let selectAll = app.buttons["Select all"], delete = app.buttons["Delete (2)"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 5))
        selectAll.tap()
        if !delete.waitForExistence(timeout: 5) { selectAll.tap() }
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "Select all must select both chats")
        delete.tap()
    }

    private func selectEverything() {
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Select more"].waitForExistence(timeout: 5))
        app.buttons["Select more"].tap()
        selectAllAndDelete()
        XCTAssertTrue(app.alerts["Delete selected items?"].waitForExistence(timeout: 5))
        app.alerts.buttons["Delete"].tap()
        XCTAssertTrue(app.buttons["Accept PIN"].waitForExistence(timeout: 5))
    }

    func testBottomNavigationSwitchesAllFivePages() {
        app.launchArguments.append("tab-navigation")
        for appearance in ["light-bar", "dark-bar"] {
            app.launchArguments.append(appearance)
            app.launch()
            XCTAssertTrue(app.staticTexts["page.chats"].waitForExistence(timeout: 5))
            // The native tab bar can expose only the accessible label after
            // changing appearance. Check the destination after every tap.
            let pages = [("groups", "Groups"), ("contacts", "Contacts"), ("notes", "Vault"),
                         ("settings", "Settings"), ("chats", "Chats")]
            for (tab, label) in pages {
                let match = NSPredicate(format: "identifier == %@ OR label == %@", "xauxat.tab.\(tab)", label)
                let item = app.buttons.matching(match).firstMatch
                XCTAssertTrue(item.waitForExistence(timeout: 5))
                waitUntil { item.isHittable }
                item.tap()
                XCTAssertTrue(app.staticTexts["page.\(tab)"].waitForExistence(timeout: 5),
                              "Tapping \(label) must show \(tab) in \(appearance)")
                if tab == "settings" || tab == "chats" { proof("\(appearance)-\(tab)") }
            }
            app.terminate()
            app.launchArguments.removeLast()
        }
    }

    func testOneAuthorizationForTheConfirmedSetOnly() {
        app.launchArguments += ["manual-pin", "group-and-contact", "second-contact", "active"]
        app.launch()
        selectEverything()
        XCTAssertEqual(app.staticTexts["pin.count"].label, "Prompts 1, deletions 0, clears 0")
        app.buttons["Accept PIN"].tap()
        waitUntil { self.app.staticTexts["pin.count"].label == "Prompts 1, deletions 2, clears 0" }
        assertResult("Messages deleted; contact retained")
        XCTAssertTrue(app.buttons["xauxat.chat.@8"].exists)
        XCTAssertFalse(app.buttons["xauxat.chat.#7"].exists)
        XCTAssertTrue(row.exists)
    }

    func testSelectAllContactsIncludesClearedHistoryAndDoesNotNotify() {
        app.launchArguments += ["manual-pin", "archived-contact", "active"]
        app.launch()
        XCTAssertTrue(app.buttons["@7"].waitForExistence(timeout: 5))
        app.buttons["@7"].press(forDuration: 1.0)
        app.buttons["Select more"].tap()
        selectAllAndDelete()
        app.alerts.buttons["Delete"].tap()
        XCTAssertTrue(app.buttons["Accept PIN"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["pin.count"].label, "Prompts 1, deletions 0, clears 0")
        app.buttons["Accept PIN"].tap()
        waitUntil { self.app.staticTexts["pin.count"].label == "Prompts 1, deletions 2, clears 0" }
        assertResult("Full deletion notify=false")
    }

    func testVaultSelectionAndConfirmationUseVaultName() {
        app.launchArguments += ["named-vault"]
        app.launch()
        app.buttons["Open vault"].press(forDuration: 1.0)
        app.buttons["Select more"].tap()
        XCTAssertTrue(app.buttons["Travel docs"].waitForExistence(timeout: 5))
        app.buttons["Delete (1)"].tap()
        let names = app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Travel docs"))
        XCTAssertTrue(names.firstMatch.waitForExistence(timeout: 5))
        app.alerts.buttons["Cancel"].tap()
        assertResult("No deletion")
    }

    func testDetailClearRequiresFreshPIN() {
        app.launchArguments += ["manual-pin", "detail-clear", "active"]
        app.launch()
        app.buttons["Clear from details"].tap()
        XCTAssertTrue(app.buttons["Cancel PIN"].waitForExistence(timeout: 5))
        app.buttons["Cancel PIN"].tap()
        XCTAssertEqual(app.staticTexts["pin.count"].label, "Prompts 1, deletions 0, clears 0")
        app.buttons["Clear from details"].tap()
        app.buttons["Accept PIN"].tap()
        waitUntil { self.app.staticTexts["pin.count"].label == "Prompts 2, deletions 0, clears 1" }
    }

    func testOwnerChangeInvalidatesAuthorization() {
        app.launchArguments += ["manual-pin", "group-and-contact", "second-contact"]
        app.launch()
        selectEverything()
        app.buttons["Change owner"].tap()
        waitUntil { !self.app.buttons["Select all"].exists }
        app.buttons["Accept PIN"].tap()
        waitUntil { !self.app.buttons["Accept PIN"].exists }
        XCTAssertEqual(app.staticTexts["pin.count"].label, "Prompts 1, deletions 0, clears 0")
        XCTAssertTrue(row.exists)
    }

    func testSingleSwipeAlsoRequiresPIN() {
        app.launchArguments.append("manual-pin")
        app.launch()
        requestDeletion()
        app.alerts["Delete chat?"].buttons["Delete chat"].tap()
        XCTAssertTrue(app.buttons["Cancel PIN"].waitForExistence(timeout: 5))
        app.buttons["Cancel PIN"].tap()
        XCTAssertEqual(app.staticTexts["pin.count"].label, "Prompts 1, deletions 0, clears 0")
        XCTAssertTrue(row.exists)
    }

    func testRemoteDeletedContactCanBeCancelledRemovedAndStaysRemovedAfterRelaunch() {
        app.launch()
        requestDeletion()
        XCTAssertTrue(app.staticTexts["This contact and its conversation will be permanently deleted."].exists)
        proof("deleted-contact-confirmation")
        app.alerts.buttons["Cancel"].tap()
        waitUntil { !self.app.alerts["Delete chat?"].exists }
        XCTAssertTrue(row.exists)
        XCTAssertEqual(result.label, "No deletion")
        requestDeletion()
        app.alerts["Delete chat?"].buttons["Delete chat"].tap()
        assertResult("Full deletion notify=false")
        XCTAssertFalse(row.exists)
        proof("deleted-contact-removed")
        app.terminate()
        app.launchArguments.append("preserve-store")
        app.launch()
        XCTAssertFalse(row.exists)
    }

    func testArchiveFromSwipeAndMoreUsesTheSelectedChat() {
        for (id, fixture) in [("@7", "group-and-contact"), ("#7", "groups-only")] {
            app.launchArguments.append(fixture)
            app.launch()
            revealActions(for: id)
            swipeAction("archive", on: id).tap()
            assertResult("Archive request 1 for " + id)
            revealActions(for: id)
            swipeAction("more", on: id).tap()
            let archive = app.buttons["xauxat.more.archive." + id]
            XCTAssertTrue(archive.waitForExistence(timeout: 3))
            XCTAssertEqual(archive.label, id == "#7" ? "Hide group" : "Hide conversation")
            archive.tap()
            assertResult("Archive request 2 for " + id)
            XCTAssertEqual(app.staticTexts["open.result"].label, "Opened 0")
            app.terminate()
            app.launchArguments.removeLast()
        }
    }

    func testGroupCanClearItsHistoryWithoutDeletingContactWithSameNumericID() {
        app.launchArguments += ["group-and-contact", "groups-only"]
        app.launch()
        let group = app.buttons["xauxat.chat.#7"]
        revealActions(for: "#7")
        swipeAction("more", on: "#7").tap()
        XCTAssertTrue(app.buttons["Clear conversation"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Delete contact"].exists)
        app.buttons["Clear conversation"].tap()
        XCTAssertTrue(app.staticTexts["Clear conversation?"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["All messages will be deleted - this cannot be undone! The messages will be deleted ONLY for you."].exists)
        proof("clear-group-history-confirmation")
        app.alerts["Clear conversation?"].buttons["Clear"].tap()
        assertResult("Cleared #7 1 time(s)")
        XCTAssertTrue(group.exists)
        XCTAssertFalse(row.exists)
        XCTAssertEqual(app.staticTexts["contact.state"].label, "Contact retained")
    }

    func testContactOnlyDeletionRejectsGroupWithSameNumericID() {
        app.launchArguments.append("group-and-contact")
        app.launch()
        app.buttons["Check contact-only API"].tap()
        assertResult("Rejected group before 0 contact requests")
        XCTAssertFalse(app.buttons["xauxat.chat.#7"].exists)
        XCTAssertTrue(row.exists)
    }

    func testLocallyDeletedContactCanBeRemoved() {
        app.launchArguments.append("deleted-by-user")
        app.launch()
        requestDeletion()
        app.alerts["Delete chat?"].buttons["Delete chat"].tap()
        assertResult("Full deletion notify=false")
        XCTAssertFalse(row.exists)
    }

    func testFailedDeletionShowsErrorAndKeepsRowForRetry() {
        app.launchArguments.append("fail-once")
        app.launch()
        requestDeletion()
        app.alerts["Delete chat?"].buttons["Delete chat"].tap()
        XCTAssertTrue(app.alerts["Error deleting chat!"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Error: Local store unavailable"].exists)
        proof("deletion-error-retains-contact")
        app.alerts.buttons.firstMatch.tap()
        waitUntil { !self.app.alerts.firstMatch.exists }
        XCTAssertTrue(row.exists)
        XCTAssertEqual(result.label, "No deletion")
        requestDeletion()
        app.alerts["Delete chat?"].buttons["Delete chat"].tap()
        assertResult("Full deletion notify=false")
    }

    func testActiveConversationDeletionStillRetainsContact() {
        app.launchArguments.append("active")
        app.launch()
        requestDeletion()
        XCTAssertTrue(app.staticTexts["The conversation will be deleted. The contact will remain in Contacts."].exists)
        app.alerts["Delete chat?"].buttons["Delete chat"].tap()
        assertResult("Messages deleted; contact retained")
    }

    func testMoreMenuRemovesInactiveContactWithoutNotification() {
        app.launch()
        revealActions()
        swipeAction("more").tap()
        XCTAssertTrue(app.buttons["Delete contact"].waitForExistence(timeout: 3))
        app.buttons["Delete contact"].tap()
        XCTAssertTrue(app.staticTexts["This contact and its conversation will be permanently deleted."].waitForExistence(timeout: 5))
        app.alerts["Delete contact?"].buttons["Delete contact"].tap()
        assertResult("Full deletion notify=false")
    }

    func testMoreMenuDeletesActiveContactSilently() {
        app.launchArguments.append("active")
        app.launch()
        revealActions()
        swipeAction("more").tap()
        XCTAssertTrue(app.buttons["Delete contact"].waitForExistence(timeout: 3))
        app.buttons["Delete contact"].tap()
        XCTAssertTrue(app.staticTexts["This contact and its conversation will be permanently deleted."].waitForExistence(timeout: 5))
        app.alerts["Delete contact?"].buttons["Delete contact"].tap()
        assertResult("Full deletion notify=false")
    }

    func testReceivedDeletionKeepsSwipeAvailableWithoutDeletingAutomatically() {
        app.launchArguments.append("active")
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.buttons["Receive deletion event"].tap()
        XCTAssertEqual(result.label, "No deletion")
        requestDeletion()
        app.alerts["Delete chat?"].buttons["Delete chat"].tap()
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
        // Let scroll velocity settle before lifting so the sixth row stays visible.
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -240)),
                    withVelocity: .slow, thenHoldForDuration: 0.5)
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

    func testRelayNoticeAppearsOnlyWhileRelaysAreNotReady() {
        let unstable = app.descendants(matching: .any)["xauxat.relayNotice.unstable"]
        let connecting = app.descendants(matching: .any)["xauxat.relayNotice.connecting"]
        app.launchArguments.append("active")
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(unstable.exists || connecting.exists, "Settled relays show no notice")
        let settledY = row.frame.minY
        app.terminate()

        app.launchArguments.append("relays-connecting")
        app.launch()
        XCTAssertTrue(connecting.waitForExistence(timeout: 5))
        XCTAssertTrue(connecting.label.contains("Connecting to relays"))
        XCTAssertFalse(unstable.exists)
        app.terminate()

        app.launchArguments[app.launchArguments.count - 1] = "relays-unstable"
        app.launch()
        XCTAssertTrue(unstable.waitForExistence(timeout: 5))
        XCTAssertTrue(unstable.label.contains("Still connecting to relays"))
        XCTAssertTrue(unstable.label.contains("New messages may arrive late. Keep XauXat open while it reconnects."),
                      "The notice is read out as one message")
        XCTAssertFalse(connecting.exists)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(row.frame.minY, unstable.frame.maxY, "The notice sits above the conversations, never over them")
        XCTAssertGreaterThan(row.frame.minY, settledY, "The notice takes its own space in the layout")
        XCTAssertTrue(row.isHittable)
        row.tap()
        waitUntil { self.app.staticTexts["open.result"].label == "Opened 1" }
        proof("relay-notice-unstable")
    }

    func testHorizontalActionsStillWorkAfterScrollingLongChatList() {
        app.launchArguments.append("many-chats")
        app.launch()
        let sixth = app.buttons["xauxat.chat.@6"]
        XCTAssertTrue(sixth.waitForExistence(timeout: 5))
        waitUntil { sixth.isHittable }
        let originalY = sixth.frame.minY
        let start = sixth.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // Let scroll velocity settle before lifting so the sixth row stays visible.
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -240)),
                    withVelocity: .slow, thenHoldForDuration: 0.5)
        waitUntil { sixth.frame.minY < originalY - 150 && sixth.isHittable }
        revealActions(for: "@6")
        XCTAssertEqual(app.staticTexts["open.result"].label, "Opened 0")
        swipeAction("more", on: "@6").tap()
        XCTAssertTrue(app.buttons["Delete contact"].waitForExistence(timeout: 3))
        proof("horizontal-actions-after-vertical-scroll")
    }

    func testLinkedGroupArchiveUsesButtonWithoutTypingInSearch() {
        app.launchArguments += ["groups-only", "linked-archive"]
        app.launch()
        let group = app.buttons["xauxat.chat.#7"]
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        let start = group.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        let archive = app.buttons["xauxat.search.archive"]
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        let hidden = app.buttons["xauxat.hiddenGroup.#8"]
        XCTAssertFalse(hidden.exists)
        archive.tap()
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        app.buttons["Close"].tap()
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertFalse(hidden.exists)
    }

    func testHiddenGroupsRequireSubmittedPINAndCloseReturnsToNormalSearch() {
        app.launchArguments.append("groups-only")
        app.launch()
        let group = app.buttons["xauxat.chat.#7"]
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        let start = group.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        let search = app.textFields["Search groups"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let hidden = app.buttons["xauxat.hiddenGroup.#8"]
        focus(search)
        search.typeText("012345")
        XCTAssertFalse(hidden.exists)
        search.typeText("\n")
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        XCTAssertFalse(group.exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertFalse(hidden.exists)
    }

    func testChatsExcludeGroupsAndVaultsBeforeAndDuringSearch() {
        app.launchArguments += ["mixed-chats", "linked-archive"]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["xauxat.chat.#9"].exists)
        for id in ["*7", "#7", "#8", "#10", "#11"] {
            XCTAssertFalse(app.buttons["xauxat.chat.\(id)"].exists)
        }
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        let search = app.textFields["Search conversations"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["xauxat.search.archive"].exists)
        focus(search)
        search.typeText("GROUP")
        XCTAssertTrue(app.staticTexts["No conversations match your search."].waitForExistence(timeout: 5))
    }

    func testGroupsExcludeHiddenChatsChannelsAndSecondaryScopesDuringSearch() {
        app.launchArguments.append("groups-only")
        app.launch()
        let group = app.buttons["xauxat.chat.#7"]
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Groups"].exists)
        for id in ["@7", "*7", "#8", "#9", "#10", "#11"] {
            XCTAssertFalse(app.buttons["xauxat.chat.\(id)"].exists)
        }
        let start = group.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        let search = app.textFields["Search groups"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        focus(search)
        search.typeText("GROUP")
        XCTAssertTrue(group.exists)
        for id in ["@7", "*7", "#8", "#9", "#10", "#11"] {
            XCTAssertFalse(app.buttons["xauxat.chat.\(id)"].exists)
        }
        search.typeText("absent")
        XCTAssertTrue(app.staticTexts["No groups match your search."].waitForExistence(timeout: 5))
    }
}
