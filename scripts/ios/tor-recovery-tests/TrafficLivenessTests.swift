import Foundation
import XauXatCore
import Tor

/// A verified runtime whose warm re-check holds its one probe until the test
/// releases it. Probes after the held one answer at once.
@MainActor final class HeldWarmCheck {
    let probe = ScriptedProbe()
    let tor: EmbeddedTorManager
    var held: CheckedContinuation<Bool, Error>?
    var heldAt: TimeInterval = 0
    var initialPort: UInt16 = 0
    var result: Result<UInt16, Error>?
    private var holding = false

    init(warmLimit: TimeInterval = 30, window: TimeInterval = 30) {
        let probe = self.probe
        tor = EmbeddedTorManager(routeProbe: { port, _ in try await probe.run(port) }, retryDelay: 0,
                                 startupTimeout: 10_000_000_000, warmRouteCheckTimeout: warmLimit,
                                 routeCheckWindow: window, routeSilenceTimeout: 0.15, trafficPollInterval: 0.02)
    }

    func ready() async throws {
        initialPort = try await tor.ensureReady()
    }

    func holdWarmCheck() async throws {
        holding = true
        probe.handler = { [unowned self] _ in
            guard self.holding else { return true }
            self.holding = false
            self.heldAt = ProcessInfo.processInfo.systemUptime
            return try await withCheckedThrowingContinuation { self.held = $0 }
        }
        tor.invalidateReadiness()
        tor.start { self.result = $0 }
        try await Tests.until { self.held != nil }
    }

    var sinceHeld: TimeInterval { ProcessInfo.processInfo.systemUptime - heldAt }
}

extension Tests {
    static func repairs() -> Int { TorTestState.commands.filter { $0 == "SETCONF SocksPort=0" }.count }
    static func elapse(_ seconds: TimeInterval) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    static func slowTrafficQueryDoesNotBlockRelaySuccess() async throws {
        reset()
        let check = HeldWarmCheck()
        try await check.ready()
        TorTestState.dropCommandContaining = "traffic/read"
        check.tor.invalidateReadiness()
        let start = ProcessInfo.processInfo.systemUptime
        let port = try await check.tor.ensureReady()
        require(TorTestState.dropCommandContaining == nil && check.probe.calls == 2,
                "The warm check must start both the traffic query and a real relay probe")
        require(ProcessInfo.processInfo.systemUptime - start < 2 && port == check.initialPort && repairs() == 0,
                "A successful probe must not wait for the five-second GETINFO timeout")
    }

    static func silentWarmRouteIsRepairedBeforeTheLimit() async throws {
        reset()
        let check = HeldWarmCheck()
        try await check.ready()
        try await check.holdWarmCheck()
        try await until { check.result != nil }
        let port = try check.result!.get()
        require(check.sinceHeld < 5 && repairs() == 1 && check.probe.calls == 3,
                "A warm route that receives nothing must be repaired once after the silence timeout, not at the old limit")
        require(port == TorTestState.port && port != check.initialPort && publishedTorPort == port,
                "Only the repaired, verified listener may be published after silence")
        require(check.tor.diagnosticText.contains("routeSilent"), "The early repair must be visible as routeSilent")
        check.held!.resume(returning: true)
        try await elapse(0.05)
        require(publishedPorts == [check.initialPort, port] && repairs() == 1,
                "The abandoned probe's late answer must not publish or repair again")
    }

    static func warmRouteWithTrafficIsNotRepairedAtTheOldLimit() async throws {
        reset()
        let check = HeldWarmCheck(warmLimit: 1)
        try await check.ready()
        try await check.holdWarmCheck()
        TorTestState.bytesRead += 600
        try await elapse(1.5)
        require(repairs() == 0 && publishedTorPort == nil && check.result == nil,
                "A route that is receiving data keeps waiting past the old limit, and stays unpublished meanwhile")
        check.held!.resume(returning: true)
        try await until { check.result != nil }
        require((try? check.result!.get()) == check.initialPort && repairs() == 0,
                "A slow but live warm route keeps its listener without repair")
        let live = check.tor.diagnosticText.components(separatedBy: "tor routeLive").count - 1
        require(live == 1, "First contact must be recorded exactly once, got \(live)")
    }

