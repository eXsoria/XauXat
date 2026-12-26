// Runs the production XauXatCallWakeManager against a controlled service.

import CryptoKit
import Foundation

enum NotificationsMode { case off, periodic, instant }
enum PushEnvironment { case development, production }
var pushEnvironment = PushEnvironment.production

@MainActor final class ChatModel {
    static let shared = ChatModel()
    var chatRunning: Bool? = true
    var notificationMode = NotificationsMode.off
    var chats: [Chat] = []
}

struct Chat { var chatInfo: ChatInfo }
enum ChatInfo { case direct(contact: Contact), local }
struct Contact {
    struct Connection { var agentConnId: String }
    var number: Int
    var ready = true
    var active = true
    var id: String { "@\(number)" }
    var activeConn: Connection? { Connection(agentConnId: "conn\(number)") }
}

private var storeOpen = true
func isChatStoreOpen() -> Bool { storeOpen }
private var callsWithdrawn: Set<String> = []
func xauXatContactInvitePermissions(_ contact: Contact) -> (messages: Bool, calls: Bool) {
    (true, !callsWithdrawn.contains(contact.id))
}

/// The core's side of the ring key command.
@MainActor private enum Core {
    static var sent: [(chatId: String, ringKey: String)] = []
    static var refuses: Set<String> = []
    static var active: Set<String> = []
    static var overlapped = false
    /// Runs while the command is in flight.
    static var inFlight: (() async -> Void)?
}

@MainActor func apiSendCallRingKey(_ contact: Contact, _ ringKey: String) async throws {
    Core.sent.append((contact.id, ringKey))
    Core.overlapped = Core.overlapped || !Core.active.insert(contact.id).inserted
    defer { Core.active.remove(contact.id) }
    let hook = Core.inFlight
    Core.inFlight = nil
    await hook?()
    await Task.yield()
    if Core.refuses.contains(contact.id) { throw CancellationError() }
}

private var modeIntent: NotificationsMode? = .instant
func xauXatNotificationModeIntent() -> NotificationsMode? { modeIntent }
private var promotionPending = false
func xauXatStoragePromotionPending() -> Bool { promotionPending }

enum CallController {
    static var enabled = true
    static func useCallKit() -> Bool { enabled }
}

@MainActor enum XauXatCallWakeClient {
    static var onion: String?
    static var requests: [(path: String, body: [String: Any])] = []
    static var cancelled = 0
    static var overlapped = false
    /// What the service answers: a 2xx status or a failure.
    static var answer: Result<Int, XauXatCallWakeFailure> = .success(204)
    /// Runs while the next register or forget request is in flight.
    static var inFlight: (() async -> Void)?
    /// The same for requests about caps.
    static var capAnswer: (String) -> Result<Int, XauXatCallWakeFailure> = { _ in .success(204) }
    static var capInFlight: (() async -> Void)?
    private static var active = 0

    static func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 20) async throws -> Int {
        requests.append((path, body))
        overlapped = overlapped || active > 0
        active += 1
        defer { active -= 1 }
        let aboutCap = path.hasPrefix("/v1/cap/")
        let hook = aboutCap ? capInFlight : inFlight
        if aboutCap { capInFlight = nil } else { inFlight = nil }
        await hook?()
        if Task.isCancelled { cancelled += 1 }
        return try (aboutCap ? capAnswer(path) : answer).get()
    }
}

/// Blocks until the main actor has run `body`.
private func onMainActor(_ body: @escaping @MainActor () async -> Void) {
    var done = false
    Task { @MainActor in
        await body()
        done = true
    }
    while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
}

/// Lets queued main actor work finish. Hooks that run in flight have to end
/// before the check that waits for them does.
@MainActor private func settle(turns: Int = 400) async {
    for _ in 0..<turns { await Task.yield() }
}

private let token = Data((0..<32).map { UInt8($0 * 8 + 3) })
private let tokenText = token.map { String(format: "%02x", $0) }.joined()

/// A manager in the state after a launch: the primary profile is open and runs
/// in Instant mode, nothing is stored and the service refuses requests about caps.
@MainActor private func launch() -> XauXatCallWakeManager {
    for scope in [XauXatStorageScope.primary, .decoy] { xauXatRemoveCallWakeState(scope) }
    setXauXatStorageScope(.primary)
    storageRefusesWrites = false
    ChatModel.shared.chatRunning = true
    ChatModel.shared.notificationMode = .off
    ChatModel.shared.chats = []
    storeOpen = true
    callsWithdrawn = []
    Core.sent = []
    Core.refuses = []
    Core.inFlight = nil
    modeIntent = .instant
    promotionPending = false
    CallController.enabled = true
    pushEnvironment = .production
    XauXatCallWakeClient.onion = "configured"
    XauXatCallWakeClient.requests = []
    XauXatCallWakeClient.cancelled = 0
    XauXatCallWakeClient.answer = .success(204)
    XauXatCallWakeClient.inFlight = nil
    XauXatCallWakeClient.capAnswer = { _ in .failure(.status(429, "rate_limited")) }
    XauXatCallWakeClient.capInFlight = nil
    return XauXatCallWakeManager()
}

@MainActor private var allPaths: [String] { XauXatCallWakeClient.requests.map(\.path) }
/// Requests about the registration only.
@MainActor private var paths: [String] { allPaths.filter { !$0.hasPrefix("/v1/cap/") } }
@MainActor private var capPaths: [String] { allPaths.filter { $0.hasPrefix("/v1/cap/") } }
private let register = "/v1/register"
private let forget = "/v1/forget"
private let addCap = "/v1/cap/add"
private let removeCap = "/v1/cap/remove"

