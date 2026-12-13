import Foundation
import SimpleXChat
import Tor

extension Tests {
    private enum EarlyCircuitResult: CaseIterable { case reachable, relayUnavailable, circuitUnconfirmed }

    static func warmCircuitDemandUsesOneStallBudget() async throws {
        for scenario in EarlyCircuitResult.allCases {
            reset()
            var resuming = false
            var budgets: [TimeInterval] = []
            let tor = EmbeddedTorManager(routeProbe: { _, budget in
                guard resuming else { return true }
                require(publishedTorPort == nil, "An early private stream may never expose an unverified listener")
                budgets.append(budget)
                if scenario == .reachable { TorTestState.circuitEstablished = true }
                return scenario != .relayUnavailable
            }, retryDelay: 0, startupTimeout: 2_000_000_000)
            let initialPort = try await tor.ensureReady()
            tor.invalidateReadiness()
            TorTestState.circuitEstablished = false
            resuming = true
            let result = try? await tor.ensureReady()
            require(!budgets.isEmpty, "A verified runtime with enough directory information must request a circuit before the stall timer")
            require(budgets[0] > 24 && budgets[0] <= 25, "Only the early stream may spend the existing 25-second stall window")
            require(TorTestState.commands.contains("GETINFO status/enough-dir-info"), "Early demand requires directory information from the current runtime")
            let repairs = TorTestState.commands.filter { $0 == "SETCONF SocksPort=0" }.count
            if scenario == .reachable {
                require(result == initialPort && budgets.count == 1 && repairs == 0, "A successful early stream must keep the current verified listener without repair")
            } else {
                require(result == nil && publishedTorPort == nil, "Either failed relay access or failed circuit confirmation must keep the route closed")
                require(budgets.count == 4 && repairs == 1, "A failed early stream must lead directly to one repair and at most three ordinary probes")
                require(budgets[1] > 31 && budgets[1] <= 32, "Repair keeps its full existing verification window")
            }
        }
    }

    /// After resume or a path change, a previously verified runtime keeps its
    /// circuit flag even when its guard connection died silently. Spend one
    /// short check on the warm route, then repair instead of 32 seconds.
    static func warmRouteCheckHandsSilentStreamToRepair() async throws {
        for healthy in [true, false] {
            reset()
            var resuming = false
            var budgets: [TimeInterval] = []
            let tor = EmbeddedTorManager(routeProbe: { _, budget in
                guard resuming else { return true }
                require(publishedTorPort == nil, "A re-checked route may never stay published while unverified")
                budgets.append(budget)
                if !healthy && budgets.count == 1 { throw TorSOCKSProbeError.timedOut(.destination) }
                return true
            }, retryDelay: 0, startupTimeout: 2_000_000_000, warmRouteCheckTimeout: 12)
            let initialPort = try await tor.ensureReady()
            tor.invalidateReadiness()
            resuming = true
            let port = try await tor.ensureReady()
            let repairs = TorTestState.commands.filter { $0 == "SETCONF SocksPort=0" }.count
            require(budgets[0] > 31 && budgets[0] <= 32, "A warm route's probe may use the whole window; silence ends it early")
            if healthy {
                require(port == initialPort && budgets.count == 1 && repairs == 0, "A healthy warm route keeps its listener without repair")
            } else {
                require(budgets.count == 2 && repairs == 1, "A silent warm stream leads directly to one repair")
                require(budgets[1] > 31 && budgets[1] <= 32, "The repaired route keeps the full verification window")
                require(publishedTorPort == port, "Only the repaired, verified listener is published")
            }
        }
    }

    /// IPv6-only (NAT64) paths cannot reach IPv4 relay literals. A new runtime
    /// starts with the current families; a live one changes them once, before
    /// networking is re-enabled for the route check.
    static func addressFamiliesFollowThePath() async throws {
        reset()
        let probe = ScriptedProbe(), tor = probe.manager()
        let familyCommands = { TorTestState.commands.filter { $0.hasPrefix("SETCONF ClientUseIPv4=") } }
        tor.addressFamiliesChanged(ipv6Only: true)
        _ = try await tor.ensureReady()
        let args = TorTestState.lastArguments
        require(args.contains("--ClientUseIPv4") && args[args.firstIndex(of: "--ClientUseIPv4")! + 1] == "0", "An IPv6-only path must start Tor without IPv4 guards")
        require(args.contains("--ClientUseIPv6") && args[args.firstIndex(of: "--ClientUseIPv6")! + 1] == "1", "Tor must be allowed to use IPv6 relays")
        require(familyCommands().isEmpty, "A fresh runtime already has the path's families")
        tor.addressFamiliesChanged(ipv6Only: false)
        tor.invalidateReadiness()
        _ = try await tor.ensureReady()
        let family = TorTestState.commands.firstIndex(of: "SETCONF ClientUseIPv4=1 ClientUseIPv6=1")
        let enable = TorTestState.commands.lastIndex(of: "SETCONF DisableNetwork=0")
        require(family != nil && enable != nil && family! < enable!, "A dual-stack path must re-enable IPv4 before the route check")
        tor.invalidateReadiness()
        _ = try await tor.ensureReady()
        require(familyCommands().count == 1 && TorTestState.threadStarts == 1, "Unchanged families send no command and keep the same Tor process")
    }

    /// Dormancy survives a process restart in Tor's state file, and a dormant
    /// Tor builds no circuit until it sees a request. The runtime is configured
    /// so that neither a restart nor a long suspension can leave it dormant.
    static func runtimeIsConfiguredNeverToBeDormant() async throws {
        reset()
        let probe = ScriptedProbe(), tor = probe.manager()
        _ = try await tor.ensureReady()
        let args = TorTestState.lastArguments
        func value(_ name: String) -> String? {
            guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
            return args[index + 1]
        }
        require(value("--DormantCanceledByStartup") == "1", "Tor must never start dormant after an unused period")
        require(value("--DormantTimeoutEnabled") == "0", "A long-suspended runtime must not become dormant on resume")
    }

    static func pathLossDuringEarlyDemandCannotPublishTheOldListener() async throws {
        reset()
        let probe = ScriptedProbe(), tor = probe.manager()
        let initialPort = try await tor.ensureReady()
        tor.networkAvailabilityChanged(online: false)
        let count = TorTestState.commands.count
        var result: Result<UInt16, Error>?
        tor.start { result = $0 }
        require(TorTestState.commands.count == count && probe.calls == 1 && publishedTorPort == nil, "An offline foreground request must remain paused even after a previously verified route")
        TorTestState.circuitEstablished = false
        var held: CheckedContinuation<Bool, Error>?
        probe.handler = { _ in try await withCheckedThrowingContinuation { held = $0 } }
        tor.networkAvailabilityChanged(online: true)
        tor.refreshPendingStartup()
        try await until { held != nil }
        tor.networkAvailabilityChanged(online: false)
        held!.resume(returning: true)
        try await Task.sleep(nanoseconds: 15_000_000)
        require(result == nil && publishedTorPort == nil && publishedPorts == [initialPort], "A delayed successful stream from a lost path must not publish")
        probe.handler = { _ in true }
        TorTestState.circuitEstablished = true
        TorTestState.port += 1
        tor.networkAvailabilityChanged(online: true)
        tor.refreshPendingStartup()
        try await until { result != nil }
        require(try result!.get() == TorTestState.port && publishedPorts == [initialPort, TorTestState.port], "Only the new path's verified listener may release the waiting caller")
    }
}