    static func liveWarmRouteIsRepairedWhenTheWindowEnds() async throws {
        reset()
        let check = HeldWarmCheck(window: 0.5)
        try await check.ready()
        try await check.holdWarmCheck()
        TorTestState.bytesRead += 600
        var repairedAfter: TimeInterval?
        for _ in 0..<1000 where repairedAfter == nil {
            if repairs() > 0 { repairedAfter = check.sinceHeld } else { try await elapse(0.005) }
        }
        require(repairedAfter != nil && repairedAfter! >= 0.4,
                "A live route that never answers is repaired when the window ends, not at the silence timeout (\(repairedAfter ?? -1))")
        try await until { check.result != nil }
        require(repairs() == 1 && (try? check.result!.get()) == TorTestState.port, "One repair, and only its verified listener is published")
        check.held!.resume(returning: true)
    }

    static func lessThanOneCellIsSilence() async throws {
        reset()
        let check = HeldWarmCheck()
        try await check.ready()
        try await check.holdWarmCheck()
        TorTestState.bytesRead += 511
        try await until { check.result != nil }
        let port = try check.result!.get()
        require(check.sinceHeld < 5 && repairs() == 1 && check.probe.calls == 3 && port == TorTestState.port,
                "Growth below one cell is silence and leads to one early repair")
        require(check.tor.diagnosticText.contains("routeSilent") && !check.tor.diagnosticText.contains("routeLive"),
                "Less than one cell must not count as first contact")
        check.held!.resume(returning: true)
    }

    static func unknownTrafficKeepsTheTimedCheck() async throws {
        reset()
        let check = HeldWarmCheck(warmLimit: 1)
        try await check.ready()
        TorTestState.failTrafficQuery = true
        let closed = TorTestState.closedControllers
        let authentications = TorTestState.commands.filter { $0 == "AUTHENTICATE" }.count
        try await check.holdWarmCheck()
        try await elapse(0.5)
        require(repairs() == 0, "Without a traffic signal the warm check keeps its timed limit, not the silence timeout")
        try await until { repairs() == 1 }
        require(check.sinceHeld < 3, "Without a traffic signal the warm check still repairs at its timed limit")
        try await until { check.result != nil }
        require((try? check.result!.get()) == TorTestState.port, "The repaired listener is verified and published")
        require(TorTestState.closedControllers == closed && TorTestState.commands.filter { $0 == "AUTHENTICATE" }.count == authentications,
                "A failed traffic query must not close or replace the control channel")
        require(!check.tor.diagnosticText.contains("routeSilent"), "An unknown signal is not silence")
        check.held!.resume(returning: true)
    }

    static func unparsableOrShrinkingTrafficIsUnknown() async throws {
        for shrinking in [false, true] {
            reset()
            let check = HeldWarmCheck(warmLimit: 1)
            try await check.ready()
            if shrinking { TorTestState.bytesRead = 1000 } else { TorTestState.trafficReply = "abc" }
            try await check.holdWarmCheck()
            if shrinking { TorTestState.bytesRead = 10 }
            try await elapse(0.5)
            require(repairs() == 0 && check.result == nil,
                    "An unparsable or shrinking total is unknown, not silence (shrinking: \(shrinking))")
            check.held!.resume(returning: true)
            try await until { check.result != nil }
            require((try? check.result!.get()) == check.initialPort && repairs() == 0,
                    "A probe answering within the timed limit keeps the listener")
        }
    }

