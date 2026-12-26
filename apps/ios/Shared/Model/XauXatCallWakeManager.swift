//
//  XauXatCallWakeManager.swift
//  XauXat (iOS)
//
//  Keeps the call wake service informed of this device's PushKit token: it is
//  registered while calls may ring the device and forgotten otherwise. A
//  registration carries the keys contacts may ring with. The key that rings a
//  contact is announced to it over the chat. Failures are silent and wait for the
//  next event; nothing here retries or logs.
//

import Foundation
import XauXatCore

@MainActor final class XauXatCallWakeManager {
    static let shared = XauXatCallWakeManager()

    /// The conditions a request was built for.
    private struct Target: Equatable {
        let scope: XauXatStorageScope
        let token: String
        let mode: NotificationsMode
        let callKit: Bool

        /// Whether calls may ring the device, so that it has to be registered.
        var rings: Bool { scope == .primary && mode == .instant && callKit }
    }

    /// PushKit token in lowercase hexadecimal.
    private var token: String?
    /// The conditions the service was last brought in line with by this process.
    private var confirmed: Target?
    /// Changes when results of earlier requests stop being valid. Comparing the
    /// profile alone would miss one that was left and opened again, or replaced.
    private var generation = 0
    private var operation: Task<Void, Never>?
    private var needsAnotherPass = false
    /// Whether the passes that follow one another have already repaired a lost
    /// registration. A service that keeps refusing must not keep them going.
    private var repaired = false
    /// Contacts whose announcement is in flight, by agent connection. A contact ID
    /// is reused once its contact is deleted.
    private var announcing: Set<String> = []
    /// Contacts whose announcement failed, which would otherwise take the place of
    /// others in every pass.
    private var unannounced: Set<String> = []
    /// Set in the background, so that each return to the foreground tries once.
    private var foregroundPassDue = false

    func pushTokenUpdated(_ token: Data?) {
        self.token = token.map { $0.map { String(format: "%02x", $0) }.joined() }
        invalidate()
        reconcile()
    }

    func scopeChanged() {
        unannounced = []
        invalidate()
        reconcile()
    }

    /// The keys are stored by chat ID, and another database reuses those IDs for
    /// other people.
    func databaseReplaced() {
        xauXatRemoveCallWakeState(xauXatStorageScope())
        unannounced = []
        invalidate()
        reconcile()
    }

    func callKitChanged() {
        confirmed = nil
        reconcile()
    }

    /// Profile storage may be erased or swapped once the chat has stopped, so no
    /// request may outlive it. Starting the chat reconciles again.
    func chatStopped() {
        operation?.cancel()
    }

    func enteredBackground() {
        foregroundPassDue = true
    }

    /// Tries again what failed earlier. Several callers may report the same return.
    func returnedToForeground() {
        guard foregroundPassDue else { return }
        foregroundPassDue = false
        reconcile()
    }

    /// A contact became reachable: sends it the key that rings it, unless it has it.
    func contactReady(_ contact: Contact) {
        Task { await announce(to: contact) }
    }

    /// A contact's key was stored and the service does not have it yet.
    func peerKeyStored() {
        reconcile()
    }

    /// `scope` is the profile the contact was deleted from: another one uses the
    /// same chat ID for someone else.
    func contactRemoved(chatId: String, scope: XauXatStorageScope) {
        guard scope == xauXatStorageScope() else { return }
        xauXatCallWakeUpdate { $0.removeContact(chatId: chatId) }
        reconcile()
    }

    /// Brings the service in line with the current profile, token, settings and
    /// contacts. Runs one pass at a time; calls made during a pass cause one more.
    func reconcile() {
        guard operation == nil else {
            needsAnotherPass = true
            return
        }
        operation = Task {
            await pass()
            operation = nil
            if needsAnotherPass {
                needsAnotherPass = false
                reconcile()
            } else {
                repaired = false
            }
        }
    }

    private func invalidate() {
        generation += 1
        confirmed = nil
    }

    /// The chat runs only while the profile chosen by the user is open. It is
    /// stopped throughout every deletion, replacement or promotion of storage.
    private var profileIsOpen: Bool {
        ChatModel.shared.chatRunning == true && !xauXatStoragePromotionPending()
    }

    /// Nil if nothing may be sent to the service now.
    private func currentTarget() -> Target? {
        guard !Task.isCancelled, profileIsOpen, let token else { return nil }
        return Target(
            scope: xauXatStorageScope(),
            token: token,
            mode: xauXatNotificationModeIntent() ?? ChatModel.shared.notificationMode,
            callKit: CallController.useCallKit()
        )
    }

    private func pass() async {
        guard !Task.isCancelled, profileIsOpen else { return }
        removeWithdrawnContacts()
        await updateRegistration()
        await syncCaps()
        await announcePending()
    }

