import XCTest

// Run on the freshly created CI simulator with the actual XauXat app installed.
// Do not issue an acceptance receipt or connect to live operators in this test.
final class InstalledAppTests: XCTestCase {
    func testFreshInstallRequiresNetworkAgreement() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "pt.exsoria.xauxat")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let welcome = app.buttons["CONTINUE PRIVATELY"]
        let age = app.switches["network-terms-age"].firstMatch
        let operators = app.switches["network-terms-operators"].firstMatch
        let accept = app.buttons["network-terms-accept"]
        let decline = app.buttons["network-terms-decline"]

        func bringIntoView(_ element: XCUIElement) {
            for _ in 0..<3 {
                if element.isHittable { return }
                app.swipeUp()
            }
            XCTAssertTrue(element.isHittable)
        }

        func expectConsentState(_ enabled: Bool) {
            XCTAssertTrue(accept.waitForExistence(timeout: 10))
            XCTAssertEqual(accept.isEnabled, enabled)
            XCTAssertFalse(welcome.exists)
        }

        func toggle(_ control: XCUIElement) {
            bringIntoView(control)
            // SwiftUI can expose the whole labelled row as a single switch.
            control.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }

        XCTAssertTrue(app.staticTexts["Connect to the SimpleX network"].waitForExistence(timeout: 20))
        // The user can see the agreement. An iOS screen capture must show only
        // the shield. The host checks this attachment using Vision.
        let protected = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        protected.name = "protected-consent"
        protected.lifetime = .keepAlways
        add(protected)
        let terms = app.buttons["Read the network terms · 28 Dec 2026"]
        bringIntoView(terms)
        terms.tap()
        XCTAssertTrue(app.navigationBars["Network terms"].waitForExistence(timeout: 10))
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "SimpleX Chat Operators Privacy Policy")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10), "The bundled network policy must be readable offline")
        app.buttons["Done"].tap()
        XCTAssertTrue(age.waitForExistence(timeout: 10))
        XCTAssertTrue(operators.exists)
        XCTAssertEqual(age.value as? String, "0")
        XCTAssertEqual(operators.value as? String, "0")
        expectConsentState(false)

        toggle(age)
        XCTAssertEqual(age.value as? String, "1")
        expectConsentState(false)
        toggle(operators)
        XCTAssertEqual(operators.value as? String, "1")
        expectConsentState(true)
        toggle(age)
        XCTAssertEqual(age.value as? String, "0")
        XCTAssertEqual(operators.value as? String, "1")
        expectConsentState(false)
        bringIntoView(decline)
        decline.tap()
        let review = app.buttons["Review network terms"]
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        XCTAssertFalse(welcome.exists)
        bringIntoView(review)
        review.tap()
        XCTAssertTrue(age.waitForExistence(timeout: 10))
        XCTAssertEqual(age.value as? String, "0")
        XCTAssertEqual(operators.value as? String, "0")
        expectConsentState(false)
        app.terminate()
        app.launch()
        XCTAssertTrue(age.waitForExistence(timeout: 20))
        XCTAssertEqual(age.value as? String, "0")
        XCTAssertEqual(operators.value as? String, "0")
        expectConsentState(false)
    }
}
