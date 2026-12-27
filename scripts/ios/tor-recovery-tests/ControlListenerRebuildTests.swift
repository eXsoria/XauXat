import Foundation
import Darwin
import XauXatCore
import Tor

// iOS reclaims the loopback listeners of a suspended app. Tor keeps tracking
// the dead sockets, so the control port refuses every connection until the
// runtime reloads a configuration that names another port.

/// Stands in for the pinned Tor's reload. It reads the app-owned torrc the
/// same way and, like Tor, serves control connections on the port it names.
@MainActor final class ScriptedReload {
    var requests = 0
    var available = true
    /// false models a runtime that has not acted on the signal yet.
    var torActs = true
    var requestedPorts: [UInt16] = []

    static var torrc: URL? {
        let args = TorTestState.lastArguments
        guard let index = args.firstIndex(of: "-f"), index + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[index + 1])
    }

    static var configuredPort: UInt16? {
        guard let torrc, let text = try? String(contentsOf: torrc, encoding: .utf8) else { return nil }
        let prefix = "ControlPort 127.0.0.1:"
        guard text.hasPrefix(prefix), text.hasSuffix("\n") else { return nil }
        return UInt16(text.dropFirst(prefix.count).dropLast())
    }

    func run() -> Bool {
        requests += 1
        guard available else { return false }
        if let port = Self.configuredPort {
            requestedPorts.append(port)
            if torActs { TorTestState.moveControlListener(to: port) }
        }
        return true
    }

    func manager(_ probe: ScriptedProbe) -> EmbeddedTorManager {
        EmbeddedTorManager(routeProbe: { port, _ in try await probe.run(port) }, retryDelay: 0,
                           startupTimeout: 3_000_000_000, controlReplyTimeout: 0.2, initialAuthenticationTimeout: 0.2,
                           controlPollDelay: 1_000_000, reloadTorConfiguration: { self.run() })
    }
}

private var receivedReloadSignals: Int32 = 0

extension Tests {
    /// The suspended app lost its control channel and both Tor listeners.
    private static func reclaimSockets() {
        TorTestState.lastController?.isConnected = false
        TorTestState.reclaimedControlPorts.insert(TorTestState.controlPort)
    }

    static func controlListenerRebuildTests() async throws {
        try await runtimeDeclaresItsControlListenerInAReloadableFile()
        try await reclaimedControlListenerIsRebuiltOnTheSameRuntime()
        try await everyReclaimIsRebuiltOnTheSameRuntime()
        try await reclaimBeforeFirstAuthenticationIsRebuilt()
        try await rebuildRestoresThePathAddressFamilies()
        try await unansweredReloadFailsBoundedAndRecoversLater()
        try await retryDuringAnUnansweredReloadConverges()
        try await unavailableReloadKeepsTheBoundedFailure()
        try await startedRuntimeNeverLeavesTheReloadSignalAtItsDefault()
        reloadSignalNeedsAnInstalledHandler()
        freeLoopbackPortCanBeBound()
    }

    static func runtimeDeclaresItsControlListenerInAReloadableFile() async throws {
        reset()
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        _ = try await manager.ensureReady()
        let args = TorTestState.lastArguments
        require(!TorTestState.lastAutoControlPort && !args.contains("--ControlPort"),
                "A command-line control port overrides the file on every reload and could never be replaced")
        guard let torrc = ScriptedReload.torrc, let file = TorTestState.controlPortFile,
              let index = args.firstIndex(of: "--ControlPortWriteToFile"), index + 1 < args.count else {
            fatalError("The runtime must start with its reloadable file and a port file")
        }
        require(args[index + 1] == file.path, "Tor must report its control port where the manager reads it")
        require(try String(contentsOf: torrc, encoding: .utf8) == "ControlPort auto\n",
                "A new runtime picks its own loopback control port and the file holds nothing else")
        require(EmbeddedTorManager.controlTorrc(port: 4321) == "ControlPort 127.0.0.1:4321\n",
                "A replaced listener stays on loopback")
        require(reload.requests == 0, "A healthy start never reloads Tor")
    }

