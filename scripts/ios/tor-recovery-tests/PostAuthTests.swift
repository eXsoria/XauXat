import Foundation

typealias Recovery = XauXatConnectionRecoveryManager
enum StorageScope { case primary, decoy }
var storageScope = StorageScope.primary
func xauXatStorageScope() -> StorageScope { storageScope }
var registrationResumes = 0
func resumePendingNotificationRegistration() { registrationResumes += 1 }
func xauXatRequiresUnlockBeforeInitialization() -> Bool { kcDecoyPassword.get() != nil }
var initializations = 0
func initChatAndMigrate(start: Bool) { precondition(!start); initializations += 1; ChatModel.shared.chatInitialized = true }

@MainActor func apiGetChatsAsync(userId: Int64) async throws -> [Int] {
    let fixture = postAuthFixture!
    fixture.reads += 1
    if let read = fixture.read { return try await read() }
    return [42]
}

@MainActor final class PostAuthFixture {
    var reads = 0
    var read: (() async throws -> [Int])?
    var events: [String] = []
    var reconnects = 0
    var failRoutes = 0
    var holdRoute = false
    var receivePending = false
    var summaryCount = 0
    var clock: TimeInterval = 100
    var held: CheckedContinuation<Void, Never>?
    lazy var manager = Recovery(dependencies: .init(
        context: {
            .init(userId: ChatModel.shared.currentUser?.userId,
                  online: ChatModel.shared.networkInfo.online,
                  active: xauXatAppIsForeground(), alternateStore: storageScope == .decoy)
        },
        ensureTor: { _ in
            self.events.append("tor")
            if self.holdRoute { await withCheckedContinuation { self.held = $0 } }
            if self.failRoutes > 0 { self.failRoutes -= 1; throw TestFailure() }
            torReady = true
            return .init(port: 19050, replaced: false)
        },
        invalidateTor: { torReady = false },
        applyTor: { self.events.append("config"); return false },
        failedRelays: {
            self.summaryCount += 1
            return self.receivePending ? [.init(userId: 1, server: "smp://private-relay.example"): 0] : [:]
        },
        reconnect: { scope in
            self.events.append("reconnect"); self.reconnects += 1
            if case .relays = scope { self.receivePending = false }
        },
        sessionState: { xauXatRecoverySessionState() },
        resumeChat: { isCurrent in
            self.events.append("resume")
            await withCheckedContinuation { continuation in
                startChatAndActivate(ifAllowed: { isCurrent() && isXauXatTorReady() }) { continuation.resume() }
            }
        },
        refreshChatList: { Task { await refreshXauXatChatList() } },
        now: { self.clock },
        retryJitter: { 1 },
        sleep: { delay in self.clock += delay; try await Task.sleep(nanoseconds: 2_000_000) }
    ))
}
@MainActor var postAuthFixture: PostAuthFixture!
@MainActor extension XauXatConnectionRecoveryManager {
    static var shared: XauXatConnectionRecoveryManager { postAuthFixture.manager }
}

