import Foundation
import Combine

/// Serializes complete recovery operations, not only the Tor bootstrap. The
/// native core still owns its outbox, acknowledgements and normal reconnects.
@MainActor
final class XauXatConnectionRecoveryManager: ObservableObject {
    enum State: String, Equatable {
        case idle, waiting, waitingForNetwork, verifyingTor, reconnectingRelays, monitoring, delayed
    }

    struct Relay: Hashable {
        let userId: Int64
        let server: String
    }

    struct RelayHealth {
        let connected: Int
        let connecting: Int
        let errors: Int
        let pendingSubscriptions: Int

        var needsRecovery: Bool {
            // These are counts of current transport-session states, not
            // historical errors. One connected session cannot establish that
            // another isolated session on the same server is healthy.
            pendingSubscriptions > 0 || errors > 0 || connecting > 0
        }

        func recoveryGrace(connectingBudget: TimeInterval, commandBudget: TimeInterval) -> TimeInterval {
            // Do not interrupt a still-connecting session just because another
            // session on this server has already failed.
            if connected == 0 && pendingSubscriptions > 0 {
                // A relay without a connected session cannot be waiting for an SMP reply yet.
                return connecting == 0 ? 0 : connectingBudget
            }
            return errors > 0 && connecting == 0 ? 0 : connectingBudget + commandBudget
        }
    }

    enum Scope: Hashable {
        case automatic
        case all
        case relays(Set<Relay>)

        func covers(_ other: Scope) -> Bool {
            switch (self, other) {
            case (.all, _), (.automatic, .automatic): true
            case let (.relays(a), .relays(b)): b.isSubset(of: a)
            default: false
            }
        }
    }

    enum Reason: String { case pendingWork, foreground, networkChange, routeRetry, sessionRetry, manual }
    enum Network: String { case unknown, wifi, cellular, ethernet, other }

    struct Context: Equatable {
        var userId: Int64?
        var online: Bool
        // Foreground availability must not depend on the chat being resumed:
        // resuming the chat itself requires a verified Tor route first.
        var active: Bool
        // A local store switch can reuse numeric profile IDs. Keep it in the
        // operation identity, but never include this flag in diagnostics.
        var alternateStore: Bool = false
        var torRequiresRelaunch: Bool = false
    }

    enum SessionState: String {
        case running, suspended, stopped, unlockRequired, uninitialized
        var canRecover: Bool { self == .running || self == .suspended }
    }

    enum Blocker: String {
        case appInactive, networkOffline, noActiveProfile, chatStopped
        case unlockRequired, chatUninitialized, chatSuspended, torStopped

        var message: String {
            switch self {
            case .torStopped: NSLocalizedString("The embedded Tor process stopped. Close XauXat completely and reopen it.", comment: "connection recovery error")
            case .appInactive: NSLocalizedString("Open XauXat to recover the private connection.", comment: "connection recovery error")
            case .networkOffline: NSLocalizedString("Waiting for a network connection. Try Wi-Fi or mobile data.", comment: "connection recovery error")
            case .noActiveProfile: NSLocalizedString("Open a chat profile before reconnecting messages.", comment: "connection recovery error")
            case .chatStopped: NSLocalizedString("Chat is stopped. Start it before reconnecting messages.", comment: "connection recovery error")
            case .unlockRequired: NSLocalizedString("Unlock XauXat before reconnecting messages.", comment: "connection recovery error")
            case .chatUninitialized: NSLocalizedString("Chat is still opening. Retry when initialization finishes.", comment: "connection recovery error")
            case .chatSuspended: NSLocalizedString("Chat could not resume after verifying Tor. Please retry.", comment: "connection recovery error")
            }
        }
    }

    struct Route {
        let port: UInt16
        let replaced: Bool
    }

    /// Counts across the current profile's relays. Never an address or an ID.
    struct RelayTotals: Equatable {
        var connected = 0, connecting = 0, errors = 0
        var activeSubscriptions = 0, pendingSubscriptions = 0
    }

    enum RelayStatus: String { case stable, connecting, unstable }

    struct Dependencies {
        var context: () -> Context
        var ensureTor: (_ force: Bool) async throws -> Route
        var invalidateTor: () -> Void
        var updateTorNetwork: ((Bool) -> Void)? = nil
        /// true when the path routes IPv6 but not IPv4 (DNS64/NAT64).
        var updateTorAddressFamilies: ((Bool) -> Void)? = nil
        var refreshStartup: () -> Void = { }
        // The pinned core reconnects all sessions itself when config changes.
        var applyTor: () throws -> Bool
        // Relay -> minimum observed stall duration. Explicit failed sessions
        // may use zero; still-connecting sessions need their native time budget.
        var failedRelays: () async throws -> [Relay: TimeInterval]
        var relayTotals: (() -> RelayTotals?)? = nil
        var reconnect: (Scope) async throws -> Void
        var sessionState: () -> SessionState = { .running }
        var routeIsCurrent: () -> Bool = { true }
        var resumeChat: (_ isCurrent: @escaping () -> Bool) async throws -> Void = { _ in }
        var refreshChatList: () -> Void = {}
        var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var retryJitter: () -> Double = { Double.random(in: 0.85...1.15) }
        var sleep: (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    }