    static func pathChangeStopsTheTrafficPoll() async throws {
        reset()
        let check = HeldWarmCheck()
        try await check.ready()
        try await check.holdWarmCheck()
        check.tor.invalidateReadiness()
        check.tor.refreshPendingStartup()
        try await until { check.result != nil }
        require((try? check.result!.get()) == check.initialPort && repairs() == 0,
                "The new path's check owns the attempt and keeps the verified listener")
        try await elapse(0.3)
        require(repairs() == 0 && publishedPorts == [check.initialPort, check.initialPort],
                "One port is published for the new attempt, and the old poller starts no repair")
        require(!check.tor.diagnosticText.contains("routeSilent"), "The superseded poller records nothing")
        check.held!.resume(returning: true)
        try await elapse(0.05)
        require(publishedPorts == [check.initialPort, check.initialPort], "The old probe's late answer is dropped")
    }

    static func offlineStopsTheTrafficPoll() async throws {
        reset()
        let check = HeldWarmCheck()
        try await check.ready()
        try await check.holdWarmCheck()
        check.tor.networkAvailabilityChanged(online: false)
        let count = TorTestState.commands.count
        try await elapse(0.3)
        require(TorTestState.commands.count == count && publishedTorPort == nil,
                "Going offline stops the traffic poll: no control command afterwards and nothing published")
        check.held!.resume(returning: true)
        try await elapse(0.05)
        require(publishedTorPort == nil && check.result == nil, "A late answer after going offline cannot publish")
    }

    static func refreshDuringTheWarmCheckOwnsTheAttempt() async throws {
        reset()
        let check = HeldWarmCheck()
        try await check.ready()
        try await check.holdWarmCheck()
        // The relay is stuck after suspension. The existing authenticated
        // connection still works, but Tor is refusing new control sockets.
        TorTestState.refuseConnections = true
        let refreshed = Task { try await check.tor.refreshConnection() }
        let port = try await refreshed.value
        require(TorTestState.controllers == 1 && TorTestState.threadStarts == 1 && port != check.initialPort,
                "Refresh can repair the listener through the surviving control socket")
        try await until { check.result != nil }
        require((try? check.result!.get()) == port && publishedTorPort == port, "Refresh returns and publishes its verified listener")
        try await elapse(0.3)
        require(!check.tor.diagnosticText.contains("routeSilent") && repairs() == 1 && publishedTorPort == port,
                "The old poller ends and records nothing against the refreshed attempt")
        check.held!.resume(returning: true)
    }

    static func timedOutRefreshReleasesButtonAndKeepsStartup() async throws {
        reset()
        let check = HeldWarmCheck()
        try await check.ready()
        try await check.holdWarmCheck()
        var retry: CheckedContinuation<Bool, Error>?
        check.probe.handler = { _ in try await withCheckedThrowingContinuation { retry = $0 } }
        do {
            _ = try await check.tor.refreshConnection(resumeTimeout: 0.3)
            fatalError("A stalled foreground refresh must return control to the user")
        } catch {
            require(error.localizedDescription == "Tor took too long to start.", "Expected the manual retry deadline")
        }
        require(!check.tor.refreshingConnection && publishedTorPort == nil && check.result == nil,
                "Timeout releases the action, never opens chat and preserves the original waiter")
        try await until { retry != nil }
        retry!.resume(returning: true)
        try await until { check.result != nil }
        require((try? check.result!.get()) == publishedTorPort && check.tor.hasCurrentRoute,
                "The pending app startup still receives a later verified route")
        check.held!.resume(returning: true)
    }

