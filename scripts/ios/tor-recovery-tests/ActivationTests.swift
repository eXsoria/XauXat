import Foundation
import Dispatch

// Minimal app collaborators for the actual production activation functions.
// The NSE waiter is held so lifecycle changes can happen before its callback.
enum AppState: String {
    case active, activating, bgRefresh, suspending, suspended, stopped
    var canSuspend: Bool { self == .active || self == .activating || self == .bgRefresh }
}
enum NSEState {
    case active, suspended
    var inactive: Bool { self == .suspended }
}
final class NSESetting {
    var value: NSEState = .suspended
    func get() -> NSEState { value }
    func set(_ value: NSEState) { self.value = value }
}
let nseStateGroupDefault = NSESetting()
let nseSuspendTimeout: TimeInterval = 5
final class AppChatState {
    static let shared = AppChatState()
    var value: AppState = .suspended
    func set(_ value: AppState) { self.value = value }
}
func setAppState(_ state: AppState) { AppChatState.shared.value = state }
final class ChatModel {
    static let shared = ChatModel()
    struct User { let userId: Int64 }
    var currentUser: User? = User(userId: 1)
    var chatInitialized = true
    var chatRunning: Bool? = true
    var ctrlInitInProgress = false
    var contentViewAccessAuthenticated = true
    static var ok = true
    struct NetworkInfo { var online = true }
    var networkInfo = NetworkInfo()
}
final class UIApplication {
    static let shared = UIApplication()
    enum State { case active, background }
    var applicationState = State.active
}
final class AppSheetState {
    static let shared = AppSheetState()
    var scenePhaseActive = true
}
final class ChatReceiver {
    static let shared = ChatReceiver()
    var starts = 0
    var stops = 0
    func stop() { stops += 1 }
    func start() { starts += 1 }
}
final class Key {
    var value: String?
    func get() -> String? { value }
}
let kcDecoyPassword = Key()
var controllerAvailable = true
func hasChatCtrl() -> Bool { controllerAvailable }
var controllerStorageMatches = true
var storagePromotionPending = false
func chatControllerMatchesCurrentStorage() -> Bool { controllerStorageMatches }
func xauXatStoragePromotionPending() -> Bool { storagePromotionPending }
var activations = 0
var torReady = true
func isXauXatTorReady() -> Bool { torReady }
let suspendLockQueue = DispatchQueue(label: "activation-test")
var suspensionExpirations: [() -> Void] = []
func apiSuspendChat(timeoutMicroseconds: Int) {}
func beginBGTask(_ onExpiration: @escaping () -> Void) -> () -> Void {
    suspensionExpirations.append(onExpiration)
    return {}
}
let chatStoreStateLock = NSLock()
var chatStoreOpen = false
var reopenSucceeds = true
var commandSucceeds = true
func getChatCtrl() -> Int { 1 }
func chat_reopen_store(_ ctrl: Int) -> String { reopenSucceeds ? "" : "test reopen failure" }
func chat_close_store(_ ctrl: Int) -> String { "" }
func fromCString(_ value: String) -> String { value }
enum Command { case apiActivateChat(restoreChat: Bool) }
func xauXatConfirmNetworkAgreement() throws {}
struct TestFailure: Error {}
func sendCommandOkRespSync(_ cmd: Command) throws {
    activations += 1
    if !commandSucceeds { throw TestFailure() }
}
func responseError(_ error: Error) -> String { "test error" }
var nseWaiter: ((Bool) -> Void)?
func waitNSESuspended(timeout: TimeInterval, suspended: @escaping (Bool) -> Void) { nseWaiter = suspended }
struct Logger {
    func debug(_ value: String) {}
    func error(_ value: String) {}
}
let logger = Logger()