@main @MainActor struct PostAuthTests {
    static var checks = 0
    static func require(_ value: Bool, _ message: String) {
        checks += 1
        precondition(value, message)
    }
    static func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        fatalError("Post-authentication recovery did not finish")
    }
    static func reset() -> PostAuthFixture {
        controllerAvailable = true; ChatModel.ok = true; torReady = false
        reopenSucceeds = true; commandSucceeds = true; setChatStoreOpen(false)
        UIApplication.shared.applicationState = .active; AppSheetState.shared.scenePhaseActive = true
        let m = ChatModel.shared
        m.previews = []; m.chatListRefreshID = nil
        m.currentUser = .init(userId: 1); m.chatInitialized = true
        m.chatRunning = true; m.ctrlInitInProgress = false; m.contentViewAccessAuthenticated = false
        m.networkInfo.online = true
        kcDecoyPassword.value = "TEST_PIN"; storageScope = .primary
        nseStateGroupDefault.value = .suspended; setAppState(.suspended)
        activations = 0; ChatReceiver.shared.starts = 0; nseWaiter = nil; initializations = 0
        let f = PostAuthFixture(); postAuthFixture = f
        return f
    }
    static func main() async throws {
        let f = reset()
        require(recoverXauXatSessionAfterAuthentication() == nil, "No route/store operation may run before the PIN authorizes the selected store")
        require(f.events.isEmpty && activations == 0 && !isChatStoreOpen(), "A locked suspended store must remain closed")
        AuthSuccessHarness().complete()
        try await until { f.reconnects == 1 && isChatStoreOpen() }
        try await until { ChatModel.shared.previews == [42] }
        require(f.reads == 1, "Unlock must read NSE previews without opening a conversation")
        require(ChatModel.shared.contentViewAccessAuthenticated && xauXatRecoverySessionState() == .running,
                "The real same-store authentication callback must leave a usable running session")
        require(f.events == ["tor", "config", "resume", "reconnect"], "PIN success must verify/apply Tor before native resume/reconnect")
        require(activations == 1 && ChatReceiver.shared.starts == 1 && initializations == 0,
                "Same-store unlock reuses the controller/profile without another initialization")
        require(storageScope == .primary && ChatModel.shared.currentUser?.userId == 1, "Unlock recovery cannot switch profile or store")
        f.manager.pause()

        // With a decoy PIN the scene callback stops at the lock, so a chat that
        // kept running is resumed from here.
        let running = reset()
        setAppState(.active); setChatStoreOpen(true); torReady = true
        registrationResumes = 0
        AuthSuccessHarness().complete()
        try await until { running.reconnects == 1 }
        require(registrationResumes == 1, "Unlocking a running session resumes registrations")
        running.manager.pause()

        for change in 0..<8 {
            let f = reset()
            ChatModel.shared.contentViewAccessAuthenticated = true
            let task = recoverXauXatSessionAfterAuthentication()
            require(task != nil, "An authorized existing suspended session is eligible for recovery")
            switch change {
            case 0: ChatModel.shared.currentUser = .init(userId: 2)
            case 1: storageScope = .decoy
            case 2: ChatModel.shared.contentViewAccessAuthenticated = false
            case 3: UIApplication.shared.applicationState = .background
            case 4: AppSheetState.shared.scenePhaseActive = false
            case 5: AppChatState.shared.set(.stopped)
            case 6: controllerAvailable = false
            default: ChatModel.shared.networkInfo.online = false
            }
            await task?.value
            require(f.events.isEmpty && activations == 0 && !isChatStoreOpen(),
                    "Queued post-auth work cannot cross identity, store, lifecycle, session or network gates")
            f.manager.pause()
        }

        for change in 0..<5 {
            let f = reset()
            f.holdRoute = true; ChatModel.shared.contentViewAccessAuthenticated = true
            let task = recoverXauXatSessionAfterAuthentication()
            try await until { f.held != nil }
            switch change {
            case 0: ChatModel.shared.currentUser = .init(userId: 2)
            case 1: storageScope = .decoy
            case 2: ChatModel.shared.contentViewAccessAuthenticated = false
            case 3: UIApplication.shared.applicationState = .background; f.manager.pause()
            default: AppSheetState.shared.scenePhaseActive = false
            }
            f.held!.resume()
            await task?.value
            require(f.events == ["tor"] && activations == 0 && !isChatStoreOpen(),
                    "A late verified route cannot reopen a stale or re-locked store")
            f.manager.pause()
        }

        let retry = reset()
        retry.failRoutes = 1; ChatModel.shared.contentViewAccessAuthenticated = true
        await recoverXauXatSessionAfterAuthentication()?.value
        try await until { retry.reconnects == 1 && ChatModel.shared.previews == [42] }
        require(retry.events == ["tor", "tor", "config", "resume", "reconnect"] && activations == 1,
                "A transient post-unlock route failure must retain incoming-only retry demand")
        retry.manager.pause()

        let incoming = reset()
        incoming.receivePending = true
        AuthSuccessHarness().complete()
        try await until { incoming.reconnects == 2 && incoming.manager.state == .idle }
        require(!incoming.receivePending && incoming.summaryCount >= 2,
                "The real unlock callback must recover stalled receive queues without an outgoing message or a new subscription event")
        require(isChatStoreOpen() && activations == 1 && ChatReceiver.shared.starts == 1 && initializations == 0,
                "Incoming-only recovery after unlock keeps the existing profile, receiver and store")
        incoming.manager.pause()

        for change in 0..<5 {
            let session = reset()
            let m = ChatModel.shared
            m.contentViewAccessAuthenticated = true
            setAppState(.active)
            setChatStoreOpen(true)
            session.read = {
                switch change {
                case 0: storageScope = .decoy
                case 1: m.currentUser = .init(userId: 2)
                case 2: m.contentViewAccessAuthenticated = false
                case 3: setChatStoreOpen(false)
                default:
                    if session.reads == 2 { return [43] }
                    m.chatListRevision &+= 1
                    m.previews = [43]
                }
                return [41]
            }
            let refreshed = await refreshXauXatChatList()
            require(change == 4 ? refreshed && m.previews == [43] && session.reads == 2 : !refreshed && m.previews.isEmpty,
                    "Old previews cannot cross stores, users, lock or closure, or overwrite a live event")
            session.manager.pause()
        }

        let cold = reset()
        controllerAvailable = false; ChatModel.shared.chatInitialized = false
        AuthSuccessHarness().complete()
        require(initializations == 1 && cold.events.isEmpty, "Deferred cold initialization remains separate from resuming an existing controller")
        cold.manager.pause()
        print("Production post-authentication recovery checks passed: \(checks)")
    }
}
