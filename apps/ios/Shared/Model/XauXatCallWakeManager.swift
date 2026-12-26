//
//  XauXatCallWakeManager.swift
//  XauXat (iOS)
//
//  Keeps the call wake service informed of this device's PushKit token: it is
//  registered while calls may ring the device and forgotten otherwise. Failures
//  are silent and wait for the next event; nothing here retries or logs.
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

    func pushTokenUpdated(_ token: Data?) {
        self.token = token.map { $0.map { String(format: "%02x", $0) }.joined() }
        invalidate()
        reconcile()
    }

    func scopeChanged() {
        invalidate()
        reconcile()
    }

    /// The keys are stored by chat ID, and another database reuses those IDs for
    /// other people.
    func databaseReplaced() {
        xauXatRemoveCallWakeState(xauXatStorageScope())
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

    /// Brings the service in line with the current profile, token and settings.
    /// Runs one pass at a time; calls made during a pass cause one more.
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
            }
        }
    }

    private func invalidate() {
        generation += 1
        confirmed = nil
    }

    private func pass() async {
        // The chat runs only while the profile chosen by the user is open. It is
        // stopped throughout every deletion, replacement or promotion of storage.
        let model = ChatModel.shared
        guard !Task.isCancelled, model.chatRunning == true, !xauXatStoragePromotionPending(), let token else { return }
        let target = Target(
            scope: xauXatStorageScope(),
            token: token,
            mode: xauXatNotificationModeIntent() ?? model.notificationMode,
            callKit: CallController.useCallKit()
        )
        let environment = pushEnvironment == .production ? "production" : "sandbox"
        let intent = xauXatCallWakeIntent(
            configured: XauXatCallWakeClient.onion != nil,
            primaryScope: target.scope == .primary,
            instant: target.mode == .instant,
            callKit: target.callKit,
            token: token,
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
        let privateKey = xauXatCallWakeUpdate { $0.ensureRegistrationKey() }
        let ts = Int64(Date().timeIntervalSince1970)
        // A key that could not be saved would be lost with the registration.
        guard xauXatCallWakeState().registrationKey == privateKey,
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
        guard let status = await send("/v1/register", body, for: target) else { return false }
        return xauXatCallWakeUpdate { state in
            // The state may have been removed together with its database.
            guard state.registrationKey == privateKey else { return false }
            state.registered(token: target.token, environment: environment, at: Date(), created: status == 201)
            return true
        }
    }

    private func forget(_ target: Target) async -> Bool {
        guard await send("/v1/forget", ["token": target.token], for: target) != nil else { return false }
        xauXatCallWakeUpdate { $0.registrationLost() }
        return true
    }

    /// Returns the status of a success that still concerns the open profile and
    /// the current token.
    private func send(_ path: String, _ body: [String: Any], for target: Target) async -> Int? {
        let sent = generation
        guard let status = try? await XauXatCallWakeClient.post(path, body),
              !Task.isCancelled, sent == generation,
              target.scope == xauXatStorageScope(), target.token == token
        else { return nil }
        return status
    }
}