@main @MainActor struct ActivationTests {
    static var checks = 0
    static func require(_ condition: Bool, _ message: String) {
        checks += 1
        guard condition else { fatalError(message) }
    }
    static func reset() {
        controllerAvailable = true
        controllerStorageMatches = true
        storagePromotionPending = false
        ChatModel.ok = true
        torReady = true
        reopenSucceeds = true
        commandSucceeds = true
        setChatStoreOpen(true)
        UIApplication.shared.applicationState = .active
        AppSheetState.shared.scenePhaseActive = true
        ChatModel.shared.networkInfo.online = true
        ChatModel.shared.chatRunning = true
        ChatModel.shared.ctrlInitInProgress = false
        ChatModel.shared.contentViewAccessAuthenticated = true
        kcDecoyPassword.value = nil
        nseStateGroupDefault.value = .suspended
        setAppState(.suspended)
        activations = 0
        ChatReceiver.shared.starts = 0
        nseWaiter = nil
    }
    static func main() {
        reset()
        setAppState(.active)
        _suspendChat(timeout: 15)
        startChatAndActivate {}
        require(AppChatState.shared.value == .active && ChatReceiver.shared.starts == 1, "Foreground must resume the first suspension")
        _suspendChat(timeout: 45)
        require(suspensionExpirations.count == 2, "Two distinct delivery windows must have been granted")
        suspensionExpirations[0]()
        require(AppChatState.shared.value == .suspending && isChatStoreOpen() && ChatReceiver.shared.stops == 0,
                "An old background expiration closed the newer delivery window")
        suspensionExpirations[1]()
        require(AppChatState.shared.value == .suspended && !isChatStoreOpen() && ChatReceiver.shared.stops == 1,
                "The current expiration must still close the stores and stop the reader")
        suspensionExpirations.removeAll()

        reset()
        require(xauXatRecoverySessionState() == .suspended, "A foreground app may have a resumable suspended core")
        setAppState(.active)
        require(xauXatRecoverySessionState() == .running, "A running core must be distinguishable from foreground availability")
        setChatStoreOpen(false)
        require(xauXatRecoverySessionState() == .suspended, "An active app with a closed store must never report a running session")
        setChatStoreOpen(true)
        setAppState(.stopped)
        require(xauXatRecoverySessionState() == .stopped, "An intentionally stopped chat must not auto-start")
        reset()
        controllerAvailable = false
        require(xauXatRecoverySessionState() == .uninitialized, "A missing controller cannot be activated")
        controllerAvailable = true
        ChatModel.shared.ctrlInitInProgress = true
        require(xauXatRecoverySessionState() == .uninitialized, "Opening a store must not race recovery")
        reset()
        kcDecoyPassword.value = "TEST_PIN"
        ChatModel.shared.contentViewAccessAuthenticated = false
        require(xauXatRecoverySessionState() == .unlockRequired, "Decoy store selection must still wait for unlock")

        reset()
        chatCloseStore()
        torReady = false
        require(reopenChatStoreForHistory() && isChatStoreOpen(), "An authorized foreground history can reopen locally while Tor is unavailable")
        require(activations == 0 && ChatReceiver.shared.starts == 0 && AppChatState.shared.value == .activating,
                "Reopening for history claims the stores without activating networking")
        torReady = true
        reopenSucceeds = false
        startChatAndActivate {}
        require(AppChatState.shared.value == .active && activations == 1, "Activation reuses the stores already reopened for history")

        reset()
        ChatModel.shared.chatRunning = false
        torReady = false
        setAppState(.activating)
        _suspendChat(timeout: 15)
        require(!isChatStoreOpen() && AppChatState.shared.value == .suspended,
                "Local-only background closes storage without waiting for a missing agent")
        require(reopenChatStoreForHistory() && isChatStoreOpen() && activations == 0,
                "Return from background can reopen history without ever starting Tor")
        require(xauXatRecoverySessionState() == .uninitialized, "Local access must not claim a running network session")

        for blocker in 0..<4 {
            reset()
            chatCloseStore()
            switch blocker {
            case 0: UIApplication.shared.applicationState = .background
            case 1: nseStateGroupDefault.value = .active
            case 2: setAppState(.stopped)
            default:
                kcDecoyPassword.value = "TEST_PIN"
                ChatModel.shared.contentViewAccessAuthenticated = false
            }
            require(!reopenChatStoreForHistory() && !isChatStoreOpen() && activations == 0,
                    "Local history must honor lifecycle, extension ownership and store authorization")
        }

        reset()
        var completions = 0
        startChatAndActivate(ifAllowed: { false }) { completions += 1 }
        require(activations == 0 && ChatReceiver.shared.starts == 0 && completions == 1, "An invalid operation must not start the receiver and must finish its waiter")
        reset()
        completions = 0
        startChatAndActivate(ifAllowed: { true }) { completions += 1 }
        require(activations == 1 && completions == 1, "A verified current operation should activate normally")

        reset()
        setAppState(.active)
        chatCloseStore()
        completions = 0
        startChatAndActivate { completions += 1 }
        require(isChatStoreOpen() && activations == 1 && completions == 1, "A stale active flag must not skip reopening the store")
        require(ChatReceiver.shared.starts == 1, "The receiver starts after the database is reopened")

        reset()
        chatCloseStore()
        reopenSucceeds = false
        completions = 0
        startChatAndActivate { completions += 1 }
        require(!isChatStoreOpen() && activations == 0 && ChatReceiver.shared.starts == 0, "Failed reopen cannot submit a native activation or start the receiver")
        require(AppChatState.shared.value == .suspended && completions == 1, "Failed reopen must remain suspended and finish the waiter")

        for pendingPromotion in [false, true] {
            reset()
            setAppState(.active)
            controllerStorageMatches = pendingPromotion
            storagePromotionPending = pendingPromotion
            require(!isChatStoreOpen(), "Obsolete or transitioning stores cannot report a running session")
            completions = 0
            startChatAndActivate { completions += 1 }
            require(activations == 0 && ChatReceiver.shared.starts == 0 && completions == 1,
                    "An erased identity or pending promotion cannot be reactivated by recovery")
        }

        reset()
        commandSucceeds = false
        completions = 0
        startChatAndActivate { completions += 1 }
        require(AppChatState.shared.value == .suspended && ChatReceiver.shared.starts == 0 && completions == 1, "Rejected native activation cannot publish an active session")

        for unavailable in 0..<6 {
            reset()
            setAppState(.active)
            switch unavailable {
            case 0: chatCloseStore()
            case 1: torReady = false
            case 2: UIApplication.shared.applicationState = .background
            case 3: AppSheetState.shared.scenePhaseActive = false
            case 4: ChatModel.shared.networkInfo.online = false
            default: setAppState(.suspended)
            }
            do {
                try xauXatRequireInviteSession()
                fatalError("Unavailable sessions cannot create or revoke an invitation")
            } catch { checks += 1 }
        }
        reset()
        setAppState(.active)
        do { try xauXatRequireInviteSession(); checks += 1 }
        catch { fatalError("A resumed store with a verified route permits invite operations") }

        // These invalidations reach the production helper through its supplied
        // current-operation guard; coordinator tests exercise the real epoch,
        // foreground, network and selected-profile comparisons.
        for invalidate in 0..<4 {
            reset()
            nseStateGroupDefault.value = .active
            completions = 0
            var current = true
            startChatAndActivate(ifAllowed: {
                current && xauXatRecoverySessionState() == .suspended
            }) { completions += 1 }
            require(activations == 0 && nseWaiter != nil, "Activation must wait for the active extension")
            switch invalidate {
            case 0: current = false
            case 1: setAppState(.suspended)
            case 2: setAppState(.stopped)
            default:
                kcDecoyPassword.value = "TEST_PIN"
                ChatModel.shared.contentViewAccessAuthenticated = false
            }
            nseWaiter!(false)
            require(activations == 0 && completions == 1, "A late NSE callback cannot activate a stale, stopped or protected session and cannot strand its waiter")
            require(nseStateGroupDefault.value == .active, "A stale NSE timeout must not rewrite the newer extension state")
        }
        reset()
        nseStateGroupDefault.value = .active
        completions = 0
        startChatAndActivate(ifAllowed: { true }) { completions += 1 }
        nseWaiter!(true)
        require(activations == 1 && completions == 1, "A current NSE callback must activate exactly once")
        reset()
        nseStateGroupDefault.value = .active
        completions = 0
        startChatAndActivate(ifAllowed: { true }) { completions += 1 }
        nseWaiter!(false)
        require(activations == 1 && completions == 1 && nseStateGroupDefault.value == .suspended, "A current NSE timeout must retain the existing bounded activation fallback")
        // A duplicate callback must neither resume a checked continuation twice
        // nor mistake a newer activation for its own operation.
        setAppState(.activating)
        nseStateGroupDefault.value = .active
        nseWaiter!(false)
        require(activations == 1 && completions == 1 && nseStateGroupDefault.value == .active, "Completed activation callbacks must be idempotent and leave newer NSE state alone")
        print("Production activation regression checks passed: \(checks)")
    }
}
