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

@MainActor enum Core {
    static var foreground = true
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
enum SessionState { case running }
func xauXatStorageScope() -> Int { 1 }
@MainActor func xauXatAppIsForeground() -> Bool { Core.foreground }
func xauXatRecoverySessionState() -> SessionState { .running }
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
    static func main() async {
        let m = ChatModel.shared
        m.deviceToken = Core.tokenA
        Core.select(.periodic)
        await drain()
        expect(Core.mode == .periodic && Core.calls == [.periodic], "startup Periodic")
        Core.select(.instant)
        await drain()
        expect(Core.mode == .instant && Core.calls.last == .instant, "Periodic to Instant")
        let count = Core.calls.count
        Core.select(.instant)
        await drain()
        expect(Core.calls.count == count, "unchanged active registration")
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

        let beforePause = Core.reads
        Core.foreground = false
        reconcileXauXatNotificationRegistration()
        await drain()
        expect(Core.reads == beforePause && m.notificationRegistrationPending, "suspended retry must not query the core")
        Core.foreground = true
        resumePendingNotificationRegistration()
        await drain()
        expect(Core.reads == beforePause + 1 && !m.notificationRegistrationPending, "resume deferred registration once")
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
        Core.foreground = true
        Core.nextRead = {
            Core.select(.periodic)
            await drain()
        }
        resumePendingNotificationRegistration()
        await drain()
        await drain()
        expect(Core.mode == .periodic && m.tokenRegistered, "changed preference during preflight is reconciled")

        Core.nextRegistration = { throw CancellationError() }
        m.deviceToken = Core.tokenA
        reconcileXauXatNotificationRegistration()
        await drain()
        expect(Core.retries == [1], "unchanged transient failure retains bounded retry")
        expect(m.notificationRegistrationError == NSLocalizedString("Check your private connection and try again.", comment: ""),
               "registration failures do not expose broker details")
        Core.intent = nil
        Core.nextRegistration = { throw CancellationError() }
        reconcileXauXatNotificationRegistration(retryAttempt: maxXauXatNotificationRegistrationRetries)
        await drain()
        expect(Core.retries == [1] && m.notificationRegistrationError != nil, "retry limit with legacy intent")
        Core.retries = []
        Core.skipCoreUpdate = true
        Core.select(.periodic)
        let countBeforeStaleRead = Core.calls.count
        await drain()
        expect(Core.calls.count == countBeforeStaleRead + 1 && !m.tokenRegistered && Core.retries == [1],
               "acknowledged registration with stale core readback receives a bounded retry")
        if !failures.isEmpty {
            for failure in failures { print("FAILED: \(failure)") }
            exit(1)
        }
        print("15 production notification reconciliation scenarios passed.")
    }
}