    enum RecoveryError: LocalizedError {
        case blocked(Blocker), superseded
        var errorDescription: String? {
            switch self {
            case let .blocked(reason): reason.message
            case .superseded: NSLocalizedString("The connection changed during recovery. Please retry.", comment: "connection recovery error")
            }
        }
    }

    // Only gate entry. Routine network changes and probes must not obscure
    // an open conversation, interrupt typing or dismiss settings.
    @Published private(set) var openedChatSession = false
    @Published private(set) var state: State = .idle
    @Published private(set) var relayStatus: RelayStatus = .stable
    private let dependencies: Dependencies
    private let cooldown: TimeInterval
    private let networkSettleDelay: TimeInterval
    private var epoch = 0
    private var outboundPending = false
    private struct DirectSend {
        let context: Context
        let started: TimeInterval
        let deadline: TimeInterval
        var attempted = false
    }
    private var directSends: [UUID: DirectSend] = [:]
    private var subscriptionPending = false
    private var subscriptionScan: (id: UUID, epoch: Int, userId: Int64, alternateStore: Bool, reconnectStartedAt: TimeInterval?)?
    private var loop: Task<Void, Never>?
    private var loopId: UUID?
    private var scheduledSummary: (loop: UUID, at: TimeInterval)?
    private var networkTask: Task<Void, Never>?
    private var networkSettling = false
    private var network: Network = .unknown
    private var routeRetry: (epoch: Int, context: Context)?
    private var sessionRetry: (epoch: Int, context: Context)?
    private var unchangedPathUpdates = 0
    private var wifiPathUpdates = 0
    private var cellularPathUpdates = 0

    private struct Flight {
        let id: UUID
        let epoch: Int
        let context: Context
        let scope: Scope
        let force: Bool
        let task: Task<Void, Error>
    }
    private var flight: Flight?
    private var lastGlobal: (epoch: Int, context: Context, time: TimeInterval)?
    private var relayAttempts: [Relay: TimeInterval] = [:]
    private var firstObserved: [Relay: TimeInterval] = [:]
    // The core opened this profile's sessions in this process at `time`.
    // Unlike lastGlobal it does not compare the whole context: the core may
    // start before the scene is active or the profile is unlocked.
    private var sessionsStart: (epoch: Int, userId: Int64, alternateStore: Bool, time: TimeInterval)?
    private var unstableSince: (userId: Int64, time: TimeInterval)?
    private var recordedTotals: RelayTotals?
    private var lastSummaryContext: Context?
    private let unstableAfter: TimeInterval
    private static let statusRefresh: TimeInterval = 5
    private var nextRelayCheck: TimeInterval?
    private var events: [String] = []
    private let startedAt: TimeInterval

    init(dependencies: Dependencies, cooldown: TimeInterval = 15, networkSettleDelay: TimeInterval = 0.5,
         unstableAfter: TimeInterval = 45) {
        self.dependencies = dependencies
        self.cooldown = cooldown
        self.unstableAfter = unstableAfter
        self.networkSettleDelay = networkSettleDelay
        self.startedAt = dependencies.now()
    }

    /// Callers share an operation only if it covers their scope, profile and
    /// network generation. A broader/newer request waits, then runs separately.
    func reconnect(_ scope: Scope = .all, reason: Reason = .manual) async throws {
        let force = reason == .manual || reason == .networkChange || reason == .routeRetry
        while true {
            try Task.checkCancellation()
            let context = dependencies.context()
            try requireAvailable(context, reason: reason)
            if let current = flight {
                let covered = current.epoch == epoch && current.context == context
                    && current.scope.covers(scope) && (!force || current.force)
                let waitingEpoch = epoch
                let result = await current.task.result
                try requireCurrent(context, waitingEpoch, reason: reason)
                if covered { return try result.get() }
                continue
            }
            // A recent session start cannot satisfy foreground entry if its
            // route was invalidated before the chat screen could open.
            if reason != .manual, dependencies.sessionState() == .running,
               (scope != .all || openedChatSession || dependencies.routeIsCurrent()),
               let restarted = recentGlobalRestart(context, epoch) {
                if scope == .automatic { nextRelayCheck = restarted + cooldown }
                if scope == .all { confirmChatSession() }
                record(reason, "coalesced_recent_global")
                // The sessions are kept, not trusted: a start behind the
                // unlock screen could not schedule its own check.
                if scope == .all, reason == .foreground, !needsSubscriptionScan {
                    requestSubscriptionScan(reconnectStartedAt: restarted)
                }
                return
            }
            let id = UUID(), operationEpoch = epoch
            let task = Task { [self] in
                defer { if flight?.id == id { flight = nil } }
                try await perform(scope, reason: reason, force: force, context: context, epoch: operationEpoch)
            }
            flight = Flight(id: id, epoch: operationEpoch, context: context, scope: scope, force: force, task: task)
            let result = await task.result
            try Task.checkCancellation()
            return try result.get()
        }
    }

