import Foundation
import Network
import OSLog
import SimpleXChat
import Tor

// NotificationService.swift owns this in the extension target.
let logger = Logger(subsystem: "pt.exsoria.xauxat.tests", category: "NSETor")

@main struct NSETests {
    static var checks = 0
    static var failures = 0

    // Report every failed expectation rather than stopping at the first one.
    static func require(_ value: Bool, _ message: String, test: String = #function, line: UInt = #line) {
        checks += 1
        guard !value else { return }
        failures += 1
        print("FAIL \(test) line \(line): \(message)")
    }

    static func until(_ message: String, test: String = #function, line: UInt = #line, _ condition: () -> Bool) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        failures += 1
        print("FAIL \(test) line \(line): timed out waiting until \(message)")
    }

    static func dualStack(route: Int = 1) -> NWPath { NWPath(.satisfied, .wifi, route: route) }
    static func ipv6Only(route: Int = 2) -> NWPath { NWPath(.satisfied, .cellular, route: route, ipv4: false, ipv6: true) }

    /// A fresh manager with its own data directory. The path, when given, is
    /// delivered before any start request, as the first monitor callback.
    static func makeManager(path: NWPath? = dualStack(), budget: TimeInterval = 1) -> NSEEmbeddedTorManager {
        NSETorTestState.reset()
        let container = FileManager.default.temporaryDirectory.appendingPathComponent("nse-tor-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        nseTestContainer = container
        let monitors = NWPathMonitor.starts
        let manager = NSEEmbeddedTorManager(bootstrapBudget: budget, controlPollInterval: 0.01)
        if let path, NWPathMonitor.starts > monitors { NWPathMonitor.current?.emit(path) }
        return manager
    }

    static var dataDirectory: URL { nseTestContainer.appendingPathComponent("TorNSE") }

    /// Resuming twice traps, so every start must call back exactly once.
    static func start(_ manager: NSEEmbeddedTorManager) async -> Result<UInt16, Error> {
        await withCheckedContinuation { continuation in
            manager.start { continuation.resume(returning: $0) }
        }
    }

    static func port(_ result: Result<UInt16, Error>) -> UInt16? { try? result.get() }

    static func failed(_ result: Result<UInt16, Error>, with expected: NSEEmbeddedTorError) -> Bool {
        guard case let .failure(error) = result else { return false }
        return error as? NSEEmbeddedTorError == expected
    }

    static func argument(_ name: String) -> String? {
        let arguments = NSETorTestState.lastArguments
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static func main() async {
        await coldStartPublishesTheLoopbackListener()
        await statusEventDuringAQueryDoesNotLoseTheCircuit()
        await staleCookieIsNeverUsed()
        await partialCookieIsNotUsed()
        await refusedControlSocketIsRetried()
        await startupKeepsItsCacheAndNeverStartsDormant()
        await ipv6OnlyPathStartsWithoutIPv4Guards()
        await pathFamilyChangeReconfiguresTheLiveRuntime()
        await missingPathCallbackDoesNotBlockStartup()
        await lateFamilyChangeReachesAnInFlightAttempt()
        await concurrentRequestsStartOneRuntime()
        await timedOutRequestsFailTogetherAndIgnoreALateListener()
        await finishedRuntimeRejectsRetrievalsWithoutRestart()
        await circuitEventAfterBootstrapPublishesThePort()
        await deadlineFailsClosedExactlyOnce()
        await everyRequestChecksTheCircuitAgain()
        await stalledControlChannelIsReplacedOnTheNextRequest()
        guard failures == 0 else {
            print("NSE Tor tests FAILED: \(failures) of \(checks) checks")
            exit(1)
        }
        print("NSE Tor tests passed: \(checks) checks")
    }

    static func coldStartPublishesTheLoopbackListener() async {
        let manager = makeManager()
        NSETorTestState.socksPort = 19222
        let result = await start(manager)
        require(port(result) == 19222, "A healthy cold start must return Tor's own loopback SOCKS listener")
        require(NSETorTestState.threadStarts == 1, "One Tor runtime must be started")
        require(argument("--SocksPort") == "127.0.0.1:auto", "The SOCKS listener must stay on loopback with a dynamic port")
        require(nseTestBackupExclusions.contains(dataDirectory), "The extension's Tor data must be excluded from backup")
    }

    /// Tor sends 650 status events between command replies while it
    /// bootstraps, which is exactly when the extension queries it.
    static func statusEventDuringAQueryDoesNotLoseTheCircuit() async {
        let manager = makeManager()
        NSETorTestState.statusBeforeInfoReply = true
        let result = await start(manager)
        require(port(result) == NSETorTestState.socksPort,
                "A status event arriving before a GETINFO reply must not cost the notification its route")
    }

    /// The port file can be rewritten before the new cookie. A cookie left by
    /// the previous extension process must not be offered to the new runtime.
    static func staleCookieIsNeverUsed() async {
        let manager = makeManager()
        try! FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try! Data(repeating: 0xEE, count: 32).write(to: dataDirectory.appendingPathComponent("control_auth_cookie"))
        NSETorTestState.cookieDelay = 0.15
        let result = await start(manager)
        require(port(result) != nil, "A previous process's cookie must not fail authentication with the new runtime")
        require(NSETorTestState.commands.filter { $0 == "AUTHENTICATE" }.count == 1,
                "Only the new runtime's cookie may be sent")
    }

    static func partialCookieIsNotUsed() async {
        let manager = makeManager()
        NSETorTestState.cookieDelay = 0.15
        NSETorTestState.partialCookieFirst = true
        let result = await start(manager)
        require(port(result) != nil, "A cookie file that is still being written must be waited for, not sent")
        require(NSETorTestState.commands.filter { $0 == "AUTHENTICATE" }.count == 1,
                "Only the complete cookie may be sent")
    }

    static func refusedControlSocketIsRetried() async {
        let manager = makeManager()
        NSETorTestState.refuseConnections = 2
        let result = await start(manager)
        require(port(result) != nil, "Tor can write its control port before it accepts connections; retry within the budget")
        require(NSETorTestState.controllers == 3, "Each refused socket must be replaced by a new attempt")
    }

    static func startupKeepsItsCacheAndNeverStartsDormant() async {
        let manager = makeManager()
        _ = await start(manager)
        require(NSETorTestState.lastAvoidDiskWrites == false,
                "A short-lived extension must persist Tor's directory cache and guard state for its next launch")
        require(argument("--DormantCanceledByStartup") == "1",
                "The extension waits for a circuit before its first SOCKS request, so Tor must never start dormant")
        require(argument("--DormantTimeoutEnabled") == "0", "A reused extension process must not become dormant")
        require(argument("--ClientUseIPv6") == "1" && argument("--ClientUseIPv4") == "1",
                "A dual-stack path keeps both address families available")
    }

    static func ipv6OnlyPathStartsWithoutIPv4Guards() async {
        let manager = makeManager(path: ipv6Only())
        let result = await start(manager)
        require(port(result) != nil, "An IPv6-only path must still reach a route")
        require(argument("--ClientUseIPv4") == "0" && argument("--ClientUseIPv6") == "1",
                "On an IPv6-only (NAT64) path Tor must not dial IPv4 guard literals")
        require(!NSETorTestState.commands.contains { $0.hasPrefix("SETCONF ClientUseIPv4") },
                "A runtime started with the right families needs no reconfiguration")
    }

    static func pathFamilyChangeReconfiguresTheLiveRuntime() async {
        let manager = makeManager()
        require(port(await start(manager)) != nil, "The dual-stack start must succeed")
        NWPathMonitor.current?.emit(ipv6Only())
        require(port(await start(manager)) != nil, "The route must be re-checked on the new path")
        let commands = NSETorTestState.commands
        let family = commands.firstIndex(of: "SETCONF ClientUseIPv4=0 ClientUseIPv6=1")
        let query = commands.lastIndex(of: "GETINFO status/circuit-established")
        require(family != nil && query != nil && family! < query!,
                "A live runtime must switch address families before its circuit is trusted on an IPv6-only path")
        require(NSETorTestState.threadStarts == 1, "The same Tor runtime must be reconfigured, not restarted")
        require(port(await start(manager)) != nil, "An unchanged path must still verify")
        require(NSETorTestState.commands.filter { $0.hasPrefix("SETCONF ClientUseIPv4") }.count == 1,
                "An unchanged path must not reconfigure Tor again")
    }

    static func missingPathCallbackDoesNotBlockStartup() async {
        let manager = makeManager(path: nil)
        let result = await start(manager)
        require(port(result) != nil, "Startup must not depend on a path callback arriving")
        require(argument("--ClientUseIPv4") == "1", "An unknown path keeps Tor's dual-stack behaviour")
    }

    /// When the first path callback is late, Tor has already started with the
    /// dual-stack default. On an IPv6-only path that attempt cannot build a
    /// circuit unless the running Tor is told at once.
    static func lateFamilyChangeReachesAnInFlightAttempt() async {
        let manager = makeManager(path: nil, budget: 3)
        NSETorTestState.circuitEstablished = false
        async let pending = start(manager)
        await until("the circuit state was queried") {
            NSETorTestState.commands.contains("GETINFO status/circuit-established")
        }
        NWPathMonitor.current?.emit(ipv6Only())
        await until("the running Tor was reconfigured") {
            NSETorTestState.commands.contains("SETCONF ClientUseIPv4=0 ClientUseIPv6=1")
        }
        NSETorTestState.circuitEstablished = true
        NSETorTestState.emit("STATUS_CLIENT NOTICE CIRCUIT_ESTABLISHED")
        require(port(await pending) != nil, "The attempt must complete once the circuit is built on the IPv6-only path")
        require(NSETorTestState.commands.filter { $0.hasPrefix("SETCONF ClientUseIPv4") }.count == 1,
                "The running Tor must be reconfigured exactly once")
    }

    static func concurrentRequestsStartOneRuntime() async {
        let manager = makeManager()
        NSETorTestState.socksPort = 19301
        async let first = start(manager), second = start(manager), third = start(manager)
        let results = await [first, second, third]
        require(results.allSatisfy { port($0) == 19301 }, "Every concurrent notification must receive the loopback endpoint")
        require(NSETorTestState.threadStarts == 1, "Concurrent notifications must share one Tor runtime")
    }

    static func timedOutRequestsFailTogetherAndIgnoreALateListener() async {
        let manager = makeManager(budget: 0.2)
        NSETorTestState.holdListenerReply = true
        async let first = start(manager), second = start(manager)
        await until("the listener was queried") { NSETorTestState.heldReplies == 1 }
        let results = await [first, second]
        require(results.allSatisfy { failed($0, with: .bootstrapTimeout) },
                "Coalesced requests must both fail closed at the budget")
        NSETorTestState.holdListenerReply = false
        NSETorTestState.socksPort = 19402
        async let retry = start(manager)
        // The timed-out attempt's answer arrives while the retry is running.
        NSETorTestState.releaseHeldReply(port: 19403)
        require(port(await retry) == 19402, "A listener answered for a timed-out attempt must not complete the retry")
        require(NSETorTestState.threadStarts == 1, "The retry must use the same live runtime")
    }

    /// C-Tor can start once in an extension process. A new extension process
    /// starts its own.
    static func finishedRuntimeRejectsRetrievalsWithoutRestart() async {
        let manager = makeManager()
        NSETorTestState.holdListenerReply = true
        async let pending = start(manager)
        await until("the listener was queried") { NSETorTestState.heldReplies == 1 }
        NSETorTestState.lastThread?.isFinished = true
        NSETorTestState.releaseHeldReply(port: 19333)
        require(failed(await pending, with: .processStopped),
                "A listener reported after the runtime finished must be rejected")
        NSETorTestState.holdListenerReply = false
        async let next = start(manager), concurrent = start(manager)
        let results = await [next, concurrent]
        require(results.allSatisfy { failed($0, with: .processStopped) },
                "Every later request in this process must be rejected")
        require(NSETorTestState.threadStarts == 1, "C-Tor must not be started twice in one extension process")
    }

    static func circuitEventAfterBootstrapPublishesThePort() async {
        let manager = makeManager(budget: 3)
        NSETorTestState.circuitEstablished = false
        async let pending = start(manager)
        await until("the circuit state was queried") {
            NSETorTestState.commands.contains("GETINFO status/circuit-established")
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        NSETorTestState.circuitEstablished = true
        NSETorTestState.emit("STATUS_CLIENT NOTICE CIRCUIT_ESTABLISHED")
        require(port(await pending) == NSETorTestState.socksPort,
                "A circuit established during bootstrap must complete the request")
    }

    static func deadlineFailsClosedExactlyOnce() async {
        let manager = makeManager(budget: 0.2)
        NSETorTestState.circuitEstablished = false
        let result = await start(manager)
        require(port(result) == nil, "Without a circuit inside the budget the request must fail closed")
        NSETorTestState.circuitEstablished = true
        NSETorTestState.emit("STATUS_CLIENT NOTICE CIRCUIT_ESTABLISHED")
        try? await Task.sleep(nanoseconds: 50_000_000)
        // A second callback would have trapped in start()'s continuation.
        require(true, "A late circuit event must not complete a finished request")
    }

    static func everyRequestChecksTheCircuitAgain() async {
        let manager = makeManager(budget: 0.2)
        require(port(await start(manager)) != nil, "The first start must succeed")
        NSETorTestState.circuitEstablished = false
        require(port(await start(manager)) == nil,
                "A previously ready runtime must not be reused without checking its circuit")
    }

    static func stalledControlChannelIsReplacedOnTheNextRequest() async {
        let manager = makeManager(budget: 0.2)
        NSETorTestState.stallNextInfo = true
        require(port(await start(manager)) == nil, "A silent control channel must fail closed within the budget")
        let result = await start(manager)
        require(port(result) != nil, "The next notification must open a fresh control channel to the live runtime")
        require(NSETorTestState.threadStarts == 1, "The live runtime must be kept")
    }
}
