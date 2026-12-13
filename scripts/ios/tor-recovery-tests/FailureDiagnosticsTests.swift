import Foundation
import Tor

// Tor's own reasons for a failing start. Host details, fingerprints and free
// text from Tor must never reach the exported journal.
/// The startup deadline of a manager under test. It expires when the test
/// says so: a real timer can fire first when the host stalls the process.
@MainActor final class StartupDeadline {
    private var expired = false
    /// Ends the running attempt's wait, or the next attempt's if none waits.
    func expire() { expired = true }
    func sleep(_: UInt64) async throws {
        while !expired { try await Task.sleep(nanoseconds: 2_000_000) }
        expired = false
    }
}

extension Tests {
    static var deadlines: [ObjectIdentifier: StartupDeadline] = [:]

    static func pendingStartup(_ probe: ScriptedProbe? = nil,
                               deadline: StartupDeadline? = nil) async throws -> (EmbeddedTorManager, Task<UInt16, Error>) {
        reset()
        TorTestState.circuitEstablished = false
        let probe = probe ?? ScriptedProbe()
        let manager: EmbeddedTorManager
        if let deadline {
            manager = EmbeddedTorManager(routeProbe: { port, _ in try await probe.run(port) }, retryDelay: 0,
                                         bootstrapStallTimeout: 60_000_000_000, startupSleep: { try await deadline.sleep($0) })
            deadlines[ObjectIdentifier(manager)] = deadline
        } else {
            manager = probe.manager()
        }
        let task = Task { try await manager.ensureReady() }
        try await until { !TorTestState.statusObservers.isEmpty && TorTestState.completedCommands.contains("GETINFO status/circuit-established") }
        return (manager, task)
    }

    static func completeStartup(_ task: Task<UInt16, Error>) async throws {
        TorTestState.circuitEstablished = true
        TorTestState.emitCircuit()
        _ = try await task.value
    }

    static func warn(_ reason: String, progress: String = "10", count: String = "5", recommendation: String = "ignore") {
        TorTestState.emitStatus("STATUS_CLIENT", "WARN", "BOOTSTRAP", [
            "PROGRESS": progress, "TAG": "conn", "SUMMARY": "Connecting to a relay",
            "WARNING": "Connection refused by 203.0.113.7", "REASON": reason, "COUNT": count,
            "RECOMMENDATION": recommendation, "HOSTID": "A1B2C3D4E5F6", "HOSTADDR": "203.0.113.7:9001"])
    }

    static func skew(_ seconds: String) {
        TorTestState.emitStatus("STATUS_GENERAL", "WARN", "CLOCK_SKEW", ["SKEW": seconds, "SOURCE": "DIRSERV:203.0.113.9:443"])
    }

    static func lines(_ manager: EmbeddedTorManager, containing text: String) -> [Substring] {
        manager.diagnosticText.split(separator: "\n").filter { $0.contains(text) }
    }

    /// Status events reach the manager through main-actor tasks. Emit a later
    /// progress event and wait for its line so earlier events were handled too.
    static func settle(_ manager: EmbeddedTorManager) async throws {
        TorTestState.emitProgress(90)
        try await until { manager.diagnosticText.contains("tor bootstrap count=90") }
        try await Task.sleep(nanoseconds: 20_000_000)
    }

    static func subscriptionIncludesGeneralStatus() async throws {
        let (_, task) = try await pendingStartup()
        require(TorTestState.commands.contains("SETEVENTS STATUS_CLIENT STATUS_GENERAL"),
                "The manager must subscribe to general status events to see clock skew")
        try await completeStartup(task)
    }

    static func bootstrapWarningIsRecordedWithoutHostDetails() async throws {
        let (manager, task) = try await pendingStartup()
        warn("TIMEOUT")
        try await until { manager.diagnosticText.contains("bootstrapWarn") }
        let text = manager.diagnosticText
        require(text.contains("bootstrapWarn reason=timeout progress=10 count=5"), "A bootstrap warning must be recorded with its mapped reason, progress and count")
        for secret in ["203.0.113.7", "A1B2C3D4E5F6", "Connection refused", "Connecting to a relay"] {
            require(!text.contains(secret), "Tor's host details and free text must never enter diagnostics")
        }
        try await completeStartup(task)
    }

