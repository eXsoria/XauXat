import Foundation

enum NotificationsMode: String { case off, periodic, instant }
struct DeviceToken { let cmdString: String }
enum NtfTknStatus { case new, active, expired
    var workingToken: Bool { self != .expired }
}

struct Logger {
    func debug(_ text: String) {}
    func error(_ text: String) {}
}
let logger = Logger()
let maxXauXatNotificationRegistrationRetries = 2

@MainActor final class ChatModel {
    static let shared = ChatModel()
    var chatRunning = true
    var deviceToken: DeviceToken?
    var savedToken: DeviceToken?
    var notificationMode = NotificationsMode.off
    var tokenStatus: NtfTknStatus?
    var reRegisterTknStatus: NtfTknStatus?
    var notificationServer: String?
    var notificationRegistrationError: String?
    var notificationRegistrationInFlight = false
    var notificationRegistrationPending = false
    var tokenRegistered = false
}

@MainActor final class XauXatCallWakeManager {
    static let shared = XauXatCallWakeManager()
    var reconciliations = 0
    func reconcile() { reconciliations += 1 }
    var returns = 0
    func returnedToForeground() { returns += 1 }
}

@MainActor enum Core {
    static var foreground = true
    static var session = SessionState.running
    static var torReady = true
    static var scope = 1
    static var nextRead: (() async -> Void)?
    static var reads = 0
    static var intent: NotificationsMode? = .off
    static var mode = NotificationsMode.off
    static var token: DeviceToken?
    static var status: NtfTknStatus?
    static var calls: [NotificationsMode] = []
    static var retries: [Int] = []
    static var skipCoreUpdate = false
    static var nextRegistration: (() async throws -> Void)?
    static let tokenA = DeviceToken(cmdString: "fixture-a")
    static let tokenB = DeviceToken(cmdString: "fixture-b")

    static func select(_ mode: NotificationsMode) {
        intent = mode
        ChatModel.shared.notificationMode = mode
        reconcileXauXatNotificationRegistration()
    }
}
@MainActor func xauXatNotificationModeIntent() -> NotificationsMode? { Core.intent }
enum SessionState { case running, unlockRequired }
@MainActor func isXauXatTorReady() -> Bool { Core.torReady }
@MainActor func xauXatStorageScope() -> Int { Core.scope }
@MainActor func xauXatAppIsForeground() -> Bool { Core.foreground }
@MainActor func xauXatRecoverySessionState() -> SessionState { Core.session }
@MainActor func readNotificationToken() async -> (DeviceToken?, NtfTknStatus?, NotificationsMode, String?)? {
    Core.reads += 1
    let hook = Core.nextRead
    Core.nextRead = nil
    await hook?()
    return (Core.token, Core.status, Core.mode, nil)
}
@MainActor func apiRegisterToken(token: DeviceToken, notificationMode: NotificationsMode) async throws -> NtfTknStatus {
    Core.calls.append(notificationMode)
    let hook = Core.nextRegistration
    Core.nextRegistration = nil
    try await hook?()
    if Core.skipCoreUpdate { return .active }
    Core.token = token
    Core.mode = notificationMode
    Core.status = .active
    return .active
}
@MainActor func apiDeleteToken(token: DeviceToken) async throws {
    Core.calls.append(.off)
    Core.token = nil
    Core.mode = .off
    Core.status = nil
}
@MainActor func scheduleXauXatNotificationRegistrationRetry(retryAttempt: Int) { Core.retries.append(retryAttempt) }