    static func probeAndSilenceProduceOneOutcome() async throws {
        reset()
        let probe = ScriptedProbe()
        let tor = EmbeddedTorManager(routeProbe: { port, _ in try await probe.run(port) }, retryDelay: 0,
                                     startupTimeout: 10_000_000_000, warmRouteCheckTimeout: 30,
                                     routeCheckWindow: 30, routeSilenceTimeout: 0.15, trafficPollInterval: 0.02)
        var port = try await tor.ensureReady()
        probe.handler = { _ in
            require(!(publishedTorPort != nil && TorTestState.networkDisabled), "No port may be published during a repair")
            try await elapse(0.15)
            require(!(publishedTorPort != nil && TorTestState.networkDisabled), "No port may be published during a repair")
            return true
        }
        for round in 0..<20 {
            let before = repairs(), published = publishedPorts.count
            tor.invalidateReadiness()
            let next = try await tor.ensureReady()
            let kept = next == port && repairs() == before
            let repaired = repairs() == before + 1 && next == TorTestState.port && next != port
            require(kept != repaired, "Round \(round) must end in exactly one outcome")
            require(publishedTorPort == next && publishedPorts.count == published + 1, "Round \(round) publishes exactly once")
            port = next
        }
    }

    static func diagnosticsCarryNoByteTotals() async throws {
        reset()
        let check = HeldWarmCheck()
        try await check.ready()
        TorTestState.bytesRead = 987654321
        try await check.holdWarmCheck()
        try await until { check.result != nil }
        require(repairs() == 1 && check.tor.diagnosticText.contains("routeSilent"), "A silent route is repaired")
        require(!check.tor.diagnosticText.contains("987654321"), "Diagnostics must not carry byte totals")
        check.held!.resume(returning: true)
    }

    private static var trafficReads: Int { TorTestState.completedCommands.filter { $0 == "GETINFO traffic/read" }.count }

    /// Starts a cold bootstrap that has no circuit yet and waits until the
    /// watchdog holds its traffic baseline and sleeps.
    private static func stalledBootstrap(_ clock: BootstrapClock) async throws -> (EmbeddedTorManager, Task<UInt16, Error>) {
        TorTestState.circuitEstablished = false
        let manager = clock.manager(ScriptedProbe())
        let operation = Task { try await manager.ensureReady() }
        try await until { !TorTestState.statusObservers.isEmpty && TorTestState.completedCommands.contains("GETINFO status/circuit-established") }
        // Not fatal: before the watchdog read a baseline this simply moves on.
        for _ in 0..<50 where !(trafficReads > 0 && clock.ticks > 0) { try await elapse(0.01) }
        return (manager, operation)
    }

    static func bootstrapWithTrafficIsNotStalled() async throws {
        reset()
        let clock = BootstrapClock()
        let (manager, operation) = try await stalledBootstrap(clock)
        for round in 0..<3 {
            let reads = trafficReads
            TorTestState.bytesRead += 600
            clock.time += 61
            try await until { trafficReads > reads || repairs() > 0 }
            require(repairs() == 0, "A bootstrap that receives data is not stalled (round \(round))")
            let tick = clock.ticks
            try await until { clock.ticks > tick }
        }
        TorTestState.circuitEstablished = true
        TorTestState.emitCircuit()
        _ = try await operation.value
        require(repairs() == 0 && !manager.diagnosticText.contains("bootstrapStalled"),
                "Received data counts as bootstrap progress; no repair discards the downloads")
    }

    static func bootstrapWithLessThanOneCellIsStalled() async throws {
        reset()
        TorTestState.establishAfterRepair = true
        let clock = BootstrapClock()
        let (manager, operation) = try await stalledBootstrap(clock)
        TorTestState.bytesRead += 100
        clock.time += 61
        _ = try await operation.value
        require(repairs() == 1 && manager.diagnosticText.contains("bootstrapStalled"),
                "Less than one cell is no progress: one repair, as before")
    }

    static func bootstrapWithUnknownTrafficIsStalledAsBefore() async throws {
        reset()
        TorTestState.establishAfterRepair = true
        TorTestState.failTrafficQuery = true
        let clock = BootstrapClock()
        let (manager, operation) = try await stalledBootstrap(clock)
        let controllers = TorTestState.controllers
        clock.time += 61
        _ = try await operation.value
        require(repairs() == 1 && manager.diagnosticText.contains("bootstrapStalled"), "An unknown traffic total keeps today's stall rule")
        require(TorTestState.controllers == controllers, "The repair runs on the same control channel")
    }
}