    static func unknownReasonIsRecordedAsOther() async throws {
        let (manager, task) = try await pendingStartup()
        warn("SOMETHING_NEW 198.51.100.4")
        try await until { manager.diagnosticText.contains("bootstrapWarn") }
        let text = manager.diagnosticText
        require(text.contains("reason=other"), "An unknown reason must be recorded as other")
        require(!text.contains("198.51.100.4") && !text.lowercased().contains("something_new"), "An unknown reason must not be copied into diagnostics")
        try await completeStartup(task)
    }

    static func repeatedWarningIsRecordedOncePerReason() async throws {
        let (manager, task) = try await pendingStartup()
        for _ in 0..<3 { warn("TIMEOUT") }
        for _ in 0..<2 { warn("TIMEOUT", recommendation: "warn") }
        try await settle(manager)
        let count = lines(manager, containing: "bootstrapWarn reason=timeout").count
        require(count == 2, "A reason is recorded once per attempt and once more when Tor recommends a warning, got \(count)")
        try await completeStartup(task)
    }

    static func warningFloodKeepsLifecycleEvents() async throws {
        let (manager, task) = try await pendingStartup()
        for index in 0..<500 {
            warn(index % 2 == 0 ? "TIMEOUT" : "NOROUTE", recommendation: index % 4 < 2 ? "ignore" : "warn")
        }
        try await settle(manager)
        let count = lines(manager, containing: "bootstrapWarn").count
        require(count >= 2 && count <= 4, "A flood of warnings must stay bounded, got \(count)")
        require(manager.diagnosticText.contains("tor start"), "Warnings must not push the attempt's lifecycle out of the journal")
        try await completeStartup(task)
    }

    static func clockSkewIsRecordedInMinutes() async throws {
        let (manager, task) = try await pendingStartup()
        skew("-11100")
        try await until { manager.diagnosticText.contains("clockSkew") }
        let text = manager.diagnosticText
        require(text.contains("clockSkew count=-185"), "Clock skew must be recorded in minutes")
        require(!text.contains("203.0.113.9") && !text.contains("DIRSERV"), "The source of a clock skew must never enter diagnostics")
        try await completeStartup(task)

        // The extreme value must neither trap nor escape the bound.
        let (extreme, extremeTask) = try await pendingStartup()
        skew(String(Int.min))
        try await until { extreme.diagnosticText.contains("clockSkew") }
        require(extreme.diagnosticText.contains("clockSkew count=-100000"), "Clock skew minutes must be bounded")
        try await completeStartup(extremeTask)
    }

    static func malformedEventNumbersAreIgnored() async throws {
        let (manager, task) = try await pendingStartup()
        skew("abc")
        warn("TIMEOUT", progress: "", count: "99999999999999999999")
        try await until { manager.diagnosticText.contains("bootstrapWarn") }
        try await settle(manager)
        require(!manager.diagnosticText.contains("clockSkew"), "A skew that is not a number must be dropped")
        guard let line = lines(manager, containing: "bootstrapWarn").first,
              let count = line.split(separator: " ").first(where: { $0.hasPrefix("count=") }).flatMap({ Int($0.dropFirst(6)) }) else {
            fatalError("A malformed warning must still be recorded with a count")
        }
        require(line.contains("progress=0") && count <= 100_000, "Malformed progress and count must be bounded")
        try await completeStartup(task)
    }

    static func reasonAndRecommendationIgnoreCase() async throws {
        let (manager, task) = try await pendingStartup()
        warn("timeout", recommendation: "WARN")
        try await until { manager.diagnosticText.contains("bootstrapWarn") }
        require(manager.diagnosticText.contains("reason=timeout"), "Reasons must be matched without regard to case")
        try await completeStartup(task)
    }
}