    static func reclaimedControlListenerIsRebuiltOnTheSameRuntime() async throws {
        reset()
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        let firstPort = try await manager.ensureReady()
        manager.invalidateReadiness()
        reclaimSockets()
        let port = try await manager.ensureReady()
        require(reload.requests == 1 && TorTestState.threadStarts == 1,
                "One reload must replace the listener without starting C-Tor again")
        require(reload.requestedPorts.count == 1 && reload.requestedPorts[0] != 19051,
                "The reload must name a port other than the reclaimed one")
        // The old channel, three refusals that prove the listener is gone,
        // then the replacement.
        require(TorTestState.controllers == 5 && TorTestState.closedControllers == 4,
                "Every refused connection must be closed and the first accepted one kept")
        let commands = TorTestState.commands
        guard let reauthenticated = commands.lastIndex(of: "AUTHENTICATE"),
              let disabled = commands.lastIndex(of: "SETCONF DisableNetwork=1"),
              let reopened = commands.lastIndex(of: "SETCONF SocksPort=\"127.0.0.1:auto\" DisableNetwork=0") else {
            fatalError("The reclaimed SOCKS listener and guard connections must be rebuilt")
        }
        require(reauthenticated < disabled && disabled < reopened, "Networking is rebuilt on the new control channel")
        require(port != firstPort && publishedTorPort == port && probe.calls == 2,
                "Only the rebuilt SOCKS listener is probed and published")
        require(manager.hasCurrentRoute, "A rebuilt runtime admits the foreground session again")
        let journal = manager.diagnosticText
        require(journal.contains("tor controlRebuild") && !journal.contains(String(reload.requestedPorts[0])),
                "The journal records the rebuild without its port")
    }

    static func everyReclaimIsRebuiltOnTheSameRuntime() async throws {
        reset()
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        _ = try await manager.ensureReady()
        for cycle in 1...3 {
            manager.invalidateReadiness()
            reclaimSockets()
            _ = try await manager.ensureReady()
            require(reload.requests == cycle && manager.hasCurrentRoute, "Each suspension gets its own rebuild")
            require(!TorTestState.reclaimedControlPorts.contains(reload.requestedPorts[cycle - 1]),
                    "A rebuild never names a listener that was already reclaimed")
        }
        require(TorTestState.threadStarts == 1, "Repeated suspensions keep the one C-Tor runtime")
    }

    static func reclaimBeforeFirstAuthenticationIsRebuilt() async throws {
        reset()
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        TorTestState.reclaimedControlPorts.insert(19051)
        _ = try await manager.ensureReady()
        require(reload.requests == 1 && TorTestState.threadStarts == 1 && manager.hasCurrentRoute,
                "A launch that was suspended before it authenticated recovers the same way")
    }

    static func rebuildRestoresThePathAddressFamilies() async throws {
        reset()
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        let families = { TorTestState.commands.filter { $0.hasPrefix("SETCONF ClientUseIPv4=0") }.count }
        _ = try await manager.ensureReady()
        manager.addressFamiliesChanged(ipv6Only: true)
        manager.invalidateReadiness()
        _ = try await manager.ensureReady()
        require(families() == 1, "The live runtime follows an IPv6-only path")
        manager.invalidateReadiness()
        reclaimSockets()
        _ = try await manager.ensureReady()
        require(reload.requests == 1 && families() == 2,
                "A reload returns Tor to its startup families, so the current path's are sent again")
    }

    static func unansweredReloadFailsBoundedAndRecoversLater() async throws {
        reset()
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        let firstPort = try await manager.ensureReady()
        manager.invalidateReadiness()
        reclaimSockets()
        reload.torActs = false
        do { _ = try await manager.ensureReady(); fatalError("A listener Tor never replaced must fail") } catch { }
        require(reload.requests == 1 && TorTestState.controllers == 4 && TorTestState.closedControllers == 4,
                "While Tor has not moved the listener the dead port is not dialled again")
        require(manager.diagnosticText.contains("last_failure=control_socket_refused") && publishedTorPort == nil && probe.calls == 1,
                "An unanswered reload stays closed and never probes the reclaimed SOCKS port")
        // Tor acts on the signal after the attempt gave up.
        TorTestState.moveControlListener(to: reload.requestedPorts[0])
        let earlier = TorTestState.commands.count
        let port = try await manager.ensureReady()
        require(reload.requests == 1 && TorTestState.threadStarts == 1 && manager.hasCurrentRoute,
                "The next attempt uses the replaced listener without another reload")
        // The reclaim that took the control listener also took the SOCKS one.
        let later = Array(TorTestState.commands[earlier...])
        guard let reauthenticated = later.firstIndex(of: "AUTHENTICATE"),
              let disabled = later.firstIndex(of: "SETCONF DisableNetwork=1"),
              let reopened = later.firstIndex(of: "SETCONF SocksPort=\"127.0.0.1:auto\" DisableNetwork=0") else {
            fatalError("The repair a rebuild owes must survive the attempt that gave up")
        }
        require(reauthenticated < disabled && disabled < reopened && port != firstPort && publishedTorPort == port,
                "Networking is rebuilt on the replaced control channel before a route is published")
        manager.invalidateReadiness()
        let settled = TorTestState.commands.count
        _ = try await manager.ensureReady()
        require(!TorTestState.commands[settled...].contains("SETCONF DisableNetwork=1"), "The owed repair runs once")
    }