func managerChecks() {
    onMainActor {
        await requestChecks()
        await triggerChecks()
        await failureChecks()
        await coalescingChecks()
        await staleResultChecks()
        await stoppedChecks()
        await lostResponseChecks()
        await foregroundChecks()
        await announcementChecks()
        await announcementLimitChecks()
        await announcementRaceChecks()
        await permissionChecks()
        await capRequestChecks()
        await capTriggerChecks()
        await capRefusalChecks()
        await capRepairChecks()
        await capRaceChecks()
        await contactRemovalChecks()
        check(!XauXatCallWakeClient.overlapped, "requests never overlap")
        check(!Core.overlapped, "a contact is never announced to twice at once")
    }
}

@MainActor private func requestChecks() async {
    var manager = launch()
    XauXatCallWakeClient.answer = .success(201)
    xauXatCallWakeUpdate { $0.pendingRemovals = ["old"] }
    let before = Int64(Date().timeIntervalSince1970)
    manager.pushTokenUpdated(token)
    await settle()
    let state = xauXatCallWakeState()
    let body = XauXatCallWakeClient.requests.first?.body ?? [:]
    check(paths == [register], "a token is registered once")
    check(Set(body.keys) == ["reg_key", "token", "env", "ts", "sig"], "register fields")
    check(body["token"] as? String == tokenText && body["env"] as? String == "production", "token is lowercase hex")
    let ts = body["ts"] as? Int64 ?? 0
    check(ts >= before && ts <= before + 5, "register carries the current time")
    if let privateKey = state.registrationKey, let publicKey = XauXatCallWake.publicKey(privateKey: privateKey),
       let signature = (body["sig"] as? String).flatMap({ XauXatCallWake.data(b64url: $0) }) {
        check(body["reg_key"] as? String == XauXatCallWake.b64url(publicKey), "register sends the stored key")
        let message = XauXatCallWake.registerMessage(
            reg: XauXatCallWake.id(publicKey: publicKey), token: tokenText, env: "production", ts: ts)
        let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        check(key?.isValidSignature(signature, for: message) == true, "register is signed with the stored key")
    } else {
        check(false, "register needs a stored key and a signature")
    }
    check(state.registration?.token == tokenText && state.registration?.environment == "production", "registration is stored")
    check(state.pendingRemovals.isEmpty, "201 marks the registration as created")

    manager = launch()
    xauXatCallWakeUpdate { $0.pendingRemovals = ["old"] }
    manager.pushTokenUpdated(token)
    await settle()
    check(xauXatCallWakeState().pendingRemovals == ["old"], "204 keeps what the service still holds")

    manager = launch()
    pushEnvironment = .development
    manager.pushTokenUpdated(token)
    await settle()
    check(XauXatCallWakeClient.requests.first?.body["env"] as? String == "sandbox", "a development build is sandbox")

    manager = launch()
    modeIntent = .off
    manager.pushTokenUpdated(token)
    await settle()
    let forgotten = XauXatCallWakeClient.requests.first
    check(paths == [forget] && forgotten?.body.count == 1 && forgotten?.body["token"] as? String == tokenText, "forget sends only the token")
    check(xauXatCallWakeState().registrationKey == nil, "forget creates no key")
}

@MainActor private func triggerChecks() async {
    var manager = launch()
    manager.reconcile()
    await settle()
    check(paths.isEmpty, "nothing is sent before there is a token")
    manager.pushTokenUpdated(token)
    await settle()
    manager.reconcile()
    await settle()
    check(paths == [register], "a confirmed registration is not repeated")
    modeIntent = .periodic
    manager.reconcile()
    await settle()
    check(paths == [register, forget] && xauXatCallWakeState().registration == nil, "leaving Instant forgets the token")
    manager.reconcile()
    await settle()
    check(paths.count == 2, "a confirmed forget is not repeated")
    modeIntent = nil
    ChatModel.shared.notificationMode = .instant
    manager.reconcile()
    await settle()
    check(paths == [register, forget, register], "without a saved choice the current mode counts")
    CallController.enabled = false
    manager.callKitChanged()
    await settle()
    check(paths.last == forget && paths.count == 4, "turning CallKit off forgets the token")
    CallController.enabled = true
    manager.callKitChanged()
    await settle()
    check(paths.last == register && paths.count == 5, "turning CallKit on registers again")

    setXauXatStorageScope(.decoy)
    manager.scopeChanged()
    await settle()
    check(paths.last == forget && paths.count == 6, "the decoy profile forgets the token")
    check(xauXatCallWakeState() == XauXatCallWakeState(), "the decoy profile stores nothing")
    setXauXatStorageScope(.primary)
    manager.scopeChanged()
    await settle()
    check(paths.last == register && paths.count == 7, "the primary profile registers again")

    let key = xauXatCallWakeState().registrationKey
    xauXatCallWakeUpdate { _ = $0.outgoingKey(chatId: "@1") }
    manager.databaseReplaced()
    await settle()
    let fresh = xauXatCallWakeState()
    check(paths.last == register && paths.count == 8, "a replaced database registers again")
    check(fresh.registrationKey != nil && fresh.registrationKey != key && fresh.outgoing.isEmpty, "no key survives a replaced database")

    manager.pushTokenUpdated(nil)
    await settle()
    check(paths.count == 8, "nothing is sent for an invalidated token")

    manager = launch()
    XauXatCallWakeClient.onion = nil
    manager.pushTokenUpdated(token)
    await settle()
    check(paths.isEmpty && xauXatCallWakeState() == XauXatCallWakeState(), "an unconfigured build does nothing")
}