// The hint names a cause the user can fix. It changes only the text shown,
// never the error delivered to callbacks or any retry decision.
extension Tests {
    static let clockSentence = "Your device's date and time look wrong, so the private connection can't start. Turn on Set Automatically in Settings, then try again."
    static let networkSentence = "This network appears to block the private connection. Try another Wi-Fi network or mobile data."

    /// Runs one attempt that ends at the startup deadline after `events`.
    static func failedStartup(_ events: () -> Void, expecting lineCount: Int) async throws -> (EmbeddedTorManager, Error) {
        let deadline = StartupDeadline()
        let (manager, task) = try await pendingStartup(deadline: deadline)
        events()
        try await until {
            manager.diagnosticText.split(separator: "\n").filter { $0.contains("clockSkew") || $0.contains("bootstrapWarn") }.count >= lineCount
        }
        deadline.expire()
        do { _ = try await task.value; fatalError("An attempt without a circuit must reach its deadline") }
        catch { return (manager, error) }
    }

    /// Runs one more attempt on a manager from failedStartup to its deadline.
    static func failAgain(_ manager: EmbeddedTorManager) async throws {
        guard let deadline = deadlines[ObjectIdentifier(manager)] else { fatalError("failAgain needs a manager from failedStartup") }
        deadline.expire()
        do { _ = try await manager.ensureReady(); fatalError("An attempt without a circuit must reach its deadline") } catch { }
    }

    static func clockHintFailure() async throws -> (EmbeddedTorManager, Error) {
        try await failedStartup({ skew("10800") }, expecting: 1)
    }

    static func largeClockSkewSetsTheClockHint() async throws {
        let (manager, error) = try await clockHintFailure()
        require(manager.failureHint == .clockSkew, "A skew of three hours must set the clock hint")
        require(manager.failureMessage(for: error) == clockSentence, "The clock hint must be shown instead of the generic failure")
        require(manager.state == .failed(clockSentence), "The failed state must carry the hint's sentence")
        require(manager.diagnosticText.contains("hint=clock_skew"), "Diagnostics must name the hint")
    }

    static func smallClockSkewSetsNoHint() async throws {
        let (manager, _) = try await failedStartup({ skew("300") }, expecting: 1)
        require(manager.failureHint == nil, "A skew of five minutes must not set a hint")
        require(manager.state == .failed("Tor took too long to start."), "Without a hint the original failure text is shown")
        require(manager.diagnosticText.contains("hint=none"), "Diagnostics must say that no hint was set")
    }

    static func refusedConnectionsBeforeAHandshakeSetTheNetworkHint() async throws {
        let (manager, error) = try await failedStartup({ warn("CONNECTREFUSED", progress: "10", recommendation: "warn") }, expecting: 1)
        require(manager.failureHint == .networkBlocksTor, "Refused relay connections before a handshake must set the network hint")
        require(manager.failureMessage(for: error) == networkSentence && manager.state == .failed(networkSentence), "The network hint must be shown")
        require(manager.diagnosticText.contains("hint=network_blocked"), "Diagnostics must name the network hint")
    }

    static func warningsAfterAHandshakeSetNoHint() async throws {
        let (manager, _) = try await failedStartup({ warn("TIMEOUT", progress: "50", recommendation: "warn") }, expecting: 1)
        require(manager.failureHint == nil, "A warning after a relay handshake must not blame the network")
    }

    static func ignoredRecommendationSetsNoHint() async throws {
        let (manager, _) = try await failedStartup({ warn("TIMEOUT", progress: "10", recommendation: "ignore") }, expecting: 1)
        require(manager.failureHint == nil, "A warning Tor asks to ignore must not set a hint")
    }

    static func clockHintWinsOverNetworkHint() async throws {
        let (manager, _) = try await failedStartup({
            skew("10800")
            warn("CONNECTREFUSED", progress: "10", recommendation: "warn")
        }, expecting: 2)
        require(manager.failureHint == .clockSkew, "A wrong clock explains refused connections too, so its hint wins")
    }

