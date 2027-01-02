//
//  CallController.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 21/05/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/services/calls.md

import Foundation
import SwiftUI
import CallKit
import StoreKit
import PushKit
import AVFoundation
import XauXatCore
import WebRTC

// Spec: spec/services/calls.md#CallController
class CallController: NSObject, CXProviderDelegate, PKPushRegistryDelegate, ObservableObject {
    static let shared = CallController()
    static let isInChina = SKStorefront().countryCode == "CHN"
    static func useCallKit() -> Bool {
        #if DEBUG
        // The personally signed LLVC prototype uses the in-app call interface.
        if Bundle.main.bundleIdentifier == "pt.exsoria.xauxat.llvcprototype" {
            return false
        }
        #endif
        return !isInChina && callKitEnabledGroupDefault.get()
    }

    private let provider = CXProvider(configuration: {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = XauXatProductPolicy.videoCallsEnabled
        configuration.supportedHandleTypes = [.generic]
        configuration.includesCallsInRecents = UserDefaults.standard.bool(forKey: DEFAULT_CALL_KIT_CALLS_IN_RECENTS)
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        if let mask = UIImage(named: "xauxat-mask"), mask.size.width > 0 {
            let size = CGSize(width: 40, height: 40)
            let height = size.width * mask.size.height / mask.size.width
            configuration.iconTemplateImageData = UIGraphicsImageRenderer(size: size).pngData { _ in
                mask.draw(in: CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height))
            }
        }
        return configuration
    }())
    private let controller = CXCallController()
    private let callManager = CallManager()
    @Published var activeCallInvitation: RcvCallInvitation?
    var shouldSuspendChat: Bool = false
    // One live call per provider. Retain its UUID for a late native end action.
    private var lastNativeCallUUID: UUID?
    private var fulfillOnConnect: CXAnswerCallAction?
    // The call the user accepted, until its audio connects or it ends. CallKit
    // may already have its answer, see keepAnswerAlive.
    private var answeringCall: UUID?
    private var pendingPushes: [UUID: Date] = [:]
    // Calls that ended here before the chat could tell the caller, and until
    // when the caller can still be ringing.
    private var pendingDeclines: [UUID: Date] = [:]
    private var reportingInvitations = Set<UUID>()
    private var systemCalls = XauXatSystemCalls()

    // PKPushRegistry is used from notification service extension
    private let registry = PKPushRegistry(queue: nil)

    override init() {
        super.init()
        provider.setDelegate(self, queue: nil)
        registry.delegate = self
        registerAfterNetworkAgreement()
    }

    func registerAfterNetworkAgreement() {
        guard XauXatNetworkAgreement.canConnect else { return }
        registry.desiredPushTypes = [.voIP]
    }

    func providerDidReset(_ provider: CXProvider) {
        logger.debug("CallController.providerDidReset")
        _ = WebRTCClient.callKitAudioChanged(AVAudioSession.sharedInstance(), active: false)
        fulfillOnConnect = nil
        answeringCall = nil
        pendingPushes.removeAll()
        systemCalls = XauXatSystemCalls()
        lastNativeCallUUID = nil
    }

    // Spec: spec/services/calls.md#CXStartCallAction
    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        logger.debug("CallController.provider CXStartCallAction")
        if callManager.startOutgoingCall(callUUID: action.callUUID.uuidString.lowercased()) {
            lastNativeCallUUID = action.callUUID
            action.fulfill()
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
        } else {
            action.fail()
        }
    }

    // Spec: spec/services/calls.md#CXAnswerCallAction
    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        logger.debug("CallController.provider CXAnswerCallAction")
        fulfillOnConnect = action
        answeringCall = action.callUUID
        keepAnswerAlive(action)
        Task { @MainActor in
            let chatIsReady = await waitUntilChatStarted(for: action)
            guard canAnswer(action) else { return }
            if !chatIsReady {
                failAnswer(action)
                return
            }
            let callUUID = action.callUUID.uuidString.lowercased()
            if !ChatModel.shared.callInvitations.values.contains(where: { $0.callUUID == callUUID }) {
                try? await justRefreshCallInvitations()
            }
            guard canAnswer(action) else { return }
            // A ring of the call wake service can be ahead of the invitation.
            while systemCalls.awaited(action.callUUID) != nil, pendingPushes[action.callUUID].map({ $0 > Date() }) == true {
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
                guard canAnswer(action) else { return }
            }
            // CallKit activates lock-screen audio after WebRTC connects.
            if callManager.answerIncomingCall(callUUID: callUUID) {
                lastNativeCallUUID = action.callUUID
            } else {
                failAnswer(action)
            }
        }
    }

    // CallKit reports a failed call when an answer outlives its time limit, and
    // a private route can need longer than that. Take the call just before.
    private func keepAnswerAlive(_ action: CXAnswerCallAction) {
        let delay = max(0, action.timeoutDate.timeIntervalSinceNow - 3)
        DispatchQueue.main.asyncAfter(deadline: .now() + min(delay, 60)) { [weak self] in
            guard let self, self.canAnswer(action), self.fulfillOnConnect === action, !action.isComplete else { return }
            self.fulfillOnConnect = nil
            action.fulfill()
        }
    }

    // The accepted call cannot start on this device.
    @MainActor
    private func failAnswer(_ action: CXAnswerCallAction) {
        let expires = pendingPushes[action.callUUID]
        let taken = action.isComplete
        rememberDecline(action.callUUID)
        finishAnswer(for: action.callUUID, connected: false)
        if taken { provider.reportCall(with: action.callUUID, endedAt: nil, reason: .failed) }
        declineWhenReady(action.callUUID, until: expires)
    }

    // Spec: spec/services/calls.md#CXEndCallAction
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        logger.debug("CallController.provider CXEndCallAction")
        let expires = pendingPushes[action.callUUID]
        let answering = answeringCall == action.callUUID
        rememberDecline(action.callUUID)
        finishAnswer(for: action.callUUID, connected: false)
        callManager.endCall(callUUID: action.callUUID.uuidString.lowercased()) { ok in
            if ok || answering || expires != nil || self.lastNativeCallUUID == action.callUUID {
                action.fulfill()
            } else {
                action.fail()
            }
            // The call ended before this device had its invitation.
            if !ok && (answering || expires != nil) {
                self.declineWhenReady(action.callUUID, until: expires)
            }
            self.suspendOnEndCall()
        }
    }

    // Spec: spec/services/calls.md#CXSetMutedCallAction
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        if callManager.enableMedia(source: .mic, enable: !action.isMuted, callUUID:  action.callUUID.uuidString.lowercased()) {
            action.fulfill()
        } else {
            action.fail()
        }
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        logger.debug("timed out: \(String(describing: action))")
        if let answer = fulfillOnConnect, answer.uuid == action.uuid {
            fulfillOnConnect = nil
            rememberDecline(answer.callUUID)
            systemCalls.close(answer.callUUID)
            answeringCall = nil
            let expires = pendingPushes.removeValue(forKey: answer.callUUID)
            callManager.endCall(callUUID: answer.callUUID.uuidString.lowercased()) { ok in
                if !ok { self.declineWhenReady(answer.callUUID, until: expires) }
            }
        }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        logger.debug("CallController: activating audioSession and audio in WebRTCClient")
        guard WebRTCClient.callKitAudioChanged(audioSession, active: true) else { return }
        let callAtActivation = ChatModel.shared.activeCall
        do {
            let hasVideo = ChatModel.shared.activeCall?.hasVideo == true
            if hasVideo {
                try audioSession.setCategory(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker, .mixWithOthers, .allowBluetooth, .allowAirPlay, .allowBluetoothA2DP])
            } else {
                try audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.mixWithOthers, .allowBluetooth, .allowAirPlay, .allowBluetoothA2DP])
            }
            // Without any delay sound is not playing from speaker or external device in incoming call
            Task { @MainActor in
                for i in 0 ... 3 {
                    try? await Task.sleep(nanoseconds: UInt64(i) * 300_000000)
                    // An answer taken early activates audio before its call exists.
                    guard callAtActivation == nil || ChatModel.shared.activeCall === callAtActivation,
                          WebRTCClient.callKitAudioActive else { return }
                    if let preferred = audioSession.preferredInputDevice() {
                        try? audioSession.setPreferredInput(preferred)
                    } else if hasVideo {
                        try? audioSession.overrideOutputAudioPort(.speaker)
                    }
                }
            }
            XauXatRealtimeAudioDevice.shared.sessionConfigured()
            logger.debug("audioSession category set")
        } catch {
            logger.error("failed activating audio session")
        }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        logger.debug("CallController: deactivating audioSession and audio in WebRTCClient")
        _ = WebRTCClient.callKitAudioChanged(audioSession, active: false)
        suspendOnEndCall()
    }

    func suspendOnEndCall() {
        if shouldSuspendChat && pendingDeclines.isEmpty {
            // The delay allows to accept the second call before suspending a chat
            // see `.onChange(of: scenePhase)` in SimpleXApp
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                logger.debug("CallController: shouldSuspendChat \(String(describing: self?.shouldSuspendChat))")
                if ChatModel.shared.activeCall == nil && self?.shouldSuspendChat == true && self?.pendingDeclines.isEmpty == true
                    && self?.answeringCall == nil {
                    self?.shouldSuspendChat = false
                    suspendChat()
                    BGManager.shared.schedule()
                }
            }
        }
    }

    // The caller gives up a setup state after the same time.
    private static let answerPreparationLimit: TimeInterval = 90

    @MainActor
    private func waitUntilChatStarted(for action: CXAnswerCallAction) async -> Bool {
        let deadline = Date().addingTimeInterval(Self.answerPreparationLimit)
        var requestedActivation = false
        var requestedUnlock = false
        let model = ChatModel.shared
        while canAnswer(action), Date() < deadline {
            let state = AppChatState.shared.value
            if state == .stopped { return false }
            if let expiry = pendingPushes[action.callUUID], expiry <= Date() { return false }
            // Only the PIN opens this chat. Hold the call while the user enters it.
            if xauXatRecoverySessionState() == .unlockRequired
                || (!model.chatInitialized && xauXatRequiresUnlockBeforeInitialization()) {
                if !requestedUnlock && !xauXatAppIsForeground() {
                    requestedUnlock = true
                    NtfManager.shared.notifyUnlockToAnswer()
                }
            } else if model.chatInitialized, model.chatRunning == true {
                if state == .active && isChatStoreOpen() { return true }
                // A foreground invitation can reach CallKit without a PushKit wake.
                if pendingPushes[action.callUUID] == nil, !requestedActivation, state != .activating,
                   xauXatRecoverySessionState() == .suspended, isXauXatTorReady(),
                   let userId = model.currentUser?.userId {
                    let scope = xauXatStorageScope()
                    requestedActivation = true
                    if !xauXatAppIsForeground() { shouldSuspendChat = true }
                    startChatAndActivate(ifAllowed: {
                        self.canAnswer(action) && xauXatRecoverySessionState().canRecover && isXauXatTorReady()
                            && model.currentUser?.userId == userId && xauXatStorageScope() == scope
                    }) {}
                    if AppChatState.shared.value == .active && isChatStoreOpen() { return true }
                }
            }
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return false }
        }
        return false
    }

    @objc(pushRegistry:didUpdatePushCredentials:forType:)
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        logger.debug("CallController: didUpdate push credentials for type \(type.rawValue)")
        guard type == .voIP else { return }
        let token = pushCredentials.token
        Task { @MainActor in XauXatCallWakeManager.shared.pushTokenUpdated(token) }
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        guard type == .voIP else { return }
        Task { @MainActor in XauXatCallWakeManager.shared.pushTokenUpdated(nil) }
    }

    // Spec: spec/services/calls.md#pushRegistryDidReceive
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        logger.debug("CallController: did receive push with type \(type.rawValue)")
        if type != .voIP {
            completion()
            return
        }
        guard XauXatNetworkAgreement.canConnect else {
            // A push submitted before the upgrade must still be reported to iOS.
            reportExpiredCall(payload: payload, completion)
            return
        }
        let allowed = AppChatState.shared.value != .stopped && xauXatStorageScope() == .primary
            // The service can still deliver a push while /forget is pending.
            && (xauXatNotificationModeIntent() ?? ChatModel.shared.notificationMode) == .instant
            && CallController.useCallKit() && xauXatCallWakeAllowedGroupDefault.get()
        if let wake = xauXatCallWakeDisposition(payload.dictionaryPayload, state: xauXatCallWakeState(), allowed: allowed, now: Date()) {
            reportWakeCall(wake, completion)
            return
        }
        // The service may have announced this call before the extension did.
        let localUUID = (payload.dictionaryPayload["callUUID"] as? String).flatMap(UUID.init(uuidString:))
        let wire = (payload.dictionaryPayload["wireCallUUID"] as? String).flatMap(UUID.init(uuidString:))
        var shownUUID = localUUID
        if let chatId = payload.dictionaryPayload["contactId"] as? String, let localUUID, let wire {
            switch systemCalls.match(chatId: chatId, wire: wire) {
            case let .live(uuid):
                shownUUID = systemCalls.invitationArrived(chatId: chatId, wire: wire, coreUUID: localUUID) ?? uuid
            case .closed:
                self.reportExpiredCall(payload: payload, completion)
                return
            case nil:
                systemCalls.add(localUUID, chatId: chatId, wire: wire, awaitsInvitation: false)
            }
        }
        // A delayed VoIP push still has to be reported to CallKit. If iOS
        // already filtered this exact invitation, keep its UUID and close
        // it immediately, without reusing the caller's repeat-call handle.
        if let uuid = shownUUID, XauXatIncomingCallPolicy.filtered(uuid.uuidString.lowercased()) {
            provider.reportNewIncomingCall(with: uuid, update: CXCallUpdate()) { error in
                if error == nil {
                    self.provider.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
                }
                completion()
            }
            return
        }
        if AppChatState.shared.value == .stopped {
            self.reportExpiredCall(payload: payload, completion)
            return
        }
        // Extract the call information from the push notification payload
        let m = ChatModel.shared
        if let contactId = payload.dictionaryPayload["contactId"] as? String,
           let displayName = payload.dictionaryPayload["displayName"] as? String,
           let uuid = shownUUID,
           let callTsInterval = payload.dictionaryPayload["callTs"] as? TimeInterval,
           let mediaStr = payload.dictionaryPayload["media"] as? String,
           let media = CallMediaType(rawValue: mediaStr) {
            let update = self.cxCallUpdate(contactId, displayName, media)
            let callUUID = uuid.uuidString.lowercased()
            let callTs = Date(timeIntervalSince1970: callTsInterval)
            if callTs.timeIntervalSinceNow >= -180 {
                logger.debug("CallController: report pushkit call via CallKit")
                pendingPushes = pendingPushes.filter { $0.value > Date() }
                let expires = min(callTs, Date()).addingTimeInterval(180)
                pendingPushes[uuid] = expires
                provider.reportNewIncomingCall(with: uuid, update: update) { error in
                    XauXatIncomingCallPolicy.record(error, id: callUUID)
                    completion()
                    Task { @MainActor in
                        guard self.pendingPushes[uuid] == expires else { return }
                        if let error, !Self.alreadyReported(error) {
                            self.pendingPushes.removeValue(forKey: uuid)
                            if XauXatIncomingCallPolicy.filtered(callUUID) {
                                self.declineWhenReady(uuid, until: expires, unseen: true)
                            }
                            guard m.callInvitations[contactId]?.callUUID == callUUID else { return }
                            m.callInvitations.removeValue(forKey: contactId)
                        } else {
                            await self.prepareChatForPush(uuid, expires: expires)
                        }
                    }
                }
            } else {
                logger.debug("CallController will expire call 1")
                self.reportExpiredCall(update: update, completion)
            }
        } else {
            logger.debug("CallController will expire call 2")
            self.reportExpiredCall(payload: payload, completion)
        }
    }

    /// Shows a call announced by the call wake service. The invitation follows over
    /// the chat: without it, the call ends by itself.
    private func reportWakeCall(_ wake: XauXatCallWakeDisposition, _ completion: @escaping () -> Void) {
        let name = NSLocalizedString("XauXat call", comment: "private callkit banner")
        guard case let .ring(chatId, wire, expires) = wake else {
            self.reportExpiredCall(update: self.cxCallUpdate("", name, .audio), completion)
            return
        }
        let update = self.cxCallUpdate(chatId, name, .audio)
        switch systemCalls.match(chatId: chatId, wire: wire) {
        case let .live(uuid):
            // iOS wants every push reported, also one for a call it already shows.
            provider.reportNewIncomingCall(with: uuid, update: update) { _ in completion() }
            return
        case .closed:
            self.reportExpiredCall(update: update, completion)
            return
        case nil: break
        }
        let uuid = UUID()
        systemCalls.add(uuid, chatId: chatId, wire: wire, awaitsInvitation: true)
        pendingPushes = pendingPushes.filter { $0.value > Date() }
        pendingPushes[uuid] = expires
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            XauXatIncomingCallPolicy.record(error, id: uuid.uuidString.lowercased())
            completion()
            Task { @MainActor in
                guard self.pendingPushes[uuid] == expires else { return }
                if error != nil {
                    // Closed as filtered by iOS: the invitation keeps this identifier.
                    self.pendingPushes.removeValue(forKey: uuid)
                    return
                }
                Task { @MainActor in await self.endWakeCall(uuid, expires: expires) }
                await self.prepareChatForPush(uuid, expires: expires)
            }
        }
    }

    /// Ends a call whose invitation did not arrive in time.
    @MainActor
    private func endWakeCall(_ uuid: UUID, expires: Date) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, expires.timeIntervalSinceNow) * 1_000_000_000))
        guard systemCalls.awaited(uuid) != nil else { return }
        finishAnswer(for: uuid, connected: false)
        provider.reportCall(with: uuid, endedAt: nil, reason: .unanswered)
        suspendOnEndCall()
    }

    /// Gives an invitation the identifier under which iOS already shows its call.
    /// Nil if the user declined that call before the invitation arrived.
    @MainActor
    func adoptInvitation(_ invitation: RcvCallInvitation) -> RcvCallInvitation? {
        guard let wire = invitation.wireCallUUID.flatMap(UUID.init(uuidString:)) else { return invitation }
        let chatId = invitation.contact.id
        let coreUUID = (invitation.coreCallUUID ?? invitation.callUUID).flatMap(UUID.init(uuidString:))
        if XauXatIncomingCallPolicy.declined(chatId: chatId, wire: wire) {
            if let coreUUID {
                Task { try? await apiDismissCall(invitation.contact, uuid: coreUUID, missed: false) }
            }
            return nil
        }
        guard let uuid = systemCalls.invitationArrived(chatId: chatId, wire: wire, coreUUID: coreUUID) else { return invitation }
        var shown = invitation
        shown.coreCallUUID = invitation.coreCallUUID ?? invitation.callUUID
        shown.callUUID = uuid.uuidString.lowercased()
        guard !XauXatIncomingCallPolicy.filtered(shown.callUUID) else {
            if let coreUUID {
                Task { try? await apiDismissCall(invitation.contact, uuid: coreUUID, missed: true) }
            }
            return nil
        }
        // From here on the call lives as long as any other one.
        if pendingPushes[uuid] != nil {
            pendingPushes[uuid] = min(invitation.callTs, Date()).addingTimeInterval(180)
        }
        return shown
    }

    /// A call can be declined before its invitation arrives, which must then neither
    /// ring again here nor through the notification extension.
    private func rememberDecline(_ uuid: UUID) {
        guard let call = systemCalls.awaited(uuid) else { return }
        XauXatIncomingCallPolicy.decline(chatId: call.chatId, wire: call.wire)
    }

    /// Asks the contact's phone to ring, should the app be closed there.
    @MainActor
    func ringClosedApp(_ call: Call) {
        guard let uuid = call.callUUID.flatMap(UUID.init(uuidString:)) else { return }
        #if DEBUG
        if XauXatDirectCallTest.shared.usesDirectSignaling(for: call.contact) { return }
        #endif
        XauXatCallWakeManager.shared.ring(call.contact, call: uuid) { [weak call] in
            guard let call, ChatModel.shared.activeCall === call else { return false }
            return call.callState == .invitationSent
        }
    }

    @MainActor
    private func prepareChatForPush(_ uuid: UUID, expires: Date) async {
        let model = ChatModel.shared
        let scope = xauXatStorageScope()
        var userId = model.currentUser?.userId
        func canPrepare() -> Bool {
            if let answer = fulfillOnConnect, answer.callUUID == uuid, !canAnswer(answer) { return false }
            return (pendingPushes[uuid] ?? pendingDeclines[uuid]) == expires && Date() < expires && AppChatState.shared.value != .stopped
                && xauXatStorageScope() == scope && model.currentUser?.userId == userId
                && !model.ctrlInitInProgress && model.migrationState == nil && !xauXatStoragePromotionPending()
                && xauXatRecoverySessionState() != .unlockRequired
                && (model.chatInitialized || !xauXatRequiresUnlockBeforeInitialization())
        }
        guard canPrepare() else { return }
        do {
            let deadline = ProcessInfo.processInfo.systemUptime + expires.timeIntervalSinceNow
            _ = try await EmbeddedTorManager.shared.readyBefore(deadline, maxAge: 15)
            guard canPrepare(), isXauXatTorReady() else { return }
            if !model.chatInitialized || model.chatRunning != true {
                guard v3DBMigrationDefault.get().startChat else { return }
                if !nseStateGroupDefault.get().inactive {
                    let suspended = await withCheckedContinuation { continuation in
                        waitNSESuspended(timeout: nseSuspendTimeout) { continuation.resume(returning: $0) }
                    }
                    guard suspended, nseStateGroupDefault.get().inactive,
                          canPrepare(), isXauXatTorReady() else { return }
                }
                if !model.chatInitialized {
                    try initializeChat(start: true, refreshInvitations: false)
                    userId = model.currentUser?.userId
                } else if model.chatRunning != true {
                    // The unlocked local profile can precede this push's Tor verification.
                    guard userId != nil, isChatStoreOpen() || chatReopenStore() else { return }
                    try startChat(refreshInvitations: false)
                }
            } else {
                guard model.chatRunning == true else { return }
                _ = try applyXauXatRecoveryConfiguration()
            }
            guard canPrepare(), userId != nil, model.chatRunning == true else { return }
            if !xauXatAppIsForeground() { shouldSuspendChat = true }
            startChatAndActivate(ifAllowed: { canPrepare() && isXauXatTorReady() }) {}
        } catch {
            logger.error("CallController: could not prepare the private connection for the incoming call")
        }
    }

    // This function fulfils the requirement to always report a call when PushKit notification is received,
    // even when there is no more active calls by the time PushKit payload is processed.
    // See the note in the bottom of this article:
    // https://developer.apple.com/documentation/pushkit/pkpushregistrydelegate/2875784-pushregistry
    private func reportExpiredCall(update: CXCallUpdate, _ completion: @escaping () -> Void) {
        logger.debug("CallController: report expired pushkit call via CallKit")
        let uuid = UUID()
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if error == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.provider.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
                }
            }
            completion()
        }
    }

    private func reportExpiredCall(payload: PKPushPayload, _ completion: @escaping () -> Void) {
        let update = CXCallUpdate()
        let displayName = payload.dictionaryPayload["displayName"] as? String
        let media = payload.dictionaryPayload["media"] as? String
        update.localizedCallerName = displayName ?? NSLocalizedString("Unknown caller", comment: "callkit banner")
        update.hasVideo = false
        reportExpiredCall(update: update, completion)
    }

    static func alreadyReported(_ error: Error) -> Bool {
        (error as? CXErrorCodeIncomingCallError)?.code == .callUUIDAlreadyExists
    }

    static func allowsInAppFallback(after error: Error) -> Bool {
        guard let callKitError = error as? CXErrorCodeIncomingCallError else { return true }
        // Keep the native UUID for duplicates and calls suppressed by system policy.
        return callKitError.code == .unknown || callKitError.code == .unentitled
    }

    // Spec: spec/services/calls.md#reportNewIncomingCall
    @MainActor
    func reportNewIncomingCall(invitation: RcvCallInvitation, completion: @escaping (Error?) -> Void) {
        logger.debug("CallController.reportNewIncomingCall, UUID=\(String(describing: invitation.callUUID))")
        if CallController.useCallKit(), let callUUID = invitation.callUUID, let uuid = UUID(uuidString: callUUID) {
            if invitation.callTs.timeIntervalSinceNow >= -180 {
                let update = cxCallUpdate(invitation: invitation)
                // PushKit owns any pending report. A restored snapshot must
                // not count as a second call while iOS evaluates the first.
                guard pendingPushes[uuid].map({ $0 > Date() }) != true, pendingDeclines[uuid] == nil,
                      !XauXatIncomingCallPolicy.filtered(callUUID),
                      reportingInvitations.insert(uuid).inserted else { return }
                if let wire = invitation.wireCallUUID.flatMap(UUID.init(uuidString:)),
                   systemCalls.match(chatId: invitation.contact.id, wire: wire) != .live(uuid) {
                    systemCalls.add(uuid, chatId: invitation.contact.id, wire: wire, awaitsInvitation: false)
                }
                provider.reportNewIncomingCall(with: uuid, update: update) { error in
                    Task { @MainActor in
                        self.reportingInvitations.remove(uuid)
                        completion(error)
                    }
                }
            }
        } else {
            presentIncomingCallInApp(invitation)
        }
    }

    func presentIncomingCallInApp(_ invitation: RcvCallInvitation) {
        guard !XauXatIncomingCallPolicy.filtered(invitation.callUUID) else { return }
        NtfManager.shared.notifyCallInvitation(invitation)
        if invitation.callTs.timeIntervalSinceNow >= -180 {
            activeCallInvitation = invitation
        }
    }

    private func cxCallUpdate(invitation: RcvCallInvitation) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: invitation.contact.id)
        update.hasVideo = false
        update.localizedCallerName = xauXatIsChatHidden(invitation.contact.id) || invitation.user.hidden || xauXatIsProfileProtected(invitation.user.userId)
            ? NSLocalizedString("XauXat call", comment: "hidden conversation callkit banner")
            : invitation.contact.displayName
        return update
    }

    private func cxCallUpdate(_ contactId: String, _ displayName: String, _ media: CallMediaType) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: contactId)
        update.hasVideo = false
        update.localizedCallerName = displayName
        return update
    }

    private func canAnswer(_ action: CXAnswerCallAction) -> Bool {
        answeringCall == action.callUUID
    }

    private func finishAnswer(for callUUID: UUID, connected: Bool) {
        pendingPushes.removeValue(forKey: callUUID)
        if !connected { systemCalls.close(callUUID) }
        if answeringCall == callUUID { answeringCall = nil }
        guard let action = fulfillOnConnect, action.callUUID == callUUID,
              !action.isComplete, action.timeoutDate > Date() else { return }
        fulfillOnConnect = nil
        if connected { action.fulfill() } else { action.fail() }
    }

    /// Tells the caller that this call ended here as soon as the chat can send,
    /// so that they do not keep ringing. `unseen` calls stay missed calls.
    func declineWhenReady(_ uuid: UUID, until expires: Date? = nil, unseen: Bool = false) {
        guard pendingDeclines[uuid] == nil else { return }
        let expires = expires ?? Date().addingTimeInterval(180)
        pendingDeclines[uuid] = expires
        let endTask = beginBGTask()
        Task { @MainActor in
            defer {
                pendingDeclines[uuid] = nil
                suspendOnEndCall()
                endTask()
            }
            while Date() < expires {
                if xauXatRecoverySessionState() == .running, let invitations = try? await apiGetCallInvitations(),
                   let invitation = invitations.first(where: { candidate in
                       guard let native = candidate.callUUID.flatMap(UUID.init(uuidString:)) else { return false }
                       return systemCalls.matches(uuid, coreUUID: native, chatId: candidate.contact.id,
                                                  wire: candidate.wireCallUUID.flatMap(UUID.init(uuidString:)))
                   }), let native = invitation.callUUID.flatMap(UUID.init(uuidString:)) {
                    let model = ChatModel.shared
                    if let shown = model.callInvitations[invitation.contact.id],
                       (shown.coreCallUUID ?? shown.callUUID) == invitation.callUUID {
                        model.callInvitations.removeValue(forKey: invitation.contact.id)
                    }
                    do {
                        try await apiDismissCall(invitation.contact, uuid: native, missed: unseen)
                        return
                    } catch {
                        logger.error("CallController: could not tell the caller that the call ended: \(responseError(error))")
                    }
                }
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }

    func reportIncomingCall(call: Call, connectedAt dateConnected: Date?) {
        logger.debug("CallController: reporting incoming call connected")
        if CallController.useCallKit(), let callUUID = call.callUUID, let uuid = UUID(uuidString: callUUID) {
            finishAnswer(for: uuid, connected: true)
        }
    }

    // Spec: spec/services/calls.md#reportOutgoingCall
    func reportOutgoingCall(call: Call, connectedAt dateConnected: Date?) {
        logger.debug("CallController: reporting outgoing call connected")
        if CallController.useCallKit(), let callUUID = call.callUUID, let uuid = UUID(uuidString: callUUID) {
            provider.reportOutgoingCall(with: uuid, connectedAt: dateConnected)
        }
    }

    func reportCallRemoteEnded(invitation: RcvCallInvitation) {
        logger.debug("CallController: reporting remote ended")
        if CallController.useCallKit(), let callUUID = invitation.callUUID, let uuid = UUID(uuidString: callUUID) {
            finishAnswer(for: uuid, connected: false)
            provider.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
        } else if activeCallInvitation?.matches(invitation) == true {
            activeCallInvitation = nil
        }
    }

    func reportCallRemoteEnded(call: Call) {
        logger.debug("CallController: reporting remote ended")
        if CallController.useCallKit(), let callUUID = call.callUUID, let uuid = UUID(uuidString: callUUID) {
            finishAnswer(for: uuid, connected: false)
            provider.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
        }
    }

    /// Ends a call that cannot be set up, on this device and for the other
    /// one. Ending it only here leaves the caller ringing, or the callee
    /// connecting, until someone hangs up.
    @MainActor
    func endCallAfterSignalingFailure(_ call: Call, reason: CXCallEndedReason = .failed) -> Bool {
        guard ChatModel.shared.activeCall === call else { return false }
        if CallController.useCallKit(), let callUUID = call.callUUID, let uuid = UUID(uuidString: callUUID) {
            finishAnswer(for: uuid, connected: false)
            provider.reportCall(with: uuid, endedAt: nil, reason: reason)
        }
        callManager.endCall(call: call) {}
        suspendOnEndCall()
        return true
    }

    /// A setup state outlasted its limit in XauXatCallSetupDeadline.
    @MainActor
    func endCallAfterSetupExpired(_ call: Call, _ expiry: XauXatCallSetupDeadline.Expiry) {
        // An invitation that never reached the relay did not ring anywhere.
        let rang = expiry == .unanswered && call.invitationDelivery?.phase != .queued
        guard endCallAfterSignalingFailure(call, reason: rang ? .unanswered : .failed) else { return }
        if rang {
            AlertManager.shared.showAlertMsg(title: "No answer", message: "The call was not answered.")
        } else {
            AlertManager.shared.showAlertMsg(title: "Call failed", message: "The call could not be established. Please try again.")
        }
    }

    @MainActor
    func startCall(_ contact: Contact, _ media: CallMediaType) {
        logger.debug("CallController.startCall")
        guard XauXatNetworkAgreement.canConnect else {
            AlertManager.shared.showAlertMsg(title: "Calls unavailable", message: "Review the network terms in XauXat before connecting.")
            return
        }
        guard xauXatContactInvitePermissions(contact).calls else {
            AlertManager.shared.showAlertMsg(
                title: "Calls unavailable",
                message: "This contact invite does not allow calls."
            )
            return
        }

        let media = XauXatProductPolicy.callMedia(media)
        let callProtection = NSLocalizedString("Calls require a relay outside Tor. Its operator can see your IP address and call timing. The other person receives a relay address. End-to-end encryption depends on both devices.", comment: "call relay disclosure")
        let voiceMaskMessage = callProtection + "\n\n" + NSLocalizedString("Your voice can still identify you. For an extra layer of privacy, use the xauxat voice mask.", comment: "call privacy warning voice mask recommendation")
        #if DEBUG
        let privacyMessage = XauXatDirectCallTest.shared.usesDirectSignaling(for: contact)
            ? voiceMaskMessage + "\n\n" + NSLocalizedString("The messaging relay can see your IP address during this test call.", comment: "direct SMP test privacy warning")
            : voiceMaskMessage
        #else
        let privacyMessage = voiceMaskMessage
        #endif

        showAlert(NSLocalizedString("Important warning", comment: "call privacy alert title"), message: privacyMessage) {
            var actions = [
                UIAlertAction(title: NSLocalizedString("Continue", comment: "start call without voice modification"), style: .default) { [weak self] _ in
                    self?.startCallAfterPrivacyConfirmation(contact, media, startWithModifiedVoice: false)
                }
            ]
            actions.append(UIAlertAction(title: NSLocalizedString("use voice mask", comment: "start call with LLVC enabled"), style: .default) { [weak self] _ in
                self?.startCallAfterPrivacyConfirmation(contact, media, startWithModifiedVoice: true)
            })
            actions.append(UIAlertAction(title: NSLocalizedString("Cancel", comment: "alert button"), style: .cancel))
            return actions
        }
    }

    @MainActor
    private func startCallAfterPrivacyConfirmation(_ contact: Contact, _ media: CallMediaType, startWithModifiedVoice: Bool) {
        guard ChatModel.shared.activeCall == nil else { return }
        #if DEBUG
        let directTest = XauXatDirectCallTest.shared.usesDirectSignaling(for: contact)
        #else
        let directTest = false
        #endif
        guard directTest || (ChatModel.shared.networkInfo.online && EmbeddedTorManager.shared.hasCurrentRoute
                             && xauXatRecoverySessionState() == .running) else {
            AlertManager.shared.showAlertMsg(
                title: "Calls unavailable",
                message: "Wait for the private connection before starting a call."
            )
            return
        }
        XauXatCallTiming.mark("outgoing.start")
        let callUUID = callManager.newOutgoingCall(contact, media, startWithModifiedVoice: startWithModifiedVoice)
        guard let uuid = UUID(uuidString: callUUID) else {
            return
        }
        if CallController.useCallKit() {
            let handle = CXHandle(type: .generic, value: contact.id)
            let action = CXStartCallAction(call: uuid, handle: handle)
            action.isVideo = media == .video
            requestTransaction(with: action, onFailure: {
                DispatchQueue.main.async {
                    if let call = ChatModel.shared.activeCall, call.callUUID == callUUID,
                       CallManager.clearActiveCall(call) {
                        AlertManager.shared.showAlertMsg(title: "Call failed", message: "The iOS call interface could not start the call.")
                    }
                }
            }) {
                let update = CXCallUpdate()
                update.remoteHandle = CXHandle(type: .generic, value: contact.id)
                update.hasVideo = false
                update.localizedCallerName = contact.displayName
                self.provider.reportCall(with: uuid, updated: update)
            }
        } else if callManager.startOutgoingCall(callUUID: callUUID) {
            logger.debug("CallController.startCall: call started")
        } else {
            logger.error("CallController.startCall: no active call")
        }
    }

    func answerCall(invitation: RcvCallInvitation, startWithModifiedVoice: Bool = false) {
        logger.debug("CallController: answering a call")
        guard XauXatNetworkAgreement.canConnect else { return }
        guard ChatModel.shared.callInvitations[invitation.contact.id]?.matches(invitation) == true else { return }
        if CallController.useCallKit(), let callUUID = invitation.callUUID, let uuid = UUID(uuidString: callUUID) {
            requestTransaction(with: CXAnswerCallAction(call: uuid))
        } else {
            callManager.answerIncomingCall(invitation: invitation, startWithModifiedVoice: startWithModifiedVoice)
        }
        if invitation.contact.id == self.activeCallInvitation?.contact.id {
            self.activeCallInvitation = nil
        }
    }

    func endCallAfterTransportClosed(_ call: Call) {
        guard ChatModel.shared.activeCall === call else { return }
        if let uuid = call.callUUID.flatMap(UUID.init(uuidString:)), lastNativeCallUUID == uuid {
            finishAnswer(for: uuid, connected: false)
            provider.reportCall(with: uuid, endedAt: nil, reason: .failed)
        }
        callManager.endCall(call: call) {}
        suspendOnEndCall()
    }

    func endCall(callUUID: String) {
        let uuid = UUID(uuidString: callUUID)
        logger.debug("CallController: ending the call with UUID \(callUUID)")
        if CallController.useCallKit(), let uuid {
            requestTransaction(with: CXEndCallAction(call: uuid))
        } else {
            callManager.endCall(callUUID: callUUID) { ok in
                if ok {
                    logger.debug("CallController.endCall: call ended")
                } else {
                    logger.error("CallController.endCall: no active call pr call invitation to end")
                }
            }
        }
    }

    func endCall(invitation: RcvCallInvitation) {
        logger.debug("CallController: ending the call with invitation")
        if activeCallInvitation?.matches(invitation) == true {
            self.activeCallInvitation = nil
        }
        callManager.endCall(invitation: invitation) {}
    }

    func endCall(call: Call, completed: @escaping () -> Void) {
        logger.debug("CallController: ending the call with call instance")
        callManager.endCall(call: call, completed: completed)
    }

    func callAction(invitation: RcvCallInvitation, action: NtfCallAction) {
        switch action {
        case .accept: answerCall(invitation: invitation)
        case .reject: endCall(invitation: invitation)
        }
    }

    func showInRecents(_ show: Bool) {
        let conf = provider.configuration
        conf.includesCallsInRecents = show
        provider.configuration = conf
    }

    // Spec: spec/services/calls.md#hasActiveCalls
    func hasActiveCalls() -> Bool {
        controller.callObserver.calls.count > 0
    }

    private func requestTransaction(with action: CXAction, onFailure: @escaping () -> Void = {}, onSuccess: @escaping () -> Void = {}) {
        controller.request(CXTransaction(action: action)) { error in
            if let error = error {
                logger.error("CallController.requestTransaction error requesting transaction: \(error.localizedDescription)")
                onFailure()
            } else {
                logger.debug("CallController.requestTransaction requested transaction successfully")
                onSuccess()
            }
        }
    }
}