    /// Only the listed chats tell anything: those of other users are not loaded.
    private func removeWithdrawnContacts() {
        let state = xauXatCallWakeState()
        let known = Set(state.outgoing.keys).union(state.incoming.values.map(\.chatId))
        guard !known.isEmpty else { return }
        for contact in listedContacts where known.contains(contact.id) && !xauXatContactInvitePermissions(contact).calls {
            xauXatCallWakeUpdate { $0.removeContact(chatId: contact.id) }
        }
    }

    private var listedContacts: [Contact] {
        ChatModel.shared.chats.compactMap { chat in
            if case let .direct(contact) = chat.chatInfo { contact } else { nil }
        }
    }

    private func updateRegistration() async {
        guard let target = currentTarget() else { return }
        let environment = pushEnvironment == .production ? "production" : "sandbox"
        let intent = xauXatCallWakeIntent(
            configured: XauXatCallWakeClient.onion != nil,
            primaryScope: target.scope == .primary,
            instant: target.mode == .instant,
            callKit: target.callKit,
            token: target.token,
            environment: environment,
            registration: xauXatCallWakeState().registration,
            confirmed: confirmed == target,
            now: Date()
        )
        guard intent != .none else { return }
        confirmed = nil
        let done = intent == .register ? await register(target, environment) : await forget(target)
        if done { confirmed = target }
    }

    private func register(_ target: Target, _ environment: String) async -> Bool {
        let (privateKey, afterUnknownOutcome) = xauXatCallWakeUpdate { $0.beginRegistration() }
        let saved = xauXatCallWakeState()
        let ts = Int64(Date().timeIntervalSince1970)
        // Without the saved key the registration would be lost, and without the
        // mark a lost answer would go unnoticed.
        guard saved.registrationKey == privateKey, saved.registrationOutcomeUnknown,
              let publicKey = XauXatCallWake.publicKey(privateKey: privateKey),
              let signature = XauXatCallWake.sign(
                  XauXatCallWake.registerMessage(
                      reg: XauXatCallWake.id(publicKey: publicKey), token: target.token, env: environment, ts: ts),
                  privateKey: privateKey)
        else { return false }
        let body: [String: Any] = [
            "reg_key": XauXatCallWake.b64url(publicKey),
            "token": target.token,
            "env": environment,
            "ts": ts,
            "sig": XauXatCallWake.b64url(signature),
        ]
        guard case let .success(status)? = await send("/v1/register", body, for: target) else { return false }
        xauXatCallWakeUpdate { state in
            // The state may have been removed together with its database.
            guard state.registrationKey == privateKey else { return }
            state.registered(token: target.token, environment: environment, at: Date(),
                             created: status == 201, afterUnknownOutcome: afterUnknownOutcome)
        }
        // The mark was saved before sending, so only a saved result clears it.
        let result = xauXatCallWakeState()
        return result.registrationKey == privateKey && !result.registrationOutcomeUnknown
            && result.registration?.token == target.token && result.registration?.environment == environment
    }

    private func forget(_ target: Target) async -> Bool {
        guard case .success? = await send("/v1/forget", ["token": target.token], for: target) else { return false }
        xauXatCallWakeUpdate { $0.registrationLost() }
        return true
    }

    /// Sends the caps the service lacks, once the registration that holds them is
    /// confirmed. The state is read again for each request, since contacts may send
    /// or lose keys during the one before. Stops at the first request that fails.
    private func syncCaps() async {
        guard let target = confirmed, target.rings else { return }
        var proceed = true
        while proceed, confirmed == target, currentTarget() == target {
            let state = xauXatCallWakeState()
            guard state.registration?.token == target.token, let privateKey = state.registrationKey else { return }
            if let cap = state.pendingRemovals.first {
                proceed = await removeCap(cap, privateKey, target)
            } else if let (cap, entry) = state.incoming.first(where: { !$0.value.registered }) {
                proceed = await addCap(cap, entry, privateKey, target)
            } else {
                return
            }
        }
    }

    private func removeCap(_ cap: String, _ privateKey: Data, _ target: Target) async -> Bool {
        let body = signedBody(["cap": cap], privateKey) { XauXatCallWake.capRemoveMessage(reg: $0, cap: cap, ts: $1) }
        guard let body else { return false }
        switch await send("/v1/cap/remove", body, for: target) {
        case .success:
            xauXatCallWakeUpdate { $0.pendingRemovals.removeAll { $0 == cap } }
            // If the result cannot be saved, the same request would come next.
            return !xauXatCallWakeState().pendingRemovals.contains(cap)
        case .failure(.status(403, _)):
            // Also the answer to a registration the service does not have.
            repairRegistration(privateKey)
            return false
        default:
            return false
        }
    }