    /// The user retries while Tor has not acted on the first reload yet.
    static func retryDuringAnUnansweredReloadConverges() async throws {
        reset()
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        _ = try await manager.ensureReady()
        manager.invalidateReadiness()
        reclaimSockets()
        reload.torActs = false
        let waiting = Task { try await manager.ensureReady() }
        for _ in 0..<5_000 where reload.requests == 0 { try await Task.sleep(nanoseconds: 200_000) }
        require(reload.requests == 1, "The first attempt must have asked for a reload")
        // Tor reads the file as it is when it finally acts.
        reload.torActs = true
        let port = try await manager.refreshConnection()
        let joined = try await waiting.value
        require(reload.requests == 2 && Set(reload.requestedPorts).count == 2 && TorTestState.threadStarts == 1,
                "The retry names its own port and asks again, on the same runtime")
        require(TorTestState.controlPort == reload.requestedPorts[1] && port == joined && publishedTorPort == port
                && manager.hasCurrentRoute, "Both callers get the route verified on the listener Tor ended up with")
    }

    static func unavailableReloadKeepsTheBoundedFailure() async throws {
        reset()
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        _ = try await manager.ensureReady()
        manager.invalidateReadiness()
        reclaimSockets()
        reload.available = false
        do { _ = try await manager.ensureReady(); fatalError("A refused warm socket must fail") } catch { }
        require(reload.requests == 1 && TorTestState.controllers == 21 && TorTestState.closedControllers == 21,
                "Without a reload the old channel and 20 warm attempts are closed, as before")
        require(manager.diagnosticText.contains("tor controlRebuild unavailable") && publishedTorPort == nil,
                "The journal says why the listener was not replaced and the app stays closed")
        require(TorTestState.commands.filter { $0 == "SETCONF DisableNetwork=1" }.isEmpty,
                "No repair is attempted without a control channel")
    }

    private static func reloadSignalDisposition() -> Int {
        var current = sigaction()
        require(sigaction(SIGHUP, nil, &current) == 0, "The signal disposition must be readable")
        return unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
    }

    /// Tor's event loop puts back the disposition it found when it stops
    /// handling the signal. Had that been the default, a reload raised just as
    /// Tor tore down would terminate the app.
    static func startedRuntimeNeverLeavesTheReloadSignalAtItsDefault() async throws {
        reset()
        let previous = signal(SIGHUP, SIG_DFL)
        let probe = ScriptedProbe(), reload = ScriptedReload(), manager = reload.manager(probe)
        _ = try await manager.ensureReady()
        require(reloadSignalDisposition() == 1, "Starting the runtime must leave the reload signal ignored, not at its default")
        require(!EmbeddedTorManager.signalTorReload(), "With nothing handling it the signal is still not raised")
        _ = signal(SIGHUP) { _ in receivedReloadSignals += 1 }
        let handled = reloadSignalDisposition()
        _ = try await reload.manager(ScriptedProbe()).ensureReady()
        require(reloadSignalDisposition() == handled, "A handler that is already installed is left in place")
        _ = signal(SIGHUP, previous)
    }

    /// The default action of the reload signal terminates the process, so it
    /// is only raised while something handles it.
    static func reloadSignalNeedsAnInstalledHandler() {
        let previous = signal(SIGHUP, SIG_DFL)
        require(!EmbeddedTorManager.signalTorReload(), "Without a handler the signal must not be raised")
        _ = signal(SIGHUP, SIG_IGN)
        require(!EmbeddedTorManager.signalTorReload(), "An ignored signal cannot reload Tor")
        receivedReloadSignals = 0
        _ = signal(SIGHUP) { _ in receivedReloadSignals += 1 }
        require(EmbeddedTorManager.signalTorReload(), "A handled signal is raised")
        for _ in 0..<200 where receivedReloadSignals == 0 { usleep(1_000) }
        require(receivedReloadSignals == 1, "The installed handler receives exactly one reload request")
        _ = signal(SIGHUP, previous)
    }

    static func freeLoopbackPortCanBeBound() {
        guard let port = EmbeddedTorManager.freeLoopbackPort() else { fatalError("A loopback port must be available") }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        require(bound, "The chosen port is free for Tor's new listener")
    }
}