@MainActor private func failureChecks() async {
    for failure in [XauXatCallWakeFailure.torUnavailable, .transport, .status(400, "stale"), .status(503, "full")] {
        let manager = launch()
        XauXatCallWakeClient.answer = .failure(failure)
        manager.pushTokenUpdated(token)
        await settle()
        check(paths == [register] && xauXatCallWakeState().registration == nil, "a failure is not retried by itself")
        XauXatCallWakeClient.answer = .success(204)
        manager.reconcile()
        await settle()
        check(paths == [register, register] && xauXatCallWakeState().registration != nil, "the next event tries again")
    }

    var manager = launch()
    manager.pushTokenUpdated(token)
    await settle()
    let registered = xauXatCallWakeState()
    modeIntent = .off
    XauXatCallWakeClient.answer = .failure(.transport)
    manager.reconcile()
    await settle()
    check(xauXatCallWakeState() == registered, "a failed forget leaves the state untouched")
    manager.reconcile()
    await settle()
    check(paths == [register, forget, forget], "a failed forget is sent again by the next event")
    modeIntent = .instant
    XauXatCallWakeClient.answer = .success(201)
    manager.reconcile()
    await settle()
    check(paths == [register, forget, forget, register], "after a forget that may have arrived, the registration is confirmed again")

    manager = launch()
    storageRefusesWrites = true
    manager.pushTokenUpdated(token)
    await settle()
    check(paths.isEmpty, "a key that was not saved is never used")
    storageRefusesWrites = false
    manager.reconcile()
    await settle()
    check(paths == [register], "the key is used once it is saved")
}

@MainActor private func coalescingChecks() async {
    let manager = launch()
    XauXatCallWakeClient.answer = .failure(.transport)
    XauXatCallWakeClient.inFlight = {
        for _ in 0..<5 { manager.reconcile() }
        await settle(turns: 100)
        check(paths.count == 1, "nothing is sent while a request is in flight")
    }
    manager.pushTokenUpdated(token)
    await settle()
    await settle()
    check(paths == [register, register], "events during a request cause one more pass")
}

@MainActor private func staleResultChecks() async {
    var manager = launch()
    XauXatCallWakeClient.inFlight = {
        setXauXatStorageScope(.decoy)
        manager.scopeChanged()
    }
    manager.pushTokenUpdated(token)
    await settle()
    check(paths == [register, forget], "a profile change during a request is followed up")
    check(xauXatCallWakeState() == XauXatCallWakeState(), "the result is not written to the other profile")

    manager = launch()
    XauXatCallWakeClient.inFlight = {
        setXauXatStorageScope(.decoy)
        manager.scopeChanged()
        setXauXatStorageScope(.primary)
        manager.scopeChanged()
    }
    manager.pushTokenUpdated(token)
    await settle()
    check(paths == [register, register], "a result from before a profile round trip is not trusted")

    manager = launch()
    XauXatCallWakeClient.inFlight = { manager.pushTokenUpdated(Data([0xab, 0xcd])) }
    manager.pushTokenUpdated(token)
    await settle()
    check(paths == [register, register] && xauXatCallWakeState().registration?.token == "abcd", "a token change during a request is followed up")

    manager = launch()
    XauXatCallWakeClient.inFlight = { manager.databaseReplaced() }
    manager.pushTokenUpdated(token)
    await settle()
    let keys = XauXatCallWakeClient.requests.compactMap { $0.body["reg_key"] as? String }
    check(keys.count == 2 && keys[0] != keys[1], "a database replaced during a request registers a fresh key")

    // Other code removes the state together with a deleted database.
    manager = launch()
    XauXatCallWakeClient.inFlight = { xauXatRemoveCallWakeState(.primary) }
    manager.pushTokenUpdated(token)
    await settle()
    check(xauXatCallWakeState() == XauXatCallWakeState(), "a registration is not stored without its key")

    manager = launch()
    XauXatCallWakeClient.inFlight = {
        modeIntent = .off
        manager.reconcile()
    }
    manager.pushTokenUpdated(token)
    await settle()
    check(paths == [register, forget] && xauXatCallWakeState().registration == nil, "a mode change during a request is followed up")
}

@MainActor private func stoppedChecks() async {
    for prepare in [{ ChatModel.shared.chatRunning = nil }, { ChatModel.shared.chatRunning = false }, { promotionPending = true }] {
        let manager = launch()
        prepare()
        manager.pushTokenUpdated(token)
        manager.scopeChanged()
        await settle()
        check(paths.isEmpty, "no request starts while the profile is closed or being replaced")
        ChatModel.shared.chatRunning = true
        promotionPending = false
        manager.reconcile()
        await settle()
        check(paths == [register], "the pass that was skipped runs after the chat starts")
    }

    let manager = launch()
    XauXatCallWakeClient.inFlight = {
        ChatModel.shared.chatRunning = false
        manager.chatStopped()
    }
    manager.pushTokenUpdated(token)
    await settle()
    check(XauXatCallWakeClient.cancelled == 1, "stopping the chat cancels the request in flight")
    check(paths == [register] && xauXatCallWakeState().registration == nil, "the result of a cancelled request is discarded")
    ChatModel.shared.chatRunning = true
    manager.reconcile()
    await settle()
    check(paths == [register, register] && xauXatCallWakeState().registration != nil, "the registration is confirmed after a restart")
}