    private func addCap(_ cap: String, _ entry: XauXatCallWakeState.Incoming, _ privateKey: Data, _ target: Target) async -> Bool {
        let ringKey = XauXatCallWake.b64url(entry.ringKey)
        let body = signedBody(["ring_key": ringKey], privateKey) {
            XauXatCallWake.capAddMessage(reg: $0, cap: cap, ringKey: ringKey, ts: $1)
        }
        guard let body else { return false }
        switch await send("/v1/cap/add", body, for: target) {
        case .success:
            // The entry may have been replaced, removed or sent again meanwhile.
            xauXatCallWakeUpdate { if $0.incoming[cap] == entry { $0.incoming[cap]?.registered = true } }
            return xauXatCallWakeState().incoming[cap] != entry
        case .failure(.status(404, "unknown_registration"?)):
            repairRegistration(privateKey)
            return false
        default:
            return false
        }
    }

    /// Adds the registration, the time and the signature of the message made from
    /// both to `fields`.
    private func signedBody(_ fields: [String: Any], _ privateKey: Data, _ message: (String, Int64) -> Data) -> [String: Any]? {
        guard let publicKey = XauXatCallWake.publicKey(privateKey: privateKey) else { return nil }
        let reg = XauXatCallWake.id(publicKey: publicKey)
        let ts = Int64(Date().timeIntervalSince1970)
        guard let signature = XauXatCallWake.sign(message(reg, ts), privateKey: privateKey) else { return nil }
        return fields.merging(["reg": reg, "ts": ts, "sig": XauXatCallWake.b64url(signature)]) { $1 }
    }

    /// The service lost the registration: the next pass makes it again and sends
    /// every cap.
    private func repairRegistration(_ privateKey: Data) {
        guard !repaired else { return }
        repaired = true
        xauXatCallWakeUpdate { if $0.registrationKey == privateKey { $0.registrationLost() } }
        confirmed = nil
        needsAnotherPass = true
    }

    /// Announces to listed contacts that never got this profile's key, or whose key
    /// the service did not know. `limit` counts attempts.
    func announcePending(limit: Int = 20) async {
        guard mayAnnounce else { return }
        let state = xauXatCallWakeState()
        var attempts = 0
        for contact in listedContacts where state.shouldAnnounce(chatId: contact.id, now: Date()) {
            guard attempts < limit, !Task.isCancelled else { return }
            if await announce(to: contact) { attempts += 1 }
        }
    }

    /// The decoy profile does not reveal that it can ring. Nothing here depends on
    /// whether this device can be rung: the key is for ringing the contact.
    private var mayAnnounce: Bool {
        XauXatCallWakeClient.onion != nil && xauXatStorageScope() == .primary && profileIsOpen && isChatStoreOpen()
    }

    /// Returns whether the key was sent, successfully or not.
    @discardableResult
    private func announce(to contact: Contact) async -> Bool {
        let chatId = contact.id
        guard mayAnnounce, contact.ready, contact.active,
              let connection = contact.activeConn?.agentConnId,
              !announcing.contains(connection), !unannounced.contains(connection),
              xauXatCallWakeState().shouldAnnounce(chatId: chatId, now: Date()),
              xauXatContactInvitePermissions(contact).calls
        else { return false }
        let privateKey = xauXatCallWakeUpdate { $0.outgoingKey(chatId: chatId) }
        // A key that was not saved could never ring the contact.
        guard xauXatCallWakeState().outgoing[chatId]?.privateKey == privateKey,
              let publicKey = XauXatCallWake.publicKey(privateKey: privateKey)
        else { return false }
        announcing.insert(connection)
        defer { announcing.remove(connection) }
        let scope = xauXatStorageScope()
        let sent = generation
        let succeeded = (try? await apiSendCallRingKey(contact, XauXatCallWake.b64url(publicKey))) != nil
        guard sent == generation, scope == xauXatStorageScope() else { return true }
        if succeeded {
            // The contact may have been removed meanwhile.
            xauXatCallWakeUpdate {
                if $0.outgoing[chatId]?.privateKey == privateKey { $0.outgoing[chatId]?.announcedAt = Date() }
            }
        }
        // Also after a success whose date could not be saved. A failure while the
        // app is being suspended says nothing about the contact.
        if isChatStoreOpen(), xauXatCallWakeState().shouldAnnounce(chatId: chatId, now: Date()) {
            unannounced.insert(connection)
        }
        return true
    }

    /// The answer of the service, or nil if it no longer concerns the open profile
    /// and the current token.
    private func send(_ path: String, _ body: [String: Any], for target: Target) async -> Result<Int, XauXatCallWakeFailure>? {
        let sent = generation
        let answer: Result<Int, XauXatCallWakeFailure>
        do {
            answer = .success(try await XauXatCallWakeClient.post(path, body))
        } catch {
            answer = .failure(error as? XauXatCallWakeFailure ?? .transport)
        }
        guard !Task.isCancelled, sent == generation,
              target.scope == xauXatStorageScope(), target.token == token
        else { return nil }
        return answer
    }
}
