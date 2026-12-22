import Foundation

typealias Recovery = XauXatConnectionRecoveryManager

enum SubscriptionStatus: Equatable { case active, pending, removed(subError: String), noSub }
final class ChatModel {
    static let shared = ChatModel()
    var chatAgentConnId: String?
    var chatSubStatus: SubscriptionStatus?
}
@MainActor extension XauXatConnectionRecoveryManager {
    static var eventTarget: XauXatConnectionRecoveryManager?
    static var shared: XauXatConnectionRecoveryManager { eventTarget! }
}

@MainActor final class RecoveryFixture {
    var context = Recovery.Context(userId: 1, online: true, active: true)
    let first = Recovery.Relay(userId: 1, server: "smp://private-relay-a.example")
    let second = Recovery.Relay(userId: 1, server: "smp://private-relay-b.example")
    var failed: Set<Recovery.Relay> = []
    var connectingGrace: TimeInterval = 0
    var health: [Recovery.Relay: Recovery.RelayHealth]? = nil
    var commands: [Recovery.Scope] = []
    var forces: [Bool] = []
    var applyCount = 0
    var summaryTimes: [TimeInterval] = []
    var summaryCount: Int { summaryTimes.count }
    var invalidations = 0
    var clock: TimeInterval = 100
    var route = Recovery.Route(port: 19050, replaced: false)
    var sessionState: Recovery.SessionState = .running
    var routeIsCurrent = true
    var resumeCount = 0
    var resume: (() async throws -> Void)?
    var resumeSucceeds = true
    var ensure: (() async throws -> Void)?
    var applyFailure = false
    var configurationReconnected = false
    var relayFailure: Recovery.Relay?
    var onReconnect: ((Recovery.Scope) async throws -> Void)?
    var summary: (() async throws -> [Recovery.Relay: TimeInterval])?
    var totals: Recovery.RelayTotals?
    var sleep: (TimeInterval) async throws -> Void = {
        try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
    }
    lazy var manager = Recovery(dependencies: .init(
        context: { self.context },
        ensureTor: { force in
            self.forces.append(force)
            try await self.ensure?()
            return self.route
        },
        invalidateTor: { self.invalidations += 1 },
        applyTor: {
            self.applyCount += 1
            if self.applyFailure { throw Failure.synthetic }
            return self.configurationReconnected
        },
        failedRelays: {
            self.summaryTimes.append(self.clock)
            if let summary = self.summary { return try await summary() }
            if let health = self.health {
                return health.filter { $0.value.needsRecovery }.mapValues {
                    $0.recoveryGrace(connectingBudget: self.connectingGrace, commandBudget: 0)
                }
            }
            return Dictionary(uniqueKeysWithValues: self.failed.map { ($0, self.connectingGrace) })
        },
        relayTotals: { self.totals },
        reconnect: { scope in
            self.commands.append(scope)
            try await self.onReconnect?(scope)
            if let relay = self.relayFailure, scope == .relays([relay]) { throw Failure.synthetic }
        },
        sessionState: { self.sessionState },
        routeIsCurrent: { self.routeIsCurrent },
        resumeChat: { isCurrent in
            self.resumeCount += 1
            try await self.resume?()
            guard isCurrent() else { throw Recovery.RecoveryError.superseded }
            if self.resumeSucceeds { self.sessionState = .running }
        },
        now: { self.clock },
        retryJitter: { 1 },
        sleep: { try await self.sleep($0) }
    ), networkSettleDelay: 0.02)

    enum Failure: Error { case synthetic }
}