    private func requireForegroundNetwork(_ context: Context, reason: Reason) throws {
        let blocker: Blocker?
        if !context.active { blocker = .appInactive }
        else if context.torRequiresRelaunch { blocker = .torStopped }
        else { blocker = context.online ? nil : .networkOffline }
        if let blocker {
            record(reason, "blocked_" + blocker.rawValue)
            throw RecoveryError.blocked(blocker)
        }
    }

    /// Diagnostic route checks also work before a profile exists or while the
    /// user intentionally stopped chat. They never activate a store or core.
    func verifyRouteOnly() async throws {
        let context = dependencies.context(), operationEpoch = epoch
        try requireForegroundNetwork(context, reason: .manual)
        record(.manual, "route_only")
        do { _ = try await dependencies.ensureTor(true) }
        catch { record(.manual, "route_failed"); throw error }
        try Task.checkCancellation()
        guard operationEpoch == epoch, dependencies.context() == context else {
            record(.manual, "superseded")
            throw RecoveryError.superseded
        }
        record(.manual, "route_verified")
    }

    private func requireAvailable(_ context: Context, reason: Reason) throws {
        try requireForegroundNetwork(context, reason: reason)
        let blocker: Blocker?
        if context.userId == nil { blocker = .noActiveProfile }
        else {
            switch dependencies.sessionState() {
            case .running, .suspended: blocker = nil
            case .stopped: blocker = .chatStopped
            case .unlockRequired: blocker = .unlockRequired
            case .uninitialized: blocker = .chatUninitialized
            }
        }
        if let blocker {
            record(reason, "blocked_" + blocker.rawValue)
            throw RecoveryError.blocked(blocker)
        }
    }

    private func requireCurrent(_ context: Context, _ operationEpoch: Int, reason: Reason) throws {
        try Task.checkCancellation()
        guard epoch == operationEpoch, dependencies.context() == context else {
            record(reason, "superseded")
            throw RecoveryError.superseded
        }
        try requireAvailable(context, reason: reason)
    }

    private func requireResumed(reason: Reason) throws {
        guard dependencies.sessionState() == .running else {
            record(reason, "blocked_chatSuspended")
            throw RecoveryError.blocked(.chatSuspended)
        }
    }

