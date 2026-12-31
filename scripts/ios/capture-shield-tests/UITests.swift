import XCTest

final class CaptureShieldTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(pt-PT)", "-AppleLocale", "pt_PT"]
        app.launch()
        XCTAssertTrue(app.staticTexts["private"].waitForExistence(timeout: 20))
        waitForWarning(shown: false)
    }

    /// The warning in front of the app. The one behind the app is always there.
    private var warnings: XCUIElementQuery { app.staticTexts.matching(identifier: "capture.warning") }

    /// Keeps a real capture of the screen and checks that nothing of the magenta app is in it.
    private func snapshot(_ name: String) {
        let capture = XCUIScreen.main.screenshot()
        let proof = XCTAttachment(screenshot: capture)
        proof.name = name
        proof.lifetime = .keepAlways
        add(proof)
        XCTAssertFalse(containsMagenta(capture.image), "\(name): the app is visible in a capture")
    }

    private func containsMagenta(_ image: UIImage) -> Bool {
        let side = 100
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image.cgImage!, in: CGRect(x: 0, y: 0, width: side, height: side))
        return stride(from: 0, to: pixels.count, by: 4).contains {
            pixels[$0] > 180 && pixels[$0 + 2] > 180 && pixels[$0 + 1] < 90
        }
    }

    private func waitForWarning(shown: Bool) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { [app] _, _ in
            app!.buttons["Tap"].isHittable != shown
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
    }

    private func rotate(_ orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { [app] _, _ in
            (app!.frame.width > app!.frame.height) == orientation.isLandscape && app!.buttons["Tap"].isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 10), .completed)
    }

    private func checkAppStillWorks(taps: Int) {
        app.buttons["Tap"].tap()
        XCTAssertEqual(app.staticTexts["taps"].label, "Taps \(taps)")
    }

    func testAppKeepsWorkingInsideTheSecureLayer() {
        snapshot("app")
        checkAppStillWorks(taps: 1)
        app.buttons["Sheet"].tap()
        XCTAssertTrue(app.staticTexts["private.sheet"].waitForExistence(timeout: 5))
        snapshot("sheet")
        app.buttons["Close sheet"].tap()
        checkAppStillWorks(taps: 2)
        let message = app.textFields["message"]
        message.tap()
        // Return closes the keyboard: in landscape on a small iPhone it leaves no room for the buttons.
        message.typeText("Ola\n")
        XCTAssertEqual(message.value as? String, "Ola")
        // An iPhone app does not rotate on an iPad or on the outer screen of a folding iPhone.
        let screen = XCUIScreen.main.screenshot().image.size
        guard screen.height / screen.width > 1.7 else { return }
        rotate(.landscapeLeft)
        checkAppStillWorks(taps: 3)
        snapshot("app-landscape")
        rotate(.portrait)
        checkAppStillWorks(taps: 4)
    }

    func testScreenshotShowsTheWarningForAMoment() {
        app.buttons["Screenshot"].tap()
        waitForWarning(shown: true)
        XCTAssertEqual(warnings.firstMatch.label, "O que acontece no XauXat,\nfica no XauXat.")
        snapshot("screenshot-warning")
        waitForWarning(shown: false)
        checkAppStillWorks(taps: 1)
    }

    func testRecordingShowsTheWarningUntilItStops() {
        app.buttons["Record for 4 seconds"].tap()
        waitForWarning(shown: true)
        snapshot("recording-warning")
        waitForWarning(shown: false)
        checkAppStillWorks(taps: 1)
    }

    func testAppOpenedDuringARecordingShowsTheWarning() {
        app.terminate()
        app.launchArguments += ["-XauXatSimulatedScreenRecording", "YES"]
        app.launch()
        XCTAssertTrue(warnings.firstMatch.waitForExistence(timeout: 10))
        waitForWarning(shown: true)
        snapshot("opened-while-recording")
    }

    private func backgroundAndReturn() {
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        let left = XCTNSPredicateExpectation(predicate: NSPredicate { [app] _, _ in
            [.runningBackground, .runningBackgroundSuspended].contains(app!.state)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [left], timeout: 10), .completed)
        app.activate()
    }

    func testReturningDuringARecordingShowsTheWarning() {
        app.buttons["Record once in the background"].tap()
        backgroundAndReturn()
        waitForWarning(shown: true)
        snapshot("returned-while-recording")
    }

    func testMissingSecureLayerKeepsContentCoveredUntilRetrySucceeds() {
        app.terminate()
        app.launchArguments += ["-MissingSecureLayerUntilBackground"]
        app.launch()
        XCTAssertTrue(warnings.firstMatch.waitForExistence(timeout: 10))
        // Stay covered past the entire initial retry sequence. A warning behind
        // the app alone would still leave the button tappable and the image magenta.
        let exposed = XCTNSPredicateExpectation(predicate: NSPredicate { [app] _, _ in
            let button = app!.buttons["Tap"]
            return button.exists && button.isHittable
        }, object: nil)
        exposed.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [exposed], timeout: 2), .completed)
        snapshot("missing-secure-layer")

        backgroundAndReturn()
        waitForWarning(shown: false)
        checkAppStillWorks(taps: 1)
        snapshot("protected-after-retry")
    }
}