private let peer = XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey())!
private let peerCap = XauXatCallWake.id(publicKey: peer)
@MainActor private var peerRegistered: Bool? { xauXatCallWakeState().incoming[peerCap]?.registered }

/// A launch whose registration is confirmed and whose service holds one cap.
@MainActor private func launchRegistered() async -> XauXatCallWakeManager {
    let manager = launch()
    XauXatCallWakeClient.answer = .success(201)
    manager.pushTokenUpdated(token)
    await settle()
    xauXatCallWakeUpdate {
        _ = $0.acceptPeerKey(chatId: "@1", ringKey: peer)
        $0.incoming[peerCap]!.registered = true
        $0.pendingRemovals = ["old"]
    }
    XauXatCallWakeClient.answer = .success(204)
    XauXatCallWakeClient.requests = []
    return manager
}

@MainActor private func visitDecoy(_ manager: XauXatCallWakeManager) async {
    setXauXatStorageScope(.decoy)
    manager.scopeChanged()
    await settle()
    setXauXatStorageScope(.primary)
}

@MainActor private func lostResponseChecks() async {
    // The decoy's forget deleted the registration, so the next register creates
    // one. Its answer is lost and the service says 204 from then on.
    var manager = await launchRegistered()
    await visitDecoy(manager)
    XauXatCallWakeClient.answer = .failure(.transport)
    manager.scopeChanged()
    await settle()
    check(peerRegistered == true, "a lost answer changes no cap yet")
    XauXatCallWakeClient.answer = .success(204)
    manager.reconcile()
    await settle()
    check(paths == [forget, register, register] && peerRegistered == false, "response lost: every cap is sent again")
    manager.reconcile()
    await settle()
    check(paths.count == 3, "the repaired registration is confirmed")

    manager = await launchRegistered()
    await visitDecoy(manager)
    XauXatCallWakeClient.answer = .success(201)
    XauXatCallWakeClient.inFlight = {
        ChatModel.shared.chatRunning = false
        manager.chatStopped()
    }
    manager.scopeChanged()
    await settle()
    ChatModel.shared.chatRunning = true
    XauXatCallWakeClient.answer = .success(204)
    manager.reconcile()
    await settle()
    check(paths == [forget, register, register] && peerRegistered == false, "chat stopped: every cap is sent again")

    manager = await launchRegistered()
    manager.scopeChanged()
    await settle()
    check(paths == [register] && peerRegistered == true, "a normal refresh keeps the caps")
    XauXatCallWakeClient.answer = .failure(.transport)
    manager.scopeChanged()
    await settle()
    XauXatCallWakeClient.answer = .success(204)
    manager.reconcile()
    await settle()
    check(peerRegistered == false && xauXatCallWakeState().pendingRemovals == ["old"], "a lost 204 keeps the pending removals")

    manager = await launchRegistered()
    XauXatCallWakeClient.answer = .success(201)
    XauXatCallWakeClient.inFlight = { storageRefusesWrites = true }
    manager.scopeChanged()
    await settle()
    check(paths == [register] && peerRegistered == true, "the result of a 201 could not be saved")
    storageRefusesWrites = false
    XauXatCallWakeClient.answer = .success(204)
    manager.reconcile()
    await settle()
    check(paths == [register, register] && peerRegistered == false, "the next pass repairs a 201 that was not saved")

    manager = await launchRegistered()
    storageRefusesWrites = true
    manager.scopeChanged()
    await settle()
    check(paths.isEmpty, "nothing is sent if the attempt cannot be marked")
    storageRefusesWrites = false
}

@MainActor private func foregroundChecks() async {
    let manager = launch()
    XauXatCallWakeClient.answer = .failure(.transport)
    manager.pushTokenUpdated(token)
    await settle()
    manager.returnedToForeground()
    await settle()
    check(paths.count == 1, "becoming active without leaving the foreground sends nothing")
    manager.enteredBackground()
    await settle()
    check(paths.count == 1, "entering the background sends nothing")
    for _ in 0..<3 {
        manager.returnedToForeground()
        await settle()
    }
    check(paths == [register, register], "each return to the foreground tries once")
    XauXatCallWakeClient.answer = .success(204)
    manager.enteredBackground()
    manager.returnedToForeground()
    await settle()
    check(paths.count == 3 && xauXatCallWakeState().registration != nil, "the next return tries again")
    manager.enteredBackground()
    manager.returnedToForeground()
    await settle()
    check(paths.count == 3, "a confirmed registration is not repeated on return")
}

@MainActor private func setContacts(_ numbers: Int...) {
    ChatModel.shared.chats = [Chat(chatInfo: .local)] + numbers.map { Chat(chatInfo: .direct(contact: Contact(number: $0))) }
}

@MainActor private var announced: [String] { Core.sent.map(\.chatId) }