    private func perform(_ requested: Scope, reason: Reason, force: Bool, context: Context, epoch operationEpoch: Int) async throws {
        var reconnectingAll = false
        let subscriptionScanId = subscriptionScan?.id
        do {
            try requireCurrent(context, operationEpoch, reason: reason)
            if case let .relays(relays) = requested {
                guard !relays.isEmpty, relays.allSatisfy({ $0.userId == context.userId }) else {
                    record(reason, "invalid_targets")
                    throw RecoveryError.superseded
                }
            }
            var stalled: [UUID] = []
            var scope = requested
            var relayBudgets: [Relay: TimeInterval] = [:]
            if dependencies.sessionState() == .suspended {
                // A suspended core cannot provide a reliable relay summary.
                // Verify Tor first, then resume the existing profile/session.
                scope = .all
                record(reason, "chat_resume_required")
            }
            if scope == .automatic {
                // No failed/pending session is evidence for leaving healthy
                // sessions alone, even when a delivery receipt is delayed.
                let failed: [Relay: TimeInterval]
                do { failed = try await dependencies.failedRelays() }
                catch { record(reason, "summary_failed"); throw error }
                try requireCurrent(context, operationEpoch, reason: reason)
                noteRelaySummary(failed, scan: subscriptionScanId, context: context, reason: reason)
                let now = dependencies.now()
                firstObserved = firstObserved.filter { failed[$0.key] != nil }
                var targets: Set<Relay> = []
                var waitingForBudget = 0
                var coolingDown = 0
                for (relay, grace) in failed where relay.userId == context.userId {
                    if firstObserved[relay] == nil {
                        firstObserved[relay] = needsSubscriptionScan ? subscriptionScan?.reconnectStartedAt ?? now : now
                    }
                    let budgetEnds = firstObserved[relay]! + max(0, grace)
                    let cooldownEnds = (relayAttempts[relay] ?? -.infinity) + cooldown
                    if now < budgetEnds {
                        waitingForBudget += 1
                    } else if now < cooldownEnds {
                        coolingDown += 1
                    } else {
                        targets.insert(relay)
                        continue
                    }
                    let eligibleAt = max(budgetEnds, cooldownEnds)
                    nextRelayCheck = min(nextRelayCheck ?? eligibleAt, eligibleAt)
                }
                record(reason, "relay_candidates", count: failed.keys.filter { $0.userId == context.userId }.count)
                if waitingForBudget > 0 { record(reason, "relay_connect_budget", count: waitingForBudget) }
                if coolingDown > 0 { record(reason, "relay_cooldown", count: coolingDown) }
                if targets.isEmpty {
                    // A connected receive session does not prove progress on
                    // a direct send command. Never escalate an ordinary outbox
                    // wait, a connecting relay, or a failed summary.
                    if waitingForBudget == 0, coolingDown == 0,
                       let totals = dependencies.relayTotals?(), totals.connected > 0,
                       totals.connecting == 0, totals.errors == 0, totals.pendingSubscriptions == 0 {
                        stalled = directSends.compactMap { id, send in
                            send.context == context && !send.attempted && send.deadline <= now ? id : nil
                        }
                    }
                    guard !stalled.isEmpty else {
                        state = .monitoring
                        record(reason, "no_eligible_failed_relays")
                        return
                    }
                    for id in stalled { directSends[id]?.attempted = true }
                    record(reason, "send_command_stalled", count: stalled.count)
                    scope = .all
                } else {
                    relayBudgets = failed.filter { targets.contains($0.key) }
                    scope = .relays(targets)
                }
            }
            if case let .relays(relays) = scope {
                guard !relays.isEmpty, relays.allSatisfy({ $0.userId == context.userId }) else {
                    throw RecoveryError.superseded
                }
            }
            state = .verifyingTor
            record(reason, "verify_route")
            let route: Route
            do { route = try await dependencies.ensureTor(force || !stalled.isEmpty) }
            catch {
                record(reason, "route_failed")
                if !(error is CancellationError), epoch == operationEpoch, dependencies.context() == context {
                    routeUnavailable()
                }
                throw error
            }
            try requireCurrent(context, operationEpoch, reason: reason)
            record(reason, "route_verified")
            if !stalled.isEmpty, !route.replaced, !stalled.contains(where: { directSends[$0] != nil }) {
                state = .monitoring
                record(reason, "send_finished_during_probe")
                return
            }
            // A replaced listener invalidates every old core session. This is
            // a reason to widen a relay repair to all servers.
            if route.replaced { scope = .all; record(reason, "endpoint_replaced") }
            let configurationReconnected: Bool
            do { configurationReconnected = try dependencies.applyTor() }
            catch {
                record(reason, "configuration_failed")
                sessionUnavailable()
                throw error
            }
            try requireCurrent(context, operationEpoch, reason: reason)
            if dependencies.sessionState() != .running {
                record(reason, "resume_chat")
                do {
                    try await dependencies.resumeChat { [self] in
                        epoch == operationEpoch && dependencies.context() == context
                    }
                }
                catch {
                    record(reason, "resume_failed")
                    if !(error is CancellationError), epoch == operationEpoch,
                       dependencies.context() == context { sessionUnavailable() }
                    throw error
                }
                try requireCurrent(context, operationEpoch, reason: reason)
                do { try requireResumed(reason: reason) }
                catch { sessionUnavailable(); throw error }
                record(reason, "chat_resumed")
                // Unlock or a retry can win the race with the scene callback.
                // Messages already committed by the NSE need no live event.
                dependencies.refreshChatList()
            }
            state = .reconnectingRelays
            reconnectingAll = configurationReconnected || scope == .all
            // Sessions the core opened or restarted seconds ago are still
            // connecting. Restarting them again only delays the subscriptions.
            let coalesced: TimeInterval? = scope == .all && !route.replaced && !configurationReconnected
                && (reason == .manual || reason == .foreground)
                ? recentGlobalRestart(context, operationEpoch) : nil
            if configurationReconnected {
                scope = .all
                record(reason, "configuration_reconnected_all")
            } else if coalesced != nil {
                record(reason, "coalesced_recent_global")
            } else if case let .relays(relays) = scope {
                for relay in relays {
                    relayAttempts[relay] = dependencies.now()
                    firstObserved[relay] = dependencies.now()
                }
                // Keep this in-memory map bounded when profiles/relays change.
                relayAttempts = relayAttempts.filter { dependencies.now() - $0.value < 300 }
                record(reason, "reconnect_selected", count: relays.count)
            } else {
                record(reason, "reconnect_all")
            }
            if configurationReconnected || coalesced != nil {
                // Do not immediately tear down the sessions the native config
                // change just restarted (simplexmq efaad8e setNetworkConfig),
                // or the ones a recent start or global reconnect opened.
            } else if case let .relays(relays) = scope {
                var failure: Error?
                for relay in relays.sorted(by: { $0.server < $1.server }) {
                    try requireCurrent(context, operationEpoch, reason: reason)
                    try requireResumed(reason: reason)
                    do { try await dependencies.reconnect(.relays([relay])) }
                    catch { record(reason, "relay_command_failed"); failure = error }
                }
                if let failure { throw failure }
            } else {
                try requireResumed(reason: reason)
                do { try await dependencies.reconnect(scope) }
                catch { record(reason, "relay_command_failed"); throw error }
            }
            try requireCurrent(context, operationEpoch, reason: reason)
            try requireResumed(reason: reason)
            if let coalesced {
                // Keep the earlier restart's time, so repeated requests cannot
                // postpone a real reconnect forever.
                requestSubscriptionScan(reconnectStartedAt: coalesced)
            } else if scope == .all {
                routeRetry = nil
                sessionRetry = nil
                // A global command/configuration acknowledgement is not proof
                // that subscriptions recovered. Only a healthy native summary
                // can satisfy the event demand, even for this same generation.
                lastGlobal = (operationEpoch, context, dependencies.now())
                firstObserved.removeAll()
                // Foreground/post-unlock/manual recovery also needs receive
                // confirmation with an empty outbox. A scan requested before
                // this command may already have finished against old sessions.
                requestSubscriptionScan(reconnectStartedAt: lastGlobal?.time)
            } else {
                // Check the new attempt at its deadline even during a long polling backoff.
                for (relay, budget) in relayBudgets {
                    guard let started = relayAttempts[relay] else { continue }
                    let deadline = started + max(cooldown, budget)
                    nextRelayCheck = min(nextRelayCheck ?? deadline, deadline)
                }
            }
            state = .monitoring
            confirmChatSession()
            record(reason, "command_accepted")
        } catch {
            if epoch == operationEpoch, dependencies.context() == context {
                state = .delayed
                // Tor/configuration/activation may all succeed before the
                // native global reconnect or its final store check fails.
                // Preserve incoming-only recovery demand in that case too.
                // Selected-relay errors must not implicitly widen the repair.
                if reconnectingAll, !(error is CancellationError) { sessionUnavailable() }
            }
            throw error
        }
    }