    static func hintSurvivesTheNextAttemptAndClearsOnSuccess() async throws {
        let (manager, _) = try await clockHintFailure()
        let starts = lines(manager, containing: "tor start").count
        let second = Task { try await manager.ensureReady() }
        try await until { lines(manager, containing: "tor start").count > starts && !TorTestState.statusObservers.isEmpty }
        require(manager.failureHint == .clockSkew, "The hint must not flicker away while the next attempt runs")
        try await completeStartup(second)
        require(manager.failureHint == nil && manager.diagnosticText.contains("hint=none"), "A successful attempt must clear the hint")
    }

    static func skewInASuccessfulAttemptDoesNotHintALaterFailure() async throws {
        let probe = ScriptedProbe()
        let (manager, task) = try await pendingStartup(probe)
        skew("10800")
        try await until { manager.diagnosticText.contains("clockSkew") }
        try await completeStartup(task)
        manager.invalidateReadiness()
        probe.handler = { _ in throw TorSOCKSProbeError.rejected(4) }
        do { _ = try await manager.ensureReady(); fatalError("A rejected route must fail") } catch { }
        require(manager.failureHint == nil, "A skew seen in an earlier, successful attempt must not explain a later failure")
    }

    static func offlineClearsTheHint() async throws {
        let (manager, _) = try await failedStartup({ warn("CONNECTREFUSED", progress: "10", recommendation: "warn") }, expecting: 1)
        require(manager.failureHint == .networkBlocksTor, "Precondition: the network hint is set")
        manager.networkAvailabilityChanged(online: false)
        require(manager.failureHint == nil, "Going offline must clear the hint")
    }

    /// Tor reports a cause when it meets it, not once per attempt. A retry
    /// that fails without a new event must keep the explanation.
    static func hintSurvivesALaterFailureWithoutNewEvents() async throws {
        let causes: [() -> Void] = [{ skew("10800") }, { warn("CONNECTREFUSED", progress: "10", recommendation: "warn") }]
        for events in causes {
            let (manager, _) = try await failedStartup(events, expecting: 1)
            guard let hint = manager.failureHint else { fatalError("Precondition: a hint is set") }
            try await failAgain(manager)
            require(manager.failureHint == hint && manager.state == .failed(hint.message),
                    "A later failure with no new event must keep the hint")
        }
    }

    static func networkChangeClearsOnlyTheNetworkHint() async throws {
        let (blocked, _) = try await failedStartup({ warn("CONNECTREFUSED", progress: "10", recommendation: "warn") }, expecting: 1)
        require(blocked.failureHint == .networkBlocksTor, "Precondition: the network hint is set")
        blocked.networkAvailabilityChanged(online: true)
        require(blocked.failureHint == nil, "A new network must not inherit the blocked-network hint")
        try await failAgain(blocked)
        require(blocked.failureHint == nil, "A failure on the new network needs its own warning before it is blamed")

        let (skewed, _) = try await clockHintFailure()
        skewed.networkAvailabilityChanged(online: true)
        require(skewed.failureHint == .clockSkew, "The device clock does not change with the network")
    }

    static func systemClockChangeClearsOnlyTheClockHint() async throws {
        let (skewed, _) = try await clockHintFailure()
        require(skewed.failureHint == .clockSkew, "Precondition: the clock hint is set")
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        try await until { skewed.failureHint == nil }

        let (blocked, _) = try await failedStartup({ warn("CONNECTREFUSED", progress: "10", recommendation: "warn") }, expecting: 1)
        blocked.systemClockChanged()
        require(blocked.failureHint == .networkBlocksTor, "Setting the clock does not unblock a network")
    }