@MainActor private func announcementChecks() async {
    // Announcing is about ringing the contact, not about this device being rung.
    var manager = launch()
    modeIntent = .off
    CallController.enabled = false
    manager.contactReady(Contact(number: 1))
    await settle()
    let outgoing = xauXatCallWakeState().outgoing["@1"]
    check(announced == ["@1"], "a ready contact is announced to without a token, Instant mode or CallKit")
    if let outgoing, let publicKey = XauXatCallWake.publicKey(privateKey: outgoing.privateKey) {
        check(Core.sent.first?.ringKey == XauXatCallWake.b64url(publicKey), "only the public key is sent")
        check(outgoing.announcedAt.map { abs($0.timeIntervalSinceNow) < 5 } == true, "the announcement is dated")
    } else {
        check(false, "an announced key is stored")
    }
    manager.contactReady(Contact(number: 1))
    manager.reconcile()
    await settle()
    check(announced.count == 1, "an announced contact stays quiet")
    check(allPaths.isEmpty, "announcing sends nothing to the service")

    let refusals: [(String, Contact, @MainActor () -> Void)] = [
        ("a contact that is not ready", Contact(number: 1, ready: false), {}),
        ("a deleted contact", Contact(number: 1, active: false), {}),
        ("a contact without call permission", Contact(number: 1), { callsWithdrawn = ["@1"] }),
        ("an unconfigured build", Contact(number: 1), { XauXatCallWakeClient.onion = nil }),
        ("the decoy profile", Contact(number: 1), { setXauXatStorageScope(.decoy) }),
        ("a stopped chat", Contact(number: 1), { ChatModel.shared.chatRunning = false }),
        ("a pending promotion", Contact(number: 1), { promotionPending = true }),
        ("a suspended core", Contact(number: 1), { storeOpen = false }),
        ("a key that was not saved", Contact(number: 1), { storageRefusesWrites = true }),
    ]
    for (name, contact, prepare) in refusals {
        manager = launch()
        prepare()
        ChatModel.shared.chats = [Chat(chatInfo: .direct(contact: contact))]
        manager.contactReady(contact)
        manager.reconcile()
        await settle()
        check(Core.sent.isEmpty && xauXatCallWakeState().outgoing.isEmpty, "nothing is announced: \(name)")
    }

    manager = launch()
    setContacts(1)
    let now = Date()
    xauXatCallWakeUpdate {
        _ = $0.outgoingKey(chatId: "@1")
        $0.outgoing["@1"]!.announcedAt = now.addingTimeInterval(-86_500)
        $0.outgoing["@1"]!.unknownAt = now.addingTimeInterval(-60)
    }
    manager.reconcile()
    await settle()
    check(announced == ["@1"], "a key the service did not know is announced again after a day")
    manager.reconcile()
    await settle()
    check(announced.count == 1, "and only once")

    // The key is saved but the date of its announcement is not.
    manager = launch()
    setContacts(1)
    Core.inFlight = { storageRefusesWrites = true }
    manager.reconcile()
    await settle()
    manager.reconcile()
    await settle()
    check(announced.count == 1, "an announcement that could not be dated is not repeated by this process")
}

@MainActor private func announcementLimitChecks() async {
    let manager = launch()
    ChatModel.shared.chats = (1...25).map { Chat(chatInfo: .direct(contact: Contact(number: $0))) }
    Core.refuses = ["@1", "@2", "@3"]
    manager.reconcile()
    await settle()
    check(announced == (1...20).map { "@\($0)" }, "a pass makes at most 20 attempts")
    check((1...3).allSatisfy { xauXatCallWakeState().outgoing["@\($0)"]?.announcedAt == nil }, "a failed announcement is not dated")
    manager.reconcile()
    await settle()
    check(announced.count == 25 && announced.suffix(5) == (21...25).map { "@\($0)" }, "failures do not take the place of others")
    manager.reconcile()
    manager.contactReady(Contact(number: 1))
    await settle()
    check(announced.count == 25, "a failed contact is not tried again")
    let key = Core.sent.first?.ringKey
    Core.refuses = []
    manager.scopeChanged()
    await settle()
    check(announced.suffix(3) == ["@1", "@2", "@3"] && announced.count == 28, "a failed contact is tried again after a profile change")
    check(key != nil && Core.sent.last { $0.chatId == "@1" }?.ringKey == key, "with the same key")

    let suspended = launch()
    setContacts(1)
    Core.refuses = ["@1"]
    Core.inFlight = { storeOpen = false }
    suspended.reconcile()
    await settle()
    storeOpen = true
    Core.refuses = []
    suspended.reconcile()
    await settle()
    check(announced == ["@1", "@1"], "an announcement cut off by suspension is tried again")

    let replaced = launch()
    setContacts(1)
    Core.refuses = ["@1"]
    replaced.reconcile()
    await settle()
    replaced.databaseReplaced()
    await settle()
    check(announced == ["@1", "@1"], "a replaced database starts afresh")
}