    /// When this profile's sessions were last opened or restarted globally,
    /// if that was within the cooldown on this network path.
    private func recentGlobalRestart(_ context: Context, _ operationEpoch: Int) -> TimeInterval? {
        let now = dependencies.now()
        if let lastGlobal, lastGlobal.epoch == operationEpoch, lastGlobal.context == context,
           now - lastGlobal.time < cooldown { return lastGlobal.time }
        if let sessionsStart, sessionsStart.epoch == operationEpoch, sessionsStart.userId == context.userId,
           sessionsStart.alternateStore == context.alternateStore,
           now - sessionsStart.time < cooldown { return sessionsStart.time }
        return nil
    }

    /// The core has just opened its relay sessions in this process. A
    /// foreground or manual recovery within the cooldown must not restart them.
    func sessionsStarted() {
        let context = dependencies.context()
        guard let userId = context.userId else { return }
        sessionsStart = (epoch, userId, context.alternateStore, dependencies.now())
        confirmChatSession()
        record(.foreground, "sessions_started")
        requestSubscriptionScan(reconnectStartedAt: sessionsStart?.time)
    }

    private func clearGlobalRestart() {
        lastGlobal = nil
        sessionsStart = nil
    }

    private func resetRelayStatus() {
        unstableSince = nil
        recordedTotals = nil
        lastSummaryContext = nil
        if relayStatus != .stable { relayStatus = .stable }
    }

    /// Called with each native summary. A healthy one satisfies the scan that
    /// was pending when it was requested. Records the counts when they change
    /// and tells the user's screens whether the relays have settled.
    private func noteRelaySummary(_ failed: [Relay: TimeInterval], scan: UUID?, context: Context, reason: Reason) {
        lastSummaryContext = context
        let unhealthy = failed.keys.filter { $0.userId == context.userId }.count
        if unhealthy == 0, subscriptionScan?.id == scan { subscriptionScan = nil }
        if let totals = dependencies.relayTotals?(), totals != recordedTotals {
            recordedTotals = totals
            // One line per change, so a slow connection cannot push the
            // reconnect history out of the bounded journal.
            record(reason, "relay_totals connected=\(totals.connected) connecting=\(totals.connecting) errors=\(totals.errors)"
                   + " subs_active=\(totals.activeSubscriptions) subs_pending=\(totals.pendingSubscriptions)")
        }
        guard unhealthy > 0, let userId = context.userId else {
            unstableSince = nil
            if relayStatus != .stable { relayStatus = .stable }
            return
        }
        let now = dependencies.now()
        if unstableSince?.userId != userId { unstableSince = (userId, now) }
        let status: RelayStatus = now - unstableSince!.time >= unstableAfter ? .unstable : .connecting
        guard status != relayStatus else { return }
        relayStatus = status
        if status == .unstable { record(reason, "relays_unstable", count: unhealthy) }
    }

    // An invite is queued separately from the message outbox. Check for
    // failed sessions while dialing, without sending a second invitation or
    // treating a missing receipt as proof of a broken connection.
    func monitorCallInvitation(whilePending: @escaping @MainActor () -> Bool) -> Task<Void, Never> {
        let context = dependencies.context()
        let generation = epoch
        return Task { [weak self] in
            guard let self else { return }
            for delay in [2.0, 6.0, 10.0, 15.0] {
                do { try await self.dependencies.sleep(delay) } catch { return }
                guard !Task.isCancelled, self.epoch == generation, self.dependencies.context() == context,
                      context.active, context.online, context.userId != nil, !context.torRequiresRelaunch,
                      self.dependencies.sessionState() == .running, whilePending() else { return }
                guard !self.networkSettling, !self.needsRouteRetry, !self.needsSessionRetry else { continue }
                self.record(.pendingWork, "call_invite_check")
                try? await self.reconnect(.automatic, reason: .pendingWork)
            }
        }
    }

    // Only the interval before the native command returns is eligible. A
    // registered item waiting for sndSent or a receipt cannot arm this path.
    func directSendStarted(_ token: UUID, timeout: TimeInterval) {
        let context = dependencies.context()
        guard context.userId != nil, context.active, context.online,
              dependencies.sessionState() == .running else { return }
        let now = dependencies.now()
        directSends[token] = DirectSend(context: context, started: now, deadline: now + max(cooldown, timeout))
        wakeForSubscriptionChange()
        updateLoop()
    }