@main @MainActor struct RecoveryTests {
    static var checks = 0
    static func require(_ value: Bool, _ message: String) {
        checks += 1
        guard value else { fatalError(message) }
    }
    static func until(_ condition: () -> Bool, message: String = "Timed out waiting for recovery condition") async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        fatalError(message)
    }
    static func failed(_ task: Task<Void, Error>, _ message: String) async {
        do { try await task.value; fatalError(message) } catch { require(true, message) }
    }

    static func stalledDirectSendRecovery() async throws {
        let f = RecoveryFixture()
        f.totals = .init(connected: 1, activeSubscriptions: 1)
        let token = UUID()
        f.manager.setOutboundPending(true)
        f.manager.directSendStarted(token, timeout: 20)
        f.clock += 19
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.forces.isEmpty, "A fresh direct command gets its native interactive timeout")
        f.clock += 1
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.forces == [true] && f.commands == [.all], "A stuck command with stable subscriptions needs a fresh check and a single reconnect")
        f.clock += 100
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands == [.all] && f.forces == [true], "A command cannot repeatedly reset healthy sessions")
        f.manager.directSendFinished(token, accepted: true)
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.forces == [true] && f.manager.diagnosticText.contains("direct_commands=0"), "Normal outbox waits do not qualify")
        require(!f.manager.diagnosticText.contains(token.uuidString), "No send token belongs in diagnostics")
        f.manager.pause()

        for change in 0..<6 {
            let g = RecoveryFixture()
            let id = UUID()
            g.totals = .init(connected: 1, activeSubscriptions: 1)
            g.manager.setOutboundPending(true)
            g.manager.directSendStarted(id, timeout: 20)
            g.clock += 30
            switch change {
            case 0: g.manager.directSendFinished(id, accepted: true)
            case 1: g.manager.directSendFinished(id, accepted: false)
            case 2: g.context.alternateStore = true
            case 3: g.context.userId = 2
            case 4: g.failed = [g.first]; g.connectingGrace = 45
            default: g.ensure = { g.manager.directSendFinished(id, accepted: true) }
            }
            try await g.manager.reconnect(.automatic, reason: .pendingWork)
            require(g.commands.isEmpty && g.forces.count == (change == 5 ? 1 : 0),
                    "Completion, identity changes and native connection budgets must prevent widening")
            g.manager.pause()
        }

        let cellular = RecoveryFixture()
        cellular.totals = .init(connected: 1, activeSubscriptions: 1)
        let photo = UUID()
        cellular.manager.directSendStarted(photo, timeout: 30)
        cellular.clock += 29
        try await cellular.manager.reconnect(.automatic, reason: .pendingWork)
        require(cellular.forces.isEmpty, "A cellular photo keeps its full command budget")
        cellular.clock += 1
        try await cellular.manager.reconnect(.automatic, reason: .pendingWork)
        require(cellular.forces == [true] && cellular.commands == [.all], "A stalled photo gets one verified reconnect")
        cellular.manager.directSendFinished(photo, accepted: true)
        cellular.manager.setOutboundPending(true)
        cellular.clock += 90
        try await cellular.manager.reconnect(.automatic, reason: .pendingWork)
        require(cellular.forces.count == 1, "An accepted photo waiting for upload must not reset healthy sessions")
        cellular.manager.pause()

        let h = RecoveryFixture()
        var waits: [TimeInterval] = []
        h.totals = .init(connected: 1, activeSubscriptions: 1)
        h.sleep = { seconds in
            waits.append(seconds)
            if waits.count <= 2 { h.clock += seconds }
            else { try await Task.sleep(nanoseconds: 10_000_000_000) }
        }
        let pending = UUID()
        h.manager.directSendStarted(pending, timeout: 20)
        try await until { h.commands == [.all] }
        require(Array(waits.prefix(2)) == [8, 12], "A stable summary at eight seconds cannot postpone the command deadline")
        h.manager.directSendFinished(pending, accepted: true)
        h.manager.pause()
    }

    static func dialingChecksOnlyFailedSessions() async {
        let healthy = RecoveryFixture()
        healthy.sleep = { healthy.clock += $0 }
        await healthy.manager.monitorCallInvitation { true }.value
        require(healthy.summaryTimes == [102, 108, 118, 133], "A queued call gets bounded relay checks without an outbox")
        require(healthy.commands.isEmpty && healthy.forces.isEmpty, "A missing answer must not reset a healthy relay or Tor")

        let failed = RecoveryFixture()
        failed.failed = [failed.first]
        failed.sleep = { failed.clock += $0 }
        await failed.manager.monitorCallInvitation { failed.commands.isEmpty }.value
        require(failed.commands == [.relays([failed.first])] && failed.summaryCount == 1,
                "Only the failed relay is repaired, and checks stop after the call ends")

        for change in 0..<5 {
            let f = RecoveryFixture()
            f.failed = [f.first]
            f.sleep = { _ in
                switch change {
                case 0: f.context.userId = 2
                case 1: f.context.alternateStore = true
                case 2: f.manager.pause()
                case 3: f.sessionState = .unlockRequired
                default: f.context.online = false
                }
            }
            await f.manager.monitorCallInvitation { true }.value
            require(f.summaryCount == 0 && f.commands.isEmpty, "A stale call cannot reconnect another session")
        }
    }

    static func invalidatedStartNeedsFreshVerification() async throws {
        let f = RecoveryFixture()
        f.routeIsCurrent = false
        f.manager.sessionsStarted()
        f.ensure = { f.routeIsCurrent = true }
        try await f.manager.reconnect(.all, reason: .foreground)
        require(f.manager.openedChatSession && f.forces == [false],
                "A recent start cannot leave the opening screen stuck on an invalidated route")
        require(f.commands.isEmpty, "Reverification must preserve the recently started sessions")
        f.manager.pause()
    }

    static func main() async throws {
        try await globalRecoveryChecksWithoutSending()
        try await preReconnectSnapshotCannotAcknowledgeForeground()
        try await healthyGlobalRecoveryStopsAfterChecking()
        if ProcessInfo.processInfo.environment["XAUXAT_INCOMING_ONLY_REGRESSIONS"] == "1" {
            print("Incoming-only recovery checks passed: \(checks)")
            return
        }
        try await stalledDirectSendRecovery()
        await dialingChecksOnlyFailedSessions()
        try await invalidatedStartNeedsFreshVerification()
        try await freshSubscriptionDoesNotWaitForOldOutboxBackoff()
        try await suspendedChatVerifiesTorBeforeResuming()
        try await openingRequiresCurrentRouteAndActiveChat()
        try await suspendedChatCannotWidenStaleProfileTargets()
        try await blockedRequestsExplainWhy()
        try await routeOnlyDoesNotActivateAStoppedOrMissingProfile()
        try await routeOnlyRejectsLateResults()
        try await changedContextCannotResumeAfterTor()
        try await failedRouteCannotResumeChat()
        try await failedResumeCannotReconnect()
        try await sessionFailuresRetryWithoutPendingMessages()
        try await globalReconnectFailuresRetryWithoutPendingMessages()
        try await suspendedSessionAfterReconnectRetriesWithoutPendingMessages()
        try await obsoleteGlobalReconnectFailuresDoNotScheduleRetries()
        try await selectedReconnectFailureDoesNotWidenToGlobalRetry()
        try await subscriptionEventsRecoverWithoutAnOpenChat()
        try await subscriptionRecoveryChecksAtTheNativeDeadline()
        try await selectiveRecoveryChecksAgainAtTheNativeDeadline()
        try await networkRecoveryChecksFromReconnectTime()
        try await cellularUpdatesPreserveResumeAndRelayDeadline()
        try await healthyAndUnrelatedSubscriptionEventsDoNotResetTor()
        try await subscriptionEventsSurviveTemporaryInactivity()
        try await globalAcknowledgementsRetainFailedSubscriptions()
        try await subscriptionEventsRespectProfileStoreAndLifecycle()
        try await subscriptionEventDuringSummaryIsNotLost()
        try await subscriptionEventDuringGlobalReconnectIsNotLost()
        try await sessionRetriesBackOffAndRespectGates()
        try await routeRecoveryCanContinueAsSessionRecovery()
        try await staleResumeFailureCannotScheduleAnotherProfile()
        try await configurationCannotClearAnUnresumedSessionRetry()
        try await unlockDuringVerificationPreventsCoreCommands()
        try await identicalRequestsShareWholeOperation()
        try await cancelledWaiterCannotAbortSharedOperation()
        relayHealthSelection()
        try await automaticRecoveryIsSelective()
        try await partialSessionFailureDoesNotHideBehindAConnectedSession()
        try await emptyAndHealthySnapshotsDoNotDisturbTor()
        try await healthyRelaysStayConnectedWhileOutboundWorkRemainsPending()
        try await broaderRequestWaitsForNarrowerOperation()
        try await globalOperationCoversConcurrentAutomaticRequest()
        try await replacementEndpointWidensRecovery()
        try await changedConfigurationDoesNotReconnectTwice()
        try await newPathCannotReuseOldOperation()
        try await queuedForegroundRequestKeepsItsOriginalSession()
        try await pathChangeStopsRemainingRelayCommands()
        try await offlineAndProfileChangesDiscardLateResults()
        try await pausePreventsLateReconnect()
        try await failuresStayClosedAndDiagnosticsStayPrivate()
        try await failedRelayDoesNotPreventOtherRepairs()
        try await automaticRetriesRespectCooldown()
        try await connectingSessionsGetTheirNativeTimeBudget()
        try await pendingWorkCanFinishDuringBackoff()
        try await offlineDuringBackoffDoesNotReconnect()
        try await pathFlapsSettleOnce()
        try await failedHandoverRetriesWithoutAnOutbox()
        try await routeRetriesBackOffAndStopAfterSuccess()
        try await routeRetriesRespectContextAndSessionGates()
        try await clearingOutboxDoesNotCancelRouteRecovery()
        try await failedManualRefreshRestartsShortRetry()
        try await verifiedConfigurationStopsRouteRetries()
        try await failedRouteInterruptsAnOlderOutboxBackoff()
        routeRetryTimingIsBounded()
        try await diagnosticJournalIsBounded()
        try await relayTotalsEnterDiagnostics()
        try await relayStatusFollowsTheSummaries()
        try await relayStatusClearsSoonAfterRecovery()
        try await manualReconnectsShareARecentGlobalRestart()
        try await freshSessionsAreNotRestartedOnForeground()
        try await freshSessionsStillRecoverWhenTheyMust()
        print("Coordinated recovery regression checks passed: \(checks)")
    }

    static func openingRequiresCurrentRouteAndActiveChat() async throws {
        let f = RecoveryFixture()
        f.sleep = parked
        let manager = f.manager
        require(!manager.openedChatSession, "A new process starts covered")
        f.routeIsCurrent = false
        manager.resume()
        require(!manager.openedChatSession, "A previous route cannot release the opening screen")
        f.routeIsCurrent = true
        for state in [Recovery.SessionState.suspended, .uninitialized, .unlockRequired] {
            f.sessionState = state
            manager.resume()
            require(!manager.openedChatSession, "A verified route must not bypass activation or unlock")
        }
        f.sessionState = .running
        f.context.online = false
        manager.resume()
        require(!manager.openedChatSession, "An offline visit waits for a new route")
        f.context.online = true
        manager.sessionsStarted()
        require(manager.openedChatSession, "Freshly started sessions can enter without another restart")
        manager.networkChanged(online: false)
        require(manager.openedChatSession, "Do not interrupt an already open conversation")
        manager.pause()
        require(!manager.openedChatSession, "Backgrounding must close the entry gate")
        f.sessionState = .suspended
        f.ensure = { throw RecoveryFixture.Failure.synthetic }
        do { try await manager.reconnect(.all, reason: .foreground); fatalError("Expected failed Tor probe") }
        catch RecoveryFixture.Failure.synthetic {}
        require(!manager.openedChatSession, "A refused control socket must keep the opening screen visible")
        f.ensure = nil
        f.resume = {
            require(!manager.openedChatSession, "Do not admit chats before the store becomes active")
        }
        try await manager.reconnect(.all, reason: .foreground)
        require(manager.openedChatSession, "A successful retry opens chats without a user send")
        manager.pause()
    }

    static func suspendedChatVerifiesTorBeforeResuming() async throws {
        for reason in [Recovery.Reason.manual, .networkChange, .pendingWork] {
            let f = RecoveryFixture()
            f.sessionState = .suspended
            f.ensure = {
                require(f.resumeCount == 0 && f.commands.isEmpty, "Tor must be checked before chat activation")
            }
            f.resume = {
                require(f.forces.count == 1 && f.applyCount == 1, "Verified routing must be applied before activation")
                require(f.commands.isEmpty, "No relay commands may precede activation")
            }
            try await f.manager.reconnect(reason == .pendingWork ? .automatic : .all, reason: reason)
            require(f.sessionState == .running && f.resumeCount == 1 && f.commands == [.all], "Foreground recovery must resume a suspended chat")
            require(f.summaryCount == 0, "A suspended core cannot be queried for relay health first")
            require(f.manager.diagnosticText.contains("chat_resumed"), "Export must explain successful chat resumption")
        }
    }

    static func blockedRequestsExplainWhy() async throws {
        for blocker in [Recovery.Blocker.appInactive, .networkOffline, .noActiveProfile, .chatStopped, .unlockRequired, .chatUninitialized, .torStopped] {
            let f = RecoveryFixture()
            switch blocker {
            case .appInactive: f.context.active = false
            case .networkOffline: f.context.online = false
            case .noActiveProfile: f.context.userId = nil
            case .chatStopped: f.sessionState = .stopped
            case .unlockRequired: f.sessionState = .unlockRequired
            case .chatUninitialized: f.sessionState = .uninitialized
            case .torStopped:
                f.context.torRequiresRelaunch = true
                f.manager.routeUnavailable()
                f.manager.setOutboundPending(true)
                require(!f.manager.diagnosticText.contains("routeRetry scheduled"), "A stopped runtime cannot recover by retrying in-process")
            default: fatalError("Unexpected fixture blocker")
            }
            do { try await f.manager.reconnect(); fatalError("Unavailable context must fail") }
            catch let error as Recovery.RecoveryError {
                guard case let .blocked(actual) = error else { fatalError("Expected specific blocker") }
                require(actual == blocker, "UI error must identify the actual preflight blocker")
            }
            require(f.manager.diagnosticText.contains("blocked_" + blocker.rawValue), "Preflight failures must not disappear from diagnostics")
            require(f.forces.isEmpty && f.applyCount == 0 && f.resumeCount == 0 && f.commands.isEmpty, "Unavailable context must do no core work")
        }
    }

    static func suspendedChatCannotWidenStaleProfileTargets() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        let stale = Recovery.Relay(userId: 2, server: "smp://old-profile.example")
        await failed(Task { try await f.manager.reconnect(.relays([stale])) }, "Stale profile targets cannot become a global repair when suspended")
        require(f.forces.isEmpty && f.applyCount == 0 && f.resumeCount == 0 && f.commands.isEmpty, "Validate requested profile before widening recovery")
    }

    static func routeOnlyDoesNotActivateAStoppedOrMissingProfile() async throws {
        for state in [Recovery.SessionState.stopped, .uninitialized, .unlockRequired] {
            let f = RecoveryFixture()
            f.context.userId = nil
            f.sessionState = state
            try await f.manager.verifyRouteOnly()
            require(f.forces == [true] && f.applyCount == 0 && f.resumeCount == 0 && f.commands.isEmpty, "Route diagnostics must never activate/open a protected or stopped chat")
        }
        for online in [true, false] {
            let f = RecoveryFixture()
            f.context.active = !online
            f.context.online = online
            await failed(Task { try await f.manager.verifyRouteOnly() }, "Route-only checks require foreground and network")
            require(f.forces.isEmpty, "Background/offline diagnostic checks must not start Tor work")
        }
    }

    static func routeOnlyRejectsLateResults() async throws {
        let f = RecoveryFixture()
        var held: CheckedContinuation<Void, Never>?
        f.ensure = { await withCheckedContinuation { held = $0 } }
        let operation = Task { try await f.manager.verifyRouteOnly() }
        try await until { held != nil }
        f.context.online = false
        f.manager.networkChanged(online: false)
        held!.resume()
        await failed(operation, "A stale route-only check cannot report success")
        require(!f.manager.diagnosticText.contains("route_verified"), "No green route result may survive a network change")
    }

    static func changedContextCannotResumeAfterTor() async throws {
        for change in 0..<4 {
            let f = RecoveryFixture()
            f.sessionState = .suspended
            var held: CheckedContinuation<Void, Never>?
            f.resume = { await withCheckedContinuation { held = $0 } }
            let operation = Task { try await f.manager.reconnect() }
            try await until { held != nil }
            switch change {
            case 0: f.context.active = false; f.manager.pause()
            case 1: f.context.userId = 2
            case 2: f.context.alternateStore = true
            default: f.context.online = false; f.manager.networkChanged(online: false)
            }
            held!.resume()
            await failed(operation, "An NSE activation waiter must reject stale foreground/profile/path state")
            require(f.sessionState == .suspended && f.commands.isEmpty, "Invalidated activation cannot resume or reconnect the core")
            require(!f.manager.diagnosticText.contains("alternateStore"), "Diagnostics must not disclose local store selection")
        }
    }

    static func failedRouteCannotResumeChat() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        f.ensure = { throw RecoveryFixture.Failure.synthetic }
        await failed(Task { try await f.manager.reconnect() }, "Tor failure must propagate")
        require(f.resumeCount == 0 && f.applyCount == 0 && f.commands.isEmpty, "Chat must stay suspended until Tor is verified")
        f.manager.pause()
    }

    static func failedResumeCannotReconnect() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        f.resume = { throw RecoveryFixture.Failure.synthetic }
        await failed(Task { try await f.manager.reconnect() }, "Activation failure must propagate")
        require(f.commands.isEmpty && f.manager.diagnosticText.contains("resume_failed"), "Failed activation must not send relay commands")
        f.manager.pause()
    }

    static func sessionFailuresRetryWithoutPendingMessages() async throws {
        for failure in 0..<3 {
            let f = RecoveryFixture()
            f.sessionState = .suspended
            var delays: [TimeInterval] = []
            f.sleep = { delay in
                // Measure session repair separately from receive confirmation
                // scheduled after the successful native command.
                if f.commands.isEmpty { delays.append(delay) }
                f.clock += delay
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            switch failure {
            case 0:
                f.applyFailure = true
                f.ensure = { if f.forces.count > 1 { f.applyFailure = false } }
            case 1:
                f.resume = { if f.resumeCount == 1 { throw RecoveryFixture.Failure.synthetic } }
            default:
                f.resumeSucceeds = false
                f.resume = { if f.resumeCount > 1 { f.resumeSucceeds = true } }
            }
            await failed(Task { try await f.manager.reconnect(.all, reason: .foreground) }, "Configuration/activation failure must propagate")
            require(f.commands.isEmpty, "An unresumed session cannot submit relay commands")
            try await until { f.commands == [.all] }
            require(delays == [2], "An empty outbox must not prevent a prompt session retry")
            require(f.forces == [false, false], "A local session failure must not force a new Tor route check")
            require(f.sessionState == .running && f.manager.diagnosticText.contains("session_retry=false"), "Successful session repair must clear its retry demand")
            f.manager.pause()
        }
    }

    static func globalReconnectFailuresRetryWithoutPendingMessages() async throws {
        for reason in [Recovery.Reason.manual, .foreground, .networkChange, .routeRetry] {
            let f = RecoveryFixture()
            var delays: [TimeInterval] = []
            f.sleep = { delay in
                if f.commands.count < 3 { delays.append(delay) }
                f.clock += delay
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            f.onReconnect = { _ in
                if f.commands.count < 3 { throw RecoveryFixture.Failure.synthetic }
            }
            await failed(Task { try await f.manager.reconnect(.all, reason: reason) }, "A failed native reconnect must reach its caller")
            try await until { f.commands.count == 3 }
            try await Task.sleep(nanoseconds: 15_000_000)
            require(f.commands == [.all, .all, .all], "An incoming-only session must retry failed global reconnects without relaunch")
            require(delays == [2, 5], "Native reconnect failures must keep bounded session backoff")
            let firstForce = reason == .manual || reason == .networkChange || reason == .routeRetry
            require(f.forces == [firstForce, false, false], "A native reconnect failure must reuse the recently verified Tor route")
            require(f.manager.diagnosticText.contains("session_retry=false") && f.manager.diagnosticText.contains("command_accepted"), "Successful native recovery must clear its demand and stop retrying")
            f.manager.pause()
        }
    }

    static func suspendedSessionAfterReconnectRetriesWithoutPendingMessages() async throws {
        let f = RecoveryFixture()
        var delays: [TimeInterval] = []
        f.sleep = { delay in
            if f.commands.count < 2 { delays.append(delay) }
            f.clock += delay
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        // A delayed native suspend can close the store after activation and
        // while the global reconnect command is still being acknowledged.
        f.onReconnect = { _ in if f.commands.count == 1 { f.sessionState = .suspended } }
        await failed(Task { try await f.manager.reconnect(.all, reason: .foreground) }, "A reconnect cannot report success for a suspended store")
        try await until { f.commands.count == 2 }
        require(f.resumeCount == 1 && f.sessionState == .running, "Retry must reopen the existing session before reconnecting")
        require(delays == [2] && f.manager.diagnosticText.contains("session_retry=false"), "A failed final session postcondition must retain incoming-only retry demand")
        f.manager.pause()
    }

    static func obsoleteGlobalReconnectFailuresDoNotScheduleRetries() async throws {
        for change in 0..<8 {
            let f = RecoveryFixture()
            f.onReconnect = { _ in
                switch change {
                case 0: throw CancellationError()
                case 1: f.context.userId = 2
                case 2: f.context.alternateStore = true
                case 3: f.context.active = false; f.manager.pause()
                case 4: f.sessionState = .unlockRequired
                case 5: f.context.online = false
                case 6: f.sessionState = .stopped
                default: f.sessionState = .uninitialized
                }
                throw RecoveryFixture.Failure.synthetic
            }
            await failed(Task { try await f.manager.reconnect() }, "An obsolete/blocked reconnect must fail")
            require(!f.manager.diagnosticText.contains("sessionRetry scheduled"), "Cancellation, another profile/store, background and lock must not schedule session work")
            f.manager.pause()
        }
    }

    static func selectedReconnectFailureDoesNotWidenToGlobalRetry() async throws {
        let f = RecoveryFixture()
        f.relayFailure = f.first
        await failed(Task { try await f.manager.reconnect(.relays([f.first])) }, "A selected-relay failure must reach its caller")
        require(f.commands == [.relays([f.first])] && !f.manager.diagnosticText.contains("sessionRetry scheduled"), "A failed selective reconnect must not create an implicit global repair")
        f.manager.pause()
    }

    static func sessionRetriesBackOffAndRespectGates() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        var delays: [TimeInterval] = []
        f.sleep = { delay in
            if f.commands.isEmpty { delays.append(delay) }
            f.clock += delay
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        f.resume = { if f.resumeCount < 4 { throw RecoveryFixture.Failure.synthetic } }
        f.manager.sessionUnavailable()
        try await until { f.commands == [.all] }
        try await Task.sleep(nanoseconds: 15_000_000)
        require(delays == [2, 5, 10, 20], "Persistent activation failure must retain bounded backoff rather than restart at two seconds")
        f.manager.pause()
        for change in 0..<7 {
            let g = RecoveryFixture()
            var sleeping: CheckedContinuation<Void, Error>?
            g.sleep = { _ in try await withCheckedThrowingContinuation { sleeping = $0 } }
            g.manager.sessionUnavailable()
            try await until { sleeping != nil }
            switch change {
            case 0: g.context.active = false; g.manager.pause()
            case 1: g.context.online = false; g.manager.networkChanged(online: false)
            case 2: g.context.userId = 2
            case 3: g.context.alternateStore = true
            case 4: g.sessionState = .stopped
            case 5: g.sessionState = .unlockRequired
            default: g.sessionState = .uninitialized
            }
            sleeping!.resume()
            try await Task.sleep(nanoseconds: 15_000_000)
            require(g.forces.isEmpty && g.commands.isEmpty, "Session retries cannot cross lifecycle/profile/network/store gates")
            g.manager.pause()
        }
    }

    static func freshSubscriptionDoesNotWaitForOldOutboxBackoff() async throws {
        for selectedChat in [false, true] {
            let f = RecoveryFixture()
            var waitingOnOldBackoff = false
            var signaledAt: TimeInterval?
            var firstNewCheck: TimeInterval?
            var repairedAt: TimeInterval?
            f.connectingGrace = 20
            f.summary = {
                if signaledAt != nil && firstNewCheck == nil { firstNewCheck = f.clock }
                return Dictionary(uniqueKeysWithValues: f.failed.map { ($0, f.connectingGrace) })
            }
            f.onReconnect = { _ in
                repairedAt = f.clock
                f.failed = []
            }
            f.sleep = { delay in
                if delay == 90 && !waitingOnOldBackoff {
                    waitingOnOldBackoff = true
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                }
                f.clock += delay
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            f.manager.setOutboundPending(true)
            try await until { waitingOnOldBackoff }
            f.failed = [f.first]
            signaledAt = f.clock
            if selectedChat {
                f.manager.setSubscriptionPending(true)
            } else {
                f.manager.subscriptionsNeedRecovery()
            }
            try await until({ repairedAt != nil }, message: "A new subscription stall was held behind an older 90-second outbox check")
            require(firstNewCheck == signaledAt! + 8, "The new demand must get the first normal summary interval")
            require(repairedAt == firstNewCheck! + 20 && f.commands == [.relays([f.first])],
                    "Only the eligible relay is repaired after its full native connection budget")
            f.manager.pause()
        }
    }

    static func subscriptionEventsRecoverWithoutAnOpenChat() async throws {
        for status in [SubscriptionStatus.pending, .removed(subError: "PRIVATE_ERROR"), .noSub] {
            let f = RecoveryFixture()
            Recovery.eventTarget = f.manager
            ChatModel.shared.chatAgentConnId = nil
            f.failed = [f.first]
            f.onReconnect = { _ in f.failed = [] }
            f.sleep = { delay in f.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
            await receiveSubscriptionStatus(status, connections: ["private-connection"])
            // Closing a selected chat must not clear the event's independent demand.
            f.manager.setSubscriptionPending(false)
            try await until { f.commands.count == 1 && f.summaryCount >= 2 }
            try await until { f.manager.state == .idle }
            require(f.commands == [.relays([f.first])], "A subscription failure on Home must recover only failed current-profile relays")
            require(f.forces == [false], "Subscription events must not force resets of a healthy Tor runtime")
            require(!f.manager.diagnosticText.contains("PRIVATE_ERROR") && !f.manager.diagnosticText.contains("private-connection"), "Incoming event journals must omit native errors and connection IDs")
            f.manager.pause()
        }
    }

    static func healthyAndUnrelatedSubscriptionEventsDoNotResetTor() async throws {
        let f = RecoveryFixture()
        Recovery.eventTarget = f.manager
        ChatModel.shared.chatAgentConnId = "selected"
        ChatModel.shared.chatSubStatus = nil
        f.sleep = { _ in try await Task.sleep(nanoseconds: 2_000_000) }
        await receiveSubscriptionStatus(.active, connections: ["selected"])
        await receiveSubscriptionStatus(.pending, connections: [])
        try await Task.sleep(nanoseconds: 15_000_000)
        require(f.summaryCount == 0 && f.forces.isEmpty && f.commands.isEmpty, "Healthy/empty events must not start a recovery scan")
        require(ChatModel.shared.chatSubStatus == .active, "The selected-chat subscription UI must still receive its actual event")
        await receiveSubscriptionStatus(.removed(subError: "redacted"), connections: ["another-profile-connection"])
        try await until { f.summaryCount == 1 && f.manager.state == .idle }
        require(f.forces.isEmpty && f.commands.isEmpty, "An event outside the active profile must stop at a healthy current-profile summary")
        f.manager.pause()
    }

    static func subscriptionRecoveryChecksAtTheNativeDeadline() async throws {
        let f = RecoveryFixture()
        f.connectingGrace = 70
        f.failed = [f.first]
        var firstSample: TimeInterval?
        var repairedAt: TimeInterval?
        f.summary = {
            if firstSample == nil { firstSample = f.clock }
            return f.failed.isEmpty ? [:] : [f.first: f.connectingGrace]
        }
        f.onReconnect = { _ in
            repairedAt = f.clock
            f.failed = []
        }
        f.sleep = { delay in
            f.clock += delay
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        f.manager.configurationApplied()
        f.manager.subscriptionsNeedRecovery()
        try await until { f.manager.state == .idle && repairedAt != nil }
        require(firstSample == 115, "Check subscriptions when the global reconnect cooldown expires")
        require(repairedAt == 170, "Count the native connection deadline from the foreground configuration reconnect")
        require(f.commands == [.relays([f.first])] && f.forces == [false], "Repair only the stalled relay without forcing Tor to restart")
    }

    static func selectiveRecoveryChecksAgainAtTheNativeDeadline() async throws {
        let f = RecoveryFixture()
        f.connectingGrace = 20
        f.failed = [f.first]
        var repairs: [TimeInterval] = []
        f.onReconnect = { _ in
            repairs.append(f.clock)
            if repairs.count == 2 { f.failed = [] }
        }
        f.sleep = { delay in
            f.clock += delay
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        f.manager.subscriptionsNeedRecovery()
        try await until { repairs.count == 2 && f.manager.state == .idle }
        require(repairs[1] - repairs[0] == 20, "A selected reconnect schedules a check at its own deadline")
    }

    static func globalRecoveryChecksWithoutSending() async throws {
        for reason in [Recovery.Reason.foreground, .manual, .routeRetry, .sessionRetry] {
            let f = RecoveryFixture()
            f.connectingGrace = 70
            var globalAt: TimeInterval?
            var selectiveAt: TimeInterval?
            f.onReconnect = { scope in
                if scope == .all {
                    globalAt = f.clock
                    // The native command was accepted, but receive queues have
                    // not recovered. No outbound item or new event wakes them.
                    f.failed = [f.first]
                } else {
                    selectiveAt = f.clock
                    f.failed = []
                }
            }
            f.sleep = { delay in
                f.clock += delay
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            try await f.manager.reconnect(.all, reason: reason)
            try await until({ selectiveAt != nil && f.manager.state == .idle },
                            message: "Incoming-only global recovery stalled without an outbound message")
            require(f.commands == [.all, .relays([f.first])], "Every global recovery must verify incoming queues and repair only the failed relay")
            require(abs(selectiveAt! - globalAt! - 70) < 0.01, "Incoming-only recovery respects the native connection budget from the global reconnect")
            require(f.summaryCount >= 2 && f.manager.diagnosticText.contains("subscription_scan=false"), "Only a healthy native summary completes incoming recovery")
            f.manager.pause()
        }
    }

    static func preReconnectSnapshotCannotAcknowledgeForeground() async throws {
        let f = RecoveryFixture()
        f.sleep = { delay in f.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
        // Foreground can request a scan before its asynchronous reconnect.
        // Let that old snapshot finish while the previous session looks healthy.
        f.manager.subscriptionsNeedRecovery()
        try await until { f.summaryCount == 1 && f.manager.state == .idle }
        f.onReconnect = { scope in f.failed = scope == .all ? [f.first] : [] }
        try await f.manager.reconnect(.all, reason: .foreground)
        try await until({ f.commands.count == 2 && f.manager.state == .idle },
                        message: "A pre-reconnect healthy snapshot discarded incoming-only recovery")
        require(f.commands == [.all, .relays([f.first])] && f.summaryCount == 3,
                "A snapshot predating foreground reconnect cannot acknowledge its receive subscriptions")
        f.manager.pause()
    }

    static func healthyGlobalRecoveryStopsAfterChecking() async throws {
        let f = RecoveryFixture()
        f.sleep = { delay in f.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
        try await f.manager.reconnect(.all, reason: .foreground)
        try await until { f.summaryCount == 1 && f.manager.state == .idle }
        require(f.commands == [.all] && f.forces == [false], "Healthy receive subscriptions stop recovery without another Tor check or reconnect")
        f.manager.pause()
    }

    static func networkRecoveryChecksFromReconnectTime() async throws {
        let f = RecoveryFixture()
        f.connectingGrace = 70
        f.failed = [f.first]
        var globalAt: TimeInterval?
        var selectiveAt: TimeInterval?
        f.onReconnect = { scope in
            if scope == .all {
                globalAt = f.clock
            } else {
                selectiveAt = f.clock
                f.failed = []
            }
        }
        f.sleep = { delay in
            f.clock += delay
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        f.manager.networkChanged(online: true, network: .cellular)
        try await until { selectiveAt != nil && f.manager.state == .idle }
        require(abs(selectiveAt! - globalAt! - 70) < 0.01, "Count the relay budget from the network reconnect, even without a native subscription event")
        require(f.commands == [.all, .relays([f.first])], "Recheck after reconnect and repair only the stalled relay")
    }

    static func cellularUpdatesPreserveResumeAndRelayDeadline() async throws {
        let f = RecoveryFixture()
        f.manager.networkChanged(online: true, network: .cellular)
        try await until { f.commands == [.all] && f.manager.state != .reconnectingRelays }
        f.manager.pause()
        f.sessionState = .suspended
        f.failed = [f.first]
        f.connectingGrace = 30
        f.manager.networkChanged(online: true, network: .cellular, matchingRoute: true)
        try await until { f.commands.count == 2 && f.manager.diagnosticText.contains("subscription_scan=true") }
        require(f.resumeCount == 1 && f.sessionState == .running && f.commands == [.all, .all],
                "Matching cellular hints must not skip the initial resume of a suspended chat")
        let resumed = f.clock
        for elapsed in [16, 29, 30] {
            f.clock = resumed + TimeInterval(elapsed)
            f.manager.networkChanged(online: true, network: .cellular, matchingRoute: true)
            try await f.manager.reconnect(.automatic, reason: .pendingWork)
            if elapsed < 30 {
                require(f.commands.count == 2, "Keep the connecting relay's original time budget")
            }
        }
        require(f.commands == [.all, .all, .relays([f.first])],
                "Repeated cellular updates must not delay selective repair of a stalled relay")
        f.manager.pause()
    }

    static func subscriptionEventsSurviveTemporaryInactivity() async throws {
        for suspended in [false, true] {
            let f = RecoveryFixture()
            Recovery.eventTarget = f.manager
            f.context.active = false
            f.sessionState = suspended ? .suspended : .running
            if suspended { f.manager.pause() }
            f.failed = [f.first]
            f.onReconnect = { _ in f.failed = [] }
            f.sleep = { delay in f.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
            await receiveSubscriptionStatus(.noSub, connections: ["private-connection"])
            try await Task.sleep(nanoseconds: 15_000_000)
            require(f.forces.isEmpty && f.commands.isEmpty, "An inactive scene must not run native recovery")
            f.context.active = true
            f.manager.resume()
            try await until { f.commands.count == 1 && f.manager.state == .idle }
            let expected: Recovery.Scope = suspended ? .all : .relays([f.first])
            require(f.commands == [expected] && f.resumeCount == (suspended ? 1 : 0) && f.sessionState == .running,
                    "Foreground must recover both an inactive live session and the same process after suspension")
            f.manager.pause()
        }
    }

    static func subscriptionEventsRespectProfileStoreAndLifecycle() async throws {
        for change in 0..<7 {
            let f = RecoveryFixture()
            Recovery.eventTarget = f.manager
            f.failed = [f.first]
            var held: CheckedContinuation<Void, Error>?
            f.sleep = { _ in try await withCheckedThrowingContinuation { held = $0 } }
            await receiveSubscriptionStatus(.pending, connections: ["private-connection"])
            try await until { held != nil }
            switch change {
            case 0: f.context.userId = 2
            case 1: f.context.alternateStore = true
            case 2: f.context.active = false; f.manager.pause()
            case 3: f.context.online = false; f.manager.networkChanged(online: false)
            case 4: f.sessionState = .unlockRequired
            case 5: f.sessionState = .stopped
            default: f.sessionState = .uninitialized
            }
            held!.resume()
            try await Task.sleep(nanoseconds: 15_000_000)
            require(f.forces.isEmpty && f.summaryCount == 0 && f.commands.isEmpty, "Delayed event recovery must respect identity, store, lifecycle and authentication gates")
            f.manager.pause()
        }
    }

    static func globalAcknowledgementsRetainFailedSubscriptions() async throws {
        for kind in 0..<3 {
            let f = RecoveryFixture()
            Recovery.eventTarget = f.manager
            f.context.active = false
            f.sessionState = kind == 1 ? .running : .suspended
            f.route = .init(port: 19050, replaced: kind == 1)
            f.configurationReconnected = kind == 2
            f.failed = [f.first]
            f.resume = { f.configurationReconnected = false }
            f.onReconnect = { scope in
                // Accepting global work does not prove any relay has connected.
                if scope == .all { f.route = .init(port: 19050, replaced: false) }
                // A later selective attempt succeeds; only its healthy native
                // summary may satisfy the outstanding subscription demand.
                if scope == .relays([f.first]) { f.failed = [] }
            }
            f.sleep = { delay in f.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
            await receiveSubscriptionStatus(.pending, connections: ["private-connection"])
            f.context.active = true
            f.manager.resume()
            try await until { f.commands.contains(.relays([f.first])) && f.manager.state == .idle }
            let expected: [Recovery.Scope] = kind == 2 ? [.relays([f.first])] : [.all, .relays([f.first])]
            require(f.commands == expected, "Resume, listener replacement and config acknowledgements must not discard still-failed subscriptions")
            require(f.summaryCount >= 2 && f.failed.isEmpty, "The same demand must survive global acceptance until an actual healthy summary")
            require(f.manager.diagnosticText.contains("subscription_scan=false"), "Healthy convergence must stop the event-driven retry loop")
            f.manager.pause()
        }
    }

    static func subscriptionEventDuringSummaryIsNotLost() async throws {
        let f = RecoveryFixture()
        Recovery.eventTarget = f.manager
        var held: CheckedContinuation<Void, Never>?
        f.sleep = { delay in f.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
        f.summary = {
            if f.summaryCount == 1 { await withCheckedContinuation { held = $0 }; return [:] }
            return f.summaryCount == 2 ? [f.first: 0] : [:]
        }
        await receiveSubscriptionStatus(.pending, connections: ["first-private-connection"])
        try await until { held != nil }
        await receiveSubscriptionStatus(.removed(subError: "private-error"), connections: ["second-private-connection"])
        held!.resume()
        try await until { f.commands == [.relays([f.first])] && f.manager.state == .idle }
        require(f.summaryCount == 3, "A snapshot started before a new subscription event cannot clear that event's recovery demand")
        f.manager.pause()
    }

    static func subscriptionEventDuringGlobalReconnectIsNotLost() async throws {
        let f = RecoveryFixture()
        Recovery.eventTarget = f.manager
        f.sleep = { delay in f.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
        f.onReconnect = { _ in
            if f.commands.count == 1 {
                f.failed = [f.first]
                await receiveSubscriptionStatus(.pending, connections: ["private-connection"])
            } else { f.failed = [] }
        }
        try await f.manager.reconnect(.all, reason: .foreground)
        try await until { f.commands.count == 2 && f.manager.state == .idle }
        require(f.commands == [.all, .relays([f.first])], "An accepted global command cannot acknowledge a later subscription failure")
        f.manager.pause()
    }

    static func staleResumeFailureCannotScheduleAnotherProfile() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        f.resume = { f.context.userId = 2; throw RecoveryFixture.Failure.synthetic }
        await failed(Task { try await f.manager.reconnect() }, "A stale activation failure must propagate")
        require(!f.manager.diagnosticText.contains("sessionRetry scheduled"), "The previous profile cannot schedule a retry for its replacement")
        f.manager.pause()
    }

    static func routeRecoveryCanContinueAsSessionRecovery() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        var delays: [TimeInterval] = []
        f.sleep = { delay in
            if f.commands.isEmpty { delays.append(delay) }
            f.clock += delay
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        f.ensure = { if f.forces.count == 1 { throw RecoveryFixture.Failure.synthetic } }
        f.resume = { if f.resumeCount == 1 { throw RecoveryFixture.Failure.synthetic } }
        await failed(Task { try await f.manager.reconnect() }, "An unavailable route must propagate before activation")
        try await until { f.commands == [.all] }
        require(f.forces == [true, true, false], "Once routing succeeds, local activation failure must continue without forcing another Tor probe")
        require(delays == [2, 5], "Changing the failing stage must not reset bounded retry backoff")
        require(f.manager.diagnosticText.contains("route_retry=false") && f.manager.diagnosticText.contains("session_retry=false"), "Full recovery must satisfy both route and session retry demands")
        f.manager.pause()
    }

    static func configurationCannotClearAnUnresumedSessionRetry() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        var sleeping: CheckedContinuation<Void, Error>?
        f.sleep = { _ in try await withCheckedThrowingContinuation { sleeping = $0 } }
        f.manager.sessionUnavailable()
        try await until { sleeping != nil }
        f.manager.configurationApplied()
        require(f.manager.diagnosticText.contains("session_retry=true"), "Applying config alone cannot declare the store/session resumed")
        f.manager.pause()
        sleeping!.resume()
    }

    static func unlockDuringVerificationPreventsCoreCommands() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        f.ensure = { f.sessionState = .unlockRequired }
        await failed(Task { try await f.manager.reconnect() }, "A protected store becoming locked must stop recovery")
        require(f.applyCount == 0 && f.resumeCount == 0 && f.commands.isEmpty, "A late Tor result cannot bypass store authentication")
    }

    static func identicalRequestsShareWholeOperation() async throws {
        let f = RecoveryFixture()
        var held: CheckedContinuation<Void, Never>?
        f.ensure = { await withCheckedContinuation { held = $0 } }
        let first = Task { try await f.manager.reconnect(.all) }
        try await until { held != nil }
        let second = Task { try await f.manager.reconnect(.all) }
        try await Task.sleep(nanoseconds: 10_000_000)
        held!.resume()
        try await first.value
        try await second.value
        require(f.forces == [true] && f.applyCount == 1 && f.commands == [.all], "Concurrent requests must share Tor, config and core reconnect")
    }

    static func cancelledWaiterCannotAbortSharedOperation() async throws {
        let f = RecoveryFixture()
        var held: CheckedContinuation<Void, Never>?
        f.ensure = { await withCheckedContinuation { held = $0 } }
        let owner = Task { try await f.manager.reconnect(.all) }
        try await until { held != nil }
        let waiter = Task { try await f.manager.reconnect(.all) }
        try await Task.sleep(nanoseconds: 10_000_000)
        owner.cancel()
        held!.resume()
        await failed(owner, "Cancelled caller must receive cancellation")
        try await waiter.value
        require(f.commands == [.all], "A cancelled waiter must not cancel shared work needed by another caller")
    }

    static func relayHealthSelection() {
        let waitingForTransport = Recovery.RelayHealth(connected: 0, connecting: 1, errors: 0, pendingSubscriptions: 1)
        require(waitingForTransport.recoveryGrace(connectingBudget: 30, commandBudget: 37.5) == 30,
                "An unconnected relay gets time to connect without also waiting for an SMP reply")
        let waitingForReply = Recovery.RelayHealth(connected: 1, connecting: 1, errors: 0, pendingSubscriptions: 1)
        require(waitingForReply.recoveryGrace(connectingBudget: 30, commandBudget: 37.5) == 67.5,
                "A shared relay still gets time for in-flight SMP commands")
        let idle = Recovery.RelayHealth(connected: 0, connecting: 0, errors: 0, pendingSubscriptions: 1)
        require(idle.recoveryGrace(connectingBudget: 30, commandBudget: 37.5) == 0,
                "An idle relay with pending subscriptions can recover immediately")
        require(Recovery.RelayHealth(connected: 1, connecting: 0, errors: 1, pendingSubscriptions: 0).needsRecovery,
                "A connected session must not hide another currently failed session on the same server")
        require(!Recovery.RelayHealth(connected: 1, connecting: 0, errors: 0, pendingSubscriptions: 0).needsRecovery,
                "A server with only healthy sessions needs no recovery")
        require(Recovery.RelayHealth(connected: 1, connecting: 1, errors: 0, pendingSubscriptions: 0).needsRecovery,
                "A connected session must not hide a still-connecting session")
        require(Recovery.RelayHealth(connected: 1, connecting: 0, errors: 0, pendingSubscriptions: 1).needsRecovery,
                "A pending subscription on a shared relay still needs recovery")
        require(Recovery.RelayHealth(connected: 0, connecting: 1, errors: 0, pendingSubscriptions: 0).needsRecovery,
                "An attempted but stalled connection is eligible after backoff")
        require(Recovery.RelayHealth(connected: 0, connecting: 0, errors: 1, pendingSubscriptions: 0).needsRecovery,
                "An errored disconnected session needs recovery")
        require(!Recovery.RelayHealth(connected: 0, connecting: 0, errors: 0, pendingSubscriptions: 0).needsRecovery,
                "An unused relay is not evidence of a failed connection")
    }

    static func automaticRecoveryIsSelective() async throws {
        let f = RecoveryFixture()
        f.failed = [f.first, f.second, .init(userId: 2, server: "another-profile")]
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(Set(f.commands) == Set([.relays([f.first]), .relays([f.second])]), "Only failed relays in the selected profile may reconnect")
        require(f.forces == [false] && f.applyCount == 1, "Automatic recovery may reuse recent verification and must apply its route once")
    }

    static func partialSessionFailureDoesNotHideBehindAConnectedSession() async throws {
        let f = RecoveryFixture()
        f.connectingGrace = 100
        f.health = [
            f.first: .init(connected: 1, connecting: 0, errors: 1, pendingSubscriptions: 0),
            f.second: .init(connected: 2, connecting: 0, errors: 0, pendingSubscriptions: 0)
        ]
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands == [.relays([f.first])], "Repair a partial failure without reconnecting an unrelated healthy server")
        require(f.forces == [false], "A partial session failure must not force a fresh Tor bootstrap")
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands.count == 1 && f.manager.diagnosticText.contains("relay_cooldown count=1"), "Partial failures respect cooldown and explain the delay")

        let g = RecoveryFixture()
        g.connectingGrace = 100
        g.health = [g.first: .init(connected: 1, connecting: 1, errors: 1, pendingSubscriptions: 0)]
        try await g.manager.reconnect(.automatic, reason: .pendingWork)
        g.clock += 99
        try await g.manager.reconnect(.automatic, reason: .pendingWork)
        require(g.commands.isEmpty && g.forces.isEmpty, "Even a mixed failed/connected server must give an in-flight session its full native budget")
        require(g.manager.diagnosticText.contains("relay_candidates count=1") && g.manager.diagnosticText.contains("relay_connect_budget count=1"), "Export distinguishes no candidates from waiting for the connection budget")
        g.clock += 1
        try await g.manager.reconnect(.automatic, reason: .pendingWork)
        require(g.commands == [.relays([g.first])], "A mixed server that stays stuck must eventually be repaired")
        require(!g.manager.diagnosticText.contains("private-relay"), "Candidate diagnostics never disclose relay addresses")
    }

    static func emptyAndHealthySnapshotsDoNotDisturbTor() async throws {
        let f = RecoveryFixture()
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands.isEmpty && f.forces.isEmpty && f.applyCount == 0, "No failed sessions must leave healthy Tor/relays untouched")
    }

    static func healthyRelaysStayConnectedWhileOutboundWorkRemainsPending() async throws {
        let f = RecoveryFixture()
        f.clock = 0
        let healthy = Recovery.RelayHealth(connected: 1, connecting: 0, errors: 0, pendingSubscriptions: 0)
        f.health = [f.first: healthy, f.second: healthy]
        let end: TimeInterval = 225
        var windowFinished = false
        f.sleep = { delay in
            guard f.clock + delay <= end else {
                f.clock = end
                windowFinished = true
                throw CancellationError()
            }
            f.clock += delay
        }
        f.manager.setOutboundPending(true)
        try await until { windowFinished }
        f.manager.setOutboundPending(false)
        require(f.summaryTimes == [8, 28, 73, 163], "A pending outbox must continue checking relay health with bounded backoff")
        require(f.commands.isEmpty && f.invalidations == 0, "Healthy relays and Tor must remain undisturbed for 225 seconds")

        f.health?[f.second] = .init(connected: 0, connecting: 0, errors: 1, pendingSubscriptions: 0)
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands == [.relays([f.second])], "A subsequent failed session must reconnect only its relay")
    }

    static func broaderRequestWaitsForNarrowerOperation() async throws {
        let f = RecoveryFixture()
        var held: CheckedContinuation<Void, Never>?
        f.ensure = { if f.forces.count == 1 { await withCheckedContinuation { held = $0 } } }
        let first = Task { try await f.manager.reconnect(.relays([f.first])) }
        try await until { held != nil }
        let broader = Task { try await f.manager.reconnect(.all) }
        try await Task.sleep(nanoseconds: 10_000_000)
        require(f.forces.count == 1, "Broader recovery must not run concurrently")
        held!.resume()
        try await first.value
        try await broader.value
        require(f.commands == [.relays([f.first]), .all], "A narrow operation cannot falsely satisfy a global request")
    }

    static func globalOperationCoversConcurrentAutomaticRequest() async throws {
        let f = RecoveryFixture()
        var held: CheckedContinuation<Void, Never>?
        f.ensure = { await withCheckedContinuation { held = $0 } }
        let global = Task { try await f.manager.reconnect(.all) }
        try await until { held != nil }
        let automatic = Task { try await f.manager.reconnect(.automatic, reason: .pendingWork) }
        try await Task.sleep(nanoseconds: 10_000_000)
        held!.resume()
        try await global.value
        try await automatic.value
        require(f.commands == [.all] && f.summaryCount == 0, "Global repair must satisfy concurrent pending-work requests")
    }

    static func replacementEndpointWidensRecovery() async throws {
        let f = RecoveryFixture()
        f.failed = [f.first]
        f.route = .init(port: 19051, replaced: true)
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands == [.all] && f.applyCount == 1, "A replaced SOCKS endpoint must be applied before reconnecting every old session")
    }

    static func changedConfigurationDoesNotReconnectTwice() async throws {
        let f = RecoveryFixture()
        f.failed = [f.first]
        f.configurationReconnected = true
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.applyCount == 1 && f.commands.isEmpty, "Native configuration reconnect must not be followed by a duplicate reconnect command")
        try await f.manager.reconnect(.all, reason: .foreground)
        require(f.forces.count == 1, "Native global reconnect must satisfy a recent foreground request")
        let foreground = RecoveryFixture()
        foreground.manager.configurationApplied()
        try await foreground.manager.reconnect(.automatic, reason: .pendingWork)
        require(foreground.commands.isEmpty && foreground.forces.isEmpty, "Foreground config application must cover immediate pending recovery")
    }

    static func newPathCannotReuseOldOperation() async throws {
        let f = RecoveryFixture()
        var held: CheckedContinuation<Void, Never>?
        f.ensure = { if f.forces.count == 1 { await withCheckedContinuation { held = $0 } } }
        let old = Task { try await f.manager.reconnect(.all) }
        try await until { held != nil }
        f.manager.networkChanged(online: true)
        try await Task.sleep(nanoseconds: 30_000_000)
        held!.resume()
        await failed(old, "An old path result must be discarded")
        try await until { f.commands.count == 1 }
        require(f.forces == [true, true] && f.commands == [.all] && f.applyCount == 1, "Latest path must force a fresh verification and exactly one reconnect")
        require(f.invalidations == 1, "Even same-type online paths must invalidate route freshness")
    }

    static func queuedForegroundRequestKeepsItsOriginalSession() async throws {
        for change in 0..<3 {
            let f = RecoveryFixture()
            var held: CheckedContinuation<Void, Never>?
            f.ensure = { if f.forces.count == 1 { await withCheckedContinuation { held = $0 } } }
            let first = Task { try await f.manager.reconnect(.relays([f.first])) }
            try await until { held != nil }
            // This main-actor task runs once the foreground caller below awaits the narrower flight.
            Task {
                switch change {
                case 0: f.context.alternateStore.toggle()
                case 1: f.context.userId = 2
                default: f.manager.pause(); f.manager.resume()
                }
                held!.resume()
            }
            var superseded = false
            do {
                try await f.manager.reconnect(.all, reason: .foreground)
            } catch Recovery.RecoveryError.superseded {
                superseded = true
            }
            await failed(first, "The superseded selective flight must stop")
            require(f.commands.isEmpty, "Queued foreground recovery issued a native reconnect for the replacement session")
            require(superseded && f.forces.count == 1 && f.applyCount == 0,
                    "An old foreground request must stop before applying the route")
            try await f.manager.reconnect(.all, reason: .foreground)
            require(f.commands == [.all], "Fresh foreground recovery must work in the replacement session")
            f.manager.pause()
        }
    }

    static func pathChangeStopsRemainingRelayCommands() async throws {
        let f = RecoveryFixture()
        var held: CheckedContinuation<Void, Never>?
        f.onReconnect = { _ in await withCheckedContinuation { held = $0 } }
        let operation = Task { try await f.manager.reconnect(.relays([f.first, f.second])) }
        try await until { held != nil }
        f.context.online = false
        f.manager.networkChanged(online: false)
        held!.resume()
        await failed(operation, "An old relay batch must stop when the path changes")
        require(f.commands.count == 1, "Remaining relay commands cannot run after a path change")
    }

    static func offlineAndProfileChangesDiscardLateResults() async throws {
        for changeProfile in [false, true] {
            let f = RecoveryFixture()
            var held: CheckedContinuation<Void, Never>?
            f.ensure = { await withCheckedContinuation { held = $0 } }
            let operation = Task { try await f.manager.reconnect(.all) }
            try await until { held != nil }
            if changeProfile { f.context.userId = 2 }
            else { f.context.online = false; f.manager.networkChanged(online: false) }
            held!.resume()
            await failed(operation, "A changed context must reject a late route")
            require(f.applyCount == 0 && f.commands.isEmpty, "Late results must not reconfigure a different profile or offline core")
        }
    }

    static func pausePreventsLateReconnect() async throws {
        let f = RecoveryFixture()
        var held: CheckedContinuation<Void, Never>?
        f.ensure = { await withCheckedContinuation { held = $0 } }
        let operation = Task { try await f.manager.reconnect(.all) }
        try await until { held != nil }
        f.context.active = false
        f.manager.pause()
        held!.resume()
        await failed(operation, "Suspended recovery must not resume with a late Tor result")
        require(f.commands.isEmpty && f.applyCount == 0, "Background transition must prevent late core work")
    }

    static func failuresStayClosedAndDiagnosticsStayPrivate() async throws {
        for failureInRoute in [true, false] {
            let f = RecoveryFixture()
            if failureInRoute { f.ensure = { throw RecoveryFixture.Failure.synthetic } }
            else { f.applyFailure = true }
            await failed(Task { try await f.manager.reconnect(.relays([f.first])) }, "Failed route/config must propagate")
            require(f.commands.isEmpty, "Failed verification/configuration cannot issue reconnect commands")
            require(!f.manager.diagnosticText.contains("private-relay") && !f.manager.diagnosticText.contains("synthetic"), "Export must exclude addresses and raw error details")
            f.manager.pause()
        }
    }

    static func failedRelayDoesNotPreventOtherRepairs() async throws {
        let f = RecoveryFixture()
        f.relayFailure = f.first
        await failed(Task { try await f.manager.reconnect(.relays([f.first, f.second])) }, "Relay failure must be reported")
        require(f.commands == [.relays([f.first]), .relays([f.second])], "One failed command must not starve other selected relays")
    }

    static func automaticRetriesRespectCooldown() async throws {
        let f = RecoveryFixture()
        f.failed = [f.first]
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands.count == 1, "Duplicate automatic requests must respect each relay's cooldown")
        f.clock += 16
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands.count == 2, "Failed sessions must remain eligible after bounded cooldown")
        try await f.manager.reconnect(.all)
        try await f.manager.reconnect(.all, reason: .foreground)
        require(f.commands.count == 3, "Recent global recovery must cover a redundant foreground request")
        try await f.manager.reconnect(.all)
        require(f.commands.count == 3 && f.forces.last == true,
                "A manual retry seconds after a global recovery re-verifies Tor but does not restart the sessions again")
        f.clock += 16
        try await f.manager.reconnect(.all)
        require(f.commands.count == 4, "After the cooldown an explicit manual retry restarts the sessions")
    }

    static func connectingSessionsGetTheirNativeTimeBudget() async throws {
        let f = RecoveryFixture()
        f.failed = [f.first]
        f.connectingGrace = 100
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        f.clock += 99
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands.isEmpty && f.forces.isEmpty, "A still-connecting relay must get its native connect/command time budget")
        f.clock += 1
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands == [.relays([f.first])], "A persistently stalled connection must eventually be recovered")
        f.clock += 16
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands.count == 1, "A restarted connection must receive a new grace window")
        f.failed = []
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        f.clock += 200
        f.failed = [f.first]
        try await f.manager.reconnect(.automatic, reason: .pendingWork)
        require(f.commands.count == 1, "A recovered relay cannot inherit an old stall timer on a new incident")
    }

    static func pendingWorkCanFinishDuringBackoff() async throws {
        let f = RecoveryFixture()
        var sleeping = false
        f.sleep = { _ in sleeping = true; try await Task.sleep(nanoseconds: 100_000_000) }
        f.failed = [f.first]
        f.manager.setOutboundPending(true)
        try await until { sleeping }
        f.manager.setOutboundPending(false)
        try await Task.sleep(nanoseconds: 15_000_000)
        require(f.commands.isEmpty && f.forces.isEmpty, "Finishing delivery during backoff must cancel recovery")
    }

    static func offlineDuringBackoffDoesNotReconnect() async throws {
        let f = RecoveryFixture()
        var sleeping = false
        f.sleep = { _ in sleeping = true; try await Task.sleep(nanoseconds: 20_000_000) }
        f.failed = [f.first]
        f.manager.setOutboundPending(true)
        try await until { sleeping }
        f.context.online = false
        try await Task.sleep(nanoseconds: 35_000_000)
        require(f.commands.isEmpty && f.forces.isEmpty, "An offline transition during retry sleep must suppress network work")
        f.manager.pause()
    }

    static func pathFlapsSettleOnce() async throws {
        let f = RecoveryFixture()
        f.manager.networkChanged(online: true)
        f.context.online = false
        f.manager.networkChanged(online: false)
        f.context.online = true
        f.manager.networkChanged(online: true)
        try await until { f.commands.count == 1 }
        try await Task.sleep(nanoseconds: 30_000_000)
        require(f.commands == [.all] && f.forces == [true] && f.invalidations == 3, "Flapping paths must produce one fresh recovery after settling")
    }

    static func failedHandoverRetriesWithoutAnOutbox() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        var delays: [TimeInterval] = []
        f.sleep = { delay in
            delays.append(delay)
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        f.ensure = { if f.forces.count == 1 { throw RecoveryFixture.Failure.synthetic } }
        f.manager.networkChanged(online: true, network: .cellular)
        try await until { f.commands == [.all] }
        require(delays.first == 0.02 && delays.contains(2), "Cellular handover must settle before a separately backed-off route retry")
        require(f.forces == [true, true] && f.summaryCount == 0, "An unavailable incoming route needs fresh verification even with an empty outbox")
        require(f.resumeCount == 1 && f.applyCount == 1, "Only the successful retry may resume messaging")
        require(f.manager.diagnosticText.contains("network=cellular") && f.manager.diagnosticText.contains("route_retry=false"), "Safe diagnostics must identify cellular handover and resolved retry demand")
        f.manager.pause()
    }

    static func routeRetriesBackOffAndStopAfterSuccess() async throws {
        let f = RecoveryFixture()
        var delays: [TimeInterval] = []
        f.sleep = { delay in
            if f.commands.isEmpty { delays.append(delay) }
            f.clock += delay
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        f.ensure = { if f.forces.count < 4 { throw RecoveryFixture.Failure.synthetic } }
        await failed(Task { try await f.manager.reconnect() }, "Initial unavailable route must be reported")
        try await until { f.commands == [.all] }
        try await Task.sleep(nanoseconds: 15_000_000)
        require(delays == [2, 5, 10], "Persistent route failure must back off rather than spin")
        require(f.forces == [true, true, true, true] && f.applyCount == 1, "Every route retry must be fresh and stay closed until success")
        require(f.manager.diagnosticText.contains("route_retry=false"), "A successful global repair must stop route-only retries")
        f.manager.pause()
    }

    static func routeRetriesRespectContextAndSessionGates() async throws {
        for change in 0..<7 {
            let f = RecoveryFixture()
            var sleeping: CheckedContinuation<Void, Error>?
            f.sleep = { _ in try await withCheckedThrowingContinuation { sleeping = $0 } }
            f.manager.routeUnavailable()
            try await until { sleeping != nil }
            switch change {
            case 0: f.context.active = false; f.manager.pause()
            case 1: f.context.online = false; f.manager.networkChanged(online: false)
            case 2: f.context.userId = 2
            case 3: f.context.alternateStore = true
            case 4: f.sessionState = .stopped
            case 5: f.sessionState = .unlockRequired
            default: f.sessionState = .uninitialized
            }
            sleeping!.resume()
            try await Task.sleep(nanoseconds: 15_000_000)
            require(f.forces.isEmpty && f.commands.isEmpty && f.resumeCount == 0, "A delayed route retry cannot cross a lifecycle, profile, store or session gate")
            f.manager.pause()
        }
    }

    static func failedManualRefreshRestartsShortRetry() async throws {
        let f = RecoveryFixture()
        f.sessionState = .suspended
        var delays: [TimeInterval] = []
        f.sleep = { seconds in
            delays.append(seconds)
            if delays.count == 2 || delays.count > 3 { try await Task.sleep(nanoseconds: 60_000_000_000) }
        }
        f.ensure = { if f.forces.count == 1 { throw RecoveryFixture.Failure.synthetic } }
        f.manager.routeUnavailable()
        try await until { delays.count == 2 }
        f.manager.routeUnavailable(afterManualRefresh: true)
        try await until { f.commands == [.all] }
        require(Array(delays.prefix(3)) == [2, 5, 2], "A failed refresh restarts the short retry even during backoff")
        require(f.manager.openedChatSession && f.resumeCount == 1 && f.forces == [true, true],
                "Foreground verification must reopen the suspended session without a send or app restart")
        f.manager.pause()
    }

    static func clearingOutboxDoesNotCancelRouteRecovery() async throws {
        let f = RecoveryFixture()
        var sleeping: CheckedContinuation<Void, Error>?
        f.sleep = { _ in try await withCheckedThrowingContinuation { sleeping = $0 } }
        f.manager.routeUnavailable()
        try await until { sleeping != nil }
        f.manager.setOutboundPending(false)
        f.manager.setSubscriptionPending(false)
        sleeping!.resume()
        try await until { f.commands == [.all] }
        require(f.forces == [true], "Incoming route recovery must survive an empty outbox and subscription summary")
        f.manager.pause()
    }

    static func verifiedConfigurationStopsRouteRetries() async throws {
        let f = RecoveryFixture()
        var sleeping: CheckedContinuation<Void, Error>?
        f.sleep = { _ in try await withCheckedThrowingContinuation { sleeping = $0 } }
        f.manager.routeUnavailable()
        try await until { sleeping != nil }
        f.manager.configurationApplied()
        sleeping!.resume()
        try await Task.sleep(nanoseconds: 15_000_000)
        require(f.forces.isEmpty && f.manager.diagnosticText.contains("route_retry=false"), "A verified foreground configuration reconnect must satisfy pending route recovery")
        f.manager.pause()
    }

    static func failedRouteInterruptsAnOlderOutboxBackoff() async throws {
        let f = RecoveryFixture()
        var oldSleep: CheckedContinuation<Void, Error>?
        var delays: [TimeInterval] = []
        f.sleep = { delay in
            delays.append(delay)
            if delay == 8 { try await withCheckedThrowingContinuation { oldSleep = $0 } }
            else { try await Task.sleep(nanoseconds: 2_000_000) }
        }
        f.manager.setOutboundPending(true)
        try await until { oldSleep != nil }
        f.ensure = { if f.forces.count == 1 { throw RecoveryFixture.Failure.synthetic } }
        await failed(Task { try await f.manager.reconnect() }, "Failed manual route must schedule prompt recovery")
        try await until { f.commands == [.all] }
        require(Array(delays.prefix(2)) == [8, 2], "Route failure must replace an older outbox backoff immediately")
        f.manager.setOutboundPending(false)
        oldSleep!.resume()
        f.manager.pause()
    }

    /// Blocks the scheduler until the test pauses the manager, so the test
    /// owns the clock.
    static let parked: (TimeInterval) async throws -> Void = { delay in
        // The network settle delay is short and real; scheduler backoffs park.
        try await Task.sleep(nanoseconds: delay < 1 ? UInt64(delay * 1_000_000_000) : 30_000_000_000)
    }

    static func relayTotalsEnterDiagnostics() async throws {
        let f = RecoveryFixture()
        f.sleep = { delay in f.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
        f.failed = [f.first]
        f.connectingGrace = 1_000
        f.totals = .init(connected: 1, connecting: 2, errors: 1, activeSubscriptions: 5, pendingSubscriptions: 3)
        f.manager.subscriptionsNeedRecovery()
        try await until { f.summaryCount >= 3 }
        let text = f.manager.diagnosticText
        require(text.contains("pendingWork relay_totals connected=1 connecting=2 errors=1 subs_active=5 subs_pending=3"),
                "A relay summary must record its session and subscription counts")
        require(text.components(separatedBy: "relay_totals").count == 2, "Unchanged counts are recorded once")
        f.totals?.connecting = 0
        let summaries = f.summaryCount
        try await until { f.summaryCount > summaries + 1 }
        require(f.manager.diagnosticText.contains("relay_totals connected=1 connecting=0 errors=1 subs_active=5 subs_pending=3"),
                "Changed counts are recorded again")
        require(!f.manager.diagnosticText.contains("private-relay"), "Counts must not bring relay addresses into diagnostics")
        f.manager.pause()
    }

    static func relayStatusFollowsTheSummaries() async throws {
        let f = RecoveryFixture()
        var seen: [Recovery.RelayStatus] = []
        f.failed = [f.first]
        f.connectingGrace = 1_000
        f.sleep = { delay in
            seen.append(f.manager.relayStatus)
            f.clock += delay
            if f.clock >= 100 + 200 { f.failed = [] }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        require(f.manager.relayStatus == .stable && f.manager.diagnosticText.contains("relays=unverified"), "No warning or health claim before the first summary")
        f.manager.subscriptionsNeedRecovery()
        try await until { f.manager.state == .idle && f.summaryCount >= 3 }
        let afterFirstScan = Array(seen.drop { $0 == .stable })
        require(afterFirstScan.first == .connecting, "A relay that is not ready yet is connecting, not unstable")
        require(afterFirstScan.contains(.unstable), "A relay still not ready after its budget makes the connection unstable")
        require(afterFirstScan.firstIndex(of: .unstable)! > afterFirstScan.firstIndex(of: .connecting)!, "Unstable follows connecting")
        require(f.manager.relayStatus == .stable && f.manager.diagnosticText.contains("relays=stable"), "A healthy summary makes the relays stable again")
        require(f.manager.diagnosticText.contains("pendingWork relays_unstable"), "Becoming unstable is recorded")
        f.manager.pause()
        require(f.manager.diagnosticText.contains("relays=unverified"), "Pausing invalidates the last summary")

        let g = RecoveryFixture()
        g.sleep = { delay in g.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
        g.failed = [g.first]
        g.connectingGrace = 1_000
        g.manager.subscriptionsNeedRecovery()
        try await until { g.manager.relayStatus == .unstable }
        g.manager.pause()
        require(g.manager.relayStatus == .stable, "Leaving the foreground clears the status")
    }

    static func relayStatusClearsSoonAfterRecovery() async throws {
        let f = RecoveryFixture()
        f.failed = [f.first]
        f.connectingGrace = 1_000
        var recoveredAt: TimeInterval?
        var lag: TimeInterval?
        f.sleep = { delay in
            if f.manager.relayStatus == .unstable, recoveredAt == nil {
                // The relay settles at the start of a long scheduler backoff.
                f.failed = []
                recoveredAt = f.clock
            }
            if let recoveredAt, lag == nil, f.manager.relayStatus == .stable { lag = f.clock - recoveredAt }
            f.clock += delay
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        f.manager.subscriptionsNeedRecovery()
        try await until { recoveredAt != nil && f.manager.state == .idle }
        require((lag ?? f.clock - recoveredAt!) <= 5, "The status must follow a recovered relay within seconds, not at the next backoff")
        require(f.commands.isEmpty && f.forces.isEmpty, "Looking at the relay status never reconnects or re-verifies Tor")
        f.manager.pause()
    }

    static func manualReconnectsShareARecentGlobalRestart() async throws {
        let f = RecoveryFixture()
        f.sleep = parked
        try await f.manager.reconnect(.all, reason: .manual)
        f.clock += 3
        try await f.manager.reconnect(.all, reason: .manual)
        require(f.commands == [.all], "A second manual reconnect seconds after the first must not restart the sessions again")
        require(f.forces == [true, true], "A coalesced manual reconnect still verifies the Tor route")
        require(f.manager.diagnosticText.contains("manual coalesced_recent_global"), "The coalesced reconnect is recorded")
        require(f.manager.diagnosticText.contains("subscription_scan=true"), "A coalesced reconnect keeps watching the subscriptions")
        f.clock += 15
        try await f.manager.reconnect(.all, reason: .manual)
        require(f.commands == [.all, .all], "After the cooldown a manual reconnect restarts the sessions")
        f.clock += 3
        f.route = .init(port: 19051, replaced: true)
        try await f.manager.reconnect(.all, reason: .manual)
        require(f.commands == [.all, .all, .all], "A replaced Tor endpoint always restarts the sessions")
        f.manager.pause()

        let single = RecoveryFixture()
        single.sleep = parked
        try await single.manager.reconnect(.all, reason: .manual)
        single.clock += 3
        try await single.manager.reconnect(.relays([single.first]), reason: .manual)
        require(single.commands == [.all, .relays([single.first])], "Reconnecting one chosen relay is never coalesced")
        single.manager.pause()
    }

    static func freshSessionsAreNotRestartedOnForeground() async throws {
        let f = RecoveryFixture()
        f.sleep = parked
        f.manager.sessionsStarted()
        f.clock += 4
        try await f.manager.reconnect(.all, reason: .foreground)
        require(f.commands.isEmpty, "Sessions the core opened seconds ago must not be restarted on foreground")
        require(f.manager.diagnosticText.contains("foreground coalesced_recent_global"), "The skipped restart is recorded")
        require(f.manager.diagnosticText.contains("subscription_scan=true"), "Fresh sessions are still watched")
        f.manager.pause()

        let suspended = RecoveryFixture()
        suspended.sleep = parked
        suspended.sessionState = .suspended
        suspended.manager.sessionsStarted()
        suspended.clock += 4
        try await suspended.manager.reconnect(.all, reason: .foreground)
        require(suspended.resumeCount == 1 && suspended.forces == [false] && suspended.applyCount == 1,
                "A fresh but inactive core is still verified, configured and resumed")
        require(suspended.commands.isEmpty, "Resuming a core that just started does not restart its sessions")
        suspended.manager.pause()

        // The core can start behind the unlock screen, where nothing may be
        // scheduled yet. The request after unlocking must still watch it.
        let locked = RecoveryFixture()
        locked.sleep = parked
        locked.sessionState = .unlockRequired
        locked.manager.sessionsStarted()
        require(locked.manager.diagnosticText.contains("subscription_scan=false"), "Nothing is scheduled behind the unlock screen")
        locked.sessionState = .running
        locked.clock += 4
        try await locked.manager.reconnect(.all, reason: .foreground)
        require(locked.commands.isEmpty, "Unlocking seconds after the core started does not restart its sessions")
        require(locked.manager.diagnosticText.contains("subscription_scan=true"),
                "Sessions kept after unlocking are watched until a summary shows them healthy")
        try await until({ locked.manager.state == .waiting }, message: "The check after unlocking must be scheduled")
        locked.manager.pause()

        let manual = RecoveryFixture()
        manual.sleep = parked
        manual.manager.sessionsStarted()
        manual.clock += 4
        try await manual.manager.reconnect(.all, reason: .manual)
        require(manual.commands.isEmpty && manual.forces == [true], "A manual reconnect right after start verifies Tor but keeps the fresh sessions")
        manual.manager.pause()
    }

    static func freshSessionsStillRecoverWhenTheyMust() async throws {
        let late = RecoveryFixture()
        late.sleep = parked
        late.manager.sessionsStarted()
        late.clock += 16
        try await late.manager.reconnect(.all, reason: .foreground)
        require(late.commands == [.all], "After the cooldown a foreground recovery restarts the sessions")
        late.manager.pause()

        let background = RecoveryFixture()
        background.sleep = parked
        background.manager.sessionsStarted()
        background.manager.pause()
        try await background.manager.reconnect(.all, reason: .foreground)
        require(background.commands == [.all], "Sessions that were in the background may be dead and are restarted")
        background.manager.pause()

        let path = RecoveryFixture()
        path.sleep = parked
        path.manager.sessionsStarted()
        path.manager.networkChanged(online: true, network: .wifi)
        try await until({ path.commands == [.all] }, message: "A new network path must restart fresh sessions")
        path.manager.pause()

        let profile = RecoveryFixture()
        profile.sleep = parked
        profile.manager.sessionsStarted()
        profile.context.userId = 2
        try await profile.manager.reconnect(.all, reason: .foreground)
        require(profile.commands == [.all], "Another profile's fresh start does not cover this one")
        profile.manager.pause()

        let broken = RecoveryFixture()
        broken.sleep = { delay in broken.clock += min(delay, 1); try await Task.sleep(nanoseconds: 2_000_000) }
        broken.manager.sessionsStarted()
        broken.manager.sessionUnavailable()
        try await until({ broken.commands == [.all] }, message: "A session repair must restart fresh sessions")
        require(broken.manager.diagnosticText.contains("sessionRetry reconnect_all"), "A session repair is never coalesced with a fresh start")
        broken.manager.pause()
    }

    static func routeRetryTimingIsBounded() {
        require(Recovery.routeRetryDelay(attempt: -1, jitter: 1) == 2, "First route retry must be prompt")
        require(Recovery.routeRetryDelay(attempt: 1000, jitter: 100) == 90, "Long outages must have a capped retry rate")
        require(Recovery.routeRetryDelay(attempt: 1, jitter: -10) == 4.25, "Jitter must be bounded below")
    }

    static func diagnosticJournalIsBounded() async throws {
        let f = RecoveryFixture()
        for _ in 0..<100 { try await f.manager.reconnect(.automatic, reason: .pendingWork) }
        require(f.manager.diagnosticText.split(separator: "\n").filter { $0.hasPrefix("+") }.count == 80, "Diagnostic journal must retain at most 80 events plus its snapshot")
    }
}