@MainActor private func announcementRaceChecks() async {
    var manager = launch()
    setContacts(1, 2)
    Core.inFlight = {
        manager.reconcile()
        manager.contactReady(Contact(number: 1))
        await settle(turns: 100)
        check(announced == ["@1", "@2"], "a contact being announced to is skipped")
    }
    manager.contactReady(Contact(number: 1))
    await settle()
    check(announced == ["@1", "@2"] && xauXatCallWakeState().outgoing.values.allSatisfy { $0.announcedAt != nil },
          "both contacts are announced to once")

    manager = launch()
    Core.inFlight = {
        setXauXatStorageScope(.decoy)
        manager.scopeChanged()
    }
    manager.contactReady(Contact(number: 1))
    await settle()
    check(xauXatCallWakeState() == XauXatCallWakeState(), "an announcement is not dated in another profile")
    setXauXatStorageScope(.primary)
    check(xauXatCallWakeState().outgoing["@1"]?.announcedAt == nil, "nor after its profile was left")

    manager = launch()
    Core.inFlight = {
        setXauXatStorageScope(.decoy)
        manager.scopeChanged()
        setXauXatStorageScope(.primary)
        manager.scopeChanged()
    }
    manager.contactReady(Contact(number: 1))
    await settle()
    check(xauXatCallWakeState().outgoing["@1"]?.announcedAt == nil, "nor after a profile round trip")

    manager = launch()
    Core.inFlight = { manager.contactRemoved(chatId: "@1", scope: .primary) }
    manager.contactReady(Contact(number: 1))
    await settle()
    check(xauXatCallWakeState().outgoing.isEmpty, "a contact removed meanwhile stays removed")

    manager = launch()
    setContacts(1, 2)
    Core.inFlight = {
        ChatModel.shared.chatRunning = false
        manager.chatStopped()
    }
    manager.reconcile()
    await settle()
    check(announced == ["@1"], "stopping the chat ends the announcements")

    // The contacts listed before a stop may belong to a profile that is gone.
    manager = launch()
    setContacts(1, 2)
    Core.inFlight = { manager.chatStopped() }
    manager.reconcile()
    await settle()
    check(announced == ["@1"], "also if the chat runs again at once")
}

@MainActor private func permissionChecks() async {
    for scope in [XauXatStorageScope.primary, .decoy] {
        let manager = launch()
        setXauXatStorageScope(scope)
        setContacts(1)
        xauXatCallWakeUpdate { state in
            for (chatId, key) in [("@1", peer), ("@2", otherPeer)] {
                _ = state.outgoingKey(chatId: chatId)
                state.outgoing[chatId]!.announcedAt = Date()
                _ = state.acceptPeerKey(chatId: chatId, ringKey: key)
            }
        }
        manager.reconcile()
        await settle()
        check(xauXatCallWakeState().incoming.count == 2, "permitted contacts keep their keys")
        callsWithdrawn = ["@1", "@2"]
        manager.reconcile()
        await settle()
        let state = xauXatCallWakeState()
        check(state.outgoing["@1"] == nil && state.incoming[peerCap] == nil && state.pendingRemovals == [peerCap],
              "withdrawing the call permission removes the contact's keys without a token")
        check(state.outgoing["@2"] != nil && state.incoming[otherCap] != nil, "contacts that are not listed are left alone")
    }
}

private let otherPeer = XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey())!
private let otherCap = XauXatCallWake.id(publicKey: otherPeer)

/// A launch whose registration is confirmed, on a service that accepts caps.
@MainActor private func launchConfirmed() async -> XauXatCallWakeManager {
    let manager = launch()
    manager.pushTokenUpdated(token)
    await settle()
    XauXatCallWakeClient.requests = []
    XauXatCallWakeClient.capAnswer = { _ in .success(204) }
    return manager
}

@MainActor private func receive(_ key: Data, from chatId: String, at now: Date = Date()) -> Bool {
    xauXatCallWakeStorePeerKey(chatId: chatId, ringKey: XauXatCallWake.b64url(key), callsAllowed: true, now: now)
}

@MainActor private func capRequestChecks() async {
    let manager = await launchConfirmed()
    check(receive(peer, from: "@1"), "a received key is stored")
    xauXatCallWakeUpdate { $0.pendingRemovals = [otherCap] }
    let before = Int64(Date().timeIntervalSince1970)
    manager.peerKeyStored()
    await settle()
    check(allPaths == [removeCap, addCap], "removals are sent before adds, without registering again")
    check(peerRegistered == true && xauXatCallWakeState().pendingRemovals.isEmpty, "both results are stored")
    guard XauXatCallWakeClient.requests.count == 2, let privateKey = xauXatCallWakeState().registrationKey,
          let publicKey = XauXatCallWake.publicKey(privateKey: privateKey),
          let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
    else { return check(false, "two requests signed with the stored key") }
    let reg = XauXatCallWake.id(publicKey: publicKey)
    let remove = XauXatCallWakeClient.requests[0].body
    let add = XauXatCallWakeClient.requests[1].body
    check(Set(remove.keys) == ["reg", "cap", "ts", "sig"], "remove fields")
    check(Set(add.keys) == ["reg", "ring_key", "ts", "sig"], "add fields")
    check(remove["reg"] as? String == reg && remove["cap"] as? String == otherCap, "remove names the registration and the cap")
    check(add["reg"] as? String == reg && add["ring_key"] as? String == XauXatCallWake.b64url(peer), "add sends the contact's key")
    func signed(_ body: [String: Any], _ message: (Int64) -> Data) -> Bool {
        guard let ts = body["ts"] as? Int64, ts >= before, ts <= before + 5,
              let signature = (body["sig"] as? String).flatMap({ XauXatCallWake.data(b64url: $0) }) else { return false }
        return verifier.isValidSignature(signature, for: message(ts))
    }
    check(signed(remove) { XauXatCallWake.capRemoveMessage(reg: reg, cap: otherCap, ts: $0) }, "remove is signed")
    check(signed(add) { XauXatCallWake.capAddMessage(reg: reg, cap: peerCap, ringKey: XauXatCallWake.b64url(peer), ts: $0) }, "add is signed")
    manager.reconcile()
    await settle()
    check(allPaths.count == 2, "nothing is sent twice")
}

