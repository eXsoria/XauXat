import Foundation
import Network

enum UserNetworkType { case wifi, cellular, ethernet, other, none }
struct UserNetworkInfo: Equatable { var networkType: UserNetworkType; var online: Bool }
final class ChatModel {
    static let shared = ChatModel()
    var networkInfo = UserNetworkInfo(networkType: .none, online: false)
    var chatInitialized = true
}
func hasChatCtrl() -> Bool { true }
private let coreLock = NSLock()
private var coreUpdates = 0
func apiSetNetworkInfo(_ info: UserNetworkInfo) throws {
    coreLock.lock(); defer { coreLock.unlock() }
    coreUpdates += 1
}
func updateCount() -> Int { coreLock.lock(); defer { coreLock.unlock() }; return coreUpdates }
struct Logger { func error(_ text: String) {} }
let logger = Logger()

@MainActor final class Fixture {
    static let shared = Fixture()
    var invalidations = 0
    var forces: [Bool] = []
    var commands = 0
    var clock: TimeInterval = 0
    var families: [Bool] = []
    var held: CheckedContinuation<Void, Never>?
    lazy var manager = XauXatConnectionRecoveryManager(dependencies: .init(
        context: { .init(userId: 1, online: ChatModel.shared.networkInfo.online, active: true) },
        ensureTor: { force in
            self.forces.append(force)
            if self.forces.count == 1 { await withCheckedContinuation { self.held = $0 } }
            return .init(port: 19050, replaced: false)
        },
        invalidateTor: { self.invalidations += 1 },
        updateTorAddressFamilies: { self.families.append($0) },
        applyTor: { false },
        failedRelays: { [:] },
        relayTotals: { .init(connected: 1, activeSubscriptions: 1) },
        reconnect: { _ in self.commands += 1 },
        now: { self.clock }
    ), networkSettleDelay: 0.002)
}
@MainActor extension XauXatConnectionRecoveryManager {
    static var shared: XauXatConnectionRecoveryManager { Fixture.shared.manager }
}