    func directSendFinished(_ token: UUID, accepted: Bool) {
        guard let send = directSends.removeValue(forKey: token) else { return }
        let elapsed = Int(max(0, dependencies.now() - send.started))
        if elapsed > 0 || !accepted {
            record(.pendingWork, accepted ? "send_command_returned_seconds" : "send_command_failed_seconds", count: elapsed)
        }
        updateLoop()
    }

    func setOutboundPending(_ pending: Bool) { outboundPending = pending; updateLoop() }
    func setSubscriptionPending(_ pending: Bool) {
        if pending && !subscriptionPending { wakeForSubscriptionChange() }
        subscriptionPending = pending
        updateLoop()
    }

    private func wakeForSubscriptionChange() {
        // An outbox or an earlier stall may already be sleeping for 90 seconds.
        // Wake only the scheduler; keep the native connection budgets and any active repair.
        guard let wake = scheduledSummary, wake.loop == loopId,
              wake.at - dependencies.now() > XauXatOutboundDeliveryPolicy.recoveryDelay(attempt: 0) else { return }
        loop?.cancel()
        loop = nil
        loopId = nil
        scheduledSummary = nil
    }
    private var hasPendingWork: Bool { outboundPending || !directSends.isEmpty || subscriptionPending || needsSubscriptionScan }
    private var needsSubscriptionScan: Bool {
        guard let subscriptionScan else { return false }
        let context = dependencies.context()
        return subscriptionScan.epoch == epoch && subscriptionScan.userId == context.userId
            && subscriptionScan.alternateStore == context.alternateStore
    }

    /// Subscription events arrive independently of the selected chat. Wake a
    /// current-profile summary scan; the event itself does not identify targets
    /// or justify resetting Tor. Preserve the signal across temporary inactive
    /// scenes, while updateLoop still gates every command on foreground/unlock.
    func subscriptionsNeedRecovery() {
        requestSubscriptionScan()
    }

    private func requestSubscriptionScan(reconnectStartedAt: TimeInterval? = nil) {
        let context = dependencies.context()
        guard let userId = context.userId, dependencies.sessionState().canRecover else { return }
        let recentGlobal = lastGlobal.flatMap { global in
            global.epoch == epoch && global.context == context && dependencies.now() - global.time < cooldown
                ? global.time : nil
        }
        let startedAt = reconnectStartedAt ?? (needsSubscriptionScan ? subscriptionScan?.reconnectStartedAt : nil) ?? recentGlobal
        wakeForSubscriptionChange()
        subscriptionScan = (UUID(), epoch, userId, context.alternateStore, startedAt)
        record(.pendingWork, "subscription_scan_requested")
        updateLoop()
    }
    private var needsRouteRetry: Bool {
        guard let routeRetry else { return false }
        return routeRetry.epoch == epoch && routeRetry.context == dependencies.context()
    }
    private var needsSessionRetry: Bool {
        guard let sessionRetry else { return false }
        return sessionRetry.epoch == epoch && sessionRetry.context == dependencies.context()
    }
    private var hasRecoveryWork: Bool {
        !dependencies.context().torRequiresRelaunch && (hasPendingWork || needsRouteRetry || needsSessionRetry)
    }

    /// A verified Tor route does not prove that configuration/store activation
    /// succeeded. Incoming-only sessions need a retry even with an empty outbox.
    func sessionUnavailable() {
        let context = dependencies.context()
        guard !context.torRequiresRelaunch, context.active, context.online, context.userId != nil,
              dependencies.sessionState().canRecover else { return }
        if !needsSessionRetry && !needsRouteRetry {
            loop?.cancel()
            loop = nil
            loopId = nil
        }
        sessionRetry = (epoch, context)
        // These callers have already verified routing. If a route retry got
        // this far before activation failed, continue as a session repair;
        // do not force a new Tor probe on every local activation attempt.
        routeRetry = nil
        clearGlobalRestart()
        record(.sessionRetry, "scheduled")
        updateLoop()
    }

    /// A temporarily unavailable route also blocks incoming messages. Recover
    /// it in the foreground even when no outbound message has been queued.
    func routeUnavailable(afterManualRefresh: Bool = false) {
        let context = dependencies.context()
        guard !context.torRequiresRelaunch, context.active, context.online, context.userId != nil,
              dependencies.sessionState().canRecover else { return }
        if afterManualRefresh || (!needsRouteRetry && !needsSessionRetry) {
            // An old outbox check may be sleeping for 90 seconds. Promoting
            // it to a failed-route repair must start the short backoff now.
            // A failed manual refresh also starts a fresh retry interval.
            // Cancel the scheduler only, never a caller's shared flight.
            loop?.cancel()
            loop = nil
            loopId = nil
        }
        routeRetry = (epoch, context)
        clearGlobalRestart()
        record(.routeRetry, "scheduled")
        updateLoop()
    }