@main @MainActor enum ReconciliationTests {
    static var failures: [String] = []
    static func expect(_ condition: Bool, _ name: String) {
        if !condition { failures.append(name) }
    }
    // The reconciler enqueues a main-actor task and can enqueue a follow-up.
    static func drain() async {
        for _ in 0..<4 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
    /// Call wake is told once per pass that settles the mode, and only then.
    static func expectCallWake(_ count: Int, _ name: String) {
        expect(XauXatCallWakeManager.shared.reconciliations == count, "call wake: " + name)
        XauXatCallWakeManager.shared.reconciliations = 0
    }
    static func main() async {
        let m = ChatModel.shared
        Core.select(.instant)
        await drain()
        expectCallWake(1, "enabled before the device token arrives")
        Core.select(.off)
        await drain()
        expectCallWake(1, "off without a registered token")
        m.chatRunning = false
        Core.select(.off)
        await drain()
        expectCallWake(0, "chat is not running")
        m.chatRunning = true
        m.deviceToken = Core.tokenA
        Core.select(.periodic)
        await drain()
        expect(Core.mode == .periodic && Core.calls == [.periodic], "startup Periodic")
        expectCallWake(1, "registered")
        Core.select(.instant)
        await drain()
        expect(Core.mode == .instant && Core.calls.last == .instant, "Periodic to Instant")
        let count = Core.calls.count
        Core.select(.instant)
        await drain()
        expect(Core.calls.count == count, "unchanged active registration")
        expectCallWake(2, "mode change, then unchanged registration")
        Core.select(.periodic)
        await drain()
        expect(Core.mode == .periodic && Core.calls.count == count + 1, "Instant to Periodic")

        Core.nextRegistration = {
            Core.select(.instant)
            await drain()
        }
        m.deviceToken = Core.tokenB
        reconcileXauXatNotificationRegistration()
        await drain()
        await drain()
        expect(Core.token?.cmdString == Core.tokenB.cmdString && Core.mode == .instant,
               "changed token and changed mode during registration")
        expectCallWake(2, "a superseded pass is left to its follow-up")

        Core.nextRegistration = {
            Core.select(.off)
            await drain()
            throw CancellationError()
        }
        m.deviceToken = Core.tokenA
        reconcileXauXatNotificationRegistration()
        await drain()
        await drain()
        expect(Core.mode == .off && Core.token == nil, "opt-out during failed replacement")
        expectCallWake(1, "a failed superseded pass is left to its follow-up")
        // Isolate the late-callback control even if the preceding regression fails.
        Core.select(.off)
        await drain()
        let beforeLateToken = Core.calls.count
        reconcileXauXatNotificationRegistration(token: Core.tokenB)
        await drain()
        expect(Core.token == nil && Core.calls.count == beforeLateToken, "late token after opt-out")

        Core.select(.instant)
        await drain()
        Core.status = .expired
        m.tokenStatus = .expired
        let beforeExpiry = Core.calls.count
        reconcileXauXatNotificationRegistration()
        await drain()
        expect(Core.calls.count == beforeExpiry + 1 && Core.status == .active, "expired current token")

        XauXatCallWakeManager.shared.reconciliations = 0
        let beforePause = Core.reads
        Core.foreground = false
        reconcileXauXatNotificationRegistration()
        await drain()
        expect(Core.reads == beforePause && m.notificationRegistrationPending, "suspended retry must not query the core")
        expectCallWake(0, "suspended pass is deferred")
        Core.foreground = true
        resumePendingNotificationRegistration()
        await drain()
        expect(Core.reads == beforePause + 1 && !m.notificationRegistrationPending, "resume deferred registration once")
        expectCallWake(1, "deferred pass")
        let callWake = XauXatCallWakeManager.shared
        expect(callWake.returns == 0, "a deferred pass reaches call wake by itself")
        for block in [{ Core.session = .unlockRequired }, { Core.torReady = false }, { Core.foreground = false }] {
            block()
            resumePendingNotificationRegistration()
            Core.session = .running; Core.torReady = true; Core.foreground = true
        }
        expect(callWake.returns == 0, "call wake waits for the unlocked session and Tor")
        resumePendingNotificationRegistration()
        await drain()
        expect(callWake.returns == 1 && Core.reads == beforePause + 1, "a resumed session reaches call wake without a deferred pass")
        expectCallWake(0, "nothing was deferred")
        Core.nextRead = {
            reconcileXauXatNotificationRegistration()
            await drain()
            Core.foreground = false
        }
        reconcileXauXatNotificationRegistration()
        await drain()
        await drain()
        expect(Core.reads == beforePause + 2 && !m.notificationRegistrationInFlight && m.notificationRegistrationPending,
               "single read across concurrent callbacks and suspension")
        expectCallWake(0, "suspension during a pass")
        Core.foreground = true
        Core.nextRead = {
            Core.select(.periodic)
            await drain()
        }
        resumePendingNotificationRegistration()
        await drain()
        await drain()
        expect(Core.mode == .periodic && m.tokenRegistered, "changed preference during preflight is reconciled")
        expectCallWake(1, "preflight superseded by a new mode")

        // Each registration below is held in flight while another call arrives.
        func registerDuring(_ event: @escaping () async throws -> Void) async -> (calls: Int, reads: Int) {
            Core.nextRegistration = event
            m.tokenRegistered = false
            XauXatCallWakeManager.shared.reconciliations = 0
            let before = (Core.calls.count, Core.reads)
            reconcileXauXatNotificationRegistration()
            for _ in 0..<3 { await drain() }
            expect(!m.notificationRegistrationInFlight, "a finished pass releases the flag")
            return (Core.calls.count - before.0, Core.reads - before.1)
        }
        let sameProfile = await registerDuring {
            reconcileXauXatNotificationRegistration()
            await drain()
        }
        expect(sameProfile == (1, 1), "a call refused in the same profile causes no extra pass")
        expectCallWake(1, "a call refused in the same profile")
        let switched = await registerDuring {
            m.chatRunning = false
            Core.scope = 2
            m.tokenRegistered = false
            m.chatRunning = true
            reconcileXauXatNotificationRegistration()
            await drain()
            expect(XauXatCallWakeManager.shared.reconciliations == 0, "the new profile's pass is refused while one is in flight")
        }
        expect(switched == (2, 1), "a profile switch during a pass causes exactly one pass for the new profile")
        expectCallWake(1, "a profile switch during a pass")
        let switchedAndFailed = await registerDuring {
            Core.scope = 1
            throw CancellationError()
        }
        expect(switchedAndFailed == (2, 1) && Core.retries.isEmpty, "a failed pass is not retried for the profile that was left")
        expectCallWake(1, "a profile switch during a failed pass")
        let stopped = await registerDuring {
            m.chatRunning = false
            Core.scope = 2
        }
        expect(stopped == (1, 0), "no pass starts while the chat is stopped")
        expectCallWake(0, "a profile switch that has not started the chat yet")
        m.chatRunning = true
        reconcileXauXatNotificationRegistration()
        await drain()
        expectCallWake(1, "the chat start after a profile switch")

        Core.nextRegistration = { throw CancellationError() }
        m.deviceToken = Core.tokenA
        reconcileXauXatNotificationRegistration()
        await drain()
        expect(Core.retries == [1], "unchanged transient failure retains bounded retry")
        expectCallWake(0, "a pass with a scheduled retry is not settled")
        expect(m.notificationRegistrationError == NSLocalizedString("Check your private connection and try again.", comment: ""),
               "registration failures do not expose broker details")
        Core.intent = nil
        Core.nextRegistration = { throw CancellationError() }
        reconcileXauXatNotificationRegistration(retryAttempt: maxXauXatNotificationRegistrationRetries)
        await drain()
        expect(Core.retries == [1] && m.notificationRegistrationError != nil, "retry limit with legacy intent")
        expectCallWake(1, "retries are exhausted")
        Core.retries = []
        Core.skipCoreUpdate = true
        Core.select(.periodic)
        let countBeforeStaleRead = Core.calls.count
        await drain()
        expect(Core.calls.count == countBeforeStaleRead + 1 && !m.tokenRegistered && Core.retries == [1],
               "acknowledged registration with stale core readback receives a bounded retry")
        expectCallWake(0, "stale readback with a scheduled retry")
        if !failures.isEmpty {
            for failure in failures { print("FAILED: \(failure)") }
            exit(1)
        }
        print("22 production notification reconciliation scenarios passed.")
    }
}