@main @MainActor struct NetworkObserverTests {
    static var checks = 0
    static func require(_ condition: Bool, _ message: String) {
        checks += 1
        guard condition else { fatalError(message) }
    }
    static func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        fatalError("Timed out waiting for production network adapter")
    }
    static func main() async throws {
        let observer = NetworkObserver(wifiGatewayGrace: 0.2), f = Fixture.shared
        observer.startMonitor()
        try await until { NWPathMonitor.current != nil }
        let monitor = NWPathMonitor.current!
        let cellular = NWPath(.satisfied, .cellular, route: 1)
        monitor.emit(cellular)
        try await until { f.held != nil }
        for _ in 0..<20 { monitor.emit(cellular) }
        try await until { f.manager.diagnosticText.contains("unchanged_path_updates=20") }
        require(f.invalidations == 1 && f.forces == [true], "Equal path callbacks cannot invalidate or replace an in-flight Tor verification")
        require(updateCount() == 1, "Repeated path snapshots cannot repeat native network-info commands")
        f.held!.resume(); f.held = nil
        try await until { f.commands == 1 }
        require(f.forces.count == 1, "Recovery must finish despite a burst of duplicate mobile path updates")
        monitor.emit(NWPath(.satisfied, .cellular, route: 2))
        try await until { f.commands == 2 }
        require(f.invalidations == 2, "A genuinely different route on the same cellular interface still needs repair")
        require(updateCount() == 1, "Route identity changes do not require redundant availability updates")
        monitor.emit(NWPath(.satisfied, .wifi, route: 3))
        try await until { f.commands == 3 && updateCount() == 2 }
        require(f.invalidations == 3 && updateCount() == 2, "Cellular to Wi-Fi must update both the core and recovery")
        observer.updateCoreNetworkInfo()
        try await until { updateCount() == 3 }
        require(NWPathMonitor.starts == 1 && f.invalidations == 3, "Opening a core must reuse availability without restarting the monitor or Tor")
        monitor.emit(NWPath(.unsatisfied, .wifi, route: 3))
        try await until { !ChatModel.shared.networkInfo.online }
        require(f.invalidations == 4 && f.commands == 3, "Losing the network must invalidate readiness without reconnecting offline")
        require(f.families == [false, false, false], "Dual-stack paths keep IPv4 enabled for Tor")
        monitor.emit(NWPath(.satisfied, .cellular, route: 4, ipv4: false, ipv6: true))
        try await until { f.families.count == 4 }
        require(f.families.last == true, "An IPv6-only (NAT64) path must reach Tor before its route check")
        try await until { f.commands == 4 }
        monitor.emit(NWPath(.satisfied, .wifi, route: 5, gateways: [5, 6]))
        try await until { f.commands == 5 && f.manager.diagnosticText.contains("subscription_scan=true") }
        let invalidations = f.invalidations, probes = f.forces.count
        f.manager.setOutboundPending(true)
        // Build 362: distinct snapshots on stationary Wi-Fi straddle the
        // cooldown. Pull to refresh at +9 must still keep the fresh sessions.
        for (i, time) in [7, 17, 26, 36].enumerated() {
            f.clock = TimeInterval(time)
            monitor.emit(NWPath(.satisfied, .wifi, route: 5, revision: i + 1, gateways: [6, 5]))
            try await until { f.manager.diagnosticText.contains("wifi_path_updates=\(i + 1)") }
            if i == 0 {
                f.clock = 9
                try await f.manager.reconnect(.all, reason: .manual)
            }
        }
        require(f.commands == 5 && f.invalidations == invalidations && f.forces.count == probes + 1,
                "Only the manual probe may run and no Wi-Fi update may restart the sessions")
        require(f.manager.diagnosticText.contains("outbound_pending=true") && f.manager.diagnosticText.contains("relays=unverified"),
                "A pending delivery and an outstanding scan are not a healthy summary")
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.manager.diagnosticText.contains("relays=stable") && f.commands == 5, "A healthy scan preserves the outbox")
        monitor.emit(NWPath(.satisfied, .wifi, route: 5, revision: 5, gateways: [5, 6]))
        try await until { f.manager.diagnosticText.contains("subscription_scan=true") }
        require(f.manager.diagnosticText.contains("wifi_path_updates=5"), "An ambiguous update must request a fresh summary")
        let token = UUID()
        f.manager.directSendStarted(token, timeout: 20)
        for revision in 6...8 {
            f.clock += 10
            monitor.emit(NWPath(.satisfied, .wifi, route: 5, revision: revision, gateways: [5, 6]))
            try await until { f.manager.diagnosticText.contains("wifi_path_updates=\(revision)") }
            try await f.manager.reconnect(.automatic, reason: .pendingWork)
            require(f.commands == (revision == 6 ? 5 : 6), "A stalled direct command keeps its deadline and gets exactly one repair")
        }
        f.manager.directSendFinished(token, accepted: true)
        monitor.emit(NWPath(.satisfied, .wifi, route: 7))
        try await until { f.commands == 7 }
        require(f.invalidations == invalidations + 1, "A new gateway on Wi-Fi must still repair the pending send's route")
        monitor.emit(NWPath(.satisfied, .wifi, route: 7, index: 2))
        try await until { f.commands == 8 }
        monitor.emit(NWPath(.satisfied, .wifi, route: 7, ipv4: false, index: 2))
        try await until { f.commands == 9 }
        require(f.invalidations == invalidations + 3 && f.families.last == true, "Interface and address family changes require recovery")
        try await cellularUpdatesAfterResume(monitor, f)
        try await wifiGatewayGaps(monitor, f)
        withExtendedLifetime(observer) {}
        f.manager.setOutboundPending(false)
        f.manager.pause()
        print("Production network observer regression checks passed: \(checks)")
    }

    static func wifiGatewayGaps(_ monitor: NWPathMonitor, _ f: Fixture) async throws {
        let initialCommands = f.commands
        let known = NWPath(.satisfied, .wifi, route: 10)
        let gap = NWPath(.satisfied, .wifi, route: 10, gateways: [])
        monitor.emit(known)
        try await until { f.commands == initialCommands + 1 }
        let invalidations = f.invalidations, commands = f.commands
        // Build 383 reported two online Wi-Fi changes six seconds apart.
        // Test a missing gateway as one possible explanation, without assuming
        // that an outstanding delivery means the receiving sessions failed.
        f.clock += 22
        monitor.emit(gap)
        monitor.emit(gap)
        f.clock += 6
        monitor.emit(known)
        try await until { f.manager.diagnosticText.contains("wifi_gateway_restored") }
        try await Task.sleep(nanoseconds: 300_000_000)
        require(f.commands == commands && f.invalidations == invalidations,
                "Restoring the same Wi-Fi gateway must preserve Tor, including after the stale timer fires")
        require(f.manager.diagnosticText.contains("outbound_pending=true") && f.manager.diagnosticText.contains("subscription_scan=true"),
                "Leave the native outbox intact and check subscriptions")
        monitor.emit(gap)
        monitor.emit(NWPath(.satisfied, .wifi, route: 11))
        try await until { f.commands == commands + 1 }
        require(f.invalidations == invalidations + 1 && f.manager.diagnosticText.contains("wifi_gateway_changed"),
                "An empty list cannot hide a new gateway")
        monitor.emit(gap)
        try await until { f.commands == commands + 2 }
        require(f.invalidations == invalidations + 2 && f.manager.diagnosticText.contains("wifi_gateway_timeout"),
                "A sustained loss of gateway hints must still recover")
        monitor.emit(known)
        try await until { f.commands == commands + 3 }
        monitor.emit(gap)
        monitor.emit(NWPath(.unsatisfied, .wifi, route: 10, gateways: []))
        try await until { !ChatModel.shared.networkInfo.online }
        try await Task.sleep(nanoseconds: 300_000_000)
        require(!ChatModel.shared.networkInfo.online && f.commands == commands + 3 && f.invalidations == invalidations + 4,
                "Offline must cancel the pending gateway timer without reviving an obsolete online path")
        monitor.emit(known)
        try await until { f.commands == commands + 4 }
        let beforeDelay = f.invalidations
        monitor.emit(gap, thenAfterBlocking: 0.3, restore: known)
        try await until { f.commands >= commands + 5 }
        require(f.invalidations == beforeDelay + 1 && f.commands == commands + 5,
                "A restoration processed after the deadline must recover once even if the timer is still queued")
    }

    static func cellularUpdatesAfterResume(_ monitor: NWPathMonitor, _ f: Fixture) async throws {
        // Build 366. Simulate distinct cellular snapshots with no advertised
        // gateway and unchanged route hints while a message is pending.
        let before = f.commands
        monitor.emit(NWPath(.satisfied, .cellular, route: 8, gateways: []))
        try await until { f.commands == before + 1 }
        f.clock = 141
        try await f.manager.reconnect(.all, reason: .foreground)
        let commands = f.commands, probes = f.forces.count, invalidations = f.invalidations
        let updates = updateCount()
        for (i, time) in [141, 144, 150, 165, 168, 171].enumerated() {
            f.clock = TimeInterval(time)
            monitor.emit(NWPath(.satisfied, .cellular, route: 8, revision: time, gateways: []))
            try await until { f.manager.diagnosticText.contains("cellular_path_updates=\(i + 1)") }
        }
        require(f.commands == commands && f.forces.count == probes && f.invalidations == invalidations,
                "Cellular updates must give the foreground relay sessions time to connect")
        require(updateCount() == updates && f.manager.diagnosticText.contains("outbound_pending=true")
                && f.manager.diagnosticText.contains("subscription_scan=true relays=unverified"),
                "Preserve the outbox and pending summary without resending availability")
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands == commands && f.manager.diagnosticText.contains("subscription_scan=false relays=stable"),
                "The pending scan can finish without a global reconnect")
        monitor.emit(NWPath(.satisfied, .cellular, route: 8, revision: 174, gateways: []))
        try await until { f.manager.diagnosticText.contains("cellular_path_updates=7") }
        require(f.manager.diagnosticText.contains("subscription_scan=true") && f.invalidations == invalidations,
                "A later ambiguous update still checks native subscriptions")

        monitor.emit(NWPath(.satisfied, .cellular, route: 8, index: 2, gateways: []))
        try await until { f.commands == commands + 1 }
        monitor.emit(NWPath(.satisfied, .cellular, route: 8, ipv4: false, index: 2, gateways: []))
        try await until { f.commands == commands + 2 }
        require(f.invalidations == invalidations + 2 && f.families.last == true,
                "A new cellular interface or a switch to IPv6-only must recheck Tor")
        monitor.emit(NWPath(.unsatisfied, .cellular, route: 8, ipv4: false, index: 2, gateways: []))
        try await until { !ChatModel.shared.networkInfo.online }
        monitor.emit(NWPath(.satisfied, .cellular, route: 8, ipv4: false, index: 2, gateways: []))
        try await until { f.commands == commands + 3 }
        require(f.invalidations == invalidations + 4, "Regaining cellular service must recover even with identical hints")
    }
}
