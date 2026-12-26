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
    /// Runs while the request is in flight.
    static var inFlight: (() async -> Void)?
    private static var active = 0

    static func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 20) async throws -> Int {
        requests.append((path, body))
        overlapped = overlapped || active > 0
        active += 1
        defer { active -= 1 }
        let hook = inFlight
        inFlight = nil
        await hook?()
        if Task.isCancelled { cancelled += 1 }
        return try answer.get()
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

/// Lets queued main actor work finish.
@MainActor private func settle() async {
    for _ in 0..<30 { await Task.yield() }
}

private let token = Data((0..<32).map { UInt8($0 * 8 + 3) })
private let tokenText = token.map { String(format: "%02x", $0) }.joined()

/// A manager in the state after a launch: the primary profile is open and runs
/// in Instant mode, and nothing is stored.
@MainActor private func launch() -> XauXatCallWakeManager {
    for scope in [XauXatStorageScope.primary, .decoy] { xauXatRemoveCallWakeState(scope) }
    setXauXatStorageScope(.primary)
    storageRefusesWrites = false
    ChatModel.shared.chatRunning = true
    ChatModel.shared.notificationMode = .off
    modeIntent = .instant
    promotionPending = false
    CallController.enabled = true
    pushEnvironment = .production
    XauXatCallWakeClient.onion = "configured"
    XauXatCallWakeClient.requests = []
    XauXatCallWakeClient.cancelled = 0
    XauXatCallWakeClient.answer = .success(204)
    XauXatCallWakeClient.inFlight = nil
    return XauXatCallWakeManager()
}

@MainActor private var paths: [String] { XauXatCallWakeClient.requests.map(\.path) }
private let register = "/v1/register"
private let forget = "/v1/forget"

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
        check(!XauXatCallWakeClient.overlapped, "requests never overlap")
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
        await settle()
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
