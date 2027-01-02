import XCTest

final class VoiceRecordingTests: XCTestCase {
    var app: XCUIApplication!
    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    }
    override func tearDownWithError() throws {
        // Release AVAudioSession and any pending permission request before
        // another test resets the grant or starts the next recording.
        if app.state != .notRunning { app.terminate() }
        app = nil
    }
    private var mic: XCUIElement { app.buttons["voice.record"] }
    private func openRecorder() {
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.mic.exists && self.mic.isHittable && self.app.staticTexts["Phase idle"].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed,
                       "The composer must be ready before sending a gesture")
    }
    /// The recording's audio must follow its index directly, without the
    /// space AVFoundation reserves ahead of it in every M4A it writes.
    private func assertNoContainerPadding(_ stage: String) {
        let label = app.staticTexts["voice.audioOffset"].label
        guard let offset = Int(label.split(separator: " ").last ?? "") else {
            return XCTFail("\(stage): unreadable audio position '\(label)'")
        }
        XCTAssertGreaterThan(offset, 0, "\(stage): the recording must be a readable M4A")
        XCTAssertLessThan(offset, 8192, "\(stage): the recording still carries reserved container space")
    }
    private func snapshot(_ name: String) {
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = name
        proof.lifetime = .keepAlways
        add(proof)
    }
    private func preview(canResume: Bool = true) {
        let phase = app.staticTexts["voice.phase"]
        let send = app.buttons["voice.send"]
        let recordingError = app.staticTexts["voice.error"]
        // Joining resumed AAC segments can take longer on a loaded simulator.
        // Require the actual completed preview, retaining every audio assertion.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            phase.exists && phase.label == "Phase preview" && send.exists && send.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 60), .completed,
                       "Preview did not finish: \(phase.label); \(recordingError.label)")
        if canResume {
            XCTAssertTrue(app.buttons["voice.resume"].isHittable)
            XCTAssertTrue(app.buttons["voice.paused.filters"].isHittable)
        } else {
            XCTAssertFalse(app.buttons["voice.resume"].exists, "The completed recorder cannot resume past the limit")
        }
        XCTAssertTrue(app.buttons["voice.delete"].isHittable)
        XCTAssertFalse(app.staticTexts["Playable 0.00"].exists, "A paused recording must already be playable")
        XCTAssertTrue(app.staticTexts["Sent 0"].exists, "Releasing must never send")
    }
    private func lockAndCaptureAudio(timeout: TimeInterval = 30) {
        let origin = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.8, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: -120)))
        let captured = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let phase = self.app.staticTexts["voice.phase"]
            let duration = self.app.staticTexts["voice.duration"]
            return phase.exists && phase.label == "Phase locked" && duration.exists
                && (Double(duration.label.split(separator: " ").last ?? "0") ?? 0) >= 1.5
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [captured], timeout: timeout), .completed,
                       "An explicit hands-free recording must capture real media before pausing")
    }
    func testStartingMicrophoneClosesPlayingSoundboard() {
        openRecorder()
        app.buttons["voice.expressions"].tap()
        app.buttons["Soundboard"].tap()
        XCTAssertTrue(app.buttons["Preview Ta-da"].waitForExistence(timeout: 5))
        app.buttons["Preview Ta-da"].tap()
        // The tray must close while capture continues. Measure captured media
        // after locking, rather than assuming audio preparation fits in a hold.
        lockAndCaptureAudio()
        XCTAssertFalse(app.buttons["Preview Ta-da"].exists, "Recording must close the soundboard")
        // The record and pause controls share an identifier. Verify the actual
        // pause surface and deliver a single touch long enough for a busy simulator.
        let pause = mic
        XCTAssertEqual(pause.label, "Pause recording")
        XCTAssertTrue(pause.isEnabled && pause.isHittable)
        pause.press(forDuration: 0.2)
        preview()
        let duration = Double(app.staticTexts["voice.playable"].label.split(separator: " ").last!)!
        XCTAssertGreaterThan(duration, 1, "Closing a playing tray cannot stop the microphone session")
    }

    func testHoldReleasePreviewResumeAndSend() {
        openRecorder()
        // Exercise a cold recording through the real UI, then discard it. The
        // measured hold below checks gestures after capture is available; it
        // does not impose a five-second deadline on cold simulator preparation.
        lockAndCaptureAudio(timeout: 60)
        mic.tap()
        preview()
        let coldFileDuration = Double(app.staticTexts["voice.playable"].label.split(separator: " ").last!)!
        XCTAssertGreaterThan(coldFileDuration, 1, "Cold preparation must produce playable AAC")
        app.buttons["voice.delete"].tap()
        XCTAssertTrue(app.staticTexts["Phase idle"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Sent 0"].exists)
        XCTAssertFalse(app.buttons["voice.send"].exists)
        XCTAssertTrue(app.staticTexts["Playable 0.00"].exists,
                      "Discarded preparation audio cannot supply the measured clip's duration")
        let record = mic
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            record.exists && record.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [hittable], timeout: 10), .completed)
        // Retain the actual physical hold/release and every preview/append check.
        record.press(forDuration: 5)
        preview()
        snapshot("released-recording-preview")
        let firstFileDuration = Double(app.staticTexts["voice.playable"].label.split(separator: " ").last!)!
        XCTAssertGreaterThan(firstFileDuration, 0.5, "The first hold must capture playable audio before testing resume")
        assertNoContainerPadding("released recording")
        app.buttons["voice.play"].tap()
        let first = app.staticTexts["voice.duration"].label
        app.buttons["voice.resume"].tap()
        XCTAssertTrue(mic.waitForExistence(timeout: 3))
        sleep(1)
        mic.tap()
        preview()
        XCTAssertNotEqual(first, app.staticTexts["voice.duration"].label, "Resume must extend the same recording")
        let resumedFileDuration = Double(app.staticTexts["voice.playable"].label.split(separator: " ").last!)!
        XCTAssertGreaterThan(resumedFileDuration, firstFileDuration + 0.5, "Resume must append audio to the same AAC file")
        assertNoContainerPadding("resumed recording")
        app.buttons["voice.send"].tap()
        XCTAssertTrue(app.staticTexts["Sent 1"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["Playable 0.00"].exists, "Finalized AAC must be playable")
    }
    func testSlideLeftCancelsWithoutLeavingMicrophoneRunning() {
        openRecorder()
        let origin = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: -140, dy: 0)))
        XCTAssertTrue(mic.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Phase idle"].exists)
        XCTAssertFalse(app.buttons["voice.send"].exists)
        mic.press(forDuration: 2)
        preview()
        app.buttons["voice.delete"].tap()
        XCTAssertTrue(app.staticTexts["Phase idle"].waitForExistence(timeout: 3))
    }
    func testSlideUpLocksAndPauseShowsPreview() {
        app.launchArguments += ["dark", "large-text"]
        openRecorder()
        let origin = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.8, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: -120)))
        XCTAssertTrue(app.staticTexts["Phase locked"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["voice.send"].exists)
        snapshot("hands-free-dark-accessibility-text")
        mic.tap()
        preview()
        XCTAssertTrue(app.staticTexts["Paused"].exists)
        app.buttons["voice.resume"].tap()
        XCTAssertTrue(app.staticTexts["Phase locked"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["Paused"].exists)
        mic.tap()
        preview()
        snapshot("preview-dark-accessibility-text")
    }
    func testBackgroundStopsLockedRecording() {
        openRecorder()
        // Background an active microphone, not one still preparing its audio session.
        lockAndCaptureAudio(timeout: 60)
        XCUIDevice.shared.press(.home)
        app.activate()
        preview()
    }
    func testLockedRecordingCanBeDeleted() {
        openRecorder()
        let origin = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.8, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: -120)))
        XCTAssertTrue(app.buttons["voice.cancel"].waitForExistence(timeout: 3))
        app.buttons["voice.cancel"].tap()
        XCTAssertTrue(app.staticTexts["Phase idle"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["voice.send"].exists)
    }
    func testDurationLimitEndsHandsFreeRecording() {
        app.launchArguments.append("short-limit")
        openRecorder()
        let origin = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: -120)))
        preview(canResume: false)
        XCTAssertFalse(app.staticTexts["Playable 0.00"].exists)
        let duration = Double(app.staticTexts["voice.playable"].label.split(separator: " ").last!)!
        XCTAssertEqual(duration, 6, accuracy: 0.3, "Hands-free capture must stop at the recording limit")
        XCTAssertTrue(app.staticTexts["Sent 0"].exists)
    }
    func testQuickTapDoesNotKeepRecording() {
        openRecorder()
        mic.tap()
        XCTAssertTrue(app.staticTexts["Phase idle"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["voice.send"].exists)
        XCTAssertTrue(app.staticTexts["Sent 0"].exists)
    }
    func testResumedRecordingHonorsTheTotalDurationLimit() {
        app.launchArguments.append("short-limit")
        openRecorder()
        // Measure the first segment in captured media, independent of how
        // much of a cold two-second hold would go to audio preparation.
        lockAndCaptureAudio(timeout: 60)
        mic.tap()
        preview()
        let first = Double(app.staticTexts["voice.playable"].label.split(separator: " ").last!)!
        XCTAssertGreaterThan(first, 1)
        XCTAssertLessThan(first, 6)
        app.buttons["voice.resume"].tap()
        preview(canResume: false)
        let duration = Double(app.staticTexts["voice.playable"].label.split(separator: " ").last!)!
        XCTAssertEqual(duration, 6, accuracy: 0.3, "Pausing cannot reset the total recording limit")
    }
    func testPermissionGrantedAfterFingerReleasedDoesNotStartRecording() {
        XCTAssertEqual(app.state, .notRunning, "Reset microphone access only after the previous recorder exits")
        app.resetAuthorizationStatus(for: .microphone)
        openRecorder()
        mic.press(forDuration: 0.2)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let microphone = springboard.alerts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Microphone")).firstMatch
        let allow = microphone.buttons["Allow"]
        // A released tap may cancel before the startup Task asks the OS. If
        // the real prompt appears, grant only after the finger has lifted.
        if allow.waitForExistence(timeout: 5) { allow.tap() }
        XCTAssertTrue(app.staticTexts["Phase idle"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["voice.send"].exists)
        XCTAssertTrue(app.staticTexts["Duration 0.00"].exists)
        XCTAssertTrue(app.staticTexts["Playable 0.00"].exists)
        XCTAssertTrue(app.staticTexts["Sent 0"].exists)

        let origin = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.8, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: -120)))
        // The new intent can be the first one to request permission. Observe
        // the real prompt or actual capture; never retry a timeout or failure.
        let permissionOrCapture = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            allow.exists || (self.app.staticTexts["Phase locked"].exists
                && (Double(self.app.staticTexts["voice.duration"].label.split(separator: " ").last ?? "0") ?? 0) >= 1.5)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [permissionOrCapture], timeout: 60), .completed,
                       "No permission prompt or media: \(app.staticTexts["voice.phase"].label), \(app.staticTexts["voice.duration"].label), \(app.staticTexts["voice.error"].label)")
        if allow.exists {
            allow.tap()
            // Presenting the OS prompt may cancel the held touch before its
            // slide-up locks. Only that empty, observed cancellation warrants
            // a new intentional gesture after permission has been granted.
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                self.app.staticTexts["Phase idle"].exists || self.app.staticTexts["Phase locked"].exists
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
            if app.staticTexts["Phase idle"].exists {
                XCTAssertTrue(app.staticTexts["Duration 0.00"].exists)
                XCTAssertTrue(app.staticTexts["Playable 0.00"].exists)
                XCTAssertTrue(app.staticTexts["Sent 0"].exists)
                XCTAssertFalse(app.buttons["voice.send"].exists)
                origin.press(forDuration: 0.8, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: -120)))
            }
        }
        let captured = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts["Phase locked"].exists
                && (Double(self.app.staticTexts["voice.duration"].label.split(separator: " ").last ?? "0") ?? 0) >= 1.5
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [captured], timeout: 60), .completed)
        mic.tap()
        preview()
        XCTAssertGreaterThan(Double(app.staticTexts["voice.playable"].label.split(separator: " ").last!)!, 1)
    }
}