@MainActor private func capTriggerChecks() async {
    // What the notification extension stored while the app was away.
    var manager = await launchConfirmed()
    check(receive(peer, from: "@1"), "the extension stores a key")
    manager.enteredBackground()
    manager.returnedToForeground()
    await settle()
    check(allPaths == [addCap] && peerRegistered == true, "returning to the foreground sends a key stored by the extension")

    manager = launch()
    XauXatCallWakeClient.capAnswer = { _ in .success(204) }
    _ = receive(peer, from: "@1")
    XauXatCallWakeClient.answer = .success(201)
    manager.pushTokenUpdated(token)
    await settle()
    check(allPaths == [register, addCap] && peerRegistered == true, "a new registration is followed by its caps")

    manager = launch()
    XauXatCallWakeClient.capAnswer = { _ in .success(204) }
    _ = receive(peer, from: "@1")
    manager.peerKeyStored()
    await settle()
    check(allPaths.isEmpty, "no cap is sent without a token")
    XauXatCallWakeClient.answer = .failure(.transport)
    manager.pushTokenUpdated(token)
    await settle()
    check(allPaths == [register] && peerRegistered == false, "no cap is sent before the registration is confirmed")

    for prepare in [{ modeIntent = .periodic }, { CallController.enabled = false }, { setXauXatStorageScope(.decoy) }] {
        manager = await launchConfirmed()
        prepare()
        _ = receive(peer, from: "@1")
        manager.callKitChanged()
        await settle()
        manager.peerKeyStored()
        await settle()
        check(allPaths == [forget] && peerRegistered == false, "a device that is not to be rung sends no cap")
    }

    manager = await launchConfirmed()
    _ = receive(peer, from: "@1")
    CallController.enabled = false
    XauXatCallWakeClient.inFlight = { storageRefusesWrites = true }
    manager.callKitChanged()
    await settle()
    check(allPaths == [forget] && xauXatCallWakeState().registration != nil, "nor if the forgotten registration could not be cleared")
    storageRefusesWrites = false

    manager = await launchConfirmed()
    _ = receive(peer, from: "@1")
    manager.peerKeyStored()
    await settle()
    check(receive(peer, from: "@1", at: Date().addingTimeInterval(3_700)), "the same key arrives again after an hour")
    manager.peerKeyStored()
    await settle()
    check(allPaths == [addCap, addCap] && peerRegistered == true, "a repeated key is sent to the service again")
}

@MainActor private func capRefusalChecks() async {
    let refusals: [(String, XauXatCallWakeFailure)] = [
        (addCap, .status(409, "cap_limit")), (addCap, .status(429, "rate_limited")), (addCap, .status(403, "bad_signature")),
        (addCap, .status(404, "not_found")), (addCap, .status(500, "internal")), (addCap, .transport), (addCap, .torUnavailable),
        (removeCap, .status(429, "rate_limited")), (removeCap, .status(404, "unknown_registration")), (removeCap, .transport),
    ]
    for (path, failure) in refusals {
        let manager = await launchConfirmed()
        setContacts(9)
        _ = receive(peer, from: "@1")
        _ = receive(otherPeer, from: "@2")
        if path == removeCap { xauXatCallWakeUpdate { $0.pendingRemovals = ["old"] } }
        XauXatCallWakeClient.capAnswer = { $0 == path ? .failure(failure) : .success(204) }
        let before = xauXatCallWakeState()
        manager.peerKeyStored()
        await settle()
        var after = xauXatCallWakeState()
        after.outgoing = [:]
        check(allPaths == [path] && after == before, "\(path) \(failure): the pass stops and changes nothing")
        check(announced == ["@9"], "\(path) \(failure): announcements still go out")
        XauXatCallWakeClient.capAnswer = { _ in .success(204) }
        manager.reconcile()
        await settle()
        let state = xauXatCallWakeState()
        check(state.pendingRemovals.isEmpty && state.incoming.values.allSatisfy(\.registered) && paths.isEmpty,
              "\(path) \(failure): the next trigger sends the rest")
    }

    let manager = await launchConfirmed()
    _ = receive(peer, from: "@1")
    xauXatCallWakeUpdate { $0.pendingRemovals = ["old"] }
    storageRefusesWrites = true
    manager.peerKeyStored()
    await settle()
    check(allPaths == [removeCap], "a result that cannot be saved is not requested over and over")
    storageRefusesWrites = false
    xauXatCallWakeUpdate { $0.pendingRemovals = [] }
    XauXatCallWakeClient.capInFlight = { storageRefusesWrites = true }
    manager.peerKeyStored()
    await settle()
    check(allPaths == [removeCap, addCap] && peerRegistered == false, "nor is an add")
    storageRefusesWrites = false
}