    static func routeRetryDelay(attempt: Int, jitter: Double) -> TimeInterval {
        let delays: [TimeInterval] = [2, 5, 10, 20, 45, 90]
        let delay = delays[min(max(0, attempt), delays.count - 1)]
        return min(90, delay * max(0.85, min(1.15, jitter)))
    }

    private func updateLoop() {
        guard hasRecoveryWork else { stopLoop(); return }
        guard loop == nil else { return }
        let context = dependencies.context()
        guard context.active, context.userId != nil, dependencies.sessionState().canRecover else {
            try? requireAvailable(context, reason: .pendingWork)
            return
        }
        let id = UUID()
        loopId = id
        loop = Task { [weak self] in
            guard let self else { return }
            var attempt = 0
            while self.hasRecoveryWork && !Task.isCancelled {
                let context = self.dependencies.context()
                let operationEpoch = self.epoch
                guard context.active else { break }
                guard context.userId != nil, self.dependencies.sessionState().canRecover else {
                    try? self.requireAvailable(context, reason: .pendingWork)
                    break
                }
                if !context.online || self.networkSettling {
                    self.state = context.online ? .waiting : .waitingForNetwork
                    do { try await self.dependencies.sleep(1) } catch { break }
                    continue
                }
                self.state = attempt == 0 ? .waiting : .monitoring
                let retryingSession = self.needsSessionRetry
                let retryingRoute = self.needsRouteRetry
                var delay = retryingRoute || retryingSession
                    ? Self.routeRetryDelay(attempt: attempt, jitter: self.dependencies.retryJitter())
                    : XauXatOutboundDeliveryPolicy.recoveryDelay(attempt: attempt)
                if !retryingRoute, !retryingSession, let nextRelayCheck = self.nextRelayCheck {
                    // Respect the native connect budget without sleeping past its end.
                    delay = min(delay, max(1, nextRelayCheck - self.dependencies.now()))
                }
                if !retryingRoute && !retryingSession {
                    let now = self.dependencies.now()
                    for send in self.directSends.values where send.context == context && !send.attempted && send.deadline > now {
                        delay = min(delay, send.deadline - now)
                    }
                }
                if self.needsRouteRetry { self.record(.routeRetry, "backoff", count: Int(delay.rounded(.up))) }
                else if retryingSession { self.record(.sessionRetry, "backoff", count: Int(delay.rounded(.up))) }
                if !retryingRoute && !retryingSession {
                    self.scheduledSummary = (id, self.dependencies.now() + delay)
                }
                do {
                    // While the user is shown that relays are not ready, look
                    // at the summary often enough for that to stay true. This
                    // only reads; reconnects keep their own schedule.
                    var remaining = delay
                    while self.relayStatus != .stable, remaining > Self.statusRefresh {
                        try await self.dependencies.sleep(Self.statusRefresh)
                        remaining -= Self.statusRefresh
                        guard self.epoch == operationEpoch, self.dependencies.context() == context,
                              !self.networkSettling, self.flight == nil else { continue }
                        let scan = self.subscriptionScan?.id
                        if let failed = try? await self.dependencies.failedRelays(),
                           self.epoch == operationEpoch, self.dependencies.context() == context {
                            self.noteRelaySummary(failed, scan: scan, context: context, reason: .pendingWork)
                        }
                        // Nothing left to wait for: do not sit out the backoff.
                        if !self.hasRecoveryWork { remaining = 0 }
                    }
                    if remaining > 0 { try await self.dependencies.sleep(remaining) }
                }
                catch { break }
                if self.scheduledSummary?.loop == id { self.scheduledSummary = nil }
                // The path, profile and pending work can change during backoff.
                guard self.hasRecoveryWork, !Task.isCancelled else { break }
                guard self.epoch == operationEpoch, self.dependencies.context() == context, !self.networkSettling else { continue }
                do {
                    if self.needsRouteRetry { try await self.reconnect(.all, reason: .routeRetry) }
                    else if self.needsSessionRetry { try await self.reconnect(.all, reason: .sessionRetry) }
                    else {
                        self.nextRelayCheck = nil
                        try await self.reconnect(.automatic, reason: .pendingWork)
                    }
                }
                catch { /* bounded retry; the core retains pending messages */ }
                attempt += 1
            }
            guard self.loopId == id else { return }
            self.loop = nil
            self.loopId = nil
            if !self.hasRecoveryWork { self.state = .idle }
        }
    }

    private func stopLoop() {
        nextRelayCheck = nil
        loop?.cancel()
        loop = nil
        loopId = nil
        if flight?.scope == .automatic { flight?.task.cancel() }
        if flight == nil { state = .idle }
    }

    func networkUnchanged() { unchangedPathUpdates += 1 }

    enum WiFiChange: String {
        case gatewayMissing = "wifi_gateway_missing", gatewayRestored = "wifi_gateway_restored"
        case gatewayTimeout = "wifi_gateway_timeout", gatewayChanged = "wifi_gateway_changed"
        case linkChanged = "wifi_link_changed"
    }

    func wifiChange(_ change: WiFiChange) {
        record(.networkChange, change.rawValue)
    }