    /// Tor reports a skew seen on a relay connection as a bootstrap problem;
    /// the general CLOCK_SKEW event only comes from directory authorities.
    static func clockSkewBootstrapWarningSetsTheClockHint() async throws {
        let (manager, _) = try await failedStartup({ warn("CLOCK_SKEW", progress: "14", recommendation: "warn") }, expecting: 1)
        require(manager.diagnosticText.contains("bootstrapWarn reason=clock_skew progress=14"), "The clock reason must be recorded by name")
        require(manager.failureHint == .clockSkew && manager.state == .failed(clockSentence),
                "A clock skew reported as a bootstrap problem must set the clock hint")
        let (ignored, _) = try await failedStartup({ warn("CLOCK_SKEW", progress: "14", recommendation: "ignore") }, expecting: 1)
        require(ignored.failureHint == nil, "A clock warning Tor asks to ignore must not set a hint")
    }

    /// Screens that reconnect show errors of several kinds. Only an error
    /// from the Tor layer may be replaced by the hint.
    static func onlyTorErrorsTakeTheHint() async throws {
        struct Unrelated: Error { }
        let (manager, error) = try await clockHintFailure()
        require(manager.torFailureMessage(for: error) == clockSentence, "A Tor startup error must take the hint")
        require(manager.torFailureMessage(for: TorSOCKSProbeError.rejected(4)) == clockSentence, "A route probe error must take the hint")
        require(manager.torFailureMessage(for: Unrelated()) == nil, "An error from outside Tor must keep its own text")
        require(manager.torFailureMessage(for: CancellationError()) == nil, "A cancellation is not a Tor failure")

        let (plain, timeout) = try await failedStartup({ skew("300") }, expecting: 1)
        require(plain.torFailureMessage(for: timeout) == "Tor took too long to start.", "Without a hint a Tor error keeps its own description")
    }

    static func callbackErrorIsUnchangedByAHint() async throws {
        let (manager, error) = try await clockHintFailure()
        require(manager.failureHint == .clockSkew, "Precondition: the clock hint is set")
        require(error.localizedDescription == "Tor took too long to start.", "The error delivered to callers must not change with a hint")
    }

    static func cancelledStartupGetsNoHint() async throws {
        let (manager, task) = try await pendingStartup()
        skew("10800")
        try await until { manager.diagnosticText.contains("clockSkew") }
        task.cancel()
        do { _ = try await task.value; fatalError("A cancelled startup must not become ready") } catch { }
        require(manager.failureHint == nil, "A cancelled startup must not set a hint")
        require(manager.failureMessage(for: CancellationError()) == CancellationError().localizedDescription, "A cancellation keeps its own text")
        TorTestState.circuitEstablished = true
        TorTestState.emitCircuit()
        try await until { if case .ready = manager.state { return true }; return false }

        // With a hint set, a cancellation still keeps its own text.
        let (hinted, _) = try await clockHintFailure()
        require(hinted.failureHint == .clockSkew, "Precondition: the clock hint is set")
        require(hinted.failureMessage(for: CancellationError()) == CancellationError().localizedDescription, "A hint must never replace a cancellation's text")
    }

    static func stoppedRuntimeKeepsItsOwnMessage() async throws {
        let (manager, _) = try await clockHintFailure()
        require(manager.failureHint == .clockSkew, "Precondition: the clock hint is set")
        TorTestState.lastThread!.isFinished = true
        do { _ = try await manager.ensureReady(); fatalError("A stopped runtime is not ready") }
        catch {
            require(manager.failureMessage(for: error).contains("Close XauXat completely and reopen it."), "A stopped runtime keeps its own, more specific message")
            if case let .failed(text) = manager.state {
                require(text.contains("Close XauXat completely and reopen it."), "The failed state keeps the stopped-runtime message")
            } else { fatalError("A stopped runtime must leave the manager failed") }

            // While another manager still holds a hint, the stopped-runtime
            // error keeps its own text.
            let (hinted, _) = try await clockHintFailure()
            require(hinted.failureHint == .clockSkew, "Precondition: the clock hint is set")
            require(hinted.failureMessage(for: error).contains("Close XauXat completely and reopen it."), "A hint must never replace the stopped-runtime message")
        }
    }
}