@MainActor private func capRepairChecks() async {
    for (path, failure) in [(addCap, XauXatCallWakeFailure.status(404, "unknown_registration")), (removeCap, .status(403, "bad_signature"))] {
        func prepare() async -> XauXatCallWakeManager {
            let manager = await launchConfirmed()
            _ = receive(otherPeer, from: "@2")
            manager.peerKeyStored()
            await settle()
            _ = receive(peer, from: "@1")
            if path == removeCap { xauXatCallWakeUpdate { $0.pendingRemovals = ["old"] } }
            XauXatCallWakeClient.requests = []
            return manager
        }
        var manager = await prepare()
        XauXatCallWakeClient.answer = .success(201)
        XauXatCallWakeClient.capAnswer = { _ in paths.isEmpty ? .failure(failure) : .success(204) }
        manager.peerKeyStored()
        await settle()
        let state = xauXatCallWakeState()
        check(allPaths == [path, register, addCap, addCap], "\(path): a lost registration is made again and gets every cap")
        check(state.registration != nil && state.pendingRemovals.isEmpty && state.incoming.values.allSatisfy(\.registered),
              "\(path): the repair is complete")

        manager = await prepare()
        XauXatCallWakeClient.answer = .success(204)
        XauXatCallWakeClient.capAnswer = { _ in .failure(failure) }
        manager.peerKeyStored()
        await settle()
        check(allPaths == [path, register, path], "\(path): a service that keeps refusing is asked once more")
        manager.reconcile()
        await settle()
        check(allPaths == [path, register, path, path, register, path], "\(path): each trigger allows one repair")
        XauXatCallWakeClient.capAnswer = { _ in .success(204) }
        manager.reconcile()
        await settle()
        check(xauXatCallWakeState().incoming.values.allSatisfy(\.registered) && xauXatCallWakeState().pendingRemovals.isEmpty,
              "\(path): it recovers with the service")
    }
}

@MainActor private func capRaceChecks() async {
    // Each change happens while the add of @1's first key is in flight.
    func duringAdd(_ change: @escaping @MainActor (XauXatCallWakeManager) -> Void) async -> XauXatCallWakeState {
        let manager = await launchConfirmed()
        _ = receive(peer, from: "@1", at: Date().addingTimeInterval(-7_200))
        XauXatCallWakeClient.capInFlight = {
            // Later requests fail, so that only the first result can be written.
            XauXatCallWakeClient.capAnswer = { _ in capPaths.count == 1 ? .success(204) : .failure(.transport) }
            change(manager)
        }
        manager.peerKeyStored()
        await settle()
        return xauXatCallWakeState()
    }

    var state = await duringAdd { _ in _ = receive(otherPeer, from: "@1") }
    check(state.incoming.count == 1 && state.incoming[otherCap]?.registered == false && state.pendingRemovals == [peerCap],
          "a key replaced meanwhile is removed and the new one is still to be sent")
    check(allPaths == [addCap, removeCap], "the removal comes next")

    state = await duringAdd { _ in _ = receive(peer, from: "@2") }
    check(state.incoming[peerCap]?.chatId == "@2" && state.incoming[peerCap]?.registered == false, "a result for another contact is not written")

    state = await duringAdd { _ in _ = receive(peer, from: "@1") }
    check(state.incoming[peerCap]?.registered == false, "a key received again meanwhile is sent again")

    state = await duringAdd { $0.contactRemoved(chatId: "@1", scope: .primary) }
    check(state.incoming.isEmpty && state.pendingRemovals == [peerCap], "a contact removed meanwhile is removed from the service")

    state = await duringAdd { $0.pushTokenUpdated(Data([0xab, 0xcd])) }
    check(state.incoming[peerCap]?.registered == false && paths == [register], "a result for the previous token is not written")

    state = await duringAdd { manager in
        setXauXatStorageScope(.decoy)
        manager.scopeChanged()
        setXauXatStorageScope(.primary)
        manager.scopeChanged()
    }
    check(state.incoming[peerCap]?.registered == false, "a result from before a profile round trip is not written")

    state = await duringAdd { _ in xauXatRemoveCallWakeState(.primary) }
    check(state == XauXatCallWakeState(), "nothing is written to a removed state")

    state = await duringAdd { manager in
        ChatModel.shared.chatRunning = false
        manager.chatStopped()
    }
    check(state.incoming[peerCap]?.registered == false && allPaths == [addCap], "stopping the chat ends the sync")

    state = await duringAdd { manager in
        _ = receive(otherPeer, from: "@2")
        modeIntent = .off
        manager.reconcile()
    }
    check(allPaths == [addCap, forget] && state.registration == nil, "leaving Instant ends a sync")

    // The answer to a removal arrives after the contact sent the key again.
    let manager = await launchConfirmed()
    xauXatCallWakeUpdate { $0.pendingRemovals = [peerCap] }
    XauXatCallWakeClient.capInFlight = { _ = receive(peer, from: "@1") }
    manager.reconcile()
    await settle()
    check(allPaths == [removeCap, addCap] && peerRegistered == true, "a key sent again during its removal is added after it")
}

@MainActor private func contactRemovalChecks() async {
    let manager = await launchConfirmed()
    _ = receive(peer, from: "@1")
    _ = receive(otherPeer, from: "@2")
    xauXatCallWakeUpdate { _ = $0.outgoingKey(chatId: "@1") }
    manager.peerKeyStored()
    await settle()
    XauXatCallWakeClient.requests = []

    manager.contactRemoved(chatId: "@1", scope: .decoy)
    await settle()
    check(xauXatCallWakeState().incoming.count == 2 && allPaths.isEmpty, "a contact deleted in another profile is not this one's")
    manager.contactRemoved(chatId: "@1", scope: .primary)
    await settle()
    let state = xauXatCallWakeState()
    check(state.outgoing.isEmpty && Array(state.incoming.keys) == [otherCap], "a deleted contact loses its keys")
    check(allPaths == [removeCap] && XauXatCallWakeClient.requests.first?.body["cap"] as? String == peerCap && state.pendingRemovals.isEmpty,
          "its cap is removed from the service")
}