    /// Only the latest settled generation may reconfigure/reconnect the core.
    func networkChanged(online: Bool, network: Network = .unknown, ipv6Only: Bool = false,
                        matchingRoute: Bool = false) {
        // Preserve the startup and resume paths. With a running core, avoid
        // cancelling a probe, resetting send deadlines or replacing a scan
        // that is already waiting for its native summary.
        if matchingRoute, online, network == self.network, network == .wifi || network == .cellular,
           dependencies.sessionState() == .running {
            if network == .cellular { cellularPathUpdates += 1 }
            else { wifiPathUpdates += 1 }
            if !networkSettling, !needsSubscriptionScan, !needsRouteRetry, !needsSessionRetry {
                requestSubscriptionScan()
            }
            return
        }
        epoch += 1
        if online { dependencies.updateTorAddressFamilies?(ipv6Only) }
        nextRelayCheck = nil
        subscriptionScan = nil
        self.network = network
        routeRetry = nil
        sessionRetry = nil
        if let updateTorNetwork = dependencies.updateTorNetwork {
            updateTorNetwork(online)
        } else {
            dependencies.invalidateTor()
        }
        // ensureReady detaches cancelled waiters without cancelling other Tor
        // clients. A new path can now check immediately after settling.
        flight?.task.cancel()
        clearGlobalRestart()
        relayAttempts.removeAll()
        firstObserved.removeAll()
        resetRelayStatus()
        networkTask?.cancel()
        networkSettling = online
        record(.networkChange, online ? "path_online_" + network.rawValue : "path_offline")
        if !online { state = .waitingForNetwork; return }
        let expectedEpoch = epoch
        networkTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.dependencies.sleep(self.networkSettleDelay) } catch { return }
            guard self.epoch == expectedEpoch, !Task.isCancelled else { return }
            self.networkSettling = false
            do { try self.requireForegroundNetwork(self.dependencies.context(), reason: .networkChange) }
            catch { return }
            // The very first Tor bootstrap precedes any profile or database.
            // Refresh only its existing callers; this opens no store/core.
            self.dependencies.refreshStartup()
            do { try self.requireAvailable(self.dependencies.context(), reason: .networkChange) }
            catch { return }
            do { try await self.reconnect(.all, reason: .networkChange) } catch { }
            self.updateLoop()
        }
    }

    func pause() {
        openedChatSession = false
        record(.foreground, "paused")
        epoch += 1
        subscriptionScan = nil
        routeRetry = nil
        sessionRetry = nil
        dependencies.invalidateTor()
        networkTask?.cancel()
        networkTask = nil
        networkSettling = false
        stopLoop()
        flight?.task.cancel()
        clearGlobalRestart()
        relayAttempts.removeAll()
        firstObserved.removeAll()
        resetRelayStatus()
        state = .idle
    }

    private func confirmChatSession() {
        guard !openedChatSession else { return }
        let context = dependencies.context()
        guard context.active, context.online, context.userId != nil, !context.torRequiresRelaunch,
              dependencies.routeIsCurrent(), dependencies.sessionState() == .running else { return }
        openedChatSession = true
    }

    func resume() {
        confirmChatSession()
        updateLoop()
    }

    /// Foreground must apply a changed endpoint before activating the core.
    /// Account for that native global reconnect when activation completes.
    func configurationApplied() {
        let context = dependencies.context()
        guard context.active, context.online, dependencies.sessionState() == .running else { return }
        routeRetry = nil
        sessionRetry = nil
        lastGlobal = (epoch, context, dependencies.now())
        firstObserved.removeAll()
        record(.foreground, "configuration_reconnected_all")
    }

    // Only allowlisted stages, elapsed seconds and aggregate counts. Never
    // interpolate errors, server addresses, user IDs or message/contact data.
    private func record(_ reason: Reason, _ stage: String, count: Int? = nil) {
        let elapsed = Int(max(0, dependencies.now() - startedAt))
        let entry = "+\(elapsed)s \(reason.rawValue) \(stage)\(count.map { " count=\($0)" } ?? "")"
        events.append(entry)
        #if DEBUG
        logger.notice("XauXat SMP: \(entry, privacy: .public)")
        #endif
        if events.count > 80 { events.removeFirst(events.count - 80) }
    }

    var diagnosticText: String {
        let context = dependencies.context()
        let unverified = lastSummaryContext != context || (relayStatus == .stable && needsSubscriptionScan)
        return "Connection recovery (current app process)\n"
            + "foreground=\(context.active) online=\(context.online) network=\(network.rawValue) profile_available=\(context.userId != nil) session=\(dependencies.sessionState().rawValue) recovery=\(state.rawValue) route_retry=\(needsRouteRetry)\n"
            + "outbound_pending=\(outboundPending) subscription_pending=\(subscriptionPending) direct_commands=\(directSends.count)\n"
            + "session_retry=\(needsSessionRetry) unchanged_path_updates=\(unchangedPathUpdates) wifi_path_updates=\(wifiPathUpdates) cellular_path_updates=\(cellularPathUpdates)\n"
            + "subscription_scan=\(needsSubscriptionScan) relays=\(unverified ? "unverified" : relayStatus.rawValue)\n"
            + events.joined(separator: "\n")
    }
}
