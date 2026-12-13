import Foundation
import Tor

// Tor's own reasons for a failing start. Host details, fingerprints and free
// text from Tor must never reach the exported journal.
extension Tests {
    static func pendingStartup(_ probe: ScriptedProbe? = nil,
                               timeout: UInt64 = 3_000_000_000) async throws -> (EmbeddedTorManager, Task<UInt16, Error>) {
        reset()
        TorTestState.circuitEstablished = false
        let manager = (probe ?? ScriptedProbe()).manager(timeout: timeout)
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
