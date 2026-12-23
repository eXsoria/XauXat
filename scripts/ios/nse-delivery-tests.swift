import Foundation

let startLock = DispatchSemaphore(value: 1)
let suspendLock = DispatchSemaphore(value: 1)
let receiptGrace: TimeInterval = 0.05
let fastNSESuspendSchedule: (delay: TimeInterval, timeout: Int) = (0.01, 1)
var xauXatNotificationFilteringEnabled = true
func useCallKit() -> Bool { true }
struct Logger {
    func debug(_ s: String) {}
    func warning(_ s: String) {}
    func error(_ s: String) {}
}
let logger = Logger()
enum NSEState: String {
    case active, suspended, suspending
    var canSuspend: Bool { self == .active }
}
var events: [String] = []
var storeOpen = true
func hasChatCtrl() -> Bool { true }
func isChatStoreOpen() -> Bool { storeOpen }
func apiSuspendChat(timeoutMicroseconds: Int) -> Bool {
    events.append("suspend \(timeoutMicroseconds)")
    return true
}
func chatCloseStore() {
    precondition(storeOpen)
    storeOpen = false
    events.append("close")
}
final class NSEChatState {
    static let shared = NSEChatState()
    var value = NSEState.active
    func set(_ state: NSEState) {
        value = state
        events.append(state.rawValue)
    }
}
struct RcvCallInvitation {}
struct Entity {
    var shouldProcessNtf = true
    var xauXatShouldSuppress = false
    var callInvitation: RcvCallInvitation?
    var msgBestAttemptNtf: Entity { self }
}
final class NotificationService {
    var threadId: UUID? = NSEThreads.shared.newThread()
    let deliveryLock = NSLock()
    var waitingForReceipts = false
    var expectingMoreMessages = false
    var notificationEntities: [String: Entity] = [:]
    var contentHandler: (() -> Void)? = { events.append("deliver") }
    func deliverNotification(_ handler: @escaping () -> Void, _ call: RcvCallInvitation?) { handler() }
    func start() { precondition(NSEThreads.shared.startThread(threadId!, self)) }
}
@main enum DeliveryTests {
    static let closed = ["suspending", "suspend 0", "close", "suspended", "deliver"]
    static func reset() {
        precondition(NSEThreads.shared.noThreads)
        storeOpen = true
        NSEChatState.shared.value = .active
        events = []
    }
    static func main() {
        let last = NotificationService()
        last.start()
        last.deliverBestAttemptNtf()
        precondition(events.isEmpty)
        last.deliverBestAttemptNtf(urgent: true)
        Thread.sleep(forTimeInterval: 0.15)
        precondition(events == closed, "expiry takes the pending handler once and closes first")

        reset()
        let first = NotificationService(), second = NotificationService()
        first.start()
        second.start()
        first.deliverBestAttemptNtf()
        precondition(events == ["deliver"] && storeOpen)
        let done = DispatchSemaphore(value: 0)
        second.contentHandler = { events.append("deliver"); done.signal() }
        second.deliverBestAttemptNtf()
        precondition(done.wait(timeout: .now() + 2) == .success)
        precondition(events == ["deliver"] + closed)
        chatSuspended()
        precondition(events == ["deliver"] + closed, "late confirmation cannot close twice")

        reset()
        let active = NotificationService(), passive = NotificationService()
        active.start()
        active.deliverBestAttemptNtf()
        let expiredId = passive.threadId!
        passive.deliverBestAttemptNtf()
        precondition(events == ["deliver"] + closed, "the last request can be a pass-through")
        precondition(!NSEThreads.shared.startThread(expiredId, passive))

        reset()
        // Expiration must hand back the handler even with native startup blocked.
        // Once unblocked, cleanup must not close a newer request's store.
        for lock in [startLock, suspendLock] {
            let expiring = NotificationService()
            expiring.start()
            lock.wait()
            let delivered = DispatchSemaphore(value: 0)
            expiring.contentHandler = { events.append("deliver"); delivered.signal() }
            DispatchQueue.global().async { expiring.deliverBestAttemptNtf(urgent: true) }
            precondition(delivered.wait(timeout: .now() + 1) == .success)
            let next = NotificationService()
            lock.signal()
            NSEThreads.shared.cleanupQueue.sync {}
            next.start()
            expiring.deliverBestAttemptNtf(urgent: true)
            precondition(events == ["deliver"] && storeOpen)
            next.deliverBestAttemptNtf(urgent: true)
            precondition(events == ["deliver"] + closed && !storeOpen)
            reset()
        }

        let blocked = NotificationService()
        blocked.start()
        startLock.wait()
        blocked.deliverBestAttemptNtf(urgent: true)
        precondition(events == ["deliver"])
        startLock.signal()
        NSEThreads.shared.cleanupQueue.sync {}
        precondition(events == ["deliver"] + closed.dropLast())
        reset()

        let call = NotificationService()
        call.start()
        call.notificationEntities["call"] = Entity(callInvitation: RcvCallInvitation())
        call.deliverBestAttemptNtf()
        precondition(events == closed, "CallKit must not wait for receipt grace")
        reset()
        let concurrent = NotificationService(), background = NotificationService()
        concurrent.start()
        background.start()
        concurrent.notificationEntities["call"] = Entity(callInvitation: RcvCallInvitation())
        suspendLock.wait()
        concurrent.deliverBestAttemptNtf()
        precondition(events == ["deliver"], "Other active notifications cannot delay PushKit handoff")
        NSEChatState.shared.value = .suspended
        storeOpen = false
        suspendLock.signal()
        NSEThreads.shared.cleanupQueue.sync {}
        background.deliverBestAttemptNtf(urgent: true)
        precondition(events == ["deliver", "deliver"])
        reset()
        xauXatNotificationFilteringEnabled = false
        let fallback = NotificationService()
        fallback.start()
        fallback.notificationEntities["call"] = Entity(callInvitation: RcvCallInvitation())
        fallback.deliverBestAttemptNtf()
        precondition(events == closed, "A normal call notification must not wait for receipt grace either")
        reset()
        NSEChatState.shared.value = .suspending
        chatSuspended()
        precondition(events == ["close", "suspended"])
        print("NSE delivery ordering, expiration, concurrent requests, pass-through and CallKit checks passed.")
    }
}
