//
//  ChatAPI.swift
//  SimpleX
//
//  Created by Evgeny Poberezkin on 27/01/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/api.md | spec/architecture.md

import Foundation
import UIKit
import Dispatch
import BackgroundTasks
import SwiftUI
@preconcurrency import XauXatCore

private var chatController: chat_ctrl?

enum TerminalItem: Identifiable {
    case cmd(Date, ChatCommand)
    case res(Date, ChatAPIResult)
    case err(Date, ChatError)
    case bad(Date, String, Data?)

    var id: Date {
        switch self {
        case let .cmd(d, _): d
        case let .res(d, _): d
        case let .err(d, _): d
        case let .bad(d, _, _): d
        }
    }

    var label: String {
        switch self {
        case let .cmd(_, cmd): "> \(xauXatDiagnosticText(cmd.cmdString).prefix(30))"
        case let .res(_, res): "< \(xauXatDiagnosticText(res.responseType))"
        case let .err(_, err): "< error \(xauXatDiagnosticText(err.errorType))"
        case let .bad(_, type, _): "< * \(xauXatDiagnosticText(type))"
        }
    }

    var details: String {
        let text = switch self {
        case let .cmd(_, cmd): cmd.cmdString
        case let .res(_, res): res.details
        case let .err(_, err): String(describing: err)
        case let .bad(_, _, json): dataToString(json)
        }
        return xauXatDiagnosticText(text)
    }
}

private final class XauXatBackgroundTaskState {
    private let lock = NSLock()
    private var id: UIBackgroundTaskIdentifier = .invalid
    private var ended = false
    private let onFinish: (Bool) -> Void

    init(onFinish: @escaping (Bool) -> Void) {
        self.onFinish = onFinish
    }

    func install(_ id: UIBackgroundTaskIdentifier) {
        lock.lock()
        if ended {
            lock.unlock()
            if id != .invalid {
                UIApplication.shared.endBackgroundTask(id)
            }
        } else {
            self.id = id
            lock.unlock()
        }
    }

    func finish(expired: Bool) {
        lock.lock()
        guard !ended else {
            lock.unlock()
            return
        }
        ended = true
        let taskId = id
        id = .invalid
        lock.unlock()

        onFinish(expired)
        if taskId != .invalid {
            UIApplication.shared.endBackgroundTask(taskId)
        }
    }
}

private func beginTrackedBGTask(
    name: String? = nil,
    onFinish: @escaping (Bool) -> Void = { _ in }
) -> (() -> Void) {
    let state = XauXatBackgroundTaskState(onFinish: onFinish)
    let id = UIApplication.shared.beginBackgroundTask(withName: name) {
        state.finish(expired: true)
    }
    state.install(id)
    return {
        state.finish(expired: false)
    }
}

// Spec: spec/architecture.md#beginBGTask
func beginBGTask(_ handler: (() -> Void)? = nil) -> (() -> Void) {
    beginTrackedBGTask { _ in handler?() }
}

@MainActor
func xauXatRecoverySessionState() -> XauXatConnectionRecoveryManager.SessionState {
    let model = ChatModel.shared
    if kcDecoyPassword.get() != nil && !model.contentViewAccessAuthenticated { return .unlockRequired }
    if AppChatState.shared.value == .stopped { return .stopped }
    guard hasChatCtrl(), !model.ctrlInitInProgress, model.chatRunning == true else { return .uninitialized }
    return AppChatState.shared.value == .active && isChatStoreOpen() ? .running : .suspended
}

/// The foreground callback may have stopped at the PIN/store-selection gate.
/// Continue only after authorization, retaining that exact selected identity.
@MainActor @discardableResult
func recoverXauXatSessionAfterAuthentication() -> Task<Void, Never>? {
    let model = ChatModel.shared
    guard model.contentViewAccessAuthenticated, xauXatAppIsForeground(),
          let userId = model.currentUser?.userId,
          xauXatRecoverySessionState().canRecover else { return nil }
    let scope = xauXatStorageScope()
    return Task {
        guard xauXatAppIsForeground(), model.contentViewAccessAuthenticated,
              model.currentUser?.userId == userId, xauXatStorageScope() == scope else { return }
        if xauXatRecoverySessionState() == .running {
            resumePendingNotificationRegistration()
            Task { await refreshXauXatChatList() }
        }
        do { try await XauXatConnectionRecoveryManager.shared.reconnect(.all, reason: .foreground) }
        catch { logger.error("XauXat post-authentication session recovery could not complete") }
    }
}

/// Counts from the latest relay summary, for the diagnostics journal only.
@MainActor private var xauXatRelayTotals: XauXatConnectionRecoveryManager.RelayTotals?

@MainActor
extension XauXatConnectionRecoveryManager {
    static let shared = XauXatConnectionRecoveryManager(dependencies: Dependencies(
        context: {
            Context(userId: ChatModel.shared.currentUser?.userId,
                    online: ChatModel.shared.networkInfo.online,
                    active: UIApplication.shared.applicationState == .active && AppSheetState.shared.scenePhaseActive,
                    alternateStore: xauXatStorageScope() == .decoy,
                    torRequiresRelaunch: EmbeddedTorManager.shared.requiresRelaunch)
        },
        ensureTor: { force in try await EmbeddedTorManager.shared.verifiedRecoveryRoute(force: force) },
        invalidateTor: { EmbeddedTorManager.shared.invalidateReadiness() },
        updateTorNetwork: { EmbeddedTorManager.shared.networkAvailabilityChanged(online: $0) },
        updateTorAddressFamilies: { EmbeddedTorManager.shared.addressFamiliesChanged(ipv6Only: $0) },
        refreshStartup: { EmbeddedTorManager.shared.refreshPendingStartup() },
        applyTor: { try applyXauXatRecoveryConfiguration() },
        failedRelays: {
            let userId = try currentUserId("connectionRecovery")
            let summary = try getAgentServersSummary()
            let cfg = getNetCfg()
            let totals = summary.currentUserSMP.smpTotals
            xauXatRelayTotals = RelayTotals(
                connected: totals.sessions.ssConnected, connecting: totals.sessions.ssConnecting,
                errors: totals.sessions.ssErrors,
                activeSubscriptions: totals.subs.ssActive, pendingSubscriptions: totals.subs.ssPending)
            #if DEBUG
            logger.notice("XauXat SMP: snapshot connecting=\(totals.sessions.ssConnecting, privacy: .public) errors=\(totals.sessions.ssErrors, privacy: .public) active=\(totals.subs.ssActive, privacy: .public) pending=\(totals.subs.ssPending, privacy: .public) sub_attempts=\(totals.stats._connSubAttempts, privacy: .public) sub_errors=\(totals.stats._connSubErrs, privacy: .public)")
            #endif
            let network = ChatModel.shared.networkInfo.networkType
            // Match the native core's cellular timeout policy before repairing
            // a connection it may still be establishing.
            let multiplier: TimeInterval = network == .cellular || network == .none ? 1.5 : 1
            let connectingBudget = TimeInterval(cfg.tcpConnectTimeout.backgroundTimeout) / 1_000_000 * multiplier
            let commandBudget = TimeInterval(cfg.tcpTimeout.backgroundTimeout) / 1_000_000 * multiplier
            var failed: [Relay: TimeInterval] = [:]
            for server in summary.currentUserSMP.currentlyUsedSMPServers {
                let sessions = server.sessionsOrNew
                let health = RelayHealth(connected: sessions.ssConnected, connecting: sessions.ssConnecting,
                                         errors: sessions.ssErrors, pendingSubscriptions: server.subsOrNew.ssPending)
                guard health.needsRecovery else { continue }
                failed[Relay(userId: userId, server: server.smpServer)] = health.recoveryGrace(connectingBudget: connectingBudget, commandBudget: commandBudget)
            }
            return failed
        },
        relayTotals: { xauXatRelayTotals },
        reconnect: { scope in
            switch scope {
            case .all:
                try await sendCommandOkResp(.reconnectAllServers)
            case let .relays(relays):
                for relay in relays.sorted(by: { $0.server < $1.server }) {
                    try Task.checkCancellation()
                    // Never send a queued command against a newly selected profile.
                    guard ChatModel.shared.currentUser?.userId == relay.userId,
                          ChatModel.shared.networkInfo.online,
                          AppSheetState.shared.scenePhaseActive,
                          AppChatState.shared.value == .active else { throw RecoveryError.superseded }
                    try await sendCommandOkResp(.reconnectServer(userId: relay.userId, smpServer: relay.server))
                }
            case .automatic:
                preconditionFailure("Automatic scope must be resolved before reconnecting")
            }
        },
        sessionState: { xauXatRecoverySessionState() },
        routeIsCurrent: { EmbeddedTorManager.shared.hasCurrentRoute },
        resumeChat: { isCurrent in
            await withCheckedContinuation { continuation in
                startChatAndActivate(ifAllowed: {
                    isCurrent() && isXauXatTorReady()
                        && xauXatRecoverySessionState() == .suspended
                }) {
                    resumePendingNotificationRegistration()
                    continuation.resume()
                }
            }
        },
        refreshChatList: { Task { await refreshXauXatChatList() } }
    ))

    var connectionLabel: LocalizedStringKey {
        switch state {
        case .idle, .waiting: "Connecting"
        case .waitingForNetwork: "Offline"
        case .verifyingTor: "Verifying Tor"
        case .reconnectingRelays: "Connecting relay"
        case .monitoring: "Waiting for relay"
        case .delayed: "Retrying"
        }
    }

    var outboundStatus: String {
        switch state {
        // Monitoring is profile-wide. It does not tell us which relay, if any,
        // is delaying this particular pending message.
        case .idle, .waiting, .monitoring: NSLocalizedString("Queued for relay", comment: "outbound message delivery status")
        case .waitingForNetwork: NSLocalizedString("Waiting for network", comment: "outbound message delivery status")
        case .verifyingTor: NSLocalizedString("Verifying Tor", comment: "outbound message delivery status")
        case .reconnectingRelays: NSLocalizedString("Connecting to relay", comment: "outbound message delivery status")
        case .delayed: NSLocalizedString("Retrying via Tor", comment: "outbound message delivery status")
        }
    }
}

final class OutboundDeliveryManager {
    static let shared = OutboundDeliveryManager()

    private struct Delivery {
        var itemIds: Set<Int64> = []
        var endTask: (() -> Void)?
    }

    private let lock = NSLock()
    private var deliveries: [UUID: Delivery] = [:]
    private var deliveryByItemId: [Int64: UUID] = [:]
    private var recentlyFinished: [Int64: Date] = [:]

    private let finishedRetention: TimeInterval = 30
    private init() {}

    func beginSend() -> UUID {
        let token = UUID()
        lock.lock()
        deliveries[token] = Delivery()
        lock.unlock()

        let endTask = beginTrackedBGTask(name: "XauXat outbound delivery") { [weak self] expired in
            if expired {
                self?.expire(token)
            }
        }

        lock.lock()
        if var delivery = deliveries[token] {
            delivery.endTask = endTask
            deliveries[token] = delivery
            lock.unlock()
        } else {
            lock.unlock()
            endTask()
        }
        logger.notice("Outbound delivery started")
        publishPendingWork()
        return token
    }

    func register(_ token: UUID, itemIds: [Int64]) {
        let uniqueItemIds = Set(itemIds)
        var taskToEnd: (() -> Void)?
        var trackedCount = 0

        lock.lock()
        pruneRecentlyFinished(now: Date())
        if var delivery = deliveries[token] {
            delivery.itemIds = uniqueItemIds.filter { recentlyFinished.removeValue(forKey: $0) == nil }
            if delivery.itemIds.isEmpty {
                deliveries.removeValue(forKey: token)
                taskToEnd = delivery.endTask
            } else {
                for itemId in delivery.itemIds {
                    deliveryByItemId[itemId] = token
                }
                trackedCount = delivery.itemIds.count
                deliveries[token] = delivery
            }
        }
        lock.unlock()

        taskToEnd?()
        publishPendingWork()
        if trackedCount > 0 {
            logger.notice("Outbound delivery tracking \(trackedCount, privacy: .public) message(s)")
        }
    }

    func commandFailed(_ token: UUID) {
        finish(token, reason: "command failed")
    }

    func statusReachedTerminalState(itemId: Int64) {
        var taskToEnd: (() -> Void)?
        var remaining = 0

        lock.lock()
        pruneRecentlyFinished(now: Date())
        if let token = deliveryByItemId.removeValue(forKey: itemId), var delivery = deliveries[token] {
            delivery.itemIds.remove(itemId)
            remaining = delivery.itemIds.count
            if delivery.itemIds.isEmpty {
                deliveries.removeValue(forKey: token)
                taskToEnd = delivery.endTask
            } else {
                deliveries[token] = delivery
            }
        } else {
            // A delivery event can race the API response that registers its item IDs.
            recentlyFinished[itemId] = Date()
        }
        lock.unlock()

        taskToEnd?()
        publishPendingWork()
        logger.notice("Outbound delivery reached terminal state; \(remaining, privacy: .public) message(s) remain in this send")
    }

    var pendingMessageCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deliveries.values.reduce(0) { count, delivery in
            count + max(1, delivery.itemIds.count)
        }
    }

    func suspendTimeout(defaultTimeout: Int, backgroundTimeRemaining: TimeInterval) -> Int {
        XauXatOutboundDeliveryPolicy.suspendTimeout(
            defaultTimeout: defaultTimeout,
            backgroundTimeRemaining: backgroundTimeRemaining,
            hasPendingDelivery: pendingMessageCount > 0
        )
    }

    private func finish(_ token: UUID, reason: String) {
        var taskToEnd: (() -> Void)?
        lock.lock()
        if let delivery = deliveries.removeValue(forKey: token) {
            for itemId in delivery.itemIds {
                deliveryByItemId.removeValue(forKey: itemId)
            }
            taskToEnd = delivery.endTask
        }
        lock.unlock()
        taskToEnd?()
        publishPendingWork()
        logger.notice("Outbound delivery ended: \(reason, privacy: .public)")
    }

    private func expire(_ token: UUID) {
        lock.lock()
        if var delivery = deliveries[token] {
            // The iOS execution grant ended, not the outbox item.
            // Keep tracking the IDs so foreground recovery can finish and the
            // eventual terminal status can stop the retry loop.
            delivery.endTask = nil
            deliveries[token] = delivery
        }
        lock.unlock()
        publishPendingWork()
        logger.error("Outbound delivery background time expired; the outbox remains pending")
    }

    private func publishPendingWork() {
        Task { @MainActor [weak self] in
            // Re-read under the delivery lock when the main-actor task runs:
            // a late "started" callback must not resurrect an already sent item.
            XauXatConnectionRecoveryManager.shared.setOutboundPending((self?.pendingMessageCount ?? 0) > 0)
        }
    }

    private func pruneRecentlyFinished(now: Date) {
        recentlyFinished = recentlyFinished.filter { now.timeIntervalSince($0.value) < finishedRetention }
    }
}

let msgDelay: Double = 7.5
let maxTaskDuration: Double = 15

private func withBGTask<T>(bgDelay: Double? = nil, f: @escaping () -> T) -> T {
    let endTask = beginBGTask()
    DispatchQueue.global().asyncAfter(deadline: .now() + maxTaskDuration, execute: endTask)
    let r = f()
    if let d = bgDelay {
        DispatchQueue.global().asyncAfter(deadline: .now() + d, execute: endTask)
    } else {
        endTask()
    }
    return r
}

// Spec: spec/api.md#chatSendCmdSync
@inline(__always)
func chatSendCmdSync<R: ChatAPIResult>(_ cmd: ChatCommand, bgTask: Bool = true, bgDelay: Double? = nil, ctrl: chat_ctrl? = nil, log: Bool = true) throws -> R {
    let res: APIResult<R> = chatApiSendCmdSync(cmd, bgTask: bgTask, bgDelay: bgDelay, ctrl: ctrl, log: log)
    return try apiResult(res)
}

// Spec: spec/api.md#chatApiSendCmdSync
func chatApiSendCmdSync<R: ChatAPIResult>(_ cmd: ChatCommand, bgTask: Bool = true, bgDelay: Double? = nil, ctrl: chat_ctrl? = nil, retryNum: Int32 = 0, log: Bool = true) -> APIResult<R> {
    if log {
        logger.debug("chatSendCmd \(cmd.cmdType)")
    }
    let start = Date.now
    let resp: APIResult<R> = bgTask
                ? withBGTask(bgDelay: bgDelay) { sendSimpleXCmd(cmd, ctrl, retryNum: retryNum) }
                : sendSimpleXCmd(cmd, ctrl, retryNum: retryNum)
    if log {
        logger.debug("chatSendCmd \(cmd.cmdType): \(resp.responseType)")
        Task {
            await TerminalItems.shared.addCommand(start, cmd.obfuscated, resp)
        }
    }
    return resp
}

// Spec: spec/api.md#chatSendCmd
@inline(__always)
func chatSendCmd<R: ChatAPIResult>(_ cmd: ChatCommand, bgTask: Bool = true, bgDelay: Double? = nil, ctrl: chat_ctrl? = nil, log: Bool = true) async throws -> R {
    let res: APIResult<R> = await chatApiSendCmd(cmd, bgTask: bgTask, bgDelay: bgDelay, ctrl: ctrl, log: log)
    return try apiResult(res)
}

// Spec: spec/api.md#chatApiSendCmdWithRetry
func chatApiSendCmdWithRetry<R: ChatAPIResult>(_ cmd: ChatCommand, bgTask: Bool = true, bgDelay: Double? = nil, inProgress: BoxedValue<Bool>? = nil, retryNum: Int32 = 0) async -> APIResult<R>? {
    let r: APIResult<R> = await chatApiSendCmd(cmd, bgTask: bgTask, bgDelay: bgDelay, retryNum: retryNum)
    if inProgress == nil || inProgress?.boxedValue == true,
       case let .error(e) = r, let alert = retryableNetworkErrorAlert(e) {
        return await withCheckedContinuation { cont in
            showRetryAlert(
                alert,
                onCancel: {
                    cont.resume(returning: nil)
                },
                onRetry: {
                    let r1: APIResult<R>? = await chatApiSendCmdWithRetry(cmd, bgTask: bgTask, bgDelay: bgDelay, inProgress: inProgress, retryNum: retryNum + 1)
                    cont.resume(returning: r1)
                }
            )
        }
    } else {
        return r
    }
}

@inline(__always)
func showRetryAlert(_ alert: (title: String, message: String), onCancel: @escaping () -> Void, onRetry: @escaping () async -> Void) {
    DispatchQueue.main.async {
        // A network error can arrive after the app backgrounds, leaving no button to resume the caller.
        guard getTopViewController() != nil else { onCancel(); return }
        showAlert(
            alert.title,
            message: alert.message,
            actions: {[
                UIAlertAction(
                    title: NSLocalizedString("Cancel", comment: "alert action"),
                    style: .cancel,
                    handler: { _ in onCancel() }
                ),
                UIAlertAction(
                    title: NSLocalizedString("Retry", comment: "alert action"),
                    style: .default,
                    handler: { _ in Task(operation: onRetry) }
                )
            ]}
        )
    }
}

func retryableNetworkErrorAlert(_ e: ChatError) -> (title: String, message: String)? {
    switch e {
    case let .errorAgent(.BROKER(addr, .TIMEOUT)): (
        title: NSLocalizedString("Connection timeout", comment: "alert title"),
        message: serverErrorAlertMessage(addr)
    )
    case let .errorAgent(.BROKER(addr, .NETWORK(.unknownCAError))): nil
    case let .errorAgent(.BROKER(addr, .NETWORK)): (
        title: NSLocalizedString("Connection error", comment: "alert title"),
        message: serverErrorAlertMessage(addr)
    )
    case let .errorAgent(.SMP(serverAddress, .PROXY(.BROKER(.TIMEOUT)))): (
        title: NSLocalizedString("Private routing timeout", comment: "alert title"),
        message: proxyErrorAlertMessage(serverAddress)
    )
    case let .errorAgent(.SMP(serverAddress, .PROXY(.BROKER(.NETWORK(.unknownCAError))))): nil
    case let .errorAgent(.SMP(serverAddress, .PROXY(.BROKER(.NETWORK)))): (
        title: NSLocalizedString("Private routing error", comment: "alert title"),
        message: proxyErrorAlertMessage(serverAddress)
    )
    case let .errorAgent(.PROXY(proxyServer, destServer, .protocolError(.PROXY(.BROKER(.TIMEOUT))))): (
        title: NSLocalizedString("Private routing timeout", comment: "alert title"),
        message: proxyDestinationErrorAlertMessage(proxyServer: proxyServer, destServer: destServer)
    )
    case let .errorAgent(.PROXY(proxyServer, destServer, .protocolError(.PROXY(.BROKER(.NETWORK(.unknownCAError)))))): nil
    case let .errorAgent(.PROXY(proxyServer, destServer, .protocolError(.PROXY(.BROKER(.NETWORK))))): (
        title: NSLocalizedString("Private routing error", comment: "alert title"),
        message: proxyDestinationErrorAlertMessage(proxyServer: proxyServer, destServer: destServer)
    )
    case let .errorAgent(.PROXY(proxyServer, destServer, .protocolError(.PROXY(.NO_SESSION)))): (
        title: NSLocalizedString("No private routing session", comment: "alert title"),
        message: proxyDestinationErrorAlertMessage(proxyServer: proxyServer, destServer: destServer)
    )
    default: nil
    }
}

func serverErrorAlertMessage(_ addr: String) -> String {
    String.localizedStringWithFormat(NSLocalizedString("Please check your network connection with %@ and try again.", comment: "alert message"), serverHostname(addr))
}

func proxyErrorAlertMessage(_ addr: String) -> String {
    String.localizedStringWithFormat(NSLocalizedString("Error connecting to forwarding server %@. Please try later.", comment: "alert message"), serverHostname(addr))
}

func proxyDestinationErrorAlertMessage(proxyServer: String, destServer: String) -> String {
    String.localizedStringWithFormat(NSLocalizedString("Forwarding server %@ failed to connect to destination server %@. Please try later.", comment: "alert message"), serverHostname(proxyServer), serverHostname(destServer))
}

private let xauXatCoreQueue = DispatchQueue(label: "pt.exsoria.xauxat.core", qos: .userInitiated, attributes: .concurrent)

/// Runs a core call that blocks its thread until the core answers. Swift's own
/// pool has one thread per processor core, so a few calls waiting for the
/// network there would keep every other task, such as a new message, from
/// starting at all.
func xauXatCoreCall<T>(_ call: @escaping () -> T) async -> T {
    await withCheckedContinuation { cont in
        xauXatCoreQueue.async { cont.resume(returning: call()) }
    }
}

// Spec: spec/api.md#chatApiSendCmd
@inline(__always)
func chatApiSendCmd<R: ChatAPIResult>(_ cmd: ChatCommand, bgTask: Bool = true, bgDelay: Double? = nil, ctrl: chat_ctrl? = nil, retryNum: Int32 = 0, log: Bool = true) async -> APIResult<R> {
    await xauXatCoreCall {
        chatApiSendCmdSync(cmd, bgTask: bgTask, bgDelay: bgDelay, ctrl: ctrl, retryNum: retryNum, log: log)
    }
}

@inline(__always)
func apiResult<R: ChatAPIResult>(_ res: APIResult<R>) throws -> R {
    switch res {
    case let .result(r): return r
    case let .error(e): throw e
    case let .invalid(type, _): throw ChatError.unexpectedResult(type: type)
    }
}

// Spec: spec/api.md#chatRecvMsg
func chatRecvMsg(_ ctrl: chat_ctrl? = nil) async -> APIResult<ChatEvent>? {
    await xauXatCoreCall {
        withBGTask(bgDelay: msgDelay) { recvSimpleXMsg(ctrl) }
    }
}

func apiGetActiveUser(ctrl: chat_ctrl? = nil) throws -> User? {
    let r: APIResult<ChatResponse0> = chatApiSendCmdSync(.showActiveUser, ctrl: ctrl)
    switch r {
    case let .result(.activeUser(user)): return user
    case .error(.error(.noActiveUser)): return nil
    default: throw r.unexpected
    }
}

func apiCreateActiveUser(
    _ p: Profile?,
    pastTimestamp: Bool = false,
    allowAdditionalIdentity: Bool = false,
    allowAdditionalProfileForMigration: Bool = false,
    ctrl: chat_ctrl? = nil
) throws -> User {
    if !allowAdditionalIdentity,
       !allowAdditionalProfileForMigration,
       !(try listUsers(ctrl: ctrl)).isEmpty {
        throw RuntimeError("XauXat Free supports one persistent identity")
    }
    let r: ChatResponse0 = try chatSendCmdSync(.createActiveUser(profile: p, pastTimestamp: pastTimestamp), ctrl: ctrl)
    if case let .activeUser(user) = r { return user }
    throw r.unexpected
}

func listUsers(ctrl: chat_ctrl? = nil) throws -> [UserInfo] {
    return try listUsersResponse(chatSendCmdSync(.listUsers, ctrl: ctrl))
}

func listUsersAsync() async throws -> [UserInfo] {
    return try listUsersResponse(await chatSendCmd(.listUsers))
}

private func listUsersResponse(_ r: ChatResponse0) throws -> [UserInfo] {
    if case let .usersList(users) = r {
        return users.sorted { $0.user.chatViewName.compare($1.user.chatViewName) == .orderedAscending }
    }
    throw r.unexpected
}

func apiSetActiveUser(_ userId: Int64, viewPwd: String?) throws -> User {
    let r: ChatResponse0 = try chatSendCmdSync(.apiSetActiveUser(userId: userId, viewPwd: viewPwd))
    if case let .activeUser(user) = r { return user }
    throw r.unexpected
}

func apiSetActiveUserAsync(_ userId: Int64, viewPwd: String?) async throws -> User {
    let r: ChatResponse0 = try await chatSendCmd(.apiSetActiveUser(userId: userId, viewPwd: viewPwd))
    if case let .activeUser(user) = r { return user }
    throw r.unexpected
}

func apiSetAllContactReceipts(enable: Bool) async throws {
    try await sendCommandOkResp(.setAllContactReceipts(enable: enable))
}

func apiSetUserContactReceipts(_ userId: Int64, userMsgReceiptSettings: UserMsgReceiptSettings) async throws {
    try await sendCommandOkResp(.apiSetUserContactReceipts(userId: userId, userMsgReceiptSettings: userMsgReceiptSettings))
}

func apiSetUserGroupReceipts(_ userId: Int64, userMsgReceiptSettings: UserMsgReceiptSettings) async throws {
    try await sendCommandOkResp(.apiSetUserGroupReceipts(userId: userId, userMsgReceiptSettings: userMsgReceiptSettings))
}

func apiSetUserAutoAcceptMemberContacts(_ userId: Int64, enable: Bool) async throws {
    try await sendCommandOkResp(.apiSetUserAutoAcceptMemberContacts(userId: userId, enable: enable))
}

func apiHideUser(_ userId: Int64, viewPwd: String) async throws -> User {
    try await setUserPrivacy_(.apiHideUser(userId: userId, viewPwd: viewPwd))
}

func apiUnhideUser(_ userId: Int64, viewPwd: String) async throws -> User {
    try await setUserPrivacy_(.apiUnhideUser(userId: userId, viewPwd: viewPwd))
}

func apiMuteUser(_ userId: Int64) async throws -> User {
    try await setUserPrivacy_(.apiMuteUser(userId: userId))
}

func apiUnmuteUser(_ userId: Int64) async throws -> User {
    try await setUserPrivacy_(.apiUnmuteUser(userId: userId))
}

func setUserPrivacy_(_ cmd: ChatCommand) async throws -> User {
    let r: ChatResponse1 = try await chatSendCmd(cmd)
    if case let .userPrivacy(_, updatedUser) = r { return updatedUser }
    throw r.unexpected
}

/// The core lists the contacts of the active user only. A caller that has to
/// activate another user first passes the contacts it listed before that.
func apiDeleteUser(_ userId: Int64, _ delSMPQueues: Bool, viewPwd: String?, contacts: [Contact]? = nil) async throws {
    let expressions = getAppFilesDirectory().appendingPathComponent("expressions-\(userId)", isDirectory: true)
    let scope = xauXatStorageScope()
    let contacts = if let contacts { contacts } else { await apiListContactsForDeletion(userId) }
    try await sendCommandOkResp(.apiDeleteUser(userId: userId, delSMPQueues: delSMPQueues, viewPwd: viewPwd))
    await MainActor.run {
        for contact in contacts {
            XauXatCallWakeManager.shared.contactRemoved(chatId: contact.id, scope: scope)
        }
    }
    try? FileManager.default.removeItem(at: expressions)
    xauXatRemoveExpressionLibraryKey(userID: userId, scope: scope)
    do {
        let vault = try XauXatVaultStorage(userID: userId, scope: scope)
        try vault.removeDeletedProfile()
        if scope == xauXatStorageScope() {
            if let groups = try xauXatHiddenGroups(userID: userId) {
                try xauXatReplaceHiddenGroups(userID: userId, scope: scope, previous: groups, with: nil)
            }
            for (id, data) in try xauXatConversationLocks() {
                if let record = try? JSONDecoder().decode(VaultPINRecord.self, from: data),
                   record.conversationUserID == userId {
                    forgetConversationProtection(id, scope: scope)
                }
            }
        }
    } catch {
        logger.error("Could not remove deleted profile's vault PIN")
    }
}

/// Empty if the contacts cannot be listed, which must not prevent the deletion.
func apiListContactsForDeletion(_ userId: Int64) async -> [Contact] {
    let r: ChatResponse1? = try? await chatSendCmd(.apiListContacts(userId: userId))
    return if case let .contactsList(_, contacts)? = r { contacts } else { [] }
}

/// Reconcile the installation's explicit choice with each local database.
/// The core's legacy "accepted" bit can come from older builds or backups.
/// It must never authorize access on its own, including on an upgrade.
@discardableResult
func xauXatConfirmNetworkAgreement(ctrl: chat_ctrl? = nil) throws -> ServerOperatorConditions {
    let unavailable = RuntimeError(String(localized: "Review the network terms in XauXat before connecting."))
    guard XauXatNetworkAgreement.canConnect else { throw unavailable }
    let result: ChatResponse0 = try chatSendCmdSync(.apiGetServerOperators, ctrl: ctrl, log: false)
    guard case let .serverOperatorConditions(current) = result,
          current.currentConditions.conditionsCommit == XauXatNetworkAgreement.commit else { throw unavailable }
    let enabled = current.serverOperators.filter(\.enabled)
    guard enabled.allSatisfy({ op in
        switch op.operatorTag {
        case .simplex: return op.legalName == "SimpleX Chat Ltd" && op.serverDomains == ["simplex.im"]
        case .flux: return op.legalName == "InFlux Technologies Limited" && op.serverDomains == ["simplexonflux.com"]
        case nil: return false
        }
    }) else { throw unavailable }
    let ids = enabled.map(\.operatorId)
    if enabled.allSatisfy({ $0.conditionsAcceptance.conditionsAccepted }) { return current }
    let response: ChatResponse0 = try chatSendCmdSync(
        .apiAcceptConditions(conditionsId: current.currentConditions.conditionsId, operatorIds: ids),
        ctrl: ctrl, log: false
    )
    guard case let .serverOperatorConditions(updated) = response,
          updated.currentConditions.conditionsId == current.currentConditions.conditionsId,
          updated.currentConditions.conditionsCommit == XauXatNetworkAgreement.commit else { throw unavailable }
    let confirmed = updated.serverOperators.filter(\.enabled)
    guard Set(confirmed.map(\.operatorId)) == Set(ids),
          confirmed.allSatisfy({ $0.conditionsAcceptance.conditionsAccepted }) else { throw unavailable }
    return updated
}

func apiStartChat(ctrl: chat_ctrl? = nil) throws -> Bool {
    try xauXatConfirmNetworkAgreement(ctrl: ctrl)
    let r: ChatResponse0 = try chatSendCmdSync(.startChat(mainApp: true, enableSndFiles: true), ctrl: ctrl)
    switch r {
    case .chatStarted, .chatRunning:
        if ctrl == nil, xauXatStorageScope() == .primary { XauXatNetworkAgreement.confirmPrimaryStore() }
        if case .chatStarted = r { return true }
        return false
    default: throw r.unexpected
    }
}

func apiCheckChatRunning() throws -> Bool {
    let r: ChatResponse0 = try chatSendCmdSync(.checkChatRunning)
    switch r {
    case .chatRunning: return true
    case .chatStopped: return false
    default: throw r.unexpected
    }
}

func apiStopChat() async throws {
    let r: ChatResponse0 = try await chatSendCmd(.apiStopChat)
    switch r {
    case .chatStopped: return
    default: throw r.unexpected
    }
}

// Spec: spec/architecture.md#apiActivateChat
@discardableResult
func apiActivateChat() -> Bool {
    guard isChatStoreOpen() || chatReopenStore() else { return false }
    do {
        try xauXatConfirmNetworkAgreement()
        try sendCommandOkRespSync(.apiActivateChat(restoreChat: true))
        return true
    } catch {
        logger.error("apiActivateChat error: \(responseError(error))")
        return false
    }
}

// Spec: spec/architecture.md#apiSuspendChat
func apiSuspendChat(timeoutMicroseconds: Int) {
    do {
        try sendCommandOkRespSync(.apiSuspendChat(timeoutMicroseconds: timeoutMicroseconds))
    } catch {
        logger.error("apiSuspendChat error: \(responseError(error))")
    }
}

// Spec: spec/services/files.md#apiSetAppFilePaths
func apiSetAppFilePaths(filesFolder: String, tempFolder: String, assetsFolder: String, ctrl: chat_ctrl? = nil) throws {
    let r: ChatResponse2 = try chatSendCmdSync(.apiSetAppFilePaths(filesFolder: filesFolder, tempFolder: tempFolder, assetsFolder: assetsFolder), ctrl: ctrl)
    if case .cmdOk = r { return }
    throw r.unexpected
}

// Spec: spec/services/files.md#apiSetEncryptLocalFiles
func apiSetEncryptLocalFiles(_ enable: Bool) throws {
    try sendCommandOkRespSync(.apiSetEncryptLocalFiles(enable: enable))
}

func apiSaveAppSettings(settings: AppSettings) throws {
    try sendCommandOkRespSync(.apiSaveSettings(settings: settings))
}

func apiGetAppSettings(settings: AppSettings) throws -> AppSettings {
    let r: ChatResponse2 = try chatSendCmdSync(.apiGetSettings(settings: settings))
    if case let .appSettings(settings) = r { return settings }
    throw r.unexpected
}

func apiExportArchive(config: ArchiveConfig) async throws -> [ArchiveError] {
    let r: ChatResponse2 = try await chatSendCmd(.apiExportArchive(config: config))
    if case let .archiveExported(archiveErrors) = r { return archiveErrors }
    throw r.unexpected
}

func apiImportArchive(config: ArchiveConfig) async throws -> [ArchiveError] {
    let r: ChatResponse2 = try await chatSendCmd(.apiImportArchive(config: config))
    if case let .archiveImported(archiveErrors) = r { return archiveErrors }
    throw r.unexpected
}

func apiDeleteStorage() async throws {
    let scope = xauXatStorageScope()
    try await sendCommandOkResp(.apiDeleteStorage)
    xauXatRemoveVaultPINs(scope)
}

func apiStorageEncryption(currentKey: String = "", newKey: String = "") async throws {
    try await sendCommandOkResp(.apiStorageEncryption(config: DBEncryptionConfig(currentKey: currentKey, newKey: newKey)))
}

func testStorageEncryption(key: String, ctrl: chat_ctrl? = nil) async throws {
    try await sendCommandOkResp(.testStorageEncryption(key: key), ctrl: ctrl)
}

@MainActor
func apiCreateVault(userID: Int64, scope: XauXatStorageScope) async throws -> Chat {
    guard XauXatPlusEntitlements.shared.isAuthorized(for: .multipleVaults),
          ChatModel.shared.currentUser?.userId == userID, xauXatStorageScope() == scope,
          ChatModel.shared.localChatReady else { throw CancellationError() }
    let response: ChatResponse0 = try await chatSendCmd(.apiCreateNoteFolder(userId: userID))
    guard case let .apiChat(user, chat, _) = response, user.userId == userID,
          case let .local(folder) = chat.chatInfo, folder.additionalFolderID != nil else {
        throw response.unexpected
    }
    return Chat(chat)
}

func apiGetChats() throws -> [ChatData] {
    let userId = try currentUserId("apiGetChats")
    return try apiChatsResponse(chatSendCmdSync(.apiGetChats(userId: userId)))
}

func apiGetChatsAsync() async throws -> [ChatData] {
    try await apiGetChatsAsync(userId: currentUserId("apiGetChats"))
}

private func apiGetChatsAsync(userId: Int64) async throws -> [ChatData] {
    let response: ChatResponse0 = try await chatSendCmd(.apiGetChats(userId: userId))
    guard case let .apiChats(user, chats) = response, user.userId == userId else { throw response.unexpected }
    return chats
}

/// Read previews already stored by the notification extension as soon as the
/// selected store is available. Relay reconnection can continue independently.
@MainActor @discardableResult
func refreshXauXatChatList() async -> Bool {
    let model = ChatModel.shared
    guard let userId = model.currentUser?.userId else { return false }
    let scope = xauXatStorageScope()
    let request = UUID()
    func available() -> Bool {
        !Task.isCancelled && xauXatAppIsForeground() && model.currentUser?.userId == userId
            && xauXatStorageScope() == scope && xauXatRecoverySessionState() == .running
            && chatControllerMatchesCurrentStorage()
    }
    guard available() else { return false }
    model.chatListRefreshID = request
    for attempt in 0..<2 {
        let revision = model.chatListRevision
        do {
            let chats = try await apiGetChatsAsync(userId: userId)
            guard available(), model.chatListRefreshID == request else { return false }
            // An incoming event or read may have changed the list while the
            // query was in flight. Fetch again instead of undoing that event.
            guard model.chatListRevision == revision else { continue }
            model.applyForegroundChats(chats)
            return true
        } catch {
            guard attempt == 0 else { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard available(), model.chatListRefreshID == request else { return false }
        }
    }
    logger.error("XauXat could not refresh foreground chat previews")
    return false
}

private func apiChatsResponse(_ r: ChatResponse0) throws -> [ChatData] {
    if case let .apiChats(_, chats) = r { return chats }
    throw r.unexpected
}

func apiGetChatTags() throws -> [ChatTag] {
    let userId = try currentUserId("apiGetChatTags")
    let r: ChatResponse0 = try chatSendCmdSync(.apiGetChatTags(userId: userId))
    if case let .chatTags(_, tags) = r { return tags }
    throw r.unexpected
}

func apiGetChatTagsAsync() async throws -> [ChatTag] {
    let userId = try currentUserId("apiGetChatTags")
    let r: ChatResponse0 = try await chatSendCmd(.apiGetChatTags(userId: userId))
    if case let .chatTags(_, tags) = r { return tags }
    throw r.unexpected
}

let loadItemsPerPage = 50

func apiGetChat(chatId: ChatId, scope: GroupChatScope?, contentTag: MsgContentTag? = nil, pagination: ChatPagination, search: String = "") async throws -> (Chat, NavigationInfo) {
    let r: ChatResponse0 = try await chatSendCmd(.apiGetChat(chatId: chatId, scope: scope, contentTag: contentTag, pagination: pagination, search: search))
    if case let .apiChat(_, chat, navInfo) = r { return (Chat.init(chat), navInfo ?? NavigationInfo()) }
    throw r.unexpected
}

func apiGetChatContentTypes(chatId: ChatId, scope: GroupChatScope? = nil) async throws -> [MsgContentTag] {
    let r: ChatResponse0 = try await chatSendCmd(.apiGetChatContentTypes(chatId: chatId, scope: scope))
    if case let .chatContentTypes(types) = r { return types.filter { if case .unknown = $0 { return false }; return true } }
    throw r.unexpected
}

@MainActor
func loadChat(chat: Chat, im: ItemsModel, contentTag: MsgContentTag? = nil, search: String = "", clearItems: Bool = true) async {
    _ = await loadChat(chatId: chat.chatInfo.id, im: im, contentTag: contentTag, search: search, clearItems: clearItems)
}

@MainActor
func waitForMessageHistoryAccess(userId: Int64?, alternateStore: Bool, requestIsCurrent: @MainActor () -> Bool) async -> Bool {
    while !Task.isCancelled && requestIsCurrent()
        && ChatModel.shared.currentUser?.userId == userId
        && (xauXatStorageScope() == .decoy) == alternateStore
        && (kcDecoyPassword.get() == nil || ChatModel.shared.contentViewAccessAuthenticated)
        && UIApplication.shared.applicationState != .background {
        if UIApplication.shared.applicationState == .active && AppSheetState.shared.scenePhaseActive { return true }
        // Authentication can finish before the scene becomes active again.
        // Keep the authorized request pending instead of silently dropping it.
        do { try await Task.sleep(nanoseconds: 25_000_000) }
        catch { return false }
    }
    return false
}

@MainActor
func shouldRetryMessageHistory(chat: Chat, im: ItemsModel) -> Bool {
    guard !im.isLoading else { return false }
    let interrupted = im.messageLoadInterrupted == chat.id
        && im.messageLoadUserId == ChatModel.shared.currentUser?.userId
        && im.messageLoadAlternateStore == (xauXatStorageScope() == .decoy)
    return im.messageLoadError == chat.id || interrupted
        || (im.reversedChatItems.isEmpty && !chat.chatItems.isEmpty)
}

@MainActor
@discardableResult
func loadChat(chatId: ChatId, im: ItemsModel, contentTag: MsgContentTag? = nil, search: String = "", openAroundItemId: ChatItem.ID? = nil, clearItems: Bool = true, onStarted: @MainActor () -> Void = {}) async -> Bool {
    let model = ChatModel.shared
    let userId = model.currentUser?.userId
    let alternateStore = xauXatStorageScope() == .decoy
    guard !Task.isCancelled, userId != nil,
          UIApplication.shared.applicationState != .background,
          kcDecoyPassword.get() == nil || model.contentViewAccessAuthenticated else { return false }
    let requestId = UUID()
    let differentChat = im.messageLoadChatId != chatId || im.messageLoadUserId != userId
        || im.messageLoadAlternateStore != alternateStore
    im.messageLoadId = requestId
    im.messageLoadChatId = chatId
    im.messageLoadUserId = userId
    im.messageLoadAlternateStore = alternateStore
    im.messageLoadError = nil
    im.messageLoadInterrupted = nil
    var completed = false
    func ownsRequest() -> Bool {
        !Task.isCancelled && im.messageLoadId == requestId
            && model.currentUser?.userId == userId
            && (xauXatStorageScope() == .decoy) == alternateStore
            && (kcDecoyPassword.get() == nil || model.contentViewAccessAuthenticated)
    }
    func isCurrent() -> Bool {
        ownsRequest()
            && UIApplication.shared.applicationState == .active
            && AppSheetState.shared.scenePhaseActive
    }
    // Background-to-foreground refreshes preserve the current scroll position;
    // only a fresh navigation/replacement should trigger initial positioning.
    if clearItems || differentChat { im.isLoading = true }
    var progress: Task<Void, Never>?
    defer {
        progress?.cancel()
        // An older request must not hide a newer request's progress.
        if im.messageLoadId == requestId {
            if !completed { im.messageLoadInterrupted = chatId }
            im.isLoading = false
            im.showLoadingProgress = nil
        }
    }
    guard await waitForMessageHistoryAccess(userId: userId, alternateStore: alternateStore, requestIsCurrent: ownsRequest) else { return false }
    // A cross-chat around-item jump navigates only on success. Keep its source
    // history intact until then; the loader replaces it atomically on success.
    if differentChat && clearItems {
        im.reversedChatItems = []
        im.chatState.clear()
    }
    onStarted()
    progress = Task { @MainActor in
        try? await Task.sleep(nanoseconds: 500_000_000)
        if !Task.isCancelled && isCurrent() { im.showLoadingProgress = chatId }
    }
    let pagination: ChatPagination = if let openAroundItemId {
        .around(chatItemId: openAroundItemId, count: loadItemsPerPage)
    } else if contentTag == nil && search.isEmpty {
        .initial(count: loadItemsPerPage)
    } else {
        .last(count: loadItemsPerPage)
    }
    for attempt in 0..<3 {
        guard isCurrent() else { return false }
        if attempt == 0 && !isChatStoreOpen() {
            if reopenChatStoreForHistory() {
                XauXatConnectionRecoveryManager.shared.sessionUnavailable()
            } else {
                do {
                    try await XauXatConnectionRecoveryManager.shared.reconnect(.all, reason: .foreground)
                } catch {
                    logger.error("Chat history session is unavailable")
                }
            }
        }
        guard isCurrent() else { return false }
        if isChatStoreOpen(), await apiLoadMessages(
            chatId, im, pagination, contentTag, search, openAroundItemId,
            { 0...0 }, replaceItems: clearItems || differentChat, canApply: isCurrent
        ) {
            guard isCurrent() else { return false }
            completed = true
            im.messageLoadInterrupted = nil
            return true
        }
        guard isCurrent() else { return false }
        if attempt < 2 {
            do { try await Task.sleep(nanoseconds: attempt == 0 ? 250_000_000 : 750_000_000) }
            catch { return false }
        }
    }
    if isCurrent() {
        completed = true
        im.messageLoadInterrupted = nil
        im.messageLoadError = chatId
    }
    return false
}

func apiGetChatItemInfo(type: ChatType, id: Int64, scope: GroupChatScope?, itemId: Int64) async throws -> ChatItemInfo {
    let r: ChatResponse0 = try await chatSendCmd(.apiGetChatItemInfo(type: type, id: id, scope: scope, itemId: itemId))
    if case let .chatItemInfo(_, _, chatItemInfo) = r { return chatItemInfo }
    throw r.unexpected
}

func apiPlanForwardChatItems(type: ChatType, id: Int64, scope: GroupChatScope?, itemIds: [Int64]) async throws -> ([Int64], ForwardConfirmation?) {
    let r: ChatResponse1 = try await chatSendCmd(.apiPlanForwardChatItems(fromChatType: type, fromChatId: id, fromScope: scope, itemIds: itemIds))
    if case let .forwardPlan(_, chatItemIds, forwardConfimation) = r { return (chatItemIds, forwardConfimation) }
    throw r.unexpected
}

func apiShareChatMsgContent(shareChatType: ChatType, shareChatId: Int64, toChatType: ChatType, toChatId: Int64, toScope: GroupChatScope?, sendAsGroup: Bool) async throws -> MsgContent {
    let r: ChatResponse1 = try await chatSendCmd(.apiShareChatMsgContent(shareChatType: shareChatType, shareChatId: shareChatId, toChatType: toChatType, toChatId: toChatId, toScope: toScope, sendAsGroup: sendAsGroup))
    if case let .chatMsgContent(_, mc) = r { return mc }
    throw r.unexpected
}

func apiShareMyAddress(toChatType: ChatType, toChatId: Int64, toScope: GroupChatScope?, sendAsGroup: Bool) async throws -> MsgContent {
    let r: ChatResponse1 = try await chatSendCmd(.apiShareMyAddress(toChatType: toChatType, toChatId: toChatId, toScope: toScope, sendAsGroup: sendAsGroup))
    if case let .chatMsgContent(_, mc) = r { return mc }
    throw r.unexpected
}

@MainActor
private func freeVaultLimitForWrite() async -> Bool? {
    guard let owner = ChatModel.shared.currentUser?.userId else { return nil }
    let scope = xauXatStorageScope()
    let limited = await XauXatPlusConfiguration.requiresFreeVaultLimit()
    guard !Task.isCancelled, owner == ChatModel.shared.currentUser?.userId,
          scope == xauXatStorageScope() else { return nil }
    return limited
}

func apiForwardChatItems(toChatType: ChatType, toChatId: Int64, toScope: GroupChatScope?, sendAsGroup: Bool = false, fromChatType: ChatType, fromChatId: Int64, fromScope: GroupChatScope?, itemIds: [Int64], ttl: Int?) async -> [ChatItem]? {
    let freeVault: Bool
    if toChatType == .local {
        guard let limited = await freeVaultLimitForWrite() else { return nil }
        freeVault = limited
    } else {
        freeVault = false
    }
    let cmd: ChatCommand = .apiForwardChatItems(freeVault: freeVault, toChatType: toChatType, toChatId: toChatId, toScope: toScope, sendAsGroup: sendAsGroup, fromChatType: fromChatType, fromChatId: fromChatId, fromScope: fromScope, itemIds: itemIds, ttl: ttl)
    return await processSendMessageCmd(toChatType: toChatType, cmd: cmd)
}

func apiCreateChatTag(tag: ChatTagData) async throws -> [ChatTag] {
    let r: ChatResponse0 = try await chatSendCmd(.apiCreateChatTag(tag: tag))
    if case let .chatTags(_, userTags) = r {
        return userTags
    }
    throw r.unexpected
}

func apiSetChatTags(type: ChatType, id: Int64, tagIds: [Int64]) async throws -> ([ChatTag], [Int64]) {
    let r: ChatResponse0 = try await chatSendCmd(.apiSetChatTags(type: type, id: id, tagIds: tagIds))
    if case let .tagsUpdated(_, userTags, chatTags) = r {
        return (userTags, chatTags)
    }
    throw r.unexpected
}

func apiDeleteChatTag(tagId: Int64) async throws  {
    try await sendCommandOkResp(.apiDeleteChatTag(tagId: tagId))
}

func apiUpdateChatTag(tagId: Int64, tag: ChatTagData) async throws  {
    try await sendCommandOkResp(.apiUpdateChatTag(tagId: tagId, tagData: tag))
}

func apiReorderChatTags(tagIds: [Int64]) async throws {
    try await sendCommandOkResp(.apiReorderChatTags(tagIds: tagIds))
}

// A direct photo command can stall before there is an item in the outbox.
// The upload and delivery events after acceptance have their own lifecycle.
private func watchDirectCommand(type: ChatType, live: Bool, messages: [ComposedMessage]) -> Bool {
    guard type == .direct, !live else { return false }
    return messages.allSatisfy { message in
        guard message.fileSource != nil else { return true }
        switch message.msgContent {
        case .image, .xauXatImage: return true
        default: return false
        }
    }
}

func apiSendMessages(type: ChatType, id: Int64, scope: GroupChatScope?, sendAsGroup: Bool = false, live: Bool = false, ttl: Int? = nil, sign: Bool = false, composedMessages: [ComposedMessage]) async -> [ChatItem]? {
    if type == .group {
        let allowed = await MainActor.run {
            guard let chat = ChatModel.shared.getGroupChat(id), chat.chatInfo.isSharedVault else { return true }
            return ChatModel.shared.chatId == chat.id && XauXatPlusEntitlements.shared.isAuthorized(for: .sharedVaults)
        }
        guard allowed else { return nil }
    }
    if type == .direct {
        let contact = await MainActor.run { () -> Contact? in
            guard let chat = ChatModel.shared.getContactChat(id),
                  case let .direct(contact) = chat.chatInfo else { return nil }
            return contact
        }
        if let contact, !xauXatContactInvitePermissions(contact).messages {
            AlertManager.shared.showAlertMsg(
                title: "Messages unavailable",
                message: "This contact invite does not allow messages."
            )
            return nil
        }
    }
    let cmd: ChatCommand = .apiSendMessages(type: type, id: id, scope: scope, sendAsGroup: sendAsGroup, live: live, ttl: ttl, sign: sign, composedMessages: composedMessages)
    let hasAttachment = composedMessages.contains { $0.fileSource != nil }
    let start = ProcessInfo.processInfo.systemUptime
    let items = await processSendMessageCmd(toChatType: type, cmd: cmd,
                                            watchDirectSend: watchDirectCommand(type: type, live: live, messages: composedMessages))
    if hasAttachment {
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        logger.info("Attachment send command completed in \(elapsed, privacy: .public) ms")
    }
    return items
}

@MainActor
func showSendSessionError(_ error: Error? = nil) {
    if let error, let message = EmbeddedTorManager.shared.torFailureMessage(for: error)
        ?? (error as? XauXatConnectionRecoveryManager.RecoveryError)?.errorDescription {
        AlertManager.shared.showAlert(Alert(title: Text("Error sending message"), message: Text(verbatim: message)))
    } else {
        AlertManager.shared.showAlertMsg(title: "Error sending message", message: "Chat is still opening. Retry when initialization finishes.")
    }
}

// The session can suspend after a tap or during media preparation. Check
// again before registering delivery or calling the native send command.
@MainActor
private func beginDirectSend() -> UUID? {
    guard xauXatRecoverySessionState() == .running else {
        showSendSessionError()
        return nil
    }
    let token = OutboundDeliveryManager.shared.beginSend()
    let network = ChatModel.shared.networkInfo.networkType
    let multiplier: TimeInterval = network == .cellular || network == .none ? 1.5 : 1
    let timeout = TimeInterval(getNetCfg().tcpTimeout.interactiveTimeout) / 1_000_000 * multiplier
    XauXatConnectionRecoveryManager.shared.directSendStarted(token, timeout: timeout)
    return token
}

private func processSendMessageCmd(toChatType: ChatType, cmd: ChatCommand, watchDirectSend: Bool = false) async -> [ChatItem]? {
    let deliveryToken: UUID
    if watchDirectSend {
        guard let token = await beginDirectSend() else { return nil }
        deliveryToken = token
    } else {
        deliveryToken = OutboundDeliveryManager.shared.beginSend()
    }
    let r: APIResult<ChatResponse1> = await chatApiSendCmd(cmd, bgTask: false)
    if case let .result(.newChatItems(_, aChatItems)) = r {
        if watchDirectSend { await XauXatConnectionRecoveryManager.shared.directSendFinished(deliveryToken, accepted: true) }
        let cItems = aChatItems.map { $0.chatItem }
        OutboundDeliveryManager.shared.register(deliveryToken, itemIds: cItems.map(\.id))
        return cItems
    }

    if watchDirectSend { await XauXatConnectionRecoveryManager.shared.directSendFinished(deliveryToken, accepted: false) }
    OutboundDeliveryManager.shared.commandFailed(deliveryToken)
    if toChatType == .direct, let networkErrorAlert = networkErrorAlert(r) {
        await MainActor.run { showAlert(networkErrorAlert) }
    } else {
        sendMessageErrorAlert(r.unexpected)
    }
    return nil
}

func apiCreateChatItems(noteFolderId: Int64, composedMessages: [ComposedMessage]) async -> [ChatItem]? {
    guard let freeVault = await freeVaultLimitForWrite() else { return nil }
    let r: APIResult<ChatResponse1> = await chatApiSendCmd(.apiCreateChatItems(freeVault: freeVault, noteFolderId: noteFolderId, composedMessages: composedMessages))
    if case let .result(.newChatItems(_, aChatItems)) = r { return aChatItems.map { $0.chatItem } }
    createChatItemsErrorAlert(r.unexpected)
    return nil
}

func apiReportMessage(groupId: Int64, chatItemId: Int64, reportReason: ReportReason, reportText: String) async -> [ChatItem]? {
    let r: APIResult<ChatResponse1> = await chatApiSendCmd(.apiReportMessage(groupId: groupId, chatItemId: chatItemId, reportReason: reportReason, reportText: reportText))
    if case let .result(.newChatItems(_, aChatItems)) = r { return aChatItems.map { $0.chatItem } }

    logger.error("apiReportMessage error: \(r.responseType)")
    AlertManager.shared.showAlertMsg(
        title: "Error creating report",
        message: "Error: \(responseError(r.unexpected))"
    )
    return nil
}

private func sendMessageErrorAlert(_ r: ChatError) {
    if let alert = r.freeVaultAlert {
        AlertManager.shared.showAlertMsg(title: alert.title, message: alert.message)
        return
    }
    logger.error("send message error: \(r.errorType)")
    AlertManager.shared.showAlertMsg(
        title: "Error sending message",
        message: "Error: \(responseError(r))"
    )
}

private func createChatItemsErrorAlert(_ r: ChatError) {
    if let alert = r.freeVaultAlert {
        AlertManager.shared.showAlertMsg(title: alert.title, message: alert.message)
        return
    }
    logger.error("apiCreateChatItems error: \(r.errorType)")
    AlertManager.shared.showAlertMsg(
        title: "Error creating message",
        message: "Error: \(responseError(r))"
    )
}

func apiUpdateChatItem(type: ChatType, id: Int64, scope: GroupChatScope?, itemId: Int64, updatedMessage: UpdatedMessage, live: Bool = false) async throws -> ChatItem {
    let r: ChatResponse1 = try await chatSendCmd(.apiUpdateChatItem(type: type, id: id, scope: scope, itemId: itemId, updatedMessage: updatedMessage, live: live), bgDelay: msgDelay)
    switch r {
    case let .chatItemUpdated(_, aChatItem): return aChatItem.chatItem
    case let .chatItemNotChanged(_, aChatItem): return aChatItem.chatItem
    default: throw r.unexpected
    }
}

func apiChatItemReaction(type: ChatType, id: Int64, scope: GroupChatScope?, itemId: Int64, add: Bool, reaction: MsgReaction) async throws -> ChatItem {
    let r: ChatResponse1 = try await chatSendCmd(.apiChatItemReaction(type: type, id: id, scope: scope, itemId: itemId, add: add, reaction: reaction), bgDelay: msgDelay)
    if case let .chatItemReaction(_, _, reaction) = r { return reaction.chatReaction.chatItem }
    throw r.unexpected
}

func apiGetReactionMembers(groupId: Int64, itemId: Int64, reaction: MsgReaction) async throws -> [MemberReaction] {
    let userId = try currentUserId("apiGetReactionMemebers")
    let r: ChatResponse1 = try await chatSendCmd(.apiGetReactionMembers(userId: userId, groupId: groupId, itemId: itemId, reaction: reaction ))
    if case let .reactionMembers(_, memberReactions) = r { return memberReactions }
    throw r.unexpected
}

func apiDeleteChatItems(type: ChatType, id: Int64, scope: GroupChatScope?, itemIds: [Int64], mode: CIDeleteMode) async throws -> [ChatItemDeletion] {
    let r: ChatResponse1 = try await chatSendCmd(.apiDeleteChatItem(type: type, id: id, scope: scope, itemIds: itemIds, mode: mode), bgDelay: msgDelay)
    if case let .chatItemsDeleted(_, items, _) = r { return items }
    throw r.unexpected
}

func apiDeleteMemberChatItems(groupId: Int64, itemIds: [Int64]) async throws -> [ChatItemDeletion] {
    let r: ChatResponse1 = try await chatSendCmd(.apiDeleteMemberChatItem(groupId: groupId, itemIds: itemIds), bgDelay: msgDelay)
    if case let .chatItemsDeleted(_, items, _) = r { return items }
    throw r.unexpected
}

func apiArchiveReceivedReports(groupId: Int64) async throws -> ChatResponse1 {
    let r: ChatResponse1 = try await chatSendCmd(.apiArchiveReceivedReports(groupId: groupId), bgDelay: msgDelay)
    if case .groupChatItemsDeleted = r { return r }
    throw r.unexpected
}

func apiDeleteReceivedReports(groupId: Int64, itemIds: [Int64], mode: CIDeleteMode) async throws -> [ChatItemDeletion] {
    let r: ChatResponse1 = try await chatSendCmd(.apiDeleteReceivedReports(groupId: groupId, itemIds: itemIds, mode: mode), bgDelay: msgDelay)
    if case let .chatItemsDeleted(_, chatItemDeletions, _) = r { return chatItemDeletions }
    throw r.unexpected
}

private let defaultXauXatNotificationModeIntent = "xauXatNotificationModeIntent"
private let maxXauXatNotificationRegistrationRetries = 2

func xauXatNotificationModeIntent() -> NotificationsMode? {
    guard let rawValue = UserDefaults.standard.string(forKey: defaultXauXatNotificationModeIntent) else { return nil }
    return NotificationsMode(rawValue: rawValue)
}

func xauXatSetNotificationModeIntent(_ mode: NotificationsMode) {
    UserDefaults.standard.set(mode.rawValue, forKey: defaultXauXatNotificationModeIntent)
}

func xauXatMigrateNotificationModeIntentIfNeeded(_ actualMode: NotificationsMode) {
    if xauXatNotificationModeIntent() == nil {
        xauXatSetNotificationModeIntent(actualMode)
    }
}

@MainActor
func xauXatApplyNotificationMode(
    _ mode: NotificationsMode, onSuperseded: @escaping () -> Void = {},
    completion: @escaping (Bool) -> Void
) {
    let m = ChatModel.shared
    let request = UUID()
    m.notificationModeRequest = request
    let finish: (Bool) -> Void = { authorized in
        guard m.notificationModeRequest == request else {
            onSuperseded()
            return
        }
        m.notificationModeRequest = nil
        guard authorized else { completion(false); return }
        xauXatSetNotificationModeIntent(mode)
        m.notificationMode = mode
        m.notificationRegistrationError = nil
        if mode != .off {
            UIApplication.shared.registerForRemoteNotifications()
        }
        reconcileXauXatNotificationRegistration(token: m.deviceToken)
        completion(true)
    }

    if mode == .off {
        finish(true)
    } else {
        NtfManager.shared.requestAuthorization(
            onDeny: {
                DispatchQueue.main.async { finish(false) }
            },
            onAuthorized: {
                DispatchQueue.main.async { finish(true) }
            }
        )
    }
}

func apiGetNtfToken() -> (DeviceToken?, NtfTknStatus?, NotificationsMode, String?) {
    let r: APIResult<ChatResponse2> = chatApiSendCmdSync(.apiGetNtfToken, log: false)
    switch r {
    case let .result(.ntfToken(token, status, ntfMode, ntfServer)): return (token, status, ntfMode, ntfServer)
    case .error(.errorAgent(.CMD(.PROHIBITED, _))): return (nil, nil, .off, nil)
    default:
        logger.debug("apiGetNtfToken response: \(r.responseType)")
        return (nil, nil, .off, nil)
    }
}

func apiRegisterToken(token: DeviceToken, notificationMode: NotificationsMode) async throws -> NtfTknStatus {
    let r: ChatResponse2 = try await chatSendCmd(.apiRegisterToken(token: token, notificationMode: notificationMode), log: false)
    if case let .ntfTokenStatus(status) = r { return status }
    throw r.unexpected
}

// The native token query can wait for the agent during suspension. Never
// occupy the main actor (or a cooperative executor thread) with that wait.
private func readNotificationToken() async -> (DeviceToken?, NtfTknStatus?, NotificationsMode, String?)? {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            guard isChatStoreOpen(), hasChatCtrl() else {
                continuation.resume(returning: nil)
                return
            }
            continuation.resume(returning: apiGetNtfToken())
        }
    }
}

@MainActor
func refreshNotificationSettings() async {
    let m = ChatModel.shared
    let scope = xauXatStorageScope()
    let intent = xauXatNotificationModeIntent()
    guard xauXatAppIsForeground(), xauXatRecoverySessionState() == .running,
          !m.notificationRegistrationInFlight, let result = await readNotificationToken(),
          !Task.isCancelled, xauXatAppIsForeground(), xauXatRecoverySessionState() == .running,
          scope == xauXatStorageScope(), intent == xauXatNotificationModeIntent(),
          !m.notificationRegistrationInFlight else { return }
    (m.savedToken, m.tokenStatus, m.notificationMode, m.notificationServer) = result
}

/// Every path that makes the session usable again after a return to the
/// foreground ends here: the scene callback, or unlocking if a PIN selects the
/// profile. Call wake retries here what failed earlier; a deferred notification
/// pass reaches it by itself.
@MainActor
func resumePendingNotificationRegistration() {
    if ChatModel.shared.notificationRegistrationPending {
        reconcileXauXatNotificationRegistration()
    } else if xauXatAppIsForeground(), xauXatRecoverySessionState() == .running, isXauXatTorReady() {
        XauXatCallWakeManager.shared.returnedToForeground()
    }
}

/// Call wake depends on the notification mode. It reconciles at the end of every
/// pass that settles the mode, not of one that is deferred, superseded or retried.
func reconcileXauXatNotificationRegistration(token: DeviceToken? = nil, retryAttempt: Int = 0) {
    Task { @MainActor in
        let m = ChatModel.shared
        if let token { m.deviceToken = token }

        guard m.chatRunning == true, !m.notificationRegistrationInFlight else { return }
        let scope = xauXatStorageScope()
        @MainActor func available() -> Bool {
            guard scope == xauXatStorageScope(), m.chatRunning == true else { return false }
            guard xauXatAppIsForeground(), xauXatRecoverySessionState() == .running else {
                m.notificationRegistrationPending = true
                return false
            }
            return true
        }
        guard available() else { return }
        m.notificationRegistrationPending = false
        let mode = xauXatNotificationModeIntent() ?? m.notificationMode
        let currentToken = m.deviceToken ?? m.savedToken
        let tokenChanged = if let currentToken, let savedToken = m.savedToken {
            currentToken.cmdString != savedToken.cmdString
        } else {
            currentToken != nil && m.savedToken == nil
        }

        if mode != .off && currentToken == nil {
            m.notificationMode = mode
            m.notificationRegistrationError = nil
            XauXatCallWakeManager.shared.reconcile()
            return
        }
        if mode == .off && m.savedToken == nil {
            m.notificationMode = .off
            m.tokenRegistered = false
            m.notificationRegistrationError = nil
            XauXatCallWakeManager.shared.reconcile()
            return
        }

        m.notificationRegistrationInFlight = true
        defer {
            m.notificationRegistrationInFlight = false
            // A profile opened during this pass had its own pass refused.
            if scope != xauXatStorageScope(), m.chatRunning == true {
                reconcileXauXatNotificationRegistration()
            }
        }
        if mode != .off, m.tokenRegistered, !tokenChanged, let currentToken {
            let result = await readNotificationToken()
            guard available() else { return }
            guard (xauXatNotificationModeIntent() ?? m.notificationMode) == mode,
                  (m.deviceToken ?? m.savedToken)?.cmdString == currentToken.cmdString else {
                reconcileXauXatNotificationRegistration()
                return
            }
            guard let (registeredToken, status, registeredMode, _) = result else {
                m.notificationRegistrationPending = true
                return
            }
            if registeredMode == mode, status?.workingToken == true,
               registeredToken?.cmdString == currentToken.cmdString {
                XauXatCallWakeManager.shared.reconcile()
                return
            }
        }
        m.notificationRegistrationError = nil
        logger.debug("reconcileXauXatNotificationRegistration \(mode.rawValue), attempt \(retryAttempt + 1)")

        do {
            let status: NtfTknStatus?
            if mode == .off {
                if let savedToken = m.savedToken {
                    try await apiDeleteToken(token: savedToken)
                }
                status = nil
            } else if let currentToken {
                status = try await apiRegisterToken(token: currentToken, notificationMode: mode)
            } else {
                status = nil
            }

            // Remember an accepted change even if suspension delays the
            // readback. A later opt-out must still delete the accepted token.
            guard scope == xauXatStorageScope(), m.chatRunning == true else { return }
            m.savedToken = mode == .off ? nil : currentToken
            m.tokenRegistered = false
            guard available() else { return }
            let result = await readNotificationToken()
            guard available() else { return }
            guard let (savedToken, actualStatus, actualMode, server) = result else {
                m.notificationRegistrationPending = true
                return
            }
            m.savedToken = mode == .off ? nil : savedToken ?? currentToken
            m.tokenStatus = mode == .off ? .new : actualStatus ?? status
            let latestMode = xauXatNotificationModeIntent() ?? mode
            m.notificationMode = latestMode
            m.notificationServer = server
            m.tokenRegistered = mode != .off && actualMode == mode && actualStatus?.workingToken == true
                && savedToken?.cmdString == currentToken?.cmdString
            m.reRegisterTknStatus = m.tokenRegistered ? nil : actualStatus ?? status
            let latestToken = m.deviceToken ?? m.savedToken
            if latestMode != mode || (mode != .off && latestToken?.cmdString != currentToken?.cmdString) {
                reconcileXauXatNotificationRegistration(token: m.deviceToken)
            } else if mode != .off,
                      m.tokenRegistered == false,
                      retryAttempt < maxXauXatNotificationRegistrationRetries {
                scheduleXauXatNotificationRegistrationRetry(retryAttempt: retryAttempt + 1)
            } else {
                XauXatCallWakeManager.shared.reconcile()
            }
        } catch {
            guard available() else { return }
            logger.error("Notification registration failed")
            m.tokenRegistered = false
            m.notificationRegistrationError = NSLocalizedString("Check your private connection and try again.", comment: "notification registration")

            let latestToken = m.deviceToken ?? m.savedToken
            if (xauXatNotificationModeIntent() ?? mode) != mode || latestToken?.cmdString != currentToken?.cmdString {
                reconcileXauXatNotificationRegistration()
            } else if retryAttempt < maxXauXatNotificationRegistrationRetries {
                scheduleXauXatNotificationRegistrationRetry(retryAttempt: retryAttempt + 1)
            } else {
                XauXatCallWakeManager.shared.reconcile()
            }
        }
    }
}

@MainActor
private func scheduleXauXatNotificationRegistrationRetry(retryAttempt: Int) {
    Task {
        let delay: UInt64 = retryAttempt == 1 ? 2_000_000_000 : 8_000_000_000
        try? await Task.sleep(nanoseconds: delay)
        guard !Task.isCancelled else { return }
        reconcileXauXatNotificationRegistration(retryAttempt: retryAttempt)
    }
}

func registerToken(token: DeviceToken) {
    reconcileXauXatNotificationRegistration(token: token)
}

func tokenStatusInfo(_ status: NtfTknStatus, register: Bool) -> String {
    String.localizedStringWithFormat(NSLocalizedString("Token status: %@.", comment: "token status"), status.text)
    + "\n" + status.info(register: register)
}

func reRegisterToken(token: DeviceToken) {
    let m = ChatModel.shared
    let mode = m.notificationMode
    logger.debug("reRegisterToken \(mode.rawValue)")
    Task {
        do {
            let status = try await apiRegisterToken(token: token, notificationMode: mode)
            await MainActor.run {
                m.tokenStatus = status
                showAlert(
                    status.workingToken
                    ? NSLocalizedString("Notifications status", comment: "alert title")
                    : NSLocalizedString("Notifications error", comment: "alert title"),
                    message: tokenStatusInfo(status, register: false)
                )
            }
        } catch {
            logger.error("Notification re-registration failed")
            await MainActor.run {
                showAlert(
                    NSLocalizedString("Error registering for notifications", comment: "alert title"),
                    message: NSLocalizedString("Check your private connection and try again.", comment: "notification registration")
                )
            }
        }
    }
}

func apiVerifyToken(token: DeviceToken, nonce: String, code: String) async throws {
    try await sendCommandOkResp(.apiVerifyToken(token: token, nonce: nonce, code: code), log: false)
}

func apiCheckToken(token: DeviceToken) async throws -> NtfTknStatus {
    let r: ChatResponse2 = try await chatSendCmd(.apiCheckToken(token: token), log: false)
    if case let .ntfTokenStatus(status) = r { return status }
    throw r.unexpected
}

func apiDeleteToken(token: DeviceToken) async throws {
    try await sendCommandOkResp(.apiDeleteToken(token: token), log: false)
}

func testProtoServer(server: String) async throws -> Result<(), ProtocolTestFailure> {
    let userId = try currentUserId("testProtoServer")
    let r: ChatResponse0 = try await chatSendCmd(.apiTestProtoServer(userId: userId, server: server))
    if case let .serverTestResult(_, _, testFailure) = r {
        if let t = testFailure {
            return .failure(t)
        }
        return .success(())
    }
    throw r.unexpected
}

func testChatRelay(address: String) async throws -> (RelayProfile?, RelayTestFailure?) {
    let userId = try currentUserId("testChatRelay")
    let r: ChatResponse0 = try await chatSendCmd(.apiTestChatRelay(userId: userId, address: address))
    if case let .chatRelayTestResult(_, relayProfile, relayTestFailure) = r {
        return (relayProfile, relayTestFailure)
    }
    throw r.unexpected
}

func getServerOperators() async throws -> ServerOperatorConditions {
    let r: ChatResponse0 = try await chatSendCmd(.apiGetServerOperators)
    if case let .serverOperatorConditions(conditions) = r { return conditions }
    logger.error("getServerOperators error: \(r.responseType)")
    throw r.unexpected
}

func getServerOperatorsSync() throws -> ServerOperatorConditions {
    let r: ChatResponse0 = try chatSendCmdSync(.apiGetServerOperators)
    if case let .serverOperatorConditions(conditions) = r { return conditions }
    logger.error("getServerOperators error: \(r.responseType)")
    throw r.unexpected
}

func setServerOperators(operators: [ServerOperator]) async throws -> ServerOperatorConditions {
    let r: ChatResponse0 = try await chatSendCmd(.apiSetServerOperators(operators: operators))
    if case let .serverOperatorConditions(conditions) = r { return conditions }
    logger.error("setServerOperators error: \(r.responseType)")
    throw r.unexpected
}

func getUserServers() async throws -> [UserOperatorServers] {
    let userId = try currentUserId("getUserServers")
    let r: ChatResponse0 = try await chatSendCmd(.apiGetUserServers(userId: userId))
    if case let .userServers(_, userServers) = r { return userServers }
    logger.error("getUserServers error: \(r.responseType)")
    throw r.unexpected
}

func setUserServers(userServers: [UserOperatorServers]) async throws {
    let userId = try currentUserId("setUserServers")
    let r: ChatResponse2 = try await chatSendCmd(.apiSetUserServers(userId: userId, userServers: userServers))
    if case .cmdOk = r { return }
    logger.error("setUserServers error: \(r.responseType)")
    throw r.unexpected
}

func validateServers(userServers: [UserOperatorServers]) async throws -> ([UserServersError], [UserServersWarning]) {
    let userId = try currentUserId("validateServers")
    let r: ChatResponse0 = try await chatSendCmd(.apiValidateServers(userId: userId, userServers: userServers))
    if case let .userServersValidation(_, serverErrors, serverWarnings) = r { return (serverErrors, serverWarnings) }
    logger.error("validateServers error: \(r.responseType)")
    throw r.unexpected
}

func getUsageConditions() async throws -> (UsageConditions, String?, UsageConditions?) {
    let r: ChatResponse0 = try await chatSendCmd(.apiGetUsageConditions)
    if case let .usageConditions(usageConditions, conditionsText, acceptedConditions) = r { return (usageConditions, conditionsText, acceptedConditions) }
    logger.error("getUsageConditions error: \(r.responseType)")
    throw r.unexpected
}

func setConditionsNotified(conditionsId: Int64) async throws {
    let r: ChatResponse2 = try await chatSendCmd(.apiSetConditionsNotified(conditionsId: conditionsId))
    if case .cmdOk = r { return }
    logger.error("setConditionsNotified error: \(r.responseType)")
    throw r.unexpected
}

func acceptConditions(conditionsId: Int64, operatorIds: [Int64]) async throws -> ServerOperatorConditions {
    let r: ChatResponse0 = try await chatSendCmd(.apiAcceptConditions(conditionsId: conditionsId, operatorIds: operatorIds))
    if case let .serverOperatorConditions(conditions) = r { return conditions }
    logger.error("acceptConditions error: \(r.responseType)")
    throw r.unexpected
}

func getChatItemTTL() throws -> ChatItemTTL {
    let userId = try currentUserId("getChatItemTTL")
    return try chatItemTTLResponse(chatSendCmdSync(.apiGetChatItemTTL(userId: userId)))
}

func getChatItemTTLAsync() async throws -> ChatItemTTL {
    let userId = try currentUserId("getChatItemTTLAsync")
    return try chatItemTTLResponse(await chatSendCmd(.apiGetChatItemTTL(userId: userId)))
}

private func chatItemTTLResponse(_ r: ChatResponse0) throws -> ChatItemTTL {
    if case let .chatItemTTL(_, chatItemTTL) = r {
        if let ttl = chatItemTTL {
            return ChatItemTTL(ttl)
        } else {
            throw RuntimeError("chatItemTTLResponse: invalid ttl")
        }
    }
    throw r.unexpected
}

func setChatItemTTL(_ chatItemTTL: ChatItemTTL) async throws {
    let userId = try currentUserId("setChatItemTTL")
    try await sendCommandOkResp(.apiSetChatItemTTL(userId: userId, seconds: chatItemTTL.seconds))
}

@MainActor
func setChatTTL(chatType: ChatType, id: Int64, _ chatItemTTL: ChatTTL) async throws {
    let userId = try currentUserId("setChatItemTTL")
    try await sendCommandOkResp(.apiSetChatTTL(userId: userId, type: chatType, id: id, seconds: chatItemTTL.value))
}

func getNetworkConfig() async throws -> NetCfg? {
    let r: ChatResponse0 = try await chatSendCmd(.apiGetNetworkConfig)
    if case let .networkConfig(cfg) = r { return cfg }
    throw r.unexpected
}

func setNetworkConfig(_ cfg: NetCfg, ctrl: chat_ctrl? = nil) throws {
    let managedCfg = xauXatManagedTorConfig(cfg)
    guard isXauXatManagedTorConfig(managedCfg) else {
        throw RuntimeError("XauXat refused to configure networking before its managed Tor route was ready.")
    }
    let r: ChatResponse2 = try chatSendCmdSync(.apiSetNetworkConfig(networkConfig: managedCfg), ctrl: ctrl)
    if case .cmdOk = r { return }
    throw r.unexpected
}

func apiSetNetworkInfo(_ networkInfo: UserNetworkInfo) throws {
    let r: ChatResponse2 = try chatSendCmdSync(.apiSetNetworkInfo(networkInfo: networkInfo))
    if case .cmdOk = r { return }
    throw r.unexpected
}

/// In the pinned simplexmq core, a changed network configuration already calls
/// reconnectAllServers. Return that fact so recovery does not reconnect twice.
func applyXauXatRecoveryConfiguration() throws -> Bool {
    let desired = xauXatManagedTorConfig(getNetCfg())
    guard isXauXatManagedTorConfig(desired) else {
        throw RuntimeError("XauXat private route is not ready.")
    }
    let response: ChatResponse0 = try chatSendCmdSync(.apiGetNetworkConfig, log: false)
    guard case let .networkConfig(current) = response else { throw response.unexpected }
    guard current != desired else { return false }
    try setNetworkConfig(desired)
    return true
}

func reconnectAllServers(reason: XauXatConnectionRecoveryManager.Reason = .manual) async throws {
    try await XauXatConnectionRecoveryManager.shared.reconnect(.all, reason: reason)
}

func reconnectServer(smpServer: String) async throws {
    let userId = try currentUserId("reconnectServer")
    try await XauXatConnectionRecoveryManager.shared.reconnect(.relays([
        .init(userId: userId, server: smpServer)
    ]), reason: .manual)
}

/// The text shown when setup or a reconnection fails. Those paths verify the
/// Tor route first, so a Tor failure gets its hint; a refusal keeps its own
/// sentence, and only a chat error falls back to its raw description.
@MainActor func xauXatConnectionErrorMessage(_ error: Error) async -> String {
    if let message = EmbeddedTorManager.shared.torFailureMessage(for: error) { return message }
    if let error = error as? RuntimeError { return error.localizedDescription }
    if let message = (error as? LocalizedError)?.errorDescription { return message }
    return responseError(error)
}

func apiSetChatSettings(type: ChatType, id: Int64, chatSettings: ChatSettings) async throws {
    try await sendCommandOkResp(.apiSetChatSettings(type: type, id: id, chatSettings: chatSettings))
}

func apiSetMemberSettings(_ groupId: Int64, _ groupMemberId: Int64, _ memberSettings: GroupMemberSettings) async throws {
    try await sendCommandOkResp(.apiSetMemberSettings(groupId: groupId, groupMemberId: groupMemberId, memberSettings: memberSettings))
}

func apiGetUpdatedGroupLinkData(_ groupId: Int64) async -> GroupInfo? {
    let r: APIResult<ChatResponse0> = await chatApiSendCmd(.apiGetUpdatedGroupLinkData(groupId: groupId))
    if case let .result(.groupInfo(_, groupInfo)) = r { return groupInfo }
    return nil
}

func apiContactInfo(_ contactId: Int64) async throws -> (ConnectionStats?, Profile?) {
    let r: ChatResponse0 = try await chatSendCmd(.apiContactInfo(contactId: contactId))
    if case let .contactInfo(_, _, connStats, customUserProfile) = r { return (connStats, customUserProfile) }
    throw r.unexpected
}

func apiGroupMemberInfoSync(_ groupId: Int64, _ groupMemberId: Int64) throws -> (GroupMember, ConnectionStats?) {
    let r: ChatResponse0 = try chatSendCmdSync(.apiGroupMemberInfo(groupId: groupId, groupMemberId: groupMemberId))
    if case let .groupMemberInfo(_, _, member, connStats_) = r { return (member, connStats_) }
    throw r.unexpected
}

func apiGroupMemberInfo(_ groupId: Int64, _ groupMemberId: Int64) async throws -> (GroupMember, ConnectionStats?) {
    let r: ChatResponse0 = try await chatSendCmd(.apiGroupMemberInfo(groupId: groupId, groupMemberId: groupMemberId))
    if case let .groupMemberInfo(_, _, member, connStats_) = r { return (member, connStats_) }
    throw r.unexpected
}

func apiContactQueueInfo(_ contactId: Int64) async throws -> (RcvMsgInfo?, ServerQueueInfo)? {
    let r: APIResult<ChatResponse0>? = await chatApiSendCmdWithRetry(.apiContactQueueInfo(contactId: contactId))
    if case let .result(.queueInfo(_, rcvMsgInfo, queueInfo)) = r { return (rcvMsgInfo, queueInfo) }
    if let r { throw r.unexpected } else { return nil }
}

func apiGroupMemberQueueInfo(_ groupId: Int64, _ groupMemberId: Int64) async throws -> (RcvMsgInfo?, ServerQueueInfo)? {
    let r: APIResult<ChatResponse0>? = await chatApiSendCmdWithRetry(.apiGroupMemberQueueInfo(groupId: groupId, groupMemberId: groupMemberId))
    if case let .result(.queueInfo(_, rcvMsgInfo, queueInfo)) = r { return (rcvMsgInfo, queueInfo) }
    if let r { throw r.unexpected } else { return nil }
}

func apiSwitchContact(contactId: Int64) throws -> ConnectionStats {
    let r: ChatResponse0 = try chatSendCmdSync(.apiSwitchContact(contactId: contactId))
    if case let .contactSwitchStarted(_, _, connectionStats) = r { return connectionStats }
    throw r.unexpected
}

func apiSwitchGroupMember(_ groupId: Int64, _ groupMemberId: Int64) throws -> ConnectionStats {
    let r: ChatResponse0 = try chatSendCmdSync(.apiSwitchGroupMember(groupId: groupId, groupMemberId: groupMemberId))
    if case let .groupMemberSwitchStarted(_, _, _, connectionStats) = r { return connectionStats }
    throw r.unexpected
}

func apiAbortSwitchContact(_ contactId: Int64) throws -> ConnectionStats {
    let r: ChatResponse0 = try chatSendCmdSync(.apiAbortSwitchContact(contactId: contactId))
    if case let .contactSwitchAborted(_, _, connectionStats) = r { return connectionStats }
    throw r.unexpected
}

func apiAbortSwitchGroupMember(_ groupId: Int64, _ groupMemberId: Int64) throws -> ConnectionStats {
    let r: ChatResponse0 = try chatSendCmdSync(.apiAbortSwitchGroupMember(groupId: groupId, groupMemberId: groupMemberId))
    if case let .groupMemberSwitchAborted(_, _, _, connectionStats) = r { return connectionStats }
    throw r.unexpected
}

func apiSyncContactRatchet(_ contactId: Int64, _ force: Bool) throws -> ConnectionStats {
    let r: ChatResponse0 = try chatSendCmdSync(.apiSyncContactRatchet(contactId: contactId, force: force))
    if case let .contactRatchetSyncStarted(_, _, connectionStats) = r { return connectionStats }
    throw r.unexpected
}

func apiSyncGroupMemberRatchet(_ groupId: Int64, _ groupMemberId: Int64, _ force: Bool) throws -> (GroupMember, ConnectionStats) {
    let r: ChatResponse0 = try chatSendCmdSync(.apiSyncGroupMemberRatchet(groupId: groupId, groupMemberId: groupMemberId, force: force))
    if case let .groupMemberRatchetSyncStarted(_, _, member, connectionStats) = r { return (member, connectionStats) }
    throw r.unexpected
}

func apiGetContactCode(_ contactId: Int64) async throws -> (Contact, String) {
    let r: ChatResponse0 = try await chatSendCmd(.apiGetContactCode(contactId: contactId))
    if case let .contactCode(_, contact, connectionCode) = r { return (contact, connectionCode) }
    throw r.unexpected
}

func apiGetGroupMemberCode(_ groupId: Int64, _ groupMemberId: Int64) async throws -> (GroupMember, String) {
    let r: ChatResponse0 = try await chatSendCmd(.apiGetGroupMemberCode(groupId: groupId, groupMemberId: groupMemberId))
    if case let .groupMemberCode(_, _, member, connectionCode) = r { return (member, connectionCode) }
    throw r.unexpected
}

func apiVerifyContact(_ contactId: Int64, connectionCode: String?) -> (Bool, String)? {
    let r: APIResult<ChatResponse0> = chatApiSendCmdSync(.apiVerifyContact(contactId: contactId, connectionCode: connectionCode))
    if case let .result(.connectionVerified(_, verified, expectedCode)) = r { return (verified, expectedCode) }
    logger.error("apiVerifyContact error: \(r.responseType)")
    return nil
}

func apiVerifyGroupMember(_ groupId: Int64, _ groupMemberId: Int64, connectionCode: String?) -> (Bool, String)? {
    let r: APIResult<ChatResponse0> = chatApiSendCmdSync(.apiVerifyGroupMember(groupId: groupId, groupMemberId: groupMemberId, connectionCode: connectionCode))
    if case let .result(.connectionVerified(_, verified, expectedCode)) = r { return (verified, expectedCode) }
    logger.error("apiVerifyGroupMember error: \(r.responseType)")
    return nil
}

func apiAddContact(incognito: Bool, preparingLock: UUID? = nil) async -> (CreatedConnLink, PendingContactConnection)? {
    do { try await MainActor.run { try xauXatRequireInviteSession() } }
    catch {
        await MainActor.run {
            AlertManager.shared.showAlertMsg(title: "Private connection not ready", message: "\(error.localizedDescription)")
        }
        return nil
    }
    guard let userId = ChatModel.shared.currentUser?.userId else {
        logger.error("apiAddContact: no current user")
        return nil
    }
    let scope = xauXatStorageScope()
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiAddContact(userId: userId, incognito: incognito), bgTask: false)
    if case let .result(.invitation(_, connLinkInv, connection)) = r {
        // The same store can switch profiles while allocation is in flight.
        // Persist the original owner's pending token so their next reload can clean up.
        guard xauXatStorageScope() == scope,
              preparingLock != nil || ChatModel.shared.currentUser?.userId == userId else { return nil }
        // Every newly allocated native ID replaces any stale Keychain policy,
        // including ordinary Free invites without advanced restrictions.
        guard xauXatSaveContactInvitePolicy(XauXatContactInvitePolicy(
            connectionId: connection.pccConnId, createdAt: .now,
            inviteLock: preparingLock.map(XauXatContactInviteLock.preparing),
            preparingUserID: preparingLock == nil ? nil : userId
        )) else {
            guard xauXatStorageScope() == scope, ChatModel.shared.currentUser?.userId == userId else { return nil }
            try? await apiDeleteChat(type: .contactConnection, id: connection.apiId)
            await MainActor.run {
                AlertManager.shared.showAlertMsg(title: "Error creating invitation", message: "Could not securely save the invitation. Please retry.")
            }
            return nil
        }
        guard xauXatStorageScope() == scope, ChatModel.shared.currentUser?.userId == userId else { return nil }
        return (connLinkInv, connection)
    }
    if let r { await MainActor.run { showAlert(connectionErrorAlert(r)) } }
    return nil
}

// A verified Tor route alone does not imply the database/core has resumed.
// In particular, never create/revoke an invite while the store is suspended.
@MainActor
func xauXatRequireInviteSession() throws {
    guard UIApplication.shared.applicationState == .active,
          AppSheetState.shared.scenePhaseActive,
          ChatModel.shared.networkInfo.online,
          isXauXatTorReady(),
          xauXatRecoverySessionState() == .running else {
        throw XauXatConnectionRecoveryManager.RecoveryError.blocked(.chatSuspended)
    }
}

func apiSetConnectionIncognito(connId: Int64, incognito: Bool) async throws -> PendingContactConnection? {
    let r: ChatResponse1 = try await chatSendCmd(.apiSetConnectionIncognito(connId: connId, incognito: incognito))
    if case let .connectionIncognitoUpdated(_, toConnection) = r { return toConnection }
    throw r.unexpected
}

func apiChangeConnectionUser(connId: Int64, userId: Int64) async throws -> PendingContactConnection? {
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiChangeConnectionUser(connId: connId, userId: userId))
    if case let .result(.connectionUserChanged(_, _, toConnection, _)) = r {return toConnection}
    if let r { throw r.unexpected } else { return nil }
}

func apiConnectPlan(connLink: String, resolveMode: PlanResolveMode = .unknown, linkOwnerSig: LinkOwnerSig? = nil, inProgress: BoxedValue<Bool>) async -> ConnectionPlanResult? {
    guard let userId = ChatModel.shared.currentUser?.userId else {
        logger.error("apiConnectPlan: no current user")
        return nil
    }
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiConnectPlan(userId: userId, connLink: connLink, resolveMode: resolveMode, linkOwnerSig: linkOwnerSig), inProgress: inProgress)
    if case let .result(.connectionPlan(_, connLink, planSimplexName, otherSimplexName, connPlan)) = r {
        return ConnectionPlanResult(connLink: connLink, planSimplexName: planSimplexName, otherSimplexName: otherSimplexName, connectionPlan: connPlan)
    }
    // a .never (typing) search that matches nothing locally is not an error to surface
    if case .error(.error(.notResolvedLocally)) = r { return nil }
    if let r { await apiConnectResponseAlert(r) }
    return nil
}

func apiConnect(incognito: Bool, connLink: CreatedConnLink) async -> (ConnReqType, PendingContactConnection)? {
    let context = await MainActor.run {
        ChatModel.shared.currentUser.map { ($0.userId, xauXatStorageScope()) }
    }
    guard let (userId, storageScope) = context else {
        logger.error("apiConnect: no current user")
        return nil
    }
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiConnect(userId: userId, incognito: incognito, connLink: connLink))
    let m = ChatModel.shared
    switch r {
    case let .result(.sentConfirmation(_, connection)):
        guard await saveFreshXauXatContactInvitePolicy(connectionId: connection.pccConnId, userId: userId, storageScope: storageScope) else { return nil }
        return (.invitation, connection)
    case let .result(.sentInvitation(_, connection)):
        guard await saveFreshXauXatContactInvitePolicy(connectionId: connection.pccConnId, userId: userId, storageScope: storageScope) else { return nil }
        return (.contact, connection)
    case let .result(.contactAlreadyExists(_, contact)):
        if let c = m.getContactChat(contact.contactId) {
            ItemsModel.shared.loadOpenChat(c.id)
        }
        await contactAlreadyExistsAlert(contact)
        return nil
    default: ()
    }
    if let r { await apiConnectResponseAlert(r) }
    return nil
}

private func saveFreshXauXatContactInvitePolicy(connectionId: Int64, userId: Int64, storageScope: XauXatStorageScope) async -> Bool {
    // SQLite can reuse a deleted connection's numeric ID. A newly accepted
    // native connection must not inherit its old revocation, expiry or limits.
    // Direct scanners apply the new link's advanced policy after registration.
    return await MainActor.run {
        guard ChatModel.shared.currentUser?.userId == userId, xauXatStorageScope() == storageScope else { return false }
        guard xauXatSaveContactInvitePolicy(XauXatContactInvitePolicy(
            connectionId: connectionId, createdAt: .now
        )) else {
            logger.error("Unable to save the new connection's invite policy")
            AlertManager.shared.showAlertMsg(title: "Error connecting", message: "Could not prepare this connection. Please try again.")
            return false
        }
        return true
    }
}

private func apiConnectResponseAlert<R>(_ r: APIResult<R>) async {
    await MainActor.run {
        switch r.unexpected {
        case .error(.invalidConnReq):
            showAlert(
                NSLocalizedString("Invalid connection link", comment: ""),
                message: NSLocalizedString("Please check that you used the correct link or ask your contact to send you another one.", comment: "")
            )
        case .error(.unsupportedConnReq):
            showAlert(
                NSLocalizedString("Unsupported connection link", comment: ""),
                message: NSLocalizedString("This link requires a newer app version. Please upgrade the app or ask your contact to send a compatible link.", comment: "")
            )
        case let .error(.simplexDomainNotReady(domain, err)):
            switch err {
            case .noValidLink:
                showAlert(
                    NSLocalizedString("No valid link", comment: ""),
                    message: String.localizedStringWithFormat(NSLocalizedString("The public name %@ is registered, but it has no valid link.", comment: ""), domain.fullDomainName)
                )
            case .unknownDomain:
                showAlert(
                    NSLocalizedString("Unconfirmed name", comment: ""),
                    message: String.localizedStringWithFormat(NSLocalizedString("The public name %@ is registered, but not added to a profile. Please add it to your address or channel profile if you are the owner.", comment: ""), domain.fullDomainName)
                )
            }
        case .errorAgent(.NO_NAME_SERVERS):
            showAlert(
                NSLocalizedString("Public name error", comment: ""),
                message: NSLocalizedString("None of your servers are set to resolve public names. Configure servers, or use a connection link.", comment: "")
            )
        case .errorAgent(.SMP(_, .AUTH)):
            showAlert(
                NSLocalizedString("Connection link removed", comment: ""),
                message: NSLocalizedString("Your contact removed this link, or it was a one-time link that was already used.\nTo connect, ask your contact to create a new link.", comment: "")
            )
        case let .errorAgent(.SMP(_, .BLOCKED(info))):
            showAlert(
                NSLocalizedString("Connection blocked", comment: ""),
                message: String.localizedStringWithFormat(NSLocalizedString("Connection is blocked by server operator:\n%@", comment: ""), info.reason.text),
                actions: {[
                    okAlertAction,
                    UIAlertAction(title: NSLocalizedString("How it works", comment: ""), style: .default) { _ in
                        DispatchQueue.main.async {
                            UIApplication.shared.open(contentModerationPostLink)
                        }
                    }
                ]}
            )
        case .errorAgent(.SMP(_, .QUOTA)):
            showAlert(
                NSLocalizedString("Undelivered messages", comment: ""),
                message: NSLocalizedString("The connection reached the limit of undelivered messages, your contact may be offline.", comment: "")
            )
        case let .errorAgent(.INTERNAL(internalErr)):
            if internalErr == "SEUniqueID" {
                showAlert(
                    NSLocalizedString("Already connected?", comment: ""),
                    message: String.localizedStringWithFormat(NSLocalizedString("It seems like you are already connected via this link. If it is not the case, there was an error (%@).", comment: ""), internalErr)
                )
            } else {
                showAlert(connectionErrorAlert(r))
            }
        case let .errorAgent(.SMP(serverAddress, .NAME(nameErr))):
            switch nameErr {
            case .NOT_FOUND:
                showAlert(
                    NSLocalizedString("Name not found", comment: ""),
                    message: NSLocalizedString("This public name is not registered. Please check the name.", comment: "")
                )
            case .NO_RESOLVER:
                showAlert(
                    NSLocalizedString("Public name error", comment: ""),
                    message: String.localizedStringWithFormat(NSLocalizedString("Server %@ does not support name resolution. Configure servers, or use a connection link.", comment: ""), serverAddress)
                )
            case let .RESOLVER(resolverErr):
                showAlert(
                    NSLocalizedString("Public name error", comment: ""),
                    message: String.localizedStringWithFormat(NSLocalizedString("Resolver error: %@", comment: ""), resolverErr)
                )
            }
        default: showAlert(connectionErrorAlert(r))
        }
    }
}

func connErrorText(_ e: ChatError) -> String {
    switch e {
    case .error(.invalidConnReq):
        NSLocalizedString("Invalid connection link", comment: "conn error description")
    case .error(.unsupportedConnReq):
        NSLocalizedString("Unsupported connection link", comment: "conn error description")
    case .errorAgent(.SMP(_, .AUTH)):
        NSLocalizedString("Connection link removed", comment: "conn error description")
    case let .errorAgent(.SMP(_, .BLOCKED(info))):
        String.localizedStringWithFormat(NSLocalizedString("Connection blocked: %@", comment: "conn error description"), info.reason.text)
    case .errorAgent(.SMP(_, .QUOTA)):
        NSLocalizedString("The connection reached the limit of undelivered messages", comment: "conn error description")
    default:
        if getNetworkErrorAlert(e) != nil {
            NSLocalizedString("Network error", comment: "conn error description")
        } else {
            String.localizedStringWithFormat(NSLocalizedString("Error: %@", comment: "conn error description"), responseError(e))
        }
    }
}

func contactAlreadyExistsAlert(_ contact: Contact) async {
    await MainActor.run {
        showAlert(
            NSLocalizedString("Contact already exists", comment: ""),
            message: String.localizedStringWithFormat(NSLocalizedString("You are already connected to %@.", comment: ""), contact.displayName)
        )
    }
}

private func connectionErrorAlert<R>(_ r: APIResult<R>) -> (title: String, message: String?) {
    networkErrorAlert(r) ?? (
        title: NSLocalizedString("Connection error", comment: ""),
        message: String.localizedStringWithFormat(NSLocalizedString("Error: %@", comment: ""), responseError(r.unexpected))
    )
}

func apiPrepareContact(connLink: CreatedConnLink, contactShortLinkData: ContactShortLinkData, verifiedDomain: SimplexDomain? = nil) async throws -> ChatData {
    let userId = try currentUserId("apiPrepareContact")
    let r: ChatResponse1 = try await chatSendCmd(.apiPrepareContact(userId: userId, connLink: connLink, contactShortLinkData: contactShortLinkData, verifiedDomain: verifiedDomain))
    if case let .newPreparedChat(_, chat) = r { return chat }
    throw r.unexpected
}

func apiPrepareGroup(connLink: CreatedConnLink, directLink: Bool, groupShortLinkData: GroupShortLinkData, verifiedDomain: SimplexDomain? = nil) async throws -> ChatData {
    let userId = try currentUserId("apiPrepareGroup")
    let r: ChatResponse1 = try await chatSendCmd(.apiPrepareGroup(userId: userId, connLink: connLink, directLink: directLink, groupShortLinkData: groupShortLinkData, verifiedDomain: verifiedDomain))
    if case let .newPreparedChat(_, chat) = r { return chat }
    throw r.unexpected
}

func apiChangePreparedContactUser(contactId: Int64, newUserId: Int64) async throws -> Contact {
    let r: ChatResponse1 = try await chatSendCmd(.apiChangePreparedContactUser(contactId: contactId, newUserId: newUserId))
    if case let .contactUserChanged(_, _, _, toContact) = r {return toContact}
    throw r.unexpected
}

func apiChangePreparedGroupUser(groupId: Int64, newUserId: Int64) async throws -> GroupInfo {
    let r: ChatResponse1 = try await chatSendCmd(.apiChangePreparedGroupUser(groupId: groupId, newUserId: newUserId))
    if case let .groupUserChanged(_, _, _, toGroup) = r {return toGroup}
    throw r.unexpected
}

func apiConnectPreparedContact(contactId: Int64, incognito: Bool, msg: MsgContent?) async -> Contact? {
    let context = await MainActor.run {
        ChatModel.shared.currentUser.map { ($0.userId, xauXatStorageScope()) }
    }
    guard let (userId, storageScope) = context else { return nil }
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiConnectPreparedContact(contactId: contactId, incognito: incognito, msg: msg))
    guard await MainActor.run(body: {
        ChatModel.shared.currentUser?.userId == userId && xauXatStorageScope() == storageScope
    }) else { return nil }
    if case let .result(.contactAlreadyExists(_, contact)) = r {
        await contactAlreadyExistsAlert(contact)
        return nil // The core did not send the optional introduction. Keep the draft.
    }
    if case let .result(.startedConnectionToContact(_, contact)) = r {
        // The core emits startedConnectionToContact only after joining a new
        // or prepared connection. Already-connected contacts return a different
        // response. A retry after a failed join needs the same initialization,
        // even when the UI has already received that prepared connection.
        if let connectionId = contact.activeConn?.connId {
            guard await saveFreshXauXatContactInvitePolicy(connectionId: connectionId, userId: userId, storageScope: storageScope) else { return nil }
        }
        return contact
    }
    if let r { await apiConnectResponseAlert(r) }
    return nil
}

func apiConnectPreparedGroup(groupId: Int64, incognito: Bool, msg: MsgContent?) async -> (GroupInfo, [RelayConnectionResult])? {
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiConnectPreparedGroup(groupId: groupId, incognito: incognito, msg: msg))
    if case let .result(.startedConnectionToGroup(_, groupInfo, relayResults)) = r { return (groupInfo, relayResults) }
    if let r { await apiConnectResponseAlert(r) }
    return nil
}

func apiConnectContactViaAddress(incognito: Bool, contactId: Int64) async -> Contact? {
    guard let userId = ChatModel.shared.currentUser?.userId else {
        logger.error("apiConnectContactViaAddress: no current user")
        return nil
    }
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiConnectContactViaAddress(userId: userId, incognito: incognito, contactId: contactId))
    if case let .result(.sentInvitationToContact(_, contact, _)) = r { return contact }
    if let r {
        logger.error("apiConnectContactViaAddress error: \(responseError(r.unexpected))")
        await MainActor.run { showAlert(connectionErrorAlert(r)) }
    }
    return nil
}

// A history-only deletion keeps the conversation and its authentication method.
private func forgetConversationProtection(_ id: String, scope: XauXatStorageScope) {
    guard scope == xauXatStorageScope() else { return }
    do {
        if let data = try xauXatConversationLocks()[id] {
            try xauXatReplaceConversationLock(id, scope: scope, previous: data, with: nil)
            if let record = try? JSONDecoder().decode(VaultPINRecord.self, from: data),
               let userID = record.conversationUserID, let face = record.faceIDItem {
                try XauXatVaultStorage(userID: userID, scope: scope).removeFaceID(face)
            }
        }
        try xauXatForgetDeletedHiddenChat(id, scope: scope)
    } catch { logger.error("Could not remove deleted conversation protection") }
}

// Deleting only the messages keeps the contact, which may still call.
@MainActor
private func forgetCallWakeKeys(_ chatId: String, scope: XauXatStorageScope, chatDeleteMode: ChatDeleteMode) {
    switch chatDeleteMode {
    case .full, .entity: XauXatCallWakeManager.shared.contactRemoved(chatId: chatId, scope: scope)
    case .messages: break
    }
}

func apiDeleteChat(type: ChatType, id: Int64, chatDeleteMode: ChatDeleteMode = .full(notify: true)) async throws {
    let chatId = type.rawValue + id.description
    let scope = xauXatStorageScope()
    DispatchQueue.main.async { ChatModel.shared.deletedChats.insert(chatId) }
    defer { DispatchQueue.main.async { ChatModel.shared.deletedChats.remove(chatId) } }
    let r: ChatResponse1 = try await chatSendCmd(.apiDeleteChat(type: type, id: id, chatDeleteMode: chatDeleteMode), bgTask: false)
    if case .direct = type, case .contactDeleted = r {
        if case .full = chatDeleteMode { forgetConversationProtection(chatId, scope: scope) }
        await forgetCallWakeKeys(chatId, scope: scope, chatDeleteMode: chatDeleteMode)
        return
    }
    if case .contactConnection = type, case .contactConnectionDeleted = r { return }
    if case .group = type, case .groupDeletedUser = r {
        if case .full = chatDeleteMode { forgetConversationProtection(chatId, scope: scope) }
        return
    }
    throw r.unexpected
}

func apiDeleteContact(id: Int64, chatDeleteMode: ChatDeleteMode = .full(notify: true)) async throws -> Contact {
    let type: ChatType = .direct
    let chatId = type.rawValue + id.description
    let scope = xauXatStorageScope()
    if case .full = chatDeleteMode {
        DispatchQueue.main.async { ChatModel.shared.deletedChats.insert(chatId) }
    }
    defer {
        if case .full = chatDeleteMode {
            DispatchQueue.main.async { ChatModel.shared.deletedChats.remove(chatId) }
        }
    }
    let r: ChatResponse1 = try await chatSendCmd(.apiDeleteChat(type: type, id: id, chatDeleteMode: chatDeleteMode), bgTask: false)
    if case let .contactDeleted(_, contact) = r {
        if case .full = chatDeleteMode { forgetConversationProtection(chatId, scope: scope) }
        await forgetCallWakeKeys(chatId, scope: scope, chatDeleteMode: chatDeleteMode)
        return contact
    }
    throw r.unexpected
}

func deleteChat(_ chat: Chat, chatDeleteMode: ChatDeleteMode = .full(notify: true)) async {
    do {
        let cInfo = chat.chatInfo
        try await apiDeleteChat(type: cInfo.chatType, id: cInfo.apiId, chatDeleteMode: chatDeleteMode)
        await MainActor.run { ChatModel.shared.removeChat(cInfo.id) }
    } catch let error {
        logger.error("deleteChat apiDeleteChat error: \(responseError(error))")
        AlertManager.shared.showAlertMsg(
            title: "Error deleting chat!",
            message: "Error: \(responseError(error))"
        )
    }
}

func deleteContactChat(
    _ chat: Chat, chatDeleteMode: ChatDeleteMode = .full(notify: true),
    stillCurrent: @MainActor () -> Bool = { true }
) async -> Alert? {
    do {
        let cInfo = chat.chatInfo
        guard let contact = cInfo.contact else {
            return mkAlert(title: "Error deleting chat!", message: "This chat is not a contact.")
        }
        let ct = try await apiDeleteContact(id: contact.contactId, chatDeleteMode: chatDeleteMode)
        await MainActor.run {
            guard stillCurrent() else { return }
            switch chatDeleteMode {
            case .full:
                ChatModel.shared.removeChat(cInfo.id)
            case .entity:
                ChatModel.shared.removeChat(cInfo.id)
                ChatModel.shared.addChat(Chat(
                    chatInfo: .direct(contact: ct),
                    chatItems: chat.chatItems
                ))
            case .messages:
                ChatModel.shared.removeChat(cInfo.id)
                ChatModel.shared.addChat(Chat(
                    chatInfo: .direct(contact: ct),
                    chatItems: []
                ))
            }
        }
    } catch let error {
        logger.error("deleteContactChat apiDeleteContact error: \(responseError(error))")
        return mkAlert(
            title: "Error deleting chat!",
            message: "Error: \(responseError(error))"
        )
    }
    return nil
}


func apiClearChat(type: ChatType, id: Int64) async throws -> ChatInfo {
    let r: ChatResponse1 = try await chatSendCmd(.apiClearChat(type: type, id: id), bgTask: false)
    if case let .chatCleared(_, updatedChatInfo) = r { return updatedChatInfo }
    throw r.unexpected
}

func clearChat(_ chat: Chat) async {
    do {
        let cInfo = chat.chatInfo
        let updatedChatInfo = try await apiClearChat(type: cInfo.chatType, id: cInfo.apiId)
        DispatchQueue.main.async { ChatModel.shared.clearChat(updatedChatInfo) }
    } catch {
        logger.error("clearChat apiClearChat error: \(responseError(error))")
        AlertManager.shared.showAlertMsg(title: "Error clearing conversation", message: "\(responseError(error))")
    }
}

func apiListContacts() throws -> [Contact] {
    let userId = try currentUserId("apiListContacts")
    let r: ChatResponse1 = try chatSendCmdSync(.apiListContacts(userId: userId))
    if case let .contactsList(_, contacts) = r { return contacts }
    throw r.unexpected
}

func apiUpdateProfile(profile: Profile) async throws -> (Profile, [Contact])? {
    let userId = try currentUserId("apiUpdateProfile")
    let r: APIResult<ChatResponse1> = await chatApiSendCmd(.apiUpdateProfile(userId: userId, profile: profile))
    switch r {
    case .result(.userProfileNoChange): return (profile, [])
    case let .result(.userProfileUpdated(_, _, toProfile, updateSummary)): return (toProfile, updateSummary.changedContacts)
    case .error(.errorStore(.duplicateName)): return nil;
    default: throw r.unexpected
    }
}

func apiSetProfileAddress(on: Bool) async throws -> User? {
    let userId = try currentUserId("apiSetProfileAddress")
    let r: ChatResponse1 = try await chatSendCmd(.apiSetProfileAddress(userId: userId, on: on))
    switch r {
    case .userProfileNoChange: return nil
    case let .userProfileUpdated(user, _, _, _): return user
    default: throw r.unexpected
    }
}

func showSetSimplexNameError<R>(_ r: APIResult<R>, isChannel: Bool) async {
    if case let .error(.simplexDomainNotReady(domain, .noValidLink)) = r.unexpected {
        let format = isChannel
            ? NSLocalizedString("The public name #%@ is registered without a channel link. Add a channel link to the name via the registration page.", comment: "alert message")
            : NSLocalizedString("The public name @%@ is registered without a contact address. Add your XauXat address to the name via the registration page.", comment: "alert message")
        await MainActor.run {
            showAlert(NSLocalizedString("Error saving name", comment: "alert title"), message: String.localizedStringWithFormat(format, domain.fullDomainName))
        }
    } else {
        await apiConnectResponseAlert(r)
    }
}

func apiSetUserDomain(_ simplexDomain: String?) async throws -> User {
    let userId = try currentUserId("apiSetUserDomain")
    let r: APIResult<ChatResponse1> = await chatApiSendCmd(.apiSetUserDomain(userId: userId, simplexDomain: simplexDomain))
    switch r {
    case let .result(.userProfileUpdated(user, _, _, _)): return user
    case let .result(.userProfileNoChange(user)): return user
    default:
        await showSetSimplexNameError(r, isChannel: false)
        throw r.unexpected
    }
}

func apiVerifyContactDomain(_ contactId: Int64) async throws -> (Contact, String?) {
    let r: ChatResponse2 = try await chatSendCmd(.apiVerifyContactDomain(contactId: contactId))
    if case let .contactDomainVerified(_, contact, verificationFailure) = r { return (contact, verificationFailure) }
    throw r.unexpected
}

func apiVerifyGroupDomain(_ groupId: Int64) async throws -> (GroupInfo, String?) {
    let r: ChatResponse2 = try await chatSendCmd(.apiVerifyGroupDomain(groupId: groupId))
    if case let .groupDomainVerified(_, groupInfo, verificationFailure) = r { return (groupInfo, verificationFailure) }
    throw r.unexpected
}

func apiSetContactPrefs(contactId: Int64, preferences: Preferences) async throws -> Contact? {
    let r: ChatResponse1 = try await chatSendCmd(.apiSetContactPrefs(contactId: contactId, preferences: preferences))
    if case let .contactPrefsUpdated(_, _, toContact) = r { return toContact }
    throw r.unexpected
}

func apiSetContactAlias(contactId: Int64, localAlias: String) async throws -> Contact? {
    let r: ChatResponse1 = try await chatSendCmd(.apiSetContactAlias(contactId: contactId, localAlias: localAlias))
    if case let .contactAliasUpdated(_, toContact) = r { return toContact }
    throw r.unexpected
}

func apiSetGroupAlias(groupId: Int64, localAlias: String) async throws -> GroupInfo? {
    let r: ChatResponse1 = try await chatSendCmd(.apiSetGroupAlias(groupId: groupId, localAlias: localAlias))
    if case let .groupAliasUpdated(_, toGroup) = r { return toGroup }
    throw r.unexpected
}

func apiSetConnectionAlias(connId: Int64, localAlias: String) async throws -> PendingContactConnection? {
    let r: ChatResponse1 = try await chatSendCmd(.apiSetConnectionAlias(connId: connId, localAlias: localAlias))
    if case let .connectionAliasUpdated(_, toConnection) = r { return toConnection }
    throw r.unexpected
}

func apiSetUserUIThemes(userId: Int64, themes: ThemeModeOverrides?) async -> Bool {
    do {
        try await sendCommandOkResp(.apiSetUserUIThemes(userId: userId, themes: themes))
        return true
    } catch {
        logger.error("apiSetUserUIThemes bad response: \(responseError(error))")
        return false
    }
}

func apiSetChatUIThemes(chatId: ChatId, themes: ThemeModeOverrides?) async -> Bool {
    do {
        try await sendCommandOkResp(.apiSetChatUIThemes(chatId: chatId, themes: themes))
        return true
    } catch {
        logger.error("apiSetChatUIThemes bad response: \(responseError(error))")
        return false
    }
}


func apiCreateUserAddress() async throws -> CreatedConnLink? {
    let userId = try currentUserId("apiCreateUserAddress")
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiCreateMyAddress(userId: userId))
    if case let .result(.userContactLinkCreated(_, connLink)) = r { return connLink }
    if case let .error(.errorAgent(.NOTICE(server, preset, expires))) = r {
        showClientNotice(server, preset, expires)
        return nil
    }
    if let r { throw r.unexpected } else { return nil }
}

func apiDeleteUserAddress() async throws -> User? {
    let userId = try currentUserId("apiDeleteUserAddress")
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiDeleteMyAddress(userId: userId))
    if case let .result(.userContactLinkDeleted(user)) = r { return user }
    if let r { throw r.unexpected } else { return nil }
}

func apiGetUserAddress() throws -> UserContactLink? {
    let userId = try currentUserId("apiGetUserAddress")
    return try userAddressResponse(chatApiSendCmdSync(.apiShowMyAddress(userId: userId)))
}

func apiGetUserAddressAsync() async throws -> UserContactLink? {
    let userId = try currentUserId("apiGetUserAddressAsync")
    return try userAddressResponse(await chatApiSendCmd(.apiShowMyAddress(userId: userId)))
}

private func userAddressResponse(_ r: APIResult<ChatResponse1>) throws -> UserContactLink? {
    switch r {
    case let .result(.userContactLink(_, contactLink)): return contactLink
    case .error(.errorStore(storeError: .userContactLinkNotFound)): return nil
    default: throw r.unexpected
    }
}

func apiAddMyAddressShortLink() async throws -> UserContactLink? {
    let userId = try currentUserId("apiAddMyAddressShortLink")
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiAddMyAddressShortLink(userId: userId))
    if case let .result(.userContactLink(_, contactLink)) = r { return contactLink }
    if let r { throw r.unexpected } else { return nil }
}

func apiSetUserAddressSettings(_ settings: AddressSettings) async throws -> UserContactLink? {
    let userId = try currentUserId("apiSetUserAddressSettings")
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiSetAddressSettings(userId: userId, addressSettings: settings))
    switch r {
    case let .result(.userContactLinkUpdated(_, contactLink)): return contactLink
    case .error(.errorStore(storeError: .userContactLinkNotFound)): return nil
    default: if let r { throw r.unexpected } else { return nil }
    }
}

func apiAcceptContactRequest(incognito: Bool, contactReqId: Int64) async -> Contact? {
    let r: APIResult<ChatResponse1>? = await chatApiSendCmdWithRetry(.apiAcceptContact(incognito: incognito, contactReqId: contactReqId))

    if case let .result(.acceptingContactRequest(_, contact)) = r { return contact }
    if case .error(.errorAgent(.SMP(_, .AUTH))) = r {
        await MainActor.run { showAlert(
            NSLocalizedString("Connection link removed", comment: ""),
            message: NSLocalizedString("The sender deleted the connection request.", comment: "")
        ) }
    } else if let r {
        if let networkErrorAlert = networkErrorAlert(r) {
            await MainActor.run { showAlert(networkErrorAlert) }
        } else {
            logger.error("apiAcceptContactRequest error: \(r.responseType)")
            await MainActor.run { showAlert(
                NSLocalizedString("Error accepting contact request", comment: ""),
                message: String.localizedStringWithFormat(NSLocalizedString("Error: %@", comment: ""), responseError(r.unexpected))
            ) }
        }
    }
    return nil
}

func apiRejectContactRequest(contactReqId: Int64) async throws -> Contact? {
    let r: ChatResponse1 = try await chatSendCmd(.apiRejectContact(contactReqId: contactReqId))
    if case let .contactRequestRejected(_, _, contact_) = r { return contact_ }
    throw r.unexpected
}

func apiChatRead(type: ChatType, id: Int64) async throws {
    try await sendCommandOkResp(.apiChatRead(type: type, id: id, scope: nil))
}

func apiSupportChatRead(type: ChatType, id: Int64, scope: GroupChatScope) async throws -> (GroupInfo, GroupMember) {
    let r: ChatResponse2 = try await chatSendCmd(.apiChatRead(type: type, id: id, scope: scope))
    if case let .memberSupportChatRead(_, groupInfo, member) = r { return (groupInfo, member) }
    throw r.unexpected
}

func apiChatItemsRead(type: ChatType, id: Int64, scope: GroupChatScope?, itemIds: [Int64]) async throws -> ChatInfo {
    let r: ChatResponse1 = try await chatSendCmd(.apiChatItemsRead(type: type, id: id, scope: scope, itemIds: itemIds))
    if case let .itemsReadForChat(_, updatedChatInfo) = r { return updatedChatInfo }
    throw r.unexpected
}

func apiChatUnread(type: ChatType, id: Int64, unreadChat: Bool) async throws {
    try await sendCommandOkResp(.apiChatUnread(type: type, id: id, unreadChat: unreadChat))
}

func uploadStandaloneFile(user: any UserLike, file: CryptoFile, ctrl: chat_ctrl? = nil) async -> (FileTransferMeta?, String?) {
    let r: APIResult<ChatResponse2> = await chatApiSendCmd(.apiUploadStandaloneFile(userId: user.userId, file: file), ctrl: ctrl)
    if case let .result(.sndStandaloneFileCreated(_, fileTransferMeta)) = r {
        return (fileTransferMeta, nil)
    } else {
        let err = responseError(r.unexpected)
        logger.error("uploadStandaloneFile error: \(err)")
        return (nil, err)
    }
}

func downloadStandaloneFile(user: any UserLike, url: String, file: CryptoFile, ctrl: chat_ctrl? = nil) async -> (RcvFileTransfer?, String?) {
    let r: APIResult<ChatResponse2> = await chatApiSendCmd(.apiDownloadStandaloneFile(userId: user.userId, url: url, file: file), ctrl: ctrl)
    if case let .result(.rcvStandaloneFileCreated(_, rcvFileTransfer)) = r {
        return (rcvFileTransfer, nil)
    } else {
        let err = responseError(r.unexpected)
        logger.error("downloadStandaloneFile error: \(err)")
        return (nil, err)
    }
}

func standaloneFileInfo(url: String, ctrl: chat_ctrl? = nil) async -> MigrationFileLinkData? {
    let r: APIResult<ChatResponse2> = await chatApiSendCmd(.apiStandaloneFileInfo(url: url), ctrl: ctrl)
    if case let .result(.standaloneFileInfo(fileMeta)) = r {
        return fileMeta
    } else {
        logger.error("standaloneFileInfo error: \(responseError(r.unexpected))")
        return nil
    }
}

// Spec: spec/services/files.md#receiveFile
private actor AutomaticAttachmentReceipts {
    static let shared = AutomaticAttachmentReceipts()
    private struct Key: Hashable {
        let decoyStore: Bool
        let userId: Int64
        let fileId: Int64
    }
    private var attempts: [Key: TimeInterval] = [:]

    func claim(decoyStore: Bool, userId: Int64, fileId: Int64) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        attempts = attempts.filter { now - $0.value < 15 }
        let key = Key(decoyStore: decoyStore, userId: userId, fileId: fileId)
        guard attempts[key] == nil else { return false }
        attempts[key] = now
        return true
    }
}

func autoReceiveAttachments(user: any UserLike, fileIds: [Int64], decoyStore: Bool) async {
    for fileId in fileIds {
        guard !Task.isCancelled, (xauXatStorageScope() == .decoy) == decoyStore,
              privacyAcceptImagesGroupDefault.get() else { return }
        guard await AutomaticAttachmentReceipts.shared.claim(decoyStore: decoyStore, userId: user.userId, fileId: fileId),
              (xauXatStorageScope() == .decoy) == decoyStore else { continue }
        await receiveFile(user: user, fileId: fileId, auto: true)
    }
}

func receiveFile(user: any UserLike, fileId: Int64, userApprovedRelays: Bool = false, auto: Bool = false) async {
    await receiveFiles(
        user: user,
        fileIds: [fileId],
        userApprovedRelays: userApprovedRelays,
        auto: auto
    )
}

func receiveFiles(user: any UserLike, fileIds: [Int64], userApprovedRelays: Bool = false, auto: Bool = false) async {
    var fileIdsToApprove: [Int64] = []
    var srvsToApprove: Set<String> = []
    var otherFileErrs: [APIResult<ChatResponse2>] = []

    for fileId in fileIds {
        let r: APIResult<ChatResponse2> = await chatApiSendCmd(
            .receiveFile(
                fileId: fileId,
                userApprovedRelays: userApprovedRelays || !privacyAskToApproveRelaysGroupDefault.get(),
                encrypted: privacyEncryptLocalFilesGroupDefault.get(),
                inline: nil
            )
        )
        switch r {
        case let .result(.rcvFileAccepted(_, chatItem)):
            await chatItemSimpleUpdate(user, chatItem)
            // TODO when aChatItem added
            //        case let .rcvFileAcceptedSndCancelled(user, aChatItem, _):
            //            await chatItemSimpleUpdate(user, aChatItem)
            //            Task { cleanupFile(aChatItem) }
        case let .error(.error(.fileNotApproved(fileId, unknownServers))):
            fileIdsToApprove.append(fileId)
            srvsToApprove.formUnion(unknownServers)
        default:
            otherFileErrs.append(r)
        }
    }

    if !auto {
        let otherErrsStr = fileErrorStrs(otherFileErrs)
        // If there are not approved files, alert is shown the same way both in case of singular and plural files reception
        if !fileIdsToApprove.isEmpty {
            let srvs = srvsToApprove
                .map(serverHostname)
                .sorted()
                .joined(separator: ", ")
            let fIds = fileIdsToApprove
            await MainActor.run {
                showAlert(
                    title: NSLocalizedString("Unknown servers!", comment: "alert title"),
                    message: (
                        String.localizedStringWithFormat(NSLocalizedString("Without Tor or VPN, your IP address will be visible to these XFTP relays: %@.", comment: "alert message"), srvs) +
                        (otherErrsStr != "" ? "\n\n" + String.localizedStringWithFormat(NSLocalizedString("Other file errors:\n%@", comment: "alert message"), otherErrsStr) : "")
                    ),
                    buttonTitle: NSLocalizedString("Download", comment: "alert button"),
                    buttonAction: {
                        Task {
                            logger.debug("apiReceiveFile fileNotApproved alert - in Task")
                            if let user = ChatModel.shared.currentUser {
                                await receiveFiles(user: user, fileIds: fIds, userApprovedRelays: true)
                            }
                        }
                    },
                    cancelButton: true
                )
            }
        } else if otherFileErrs.count == 1 { // If there is a single other error, we differentiate on it
            let errorResponse = otherFileErrs.first!
            switch errorResponse {
            case let .result(.rcvFileAcceptedSndCancelled(_, rcvFileTransfer)):
                logger.debug("receiveFiles error: sender cancelled file transfer \(rcvFileTransfer.fileId)")
                await MainActor.run {
                    showAlert(
                        NSLocalizedString("Cannot receive file", comment: "alert title"),
                        message: NSLocalizedString("Sender cancelled file transfer.", comment: "alert message")
                    )
                }
            case .error(.error(.fileCancelled)), .error(.error(.fileAlreadyReceiving)):
                logger.debug("receiveFiles ignoring FileCancelled or FileAlreadyReceiving error")
            default:
                await MainActor.run {
                    showAlert(
                        NSLocalizedString("Error receiving file", comment: "alert title"),
                        message: responseError(errorResponse.unexpected)
                    )
                }
            }
        } else if otherFileErrs.count > 1 { // If there are multiple other errors, we show general alert
            await MainActor.run {
                showAlert(
                    NSLocalizedString("Error receiving file", comment: "alert title"),
                    message: String.localizedStringWithFormat(NSLocalizedString("File errors:\n%@", comment: "alert message"), otherErrsStr)
                )
            }
        }
    }

    func fileErrorStrs(_ errs: [APIResult<ChatResponse2>]) -> String {
        var errStr = ""
        if errs.count >= 1 {
            errStr = String(describing: errs[0].unexpected)
        }
        if errs.count >= 2 {
            errStr += "\n\(String(describing: errs[1].unexpected))"
        }
        if errs.count > 2 {
            errStr += "\nand \(errs.count - 2) other error(s)"
        }
        return errStr
    }
}

// Spec: spec/services/files.md#cancelFile
func cancelFile(user: User, fileId: Int64) async {
    if let chatItem = await apiCancelFile(fileId: fileId) {
        await chatItemSimpleUpdate(user, chatItem)
        cleanupFile(chatItem)
    }
}

func apiCancelFile(fileId: Int64, ctrl: chat_ctrl? = nil) async -> AChatItem? {
    let r: APIResult<ChatResponse2> = await chatApiSendCmd(.cancelFile(fileId: fileId), ctrl: ctrl)
    switch r {
    case let .result(.sndFileCancelled(_, chatItem, _, _)) : return chatItem
    case let .result(.rcvFileCancelled(_, chatItem, _)) : return chatItem
    default:
        logger.error("apiCancelFile error: \(responseError(r.unexpected))")
        return nil
    }
}

func listRemoteCtrls() async throws -> [RemoteCtrlInfo] {
    let r: ChatResponse2 = try await chatSendCmd(.listRemoteCtrls, log: false)
    if case let .remoteCtrlList(rcInfo) = r { return rcInfo }
    throw r.unexpected
}

func stopRemoteCtrl() async throws {
    try await sendCommandOkResp(.stopRemoteCtrl)
}

func deleteRemoteCtrl(_ rcId: Int64) async throws {
    try await sendCommandOkResp(.deleteRemoteCtrl(remoteCtrlId: rcId))
}

func networkErrorAlert<R>(_ res: APIResult<R>) -> (title: String, message: String?)? {
    if case let .error(e) = res {
        getNetworkErrorAlert(e)
    } else {
        nil
    }
}

func acceptContactRequest(incognito: Bool, contactRequestId: Int64, inProgress: Binding<Bool>? = nil) async {
    await MainActor.run { inProgress?.wrappedValue = true }
    if let contact = await apiAcceptContactRequest(incognito: incognito, contactReqId: contactRequestId) {
        let chat = Chat(chatInfo: ChatInfo.direct(contact: contact), chatItems: [])
        await MainActor.run {
            if contact.contactRequestId != nil { // means contact request was initially created with contact, so we don't need to replace it
                ChatModel.shared.updateContact(contact)
            } else {
                ChatModel.shared.replaceChat(contactRequestChatId(contactRequestId), chat)
            }
            inProgress?.wrappedValue = false
        }
        if contact.sndReady {
            let chatId = chat.id
            DispatchQueue.main.async {
                dismissAllSheets(animated: true) {
                    ItemsModel.shared.loadOpenChat(chatId)
                }
            }
        }
    } else {
        await MainActor.run { inProgress?.wrappedValue = false }
    }
}

func rejectContactRequest(_ contactRequestId: Int64, dismissToChatList: Bool = false) async {
    do {
        let contact_ = try await apiRejectContactRequest(contactReqId: contactRequestId)
        await MainActor.run {
            if let contact = contact_ { // means contact request was initially created with contact, so we need to remove contact chat
                ChatModel.shared.removeChat(contact.id)
            } else {
                ChatModel.shared.removeChat(contactRequestChatId(contactRequestId))
            }
            if dismissToChatList {
                ChatModel.shared.chatId = nil
            }
        }
    } catch let error {
        logger.error("rejectContactRequest: \(responseError(error))")
        await MainActor.run {
            showAlert(
                NSLocalizedString("Error rejecting contact request", comment: "alert title"),
                message: responseError(error)
            )
        }
    }
}

/// `callUUID` reaches the contact with the invitation, so that its phone recognises
/// a ring of the call wake service as the same call.
func apiSendCallInvitation(_ contact: Contact, _ callType: CallType, callUUID: String?) async throws {
    try await sendCallCommand(contact) { .apiSendCallInvitation(contact: $0, callType: callType, callUUID: callUUID) }
}

func apiRejectCall(_ contact: Contact) async throws {
    try await sendCallCommand(contact) { .apiRejectCall(contact: $0) }
}

func apiSendCallOffer(_ contact: Contact, _ rtcSession: String, _ rtcIceCandidates: String, media: CallMediaType, capabilities: CallCapabilities) async throws {
    let webRtcSession = WebRTCSession(rtcSession: rtcSession, rtcIceCandidates: rtcIceCandidates)
    let callOffer = WebRTCCallOffer(callType: CallType(media: media, capabilities: capabilities), rtcSession: webRtcSession)
    try await sendCallCommand(contact) { .apiSendCallOffer(contact: $0, callOffer: callOffer) }
}

func apiSendCallAnswer(_ contact: Contact, _ rtcSession: String, _ rtcIceCandidates: String) async throws {
    let answer = WebRTCSession(rtcSession: rtcSession, rtcIceCandidates: rtcIceCandidates)
    try await sendCallCommand(contact) { .apiSendCallAnswer(contact: $0, answer: answer) }
}

func apiSendCallExtraInfo(_ contact: Contact, _ rtcIceCandidates: String, session: String? = nil) async throws {
    let extraInfo = WebRTCExtraInfo(rtcSession: session, rtcIceCandidates: rtcIceCandidates)
    try await sendCallCommand(contact) { .apiSendCallExtraInfo(contact: $0, extraInfo: extraInfo) }
}

func apiDismissCall(_ contact: Contact, uuid: UUID, missed: Bool) async throws {
    try await sendCallCommand(contact) { .apiDismissCall(contact: $0, uuid: uuid, missed: missed) }
}

func apiEndCall(_ contact: Contact) async throws {
    try await sendCallCommand(contact) { .apiEndCall(contact: $0) }
}

/// `ringKey` is the public key this device signs its ring requests with.
func apiSendCallRingKey(_ contact: Contact, _ ringKey: String) async throws {
    try await sendCommandOkResp(.apiSendCallRingKey(contact: contact, ringKey: ringKey))
}

func apiGetCallInvitationsSync() throws -> [RcvCallInvitation] {
    let r: ChatResponse2 = try chatSendCmdSync(.apiGetCallInvitations)
    if case let .callInvitations(invs) = r { return invs }
    throw r.unexpected
}

func apiGetCallInvitations() async throws -> [RcvCallInvitation] {
    let r: ChatResponse2 = try await chatSendCmd(.apiGetCallInvitations)
    if case let .callInvitations(invs) = r { return invs }
    throw r.unexpected
}

func apiCallStatus(_ contact: Contact, _ status: String) async throws {
    if let callStatus = WebRTCCallStatus.init(rawValue: status) {
        try await sendCallCommand(contact) { .apiCallStatus(contact: $0, callStatus: callStatus) }
    } else {
        logger.debug("apiCallStatus: call status \(status) not used")
    }
}

private func sendCallCommand(_ contact: Contact, _ command: @escaping (Contact) -> ChatCommand) async throws {
    #if DEBUG
    if try await XauXatDirectCallTest.shared.sendIfSelected(contact, command) { return }
    #endif
    try await sendCommandOkResp(command(contact))
}

func markChatRead(_ im: ItemsModel, _ chat: Chat) async {
    do {
        if chat.chatStats.unreadCount > 0 {
            let cInfo = chat.chatInfo
            try await apiChatRead(type: cInfo.chatType, id: cInfo.apiId)
            await MainActor.run {
                withAnimation { ChatModel.shared.markAllChatItemsRead(im, cInfo) }
            }
        }
        if chat.chatStats.unreadChat {
            await markChatUnread(chat, unreadChat: false)
        }
    } catch {
        logger.error("markChatRead apiChatRead error: \(responseError(error))")
    }
}

func markChatUnread(_ chat: Chat, unreadChat: Bool = true) async {
    do {
        let cInfo = chat.chatInfo
        try await apiChatUnread(type: cInfo.chatType, id: cInfo.apiId, unreadChat: unreadChat)
        await MainActor.run {
            withAnimation { ChatModel.shared.markChatUnread(cInfo, unreadChat: unreadChat) }
        }
    } catch {
        logger.error("markChatUnread apiChatUnread error: \(responseError(error))")
    }
}

func markSupportChatRead(_ groupInfo: GroupInfo, _ member: GroupMember) async {
    do {
        if member.supportChatNotRead {
            let (updatedGroupInfo, updatedMember) = try await apiSupportChatRead(type: .group, id: groupInfo.apiId, scope: .memberSupport(groupMemberId_: member.groupMemberId))
            await MainActor.run {
                _ = ChatModel.shared.upsertGroupMember(updatedGroupInfo, updatedMember)
                ChatModel.shared.updateGroup(updatedGroupInfo)
            }
        }
    } catch {
        logger.error("markSupportChatRead apiChatRead error: \(responseError(error))")
    }
}

func apiMarkChatItemsRead(_ im: ItemsModel, _ cInfo: ChatInfo, _ itemIds: [ChatItem.ID], mentionsRead: Int) async {
    do {
        let updatedChatInfo = try await apiChatItemsRead(type: cInfo.chatType, id: cInfo.apiId, scope: cInfo.groupChatScope(), itemIds: itemIds)
        await MainActor.run {
            ChatModel.shared.updateChatInfo(updatedChatInfo)
            ChatModel.shared.markChatItemsRead(im, cInfo, itemIds, mentionsRead)
        }
    } catch {
        logger.error("apiChatItemsRead error: \(responseError(error))")
    }
}

private func sendCommandOkResp(_ cmd: ChatCommand, ctrl: chat_ctrl? = nil, log: Bool = true) async throws {
    let r: ChatResponse2 = try await chatSendCmd(cmd, ctrl: ctrl, log: log)
    if case .cmdOk = r { return }
    throw r.unexpected
}

private func sendCommandOkRespSync(_ cmd: ChatCommand) throws {
    let r: ChatResponse2 = try chatSendCmdSync(cmd)
    if case .cmdOk = r { return }
    throw r.unexpected
}

@MainActor
func apiNewGroup(incognito: Bool, groupProfile: GroupProfile) throws -> GroupInfo {
    if groupProfile.groupPreferences?.sharedVault == true {
        guard XauXatPlusEntitlements.shared.isAuthorized(for: .sharedVaults) else { throw RuntimeError("XauXat Plus") }
    }
    let userId = try currentUserId("apiNewGroup")
    let r: ChatResponse2 = try chatSendCmdSync(.apiNewGroup(userId: userId, incognito: incognito, groupProfile: xauxatPrivateGroupProfile(groupProfile)))
    if case let .groupCreated(_, groupInfo) = r { return groupInfo }
    throw r.unexpected
}

enum PublicGroupCreationResult {
    case created(GroupInfo, GroupLink, [GroupRelay])
    case creationFailed([AddRelayResult])
}

func apiNewPublicGroup(incognito: Bool, relayIds: [Int64], groupProfile: GroupProfile) async throws -> PublicGroupCreationResult? {
    let userId = try currentUserId("apiNewPublicGroup")
    let r: APIResult<ChatResponse2>? = await chatApiSendCmdWithRetry(.apiNewPublicGroup(userId: userId, incognito: incognito, relayIds: relayIds, groupProfile: groupProfile))
    switch r {
    case let .result(.publicGroupCreated(_, groupInfo, groupLink, groupRelays)):
        return .created(groupInfo, groupLink, groupRelays)
    case let .result(.publicGroupCreationFailed(_, addRelayResults)):
        return .creationFailed(addRelayResults)
    default: if let r { throw r.unexpected } else { return nil }
    }
}

func apiGetGroupRelays(_ groupId: Int64) async -> [GroupRelay] {
    let r: APIResult<ChatResponse2> = await chatApiSendCmd(.apiGetGroupRelays(groupId: groupId))
    if case let .result(.groupRelays(_, _, relays)) = r { return relays }
    return []
}

enum AddGroupRelaysResult {
    case added(GroupInfo, GroupLink, [GroupRelay])
    case addFailed([AddRelayResult])
}

func apiAddGroupRelays(_ groupId: Int64, relayIds: [Int64]) async throws -> AddGroupRelaysResult? {
    let r: APIResult<ChatResponse2>? = await chatApiSendCmdWithRetry(.apiAddGroupRelays(groupId: groupId, relayIds: relayIds))
    switch r {
    case let .result(.groupRelaysAdded(_, groupInfo, groupLink, groupRelays)):
        return .added(groupInfo, groupLink, groupRelays)
    case let .result(.groupRelaysAddFailed(_, addRelayResults)):
        return .addFailed(addRelayResults)
    default: if let r { throw r.unexpected } else { return nil }
    }
}

let XAUXAT_GROUP_MEMBER_LIMIT = 100

struct XauXatGroupCapacity: Equatable {
    let occupied: Int
    let limit: Int

    var remaining: Int { max(0, limit - occupied) }
    var isFull: Bool { remaining == 0 }
}

private enum XauXatGroupLimitError: Error, CustomStringConvertible {
    case reached(limit: Int)
    case insufficientCapacity(remaining: Int, limit: Int)

    var description: String {
        switch self {
        case let .reached(limit):
            return String.localizedStringWithFormat(
                NSLocalizedString("XauXat groups can have up to %d members.", comment: "Group member limit error"),
                limit
            )
        case let .insufficientCapacity(remaining, _):
            return String.localizedStringWithFormat(
                NSLocalizedString("Remaining spots in this group: %d.", comment: "Group remaining capacity error"),
                remaining
            )
        }
    }
}

private func xauxatPrivateGroupProfile(_ groupProfile: GroupProfile) -> GroupProfile {
    guard !groupProfile.isChannel else { return groupProfile }
    var profile = groupProfile
    var admission = profile.memberAdmission_
    admission.review = .all
    profile.memberAdmission = admission
    return profile
}

private func xauxatGroupSeatOccupied(_ member: GroupMember) -> Bool {
    member.memberCurrent || member.memberStatus == .memInvited
}

func apiXauXatGroupCapacity(_ groupId: Int64) async throws -> XauXatGroupCapacity {
    let r: ChatResponse2 = try await chatSendCmd(.apiListMembers(groupId: groupId))
    guard case let .groupMembers(_, group) = r else { throw r.unexpected }
    // The core returns the local membership separately from the other members.
    let ownSeat = xauxatGroupSeatOccupied(group.groupInfo.membership) ? 1 : 0
    return XauXatGroupCapacity(
        occupied: ownSeat + group.members.filter(xauxatGroupSeatOccupied).count,
        limit: XAUXAT_GROUP_MEMBER_LIMIT
    )
}

func apiRequireXauXatGroupCapacity(_ groupId: Int64, adding: Int = 1) async throws -> XauXatGroupCapacity {
    let capacity = try await apiXauXatGroupCapacity(groupId)
    guard adding <= capacity.remaining else {
        throw capacity.isFull
            ? XauXatGroupLimitError.reached(limit: capacity.limit)
            : XauXatGroupLimitError.insufficientCapacity(remaining: capacity.remaining, limit: capacity.limit)
    }
    return capacity
}

func apiEnsureXauXatGroupAdmission(_ groupInfo: GroupInfo) async throws -> GroupInfo {
    guard !groupInfo.isChannel, groupInfo.groupProfile.memberAdmission_.review != .all else { return groupInfo }
    return try await apiUpdateGroup(groupInfo.groupId, groupInfo.groupProfile)
}

func apiAddMember(
    _ groupId: Int64, _ contactId: Int64, _ memberRole: GroupMemberRole,
    stillEligible: @MainActor () -> Bool = { true }
) async throws -> GroupMember {
    _ = try await apiRequireXauXatGroupCapacity(groupId)
    guard await stillEligible() else { throw CancellationError() }
    let r: ChatResponse2 = try await chatSendCmd(.apiAddMember(groupId: groupId, contactId: contactId, memberRole: memberRole))
    if case let .sentGroupInvitation(_, _, _, member) = r { return member }
    throw r.unexpected
}

enum JoinGroupResult {
    case joined(groupInfo: GroupInfo)
    case invitationRemoved
    case groupNotFound
}

func apiJoinGroup(_ groupId: Int64, sharedVault: Bool) async throws -> JoinGroupResult? {
    if sharedVault {
        let allowed = await MainActor.run {
            XauXatPlusEntitlements.shared.isAuthorized(for: .sharedVaults)
                && ChatModel.shared.getGroupChat(groupId)?.chatInfo.isSharedVault == true
        }
        guard allowed else { throw RuntimeError("XauXat Plus") }
    }
    let r: APIResult<ChatResponse2>? = await chatApiSendCmdWithRetry(.apiJoinGroup(groupId: groupId, sharedVault: sharedVault))
    switch r {
    case let .result(.userAcceptedGroupSent(_, groupInfo, _)): return .joined(groupInfo: groupInfo)
    case .error(.errorAgent(.SMP(_, .AUTH))): return .invitationRemoved
    case .error(.errorStore(.groupNotFound)): return .groupNotFound
    default: if let r { throw r.unexpected } else { return nil }
    }
}

func apiAcceptMember(_ groupId: Int64, _ groupMemberId: Int64, _ memberRole: GroupMemberRole) async throws -> (GroupInfo, GroupMember) {
    _ = try await apiRequireXauXatGroupCapacity(groupId)
    let r: ChatResponse2 = try await chatSendCmd(.apiAcceptMember(groupId: groupId, groupMemberId: groupMemberId, memberRole: memberRole))
    if case let .memberAccepted(_, groupInfo, member) = r { return (groupInfo, member) }
    throw r.unexpected
}

func apiDeleteMemberSupportChat(_ groupId: Int64, _ groupMemberId: Int64) async throws -> (GroupInfo, GroupMember) {
    let r: ChatResponse2 = try await chatSendCmd(.apiDeleteMemberSupportChat(groupId: groupId, groupMemberId: groupMemberId))
    if case let .memberSupportChatDeleted(_, groupInfo, member) = r { return (groupInfo, member) }
    throw r.unexpected
}

func apiRemoveMembers(_ groupId: Int64, _ memberIds: [Int64], _ withMessages: Bool) async throws -> (GroupInfo, [GroupMember]) {
    let r: ChatResponse2 = try await chatSendCmd(.apiRemoveMembers(groupId: groupId, memberIds: memberIds, withMessages: withMessages), bgTask: false)
    if case let .userDeletedMembers(_, updatedGroupInfo, members, _withMessages) = r { return (updatedGroupInfo, members) }
    throw r.unexpected
}

func apiMembersRole(_ groupId: Int64, _ memberIds: [Int64], _ memberRole: GroupMemberRole) async throws -> [GroupMember] {
    let r: ChatResponse2 = try await chatSendCmd(.apiMembersRole(groupId: groupId, memberIds: memberIds, memberRole: memberRole), bgTask: false)
    if case let .membersRoleUser(_, _, members, _) = r { return members }
    throw r.unexpected
}

func apiBlockMembersForAll(_ groupId: Int64, _ memberIds: [Int64], _ blocked: Bool) async throws -> [GroupMember] {
    let r: ChatResponse2 = try await chatSendCmd(.apiBlockMembersForAll(groupId: groupId, memberIds: memberIds, blocked: blocked), bgTask: false)
    if case let .membersBlockedForAllUser(_, _, members, _) = r { return members }
    throw r.unexpected
}

func leaveGroup(_ groupId: Int64) async {
    do {
        let groupInfo = try await apiLeaveGroup(groupId)
        DispatchQueue.main.async { ChatModel.shared.updateGroup(groupInfo) }
    } catch let error {
        logger.error("leaveGroup error: \(responseError(error))")
    }
}

func apiLeaveGroup(_ groupId: Int64) async throws -> GroupInfo {
    let r: ChatResponse2 = try await chatSendCmd(.apiLeaveGroup(groupId: groupId), bgTask: false)
    if case let .leftMemberUser(_, groupInfo) = r { return groupInfo }
    throw r.unexpected
}

// use ChatModel's loadGroupMembers from views
func apiListMembers(_ groupId: Int64) async -> [GroupMember] {
    let r: APIResult<ChatResponse2> = await chatApiSendCmd(.apiListMembers(groupId: groupId))
    if case let .result(.groupMembers(_, group)) = r { return group.members }
    return []
}

func filterMembersToAdd(_ ms: [GMember]) -> [Contact] {
    let memberContactIds = ms.compactMap{ m in m.wrapped.memberCurrent ? m.wrapped.memberContactId : nil }
    guard let excluded = xauXatPickerExclusions() else { return [] }
    return ChatModel.shared.chats
        .compactMap{ c in c.chatInfo.sendMsgEnabled ? c.chatInfo.contact : nil }
        .filter{ c in !excluded.contains(c.id) && !c.sendMsgToConnect && !memberContactIds.contains(c.apiId) }
        .sorted{ $0.displayName.lowercased() < $1.displayName.lowercased() }
}

func apiUpdateGroup(_ groupId: Int64, _ groupProfile: GroupProfile) async throws -> GroupInfo {
    let r: ChatResponse2 = try await chatSendCmd(.apiUpdateGroupProfile(groupId: groupId, groupProfile: xauxatPrivateGroupProfile(groupProfile)))
    if case let .groupUpdated(_, toGroup) = r { return toGroup }
    throw r.unexpected
}

func apiSetGroupInviteRole(_ groupId: Int64, _ inviteRole: GroupMemberRole) async throws -> GroupInfo {
    let r: ChatResponse2 = try await chatSendCmd(.apiSetGroupInviteRole(groupId: groupId, inviteRole: inviteRole))
    if case let .groupUpdated(_, toGroup) = r { return toGroup }
    throw r.unexpected
}

func apiSetPublicGroupAccess(_ groupId: Int64, access: PublicGroupAccess) async throws -> GroupInfo {
    let r: APIResult<ChatResponse2> = await chatApiSendCmd(.apiSetPublicGroupAccess(groupId: groupId, access: access))
    if case let .result(.groupUpdated(_, toGroup)) = r { return toGroup }
    await showSetSimplexNameError(r, isChannel: true)
    throw r.unexpected
}

func apiCreateGroupLink(_ groupId: Int64, memberRole: GroupMemberRole = .member, enforceGroupLimit: Bool = true) async throws -> GroupLink? {
    if enforceGroupLimit {
        _ = try await apiRequireXauXatGroupCapacity(groupId)
    }
    let r: APIResult<ChatResponse2>? = await chatApiSendCmdWithRetry(.apiCreateGroupLink(groupId: groupId, memberRole: memberRole))
    if case let .result(.groupLinkCreated(_, _, groupLink)) = r { return groupLink }
    if case let .error(.errorAgent(.NOTICE(server, preset, expires))) = r {
        showClientNotice(server, preset, expires)
        return nil
    }
    if let r { throw r.unexpected } else { return nil }
}

func apiGroupLinkMemberRole(_ groupId: Int64, memberRole: GroupMemberRole = .member) async throws -> GroupLink {
    let r: ChatResponse2 = try await chatSendCmd(.apiGroupLinkMemberRole(groupId: groupId, memberRole: memberRole))
    if case let .groupLink(_, _, groupLink) = r { return groupLink }
    throw r.unexpected
}

func apiDeleteGroupLink(_ groupId: Int64) async throws {
    let r: APIResult<ChatResponse2>? = await chatApiSendCmdWithRetry(.apiDeleteGroupLink(groupId: groupId))
    if case .result(.groupLinkDeleted) = r { return }
    if let r { throw r.unexpected }
    throw CancellationError()
}

func apiGetGroupLink(_ groupId: Int64) throws -> GroupLink? {
    let r: APIResult<ChatResponse2> = chatApiSendCmdSync(.apiGetGroupLink(groupId: groupId), log: false)
    switch r {
    case let .result(.groupLink(_, _, groupLink)):
        return groupLink
    case .error(.errorStore(storeError: .groupLinkNotFound)):
        return nil
    default: throw r.unexpected
    }
}

func apiAddGroupShortLink(_ groupId: Int64) async throws -> GroupLink? {
    let r: APIResult<ChatResponse2>? = await chatApiSendCmdWithRetry(.apiAddGroupShortLink(groupId: groupId))
    if case let .result(.groupLink(_, _, groupLink)) = r { return groupLink }
    if let r { throw r.unexpected } else { return nil }
}

func apiCreateMemberContact(_ groupId: Int64, _ groupMemberId: Int64) async throws -> Contact {
    let r: ChatResponse2 = try await chatSendCmd(.apiCreateMemberContact(groupId: groupId, groupMemberId: groupMemberId))
    if case let .newMemberContact(_, contact, _, _) = r { return contact }
    throw r.unexpected
}

func apiSendMemberContactInvitation(_ contactId: Int64, _ msg: MsgContent) async throws -> Contact {
    let r: ChatResponse2 = try await chatSendCmd(.apiSendMemberContactInvitation(contactId: contactId, msg: msg), bgDelay: msgDelay)
    if case let .newMemberContactSentInv(_, contact, _, _) = r { return contact }
    throw r.unexpected
}

func apiAcceptMemberContact(contactId: Int64) async -> Contact? {
    let r: APIResult<ChatResponse2>? = await chatApiSendCmdWithRetry(.apiAcceptMemberContact(contactId: contactId))
    if case let .result(.memberContactAccepted(_, contact)) = r { return contact }
    if let r { await apiConnectResponseAlert(r) }
    return nil
}

func acceptMemberContact(contactId: Int64, inProgress: Binding<Bool>? = nil) async {
    await MainActor.run { inProgress?.wrappedValue = true }
    if let contact = await apiAcceptMemberContact(contactId: contactId) {
        await MainActor.run {
            ChatModel.shared.updateContact(contact)
            inProgress?.wrappedValue = false
        }
        if contact.sndReady {
            DispatchQueue.main.async {
                dismissAllSheets(animated: true) {
                    ItemsModel.shared.loadOpenChat(contact.id)
                }
            }
        }
    } else {
        await MainActor.run { inProgress?.wrappedValue = false }
    }
}

func getAgentSubsTotal() async throws -> (SMPServerSubs, Bool) {
    let userId = try currentUserId("getAgentSubsTotal")
    let r: ChatResponse2 = try await chatSendCmd(.getAgentSubsTotal(userId: userId), log: false)
    if case let .agentSubsTotal(_, subsTotal, hasSession) = r { return (subsTotal, hasSession) }
    logger.error("getAgentSubsTotal error: \(r.responseType)")
    throw r.unexpected
}

func getAgentServersSummary() throws -> PresentedServersSummary {
    let userId = try currentUserId("getAgentServersSummary")
    let r: ChatResponse2 = try chatSendCmdSync(.getAgentServersSummary(userId: userId), log: false)
    if case let .agentServersSummary(_, serversSummary) = r { return serversSummary }
    logger.error("getAgentServersSummary error: \(r.responseType)")
    throw r.unexpected
}

func resetAgentServersStats() async throws {
    try await sendCommandOkResp(.resetAgentServersStats)
}

private func currentUserId(_ funcName: String) throws -> Int64 {
    if let userId = ChatModel.shared.currentUser?.userId {
        return userId
    }
    throw RuntimeError("\(funcName): no current user")
}

func initializeChat(start: Bool, confirmStart: Bool = false, dbKey: String? = nil, refreshInvitations: Bool = true, confirmMigrations: MigrationConfirmation? = nil) throws {
    logger.debug("initializeChat")
    let m = ChatModel.shared
    m.ctrlInitInProgress = true
    var initializationCompleted = false
    defer {
        m.ctrlInitInProgress = false
        // The native controller can already exist when profile/data loading
        // or startChat fails. Do not let the early readiness flag suppress
        // the next foreground/manual initialization attempt in this process.
        if !initializationCompleted { m.chatInitialized = false }
    }
    (m.chatDbEncrypted, m.chatDbStatus) = chatMigrateInit(dbKey, confirmMigrations: confirmMigrations)
    if  m.chatDbStatus != .ok { return }
    // chatMigrateInit caches its controller/result. A suspended failed startup
    // must reopen that controller's stores before retrying profile/data reads.
    guard isChatStoreOpen() || chatReopenStore() else {
        throw RuntimeError("XauXat could not reopen its local chat storage. Please retry.")
    }
    _ = protectPrivateAppDataFromSystemBackup()
    NetworkObserver.shared.updateCoreNetworkInfo()
    // If we migrated successfully means previous re-encryption process on database level finished successfully too
    if encryptionStartedDefault.get() {
        encryptionStartedDefault.set(false)
    }
    try apiSetAppFilePaths(filesFolder: getAppFilesDirectory().path, tempFolder: getTempFilesDirectory().path, assetsFolder: getWallpaperDirectory().deletingLastPathComponent().path)
    try apiSetEncryptLocalFiles(privacyEncryptLocalFilesGroupDefault.get())
    m.chatInitialized = true
    m.currentUser = try apiGetActiveUser()
    m.conditions = try getServerOperatorsSync()
    if shouldImportAppSettingsDefault.get() {
        do {
            let appSettings = try apiGetAppSettings(settings: AppSettings.current.prepareForExport())
            appSettings.importIntoApp()
            shouldImportAppSettingsDefault.set(false)
        } catch {
            logger.error("Error while importing app settings: \(error)")
        }
    }
    if m.currentUser == nil {
        onboardingStageDefault.set(.step1_SimpleXInfo)
        privacyDeliveryReceiptsSet.set(true)
        m.onboardingStage = .step1_SimpleXInfo
    } else if confirmStart {
        showStartChatAfterRestartAlert { start in
            do {
                if start { AppChatState.shared.set(.active) }
                try chatInitialized(start: start, refreshInvitations: refreshInvitations)
            } catch let error {
                logger.error("ChatInitialized error: \(error)")
            }
        }
    } else {
        try chatInitialized(start: start, refreshInvitations: refreshInvitations)
    }
    initializationCompleted = true
}

func showStartChatAfterRestartAlert(result: @escaping (_ start: Bool) -> Void) {
    AlertManager.shared.showAlert(Alert(
        title: Text("Start chat?"),
        message: Text("Chat is stopped. If you already used this database on another device, you should transfer it back before starting chat."),
        primaryButton: .default(Text("Ok")) {
            result(true)
        },
        secondaryButton: .cancel {
            result(false)
        }
    ))
}

private func chatInitialized(start: Bool, refreshInvitations: Bool) throws {
    let m = ChatModel.shared
    if m.currentUser == nil { return }
    if start {
        try startChat(refreshInvitations: refreshInvitations)
    } else {
        m.chatRunning = false
        m.users = try listUsers()
        try getUserChatData()
        NtfManager.shared.setNtfBadgeCount(m.totalUnreadCountForAllUsers())
        m.onboardingStage = onboardingStageDefault.get()
    }
}

// Spec: spec/architecture.md#startChat
func startChat(refreshInvitations: Bool = true, onboarding: Bool = false) throws {
    logger.debug("startChat")
    guard isXauXatTorReady() else {
        throw RuntimeError("Embedded Tor is not ready")
    }
    let m = ChatModel.shared
    try setNetworkConfig(getNetCfg())
    let chatRunning = try apiCheckChatRunning()
    var openedSessions = false
    m.users = try listUsers()
    // A core started by another app entry point may precede the first local
    // screen. Running networking alone must never leave onboardingStage nil.
    if !chatRunning || m.onboardingStage == nil {
        // An offline unlock already prepared this profile. A second synchronous
        // read would replace the conversation behind an in-progress PIN or draft.
        if !(m.chatRunning == false && m.onboardingStage == .onboardingComplete && m.localChatReady) {
            try getUserChatData()
        }
        NtfManager.shared.setNtfBadgeCount(m.totalUnreadCountForAllUsers())
        if (refreshInvitations) {
            Task { try await refreshCallInvitations() }
        }
        (m.savedToken, m.tokenStatus, m.notificationMode, m.notificationServer) = apiGetNtfToken()
        xauXatMigrateNotificationModeIntentIfNeeded(m.notificationMode)
        if !chatRunning {
            _ = try apiStartChat()
            openedSessions = true
        }
        if !onboarding {
            withAnimation {
                let savedOnboardingStage = onboardingStageDefault.get()
                m.onboardingStage = [.step1_SimpleXInfo, .step2_CreateProfile].contains(savedOnboardingStage) && m.users.count == 1
                ? .step4_NetworkCommitments
                : savedOnboardingStage
                if m.onboardingStage == .onboardingComplete && !privacyDeliveryReceiptsSet.get() {
                    m.setDeliveryReceipts = true
                }
            }
        }
    }
    ChatReceiver.shared.start()
    m.chatRunning = true
    if openedSessions {
        // The relay sessions are seconds old. Tell recovery, so the reconnect
        // that follows unlocking does not tear them down mid-handshake.
        if Thread.isMainThread {
            MainActor.assumeIsolated { XauXatConnectionRecoveryManager.shared.sessionsStarted() }
        } else {
            Task { @MainActor in XauXatConnectionRecoveryManager.shared.sessionsStarted() }
        }
    }
    #if DEBUG
    XauXatCallTiming.exportTransportSnapshot()
    #endif
    reconcileXauXatNotificationRegistration(token: m.deviceToken)
    chatLastStartGroupDefault.set(Date.now)
}

func startChatWithTemporaryDatabase(ctrl: chat_ctrl) throws -> User? {
    logger.debug("startChatWithTemporaryDatabase")
    guard isXauXatTorReady() else {
        throw RuntimeError("Embedded Tor is not ready")
    }
    let migrationActiveUser = try? apiGetActiveUser(ctrl: ctrl) ?? apiCreateActiveUser(
        Profile(displayName: "Temp", fullName: ""),
        allowAdditionalProfileForMigration: true,
        ctrl: ctrl
    )
    try setNetworkConfig(getNetCfg(), ctrl: ctrl)
    try apiSetAppFilePaths(filesFolder: getMigrationTempFilesDirectory().path, tempFolder: getMigrationTempFilesDirectory().path, assetsFolder: getWallpaperDirectory().deletingLastPathComponent().path, ctrl: ctrl)
    _ = try apiStartChat(ctrl: ctrl)
    return migrationActiveUser
}

func changeActiveUser(_ userId: Int64, viewPwd: String?) {
    do {
        try changeActiveUser_(userId, viewPwd: viewPwd)
    } catch let error {
        logger.error("Unable to set active user: \(responseError(error))")
    }
}

private func changeActiveUser_(_ userId: Int64, viewPwd: String?) throws {
    let m = ChatModel.shared
    m.currentUser = try apiSetActiveUser(userId, viewPwd: viewPwd)
    m.users = try listUsers()
    try getUserChatData()
}

func changeActiveUserAsync_(_ userId: Int64?, viewPwd: String?, keepingChatId: String? = nil) async throws {
    let currentUser = if let userId = userId {
        try await apiSetActiveUserAsync(userId, viewPwd: viewPwd)
    } else {
        try apiGetActiveUser()
    }
    let users = try await listUsersAsync()
    await MainActor.run {
        let m = ChatModel.shared
        m.currentUser = currentUser
        m.users = users
    }
    try await getUserChatDataAsync(keepingChatId: keepingChatId)
    await MainActor.run {
        if let currentUser = currentUser, var (_, invitation) = ChatModel.shared.callInvitations.first(where: { _, inv in inv.user.userId == userId }) {
            invitation.user = currentUser
            scheduleIncomingCall(invitation)
        }
    }
}

func getUserChatData() throws {
    let m = ChatModel.shared
    m.userAddress = try apiGetUserAddress()
    m.chatItemTTL = try getChatItemTTL()
    let chats = try apiGetChats()
    let tags = try apiGetChatTags()
    m.updateChats(chats)
    Task {
        guard m.chatRunning == true else { return }
        await expirePendingXauXatContactInvites()
        await expirePendingXauXatGroupAccesses()
    }
    let tm = ChatTagsModel.shared
    tm.activeFilter = nil
    tm.userTags = tags
    tm.updateChatTags(m.chats)
}

private func getUserChatDataAsync(keepingChatId: String?) async throws {
    let m = ChatModel.shared
    let tm = ChatTagsModel.shared
    if m.currentUser != nil {
        let userAddress = try await apiGetUserAddressAsync()
        let chatItemTTL = try await getChatItemTTLAsync()
        let chats = try await apiGetChatsAsync()
        let tags = try await apiGetChatTagsAsync()
        await MainActor.run {
            m.userAddress = userAddress
            m.chatItemTTL = chatItemTTL
            m.updateChats(chats, keepingChatId: keepingChatId)
            tm.activeFilter = nil
            tm.userTags = tags
            tm.updateChatTags(m.chats)
        }
        await expirePendingXauXatContactInvites()
        await expirePendingXauXatGroupAccesses()
    } else {
        await MainActor.run {
            m.userAddress = nil
            m.updateChats([])
            tm.activeFilter = nil
            tm.userTags = []
            tm.presetTags = [:]
        }
    }
}

// Spec: spec/architecture.md#ChatReceiver
class ChatReceiver {
    private let receiveLock = NSLock()
    private var receiveLoop: Task<Void, Never>?
    private var receiveMessages = false
    private var _lastMsgTime = Date.now

    static let shared = ChatReceiver()

    var lastMsgTime: Date { receiveLock.withLock { _lastMsgTime } }

    func start() {
        logger.debug("ChatReceiver.start")
        receiveLock.withLock {
            receiveMessages = true
            _lastMsgTime = .now
            if receiveLoop == nil { receiveLoop = Task { await receiveMsgLoop() } }
        }
    }

    private func receiveMsgLoop() async {
        while receiveLock.withLock({
            if !receiveMessages { receiveLoop = nil }
            return receiveMessages
        }) {
            await receiveBurst()
        }
    }

    private func receiveBurst() async {
        // Drain queued events in order, sharing a bounded background task.
        // Keep the normal native timeout even for the last read in a burst:
        // the native timeout covers more than just waiting for a queue item.
        let endTask = beginBGTask()
        DispatchQueue.global().asyncAfter(deadline: .now() + maxTaskDuration) { endTask() }
        defer { DispatchQueue.global().asyncAfter(deadline: .now() + msgDelay) { endTask() } }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        for _ in 0..<32 {
            guard receiveLock.withLock({ receiveMessages }) else { return }
            if let msg: APIResult<ChatEvent> = await xauXatCoreCall({ recvSimpleXMsg() }) {
                receiveLock.withLock { _lastMsgTime = .now }
                Task { await TerminalItems.shared.addResult(msg) }
                switch msg {
                case let .result(evt):
                    await processReceivedMsg(evt)
                    await Task.yield()
                    guard ProcessInfo.processInfo.systemUptime < deadline else { return }
                    continue
                case let .error(err): logger.debug("chatRecvMsg error: \(responseError(err))")
                case let .invalid(type, _): logger.debug("chatRecvMsg invalid event: \(type)")
                }
            }
            _ = try? await Task.sleep(nanoseconds: 7_500_000)
            return
        }
    }

    func stop() {
        logger.debug("ChatReceiver.stop")
        // A native read can remain in flight after stop. A quick restart
        // reuses that reader so events are still processed in order.
        receiveLock.withLock { receiveMessages = false }
    }
}

// Spec: spec/api.md#processReceivedMsg
func processReceivedMsg(_ res: ChatEvent) async {
    let m = ChatModel.shared
    logger.debug("processReceivedMsg: \(res.responseType)")
    switch res {
    case let .contactDeletedByContact(user, contact):
        let scope = xauXatStorageScope()
        if active(user) && contact.directOrUsed {
            await MainActor.run {
                m.updateContact(contact)
            }
        }
        await XauXatCallWakeManager.shared.contactRemoved(chatId: contact.id, scope: scope)
    case let .contactConnected(user, contact, _):
        if await rejectExpiredContactInvite(contact) { return }
        markContactInviteUsed(contact)
        await fulfillXauXatOneTimeGroupInvite(contact)
        if active(user) && contact.directOrUsed {
            await MainActor.run {
                m.updateContact(contact)
                if let conn = contact.activeConn {
                    m.replaceConnReqView(conn.id, contact.id)
                    m.removeChat(conn.id)
                }
                if contact.id == m.chatId, let conn = contact.activeConn {
                    m.chatAgentConnId = conn.agentConnId
                    m.chatSubStatus = .active
                }
                XauXatCallWakeManager.shared.contactReady(contact)
            }
        }
        if contact.directOrUsed {
            NtfManager.shared.notifyContactConnected(user, contact)
        }
    case let .contactConnecting(user, contact):
        if await rejectExpiredContactInvite(contact) { return }
        markContactInviteUsed(contact)
        if active(user) && contact.directOrUsed {
            await MainActor.run {
                m.updateContact(contact)
                if let conn = contact.activeConn {
                    m.replaceConnReqView(conn.id, contact.id)
                    m.removeChat(conn.id)
                }
            }
        }
    case let .contactSndReady(user, contact):
        if await rejectExpiredContactInvite(contact) { return }
        markContactInviteUsed(contact)
        await fulfillXauXatOneTimeGroupInvite(contact)
        if active(user) && contact.directOrUsed {
            await MainActor.run {
                m.updateContact(contact)
                if let conn = contact.activeConn {
                    m.replaceConnReqView(conn.id, contact.id)
                    m.removeChat(conn.id)
                }
                XauXatCallWakeManager.shared.contactReady(contact)
            }
        }
    case let .receivedContactRequest(user, contactRequest, chat_):
        if active(user) {
            await MainActor.run {
                if let chat = chat_ { // means contact request was created with contact, so we need to add/update contact chat
                    if !m.hasChat(chat.id) {
                        m.addChat(Chat(chat))
                    } else if m.chatId == chat.id {
                        m.updateChatInfo(chat.chatInfo)
                    } else {
                        m.replaceChat(chat.id, Chat(chat))
                    }
                } else {
                    let cInfo = ChatInfo.contactRequest(contactRequest: contactRequest)
                    if m.hasChat(contactRequest.id) {
                        m.updateChatInfo(cInfo)
                    } else {
                        m.addChat(Chat(
                            chatInfo: cInfo,
                            chatItems: []
                        ))
                    }
                }
            }
        }
        NtfManager.shared.notifyContactRequest(user, contactRequest)
    case let .contactUpdated(user, toContact):
        if active(user) && m.hasChat(toContact.id) {
            await MainActor.run {
                let cInfo = ChatInfo.direct(contact: toContact)
                m.updateChatInfo(cInfo)
            }
        }
    case let .groupMemberUpdated(user, groupInfo, _, toMember):
        if active(user) {
            await MainActor.run {
                _ = m.upsertGroupMember(groupInfo, toMember)
            }
        }
    case let .subscriptionStatus(status, connections):
        await MainActor.run {
            if !connections.isEmpty {
                switch status {
                case .active:
                    #if DEBUG
                    logger.notice("XauXat SMP: subscription active count=\(connections.count, privacy: .public)")
                    #endif
                case .pending, .removed, .noSub:
                    #if DEBUG
                    logger.notice("XauXat SMP: subscription unavailable count=\(connections.count, privacy: .public)")
                    #endif
                    XauXatConnectionRecoveryManager.shared.subscriptionsNeedRecovery()
                }
            }
            if let chatAgentConnId = m.chatAgentConnId, connections.contains(chatAgentConnId) {
                m.chatSubStatus = status
            }
        }
    case let .chatInfoUpdated(user, chatInfo):
        if active(user) {
            await MainActor.run {
                m.updateChatInfo(chatInfo)
            }
        }
    case let .newChatItems(user, chatItems):
        for chatItem in chatItems {
            let cInfo = chatItem.chatInfo
            let cItem = chatItem.chatItem
            await MainActor.run {
                if active(user) {
                    m.activeCall?.observeInvitationStatus(userId: user.userId, chatId: cInfo.id, item: cItem)
                    m.addChatItem(cInfo, cItem)
                    if cItem.isActiveReport {
                        m.increaseGroupReportsCounter(cInfo.id)
                    }
                } else if !cInfo.isSharedVault && cItem.isRcvNew && cInfo.ntfsEnabled(chatItem: cItem) && !xauXatIsChatHidden(cInfo.id) && !m.xauXatIsProtectedProfile(user.userId) {
                    m.increaseUnreadCounter(user: user)
                }
            }
            if !cInfo.isSharedVault, let file = cItem.autoReceiveFile() {
                #if DEBUG
                if file.fileProtocol == .xftp {
                    logger.notice("XFTP invitation received file=\(file.fileId, privacy: .private(mask: .hash))")
                }
                #endif
                let decoyStore = xauXatStorageScope() == .decoy
                Task {
                    await autoReceiveAttachments(user: user, fileIds: [file.fileId], decoyStore: decoyStore)
                }
            }
            if cItem.showNotification {
                NtfManager.shared.notifyMessageReceived(user, cInfo, cItem)
            }
        }
    case let .chatItemsStatusesUpdated(user, chatItems):
        for chatItem in chatItems {
            let cInfo = chatItem.chatInfo
            let cItem = chatItem.chatItem
            if !cItem.isDeletedContent && active(user) {
                await MainActor.run {
                    guard active(user) else { return }
                    m.activeCall?.observeInvitationStatus(userId: user.userId, chatId: cInfo.id, item: cItem)
                    _ = m.upsertChatItem(cInfo, cItem)
                }
            }
            switch cItem.meta.itemStatus {
            // MWARN is retried by the agent. Success or a final send error ends tracking.
            case .sndNew, .sndWarning: ()
            case .sndSent, .sndRcvd, .sndErrorAuth, .sndError:
                OutboundDeliveryManager.shared.statusReachedTerminalState(itemId: cItem.id)
            case .rcvNew, .rcvRead, .invalid: ()
            }
        }
    case let .chatItemUpdated(user, aChatItem):
        await chatItemSimpleUpdate(user, aChatItem)
    case let .chatItemReaction(user, _, r):
        if active(user) {
            await MainActor.run {
                m.updateChatItem(r.chatInfo, r.chatReaction.chatItem)
            }
        }
    case let .chatItemsDeleted(user, items, _):
        if !active(user) {
            for item in items {
                let d = item.deletedChatItem
                if item.toChatItem == nil && !d.chatInfo.isSharedVault && d.chatItem.isRcvNew && d.chatInfo.ntfsEnabled(chatItem: d.chatItem) && !xauXatIsChatHidden(d.chatInfo.id) {
                    await MainActor.run {
                        m.decreaseUnreadCounter(user: user)
                    }
                }
            }
            return
        }

        await MainActor.run {
            for item in items {
                if let toChatItem = item.toChatItem {
                    _ = m.upsertChatItem(toChatItem.chatInfo, toChatItem.chatItem)
                } else {
                    m.removeChatItem(item.deletedChatItem.chatInfo, item.deletedChatItem.chatItem)
                }
                if item.deletedChatItem.chatItem.isActiveReport {
                    m.decreaseGroupReportsCounter(item.deletedChatItem.chatInfo.id)
                }
            }
            if let updatedChatInfo = items.last?.deletedChatItem.chatInfo {
                m.updateChatInfo(updatedChatInfo)
            }
        }
    case let .groupChatItemsDeleted(user, groupInfo, chatItemIDs, _, member_):
        await groupChatItemsDeleted(user, groupInfo, chatItemIDs, member_)
    case let .receivedGroupInvitation(user, groupInfo, _, _),
         let .receivedGroupInvitationViaGroup(user, groupInfo, _, _, _):
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo) // update so that repeat group invitations are not duplicated
                // NtfManager.shared.notifyContactRequest(contactRequest) // TODO notifyGroupInvitation?
            }
        }
    case let .userAcceptedGroupSent(user, groupInfo, hostContact):
        if !active(user) { return }

        await MainActor.run {
            m.updateGroup(groupInfo)
            if let conn = hostContact?.activeConn {
                m.replaceConnReqView(conn.id, groupInfo.id)
                m.removeChat(conn.id)
            }
        }
    case let .groupLinkConnecting(user, groupInfo, hostMember):
        if !active(user) { return }
        await MainActor.run {
            m.updateGroup(groupInfo)
            _ = m.upsertGroupMember(groupInfo, hostMember)
            if let hostConn = hostMember.activeConn {
                m.replaceConnReqView(hostConn.id, groupInfo.id)
                m.removeChat(hostConn.id)
            }
        }
    case let .businessLinkConnecting(user, groupInfo, _, fromContact):
        if !active(user) { return }

        await MainActor.run {
            m.updateGroup(groupInfo)
        }
        if m.chatId == fromContact.id {
            ItemsModel.shared.loadOpenChat(groupInfo.id)
        }
        await MainActor.run {
            m.removeChat(fromContact.id)
        }
    case let .joinedGroupMemberConnecting(user, groupInfo, _, member):
        if active(user) {
            await MainActor.run {
                _ = m.upsertGroupMember(groupInfo, member)
            }
        }
    case let .memberAcceptedByOther(user, groupInfo, _, member):
        if active(user) {
            await MainActor.run {
                _ = m.upsertGroupMember(groupInfo, member)
                m.updateGroup(groupInfo)
            }
        }
    case let .deletedMemberUser(user, groupInfo, member, withMessages): // TODO update user member
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo)
                if withMessages {
                    m.removeMemberItems(groupInfo.membership, byMember: member, groupInfo)
                }
            }
        }
    case let .deletedMember(user, groupInfo, byMember, deletedMember, withMessages):
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo)
                _ = m.upsertGroupMember(groupInfo, deletedMember)
                if withMessages {
                    m.removeMemberItems(deletedMember, byMember: byMember, groupInfo)
                }
            }
        }
    case let .leftMember(user, groupInfo, member):
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo)
                _ = m.upsertGroupMember(groupInfo, member)
            }
        }
    case let .groupDeleted(user, groupInfo, _): // TODO update user member
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo)
            }
        }
    case let .userJoinedGroup(user, groupInfo, hostMember):
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo)
                _ = m.upsertGroupMember(groupInfo, hostMember)
            }
            if m.chatId == groupInfo.id {
                if groupInfo.membership.memberPending {
                    await MainActor.run {
                        m.secondaryPendingInviteeChatOpened = true
                    }
                } else if case .memberSupport(nil) = m.secondaryIM?.groupScopeInfo {
                    await MainActor.run {
                        m.secondaryPendingInviteeChatOpened = false
                    }
                }
            }
        }
    case let .joinedGroupMember(user, groupInfo, member):
        if active(user) {
            await MainActor.run {
                _ = m.upsertGroupMember(groupInfo, member)
            }
        }
    case let .connectedToGroupMember(user, groupInfo, member, memberContact):
        if active(user) {
            await MainActor.run {
                _ = m.upsertGroupMember(groupInfo, member)
            }
        }
    case let .groupUpdated(user, toGroup):
        if active(user) {
            await MainActor.run {
                m.updateGroup(toGroup)
            }
        }
    case let .groupLinkDataUpdated(user, groupInfo, _, groupRelays, _):
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo)
                let relaysModel = ChannelRelaysModel.shared
                if relaysModel.groupId == groupInfo.groupId {
                    relaysModel.set(groupId: groupInfo.groupId, groupRelays: groupRelays)
                }
            }
        }
    case let .groupRelayUpdated(user, groupInfo, member, groupRelay):
        if active(user) {
            await MainActor.run {
                _ = m.upsertGroupMember(groupInfo, member)
                ChannelRelaysModel.shared.updateRelay(groupInfo, groupRelay)
            }
        }
    case let .memberRole(user, groupInfo, byMember: _, member: member, fromRole: _, toRole: _):
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo)
                _ = m.upsertGroupMember(groupInfo, member)
            }
        }
    case let .memberBlockedForAll(user, groupInfo, byMember: _, member: member, blocked: _):
        if active(user) {
            await MainActor.run {
                m.updateGroup(groupInfo)
                _ = m.upsertGroupMember(groupInfo, member)
            }
        }
    case let .newMemberContactReceivedInv(user, contact, _, _):
        if active(user) {
            await MainActor.run {
                m.updateContact(contact)
            }
        }
    case let .rcvFileAccepted(user, aChatItem): // usually rcvFileAccepted is a response, but it's also an event for XFTP files auto-accepted from NSE
        await chatItemSimpleUpdate(user, aChatItem)
// TODO when aChatItem added
//    case let .rcvFileAcceptedSndCancelled(user, aChatItem, _): // usually rcvFileAcceptedSndCancelled is a response, but it's also an event for legacy files auto-accepted from NSE.
//        await chatItemSimpleUpdate(user, aChatItem)
//        Task { cleanupFile(aChatItem) }
    case let .rcvFileStart(user, aChatItem):
        await chatItemSimpleUpdate(user, aChatItem)
    case let .rcvFileDescrReady(_, aChatItem):
        #if DEBUG
        if let file = aChatItem.chatItem.file {
            logger.notice("XFTP description received file=\(file.fileId, privacy: .private(mask: .hash))")
        }
        #endif
    case let .rcvFileComplete(user, aChatItem):
        logger.info("Attachment receive completed")
        #if DEBUG
        if let file = aChatItem.chatItem.file, file.fileProtocol == .xftp {
            logger.notice("XFTP playable file=\(file.fileId, privacy: .private(mask: .hash))")
        }
        #endif
        await chatItemSimpleUpdate(user, aChatItem)
    case let .rcvFileSndCancelled(user, aChatItem, _):
        await chatItemSimpleUpdate(user, aChatItem)
        Task { cleanupFile(aChatItem) }
    case let .rcvFileProgressXFTP(user, aChatItem, receivedSize, totalSize, transfer):
        #if DEBUG
        logger.notice("XFTP progress file=\(transfer.fileId, privacy: .private(mask: .hash)) bytes=\(receivedSize, privacy: .public)/\(totalSize, privacy: .public)")
        #endif
        if let aChatItem = aChatItem {
            await chatItemSimpleUpdate(user, aChatItem)
        }
    case let .rcvFileError(user, aChatItem, _, _):
        if let aChatItem = aChatItem {
            await chatItemSimpleUpdate(user, aChatItem)
            Task { cleanupFile(aChatItem) }
        }
    case let .rcvFileWarning(user, aChatItem, _, _):
        if let aChatItem = aChatItem {
            await chatItemSimpleUpdate(user, aChatItem)
        }
    case let .sndFileStart(user, aChatItem, _):
        await chatItemSimpleUpdate(user, aChatItem)
    case let .sndFileComplete(user, aChatItem, _):
        await chatItemSimpleUpdate(user, aChatItem)
        Task { cleanupDirectFile(aChatItem) }
    case let .sndFileRcvCancelled(user, aChatItem, _):
        if let aChatItem = aChatItem {
            await chatItemSimpleUpdate(user, aChatItem)
            Task { cleanupDirectFile(aChatItem) }
        }
    case let .sndFileProgressXFTP(user, aChatItem, _, _, _):
        if let aChatItem = aChatItem {
            await chatItemSimpleUpdate(user, aChatItem)
        }
    case let .sndFileCompleteXFTP(user, aChatItem, _):
        logger.info("Attachment upload completed")
        await chatItemSimpleUpdate(user, aChatItem)
    case let .sndFileError(user, aChatItem, _, _):
        if let aChatItem = aChatItem {
            await chatItemSimpleUpdate(user, aChatItem)
            Task { cleanupFile(aChatItem) }
        }
    case let .sndFileWarning(user, aChatItem, _, _):
        if let aChatItem = aChatItem {
            await chatItemSimpleUpdate(user, aChatItem)
        }
    case let .callInvitation(invitation):
        XauXatCallTiming.mark("invitation.received")
        guard xauXatContactInvitePermissions(invitation.contact).calls else {
            logger.info("Ignoring call disallowed by XauXat contact invite policy")
            break
        }
        await MainActor.run {
            guard !XauXatIncomingCallPolicy.filtered(invitation.callUUID) else {
                endFilteredCall(invitation)
                return
            }
            guard let invitation = CallController.shared.adoptInvitation(invitation) else { return }
            m.callInvitations[invitation.contact.id] = invitation
            scheduleIncomingCall(invitation)
        }
    case let .callOffer(_, contact, callType, offer, sharedKey, askConfirmation):
        XauXatCallTiming.mark("offer.received")
        await withCall(contact) { call in
            let accepted = await MainActor.run {
                guard m.activeCall === call,
                      (call.callState == .waitCapabilities && call.invitationDelivery != nil) || call.callState == .invitationSent else { return false }
                call.callState = .offerReceived
                call.sharedKey = sharedKey
                return true
            }
            guard accepted else { return }
            let processOffer = {
                let useRelay = true
                let iceServers = getIceServers()
                logger.debug(".callOffer useRelay \(useRelay)")
                logger.debug(".callOffer ICE server count: \(iceServers?.count ?? 0)")
                await call.callCommand.processCommand(.offer(
                    offer: offer.rtcSession,
                    iceCandidates: offer.rtcIceCandidates,
                    media: callType.media, aesKey: sharedKey,
                    iceServers: iceServers,
                    relay: useRelay
                ))
            }
            if askConfirmation {
                await call.confirmUnencryptedOffer(processOffer)
            } else {
                await processOffer()
            }
        }
    case let .callAnswer(_, contact, answer):
        XauXatCallTiming.mark("answer.received")
        await withCall(contact) { call in
            let accepted = await MainActor.run {
                guard m.activeCall === call,
                      call.callState == .invitationAccepted || call.callState == .offerSent else { return false }
                call.callState = .answerReceived
                return true
            }
            guard accepted else { return }
            await call.callCommand.processCommand(.answer(answer: answer.rtcSession, iceCandidates: answer.rtcIceCandidates))
        }
    case let .callExtraInfo(_, contact, extraInfo):
        await withCall(contact) { call in
            await call.callCommand.processCommand(.ice(iceCandidates: extraInfo.rtcIceCandidates, session: extraInfo.rtcSession))
        }
    case let .callEnded(_, contact):
        XauXatCallTiming.mark("end.received")
        await MainActor.run {
            let controller = CallController.shared
            if let invitation = m.callInvitations.removeValue(forKey: contact.id) {
                controller.reportCallRemoteEnded(invitation: invitation)
            } else if controller.activeCallInvitation?.contact.id == contact.id {
                controller.activeCallInvitation = nil
            }
            if let call = m.activeCall, call.contact.apiId == contact.apiId {
                let unanswered = call.direction == .outgoing
                    && (call.callState == .waitCapabilities || call.callState == .invitationSent)
                if CallManager.clearActiveCall(call) {
                    controller.reportCallRemoteEnded(call: call)
                    if unanswered {
                        AlertManager.shared.showAlertMsg(
                            title: "Call not answered",
                            message: "The other person declined the call or is not available."
                        )
                    }
                }
            }
        }
    case let .callRingKey(_, contact, ringKey):
        let callsAllowed = xauXatContactInvitePermissions(contact).calls
        if xauXatCallWakeStorePeerKey(chatId: contact.id, ringKey: ringKey, callsAllowed: callsAllowed) {
            await XauXatCallWakeManager.shared.peerKeyStored()
        }
    case .chatSuspended:
        chatSuspended()
    case let .contactSwitch(user, contact, switchProgress):
        if active(user) {
            await MainActor.run {
                m.updateContactConnectionStats(contact, switchProgress.connectionStats)
            }
        }
    case let .groupMemberSwitch(user, groupInfo, member, switchProgress):
        if active(user) {
            await MainActor.run {
                m.updateGroupMemberConnectionStats(groupInfo, member, switchProgress.connectionStats)
            }
        }
    case let .contactRatchetSync(user, contact, ratchetSyncProgress):
        if active(user) {
            await MainActor.run {
                m.updateContactConnectionStats(contact, ratchetSyncProgress.connectionStats)
            }
        }
    case let .groupMemberRatchetSync(user, groupInfo, member, ratchetSyncProgress):
        if active(user) {
            await MainActor.run {
                m.updateGroupMemberConnectionStats(groupInfo, member, ratchetSyncProgress.connectionStats)
            }
        }
    case let .contactDisabled(user, contact):
        if active(user) {
            await MainActor.run {
                m.updateContact(contact)
            }
        }
    case .remoteCtrlFound, .remoteCtrlSessionCode, .remoteCtrlConnected:
        // Never accept a pending session from an older controller.
        do { try await stopRemoteCtrl() }
        catch { logger.error("Could not stop legacy desktop session") }
    case .remoteCtrlStopped:
        break
    case let .contactPQEnabled(user, contact, _):
        if active(user) {
            await MainActor.run {
                m.updateContact(contact)
            }
        }
    default:
        logger.debug("unsupported event: \(res.responseType)")
    }

    func withCall(_ contact: Contact, _ perform: (Call) async -> Void) async {
        if let call = m.activeCall, call.contact.apiId == contact.apiId {
            await perform(call)
        } else {
            logger.debug("processReceivedMsg: ignoring \(res.responseType), not in call with the contact \(contact.id)")
        }
    }
}

private func markContactInviteUsed(_ contact: Contact) {
    guard let connectionId = contact.activeConn?.connId else { return }
    _ = xauXatSetContactInviteState(connectionId: connectionId, state: .used)
}

private func fulfillXauXatOneTimeGroupInvite(_ contact: Contact) async {
    guard let connectionId = contact.activeConn?.connId else { return }
    await fulfillXauXatOneTimeGroupInvite(connectionId: connectionId, contactId: contact.apiId)
}

func fulfillXauXatOneTimeGroupInvite(connectionId: Int64, contactId: Int64) async {
    guard let invite = xauXatClaimOneTimeGroupInvite(connectionId: connectionId, contactId: contactId) else { return }
    do {
        let member = try await apiAddMember(
            invite.groupId,
            contactId,
            invite.memberRole
        )
        _ = xauXatCompleteOneTimeGroupInvite(connectionId: connectionId)
        await MainActor.run {
            guard let chat = ChatModel.shared.getGroupChat(invite.groupId),
                  case let .group(groupInfo, _) = chat.chatInfo else { return }
            _ = ChatModel.shared.upsertGroupMember(groupInfo, member)
        }
    } catch {
        let message = responseError(error)
        _ = xauXatFailOneTimeGroupInvite(connectionId: connectionId, error: message)
        logger.error("fulfillXauXatOneTimeGroupInvite: \(message)")
    }
}

private func rejectExpiredContactInvite(_ contact: Contact) async -> Bool {
    guard let connectionId = contact.activeConn?.connId,
          let policy = xauXatObserveContactInvitePolicy(connectionId: connectionId),
          policy.state == .expired || policy.state == .revoked else { return false }
    do {
        try await apiDeleteChat(type: .direct, id: contact.apiId)
    } catch {
        logger.error("rejectExpiredContactInvite: \(responseError(error))")
    }
    await MainActor.run {
        let m = ChatModel.shared
        m.removeChat(contact.id)
        m.removeChat(":\(connectionId)")
        if m.showingInvitation?.pcc.pccConnId == connectionId {
            m.showingInvitation = nil
        }
    }
    return true
}

// Only preparations owned by a running operation survive a foreground reload.
// A process restart clears this set without persisting an access code.
@MainActor
enum InvitePreparations {
    static var active = Set<UUID>()
}

@MainActor
func expirePendingXauXatContactInvites() async {
    guard let owner = ChatModel.shared.currentUser?.userId else { return }
    let scope = xauXatStorageScope()
    func current() -> Bool {
        owner == ChatModel.shared.currentUser?.userId && scope == xauXatStorageScope()
    }
    let policies = xauXatContactInvitePolicies()
    guard !policies.isEmpty else { return }
    let policiesById = Dictionary(uniqueKeysWithValues: policies.map { ($0.connectionId, $0) })
    let (pendingConnections, contacts) = {
        var pendingConnections: [PendingContactConnection] = []
        var contacts: [Contact] = []
        for chat in ChatModel.shared.chats {
            switch chat.chatInfo {
            case let .contactConnection(connection):
                guard let policy = policiesById[connection.pccConnId] else { continue }
                if case let .preparing(token)? = policy.inviteLock {
                    if connection.initiated && !InvitePreparations.active.contains(token) {
                        pendingConnections.append(connection)
                    }
                } else if policy.state == .expired || policy.state == .revoked {
                    pendingConnections.append(connection)
                }
            case let .direct(contact):
                if let connectionId = contact.activeConn?.connId, policiesById[connectionId] != nil {
                    contacts.append(contact)
                }
            default:
                break
            }
        }
        return (pendingConnections, contacts)
    }()
    for connection in pendingConnections {
        guard current() else { return }
        guard let policy = policiesById[connection.pccConnId] else { continue }
        if case let .preparing(token)? = policy.inviteLock {
            guard !InvitePreparations.active.contains(token),
                  xauXatAbandonInvitePreparation(connectionId: connection.pccConnId, token: token, userID: owner) else { continue }
        }
        do { try await apiDeleteChat(type: .contactConnection, id: connection.apiId) }
        catch { continue } // Keep the pending record visible to the next cleanup.
        guard current() else { return }
        ChatModel.shared.removeChat(connection.id)
        if ChatModel.shared.showingInvitation?.pcc.pccConnId == connection.pccConnId {
            ChatModel.shared.showingInvitation = nil
        }
    }
    for contact in contacts {
        guard current() else { return }
        guard let connectionId = contact.activeConn?.connId,
              let policy = policiesById[connectionId] else { continue }
        if case .preparing? = policy.inviteLock { continue }
        if policy.state == .expired || policy.state == .revoked {
            try? await apiDeleteChat(type: .direct, id: contact.apiId)
            guard current() else { return }
            ChatModel.shared.removeChat(contact.id)
        } else if policy.state == .active {
            _ = xauXatSetContactInviteState(connectionId: connectionId, state: .used)
        }
    }
}

func expirePendingXauXatGroupAccesses() async {
    let expiryScope = xauXatStorageScope()
    let expiredProtectedLinks = xauXatGroupAccessPolicies().filter { $0.isExpired() }
    for policy in expiredProtectedLinks {
        do {
            try await apiDeleteGroupLink(policy.groupId)
            _ = xauXatReplaceGroupAccessPolicy(policy, with: nil, scope: expiryScope)
        } catch {
            // Keep the expired policy locally. Its authenticated envelope still
            // rejects access, and cleanup will be retried after connectivity returns.
            logger.warning("Unable to remove expired protected group access: \(responseError(error))")
        }
    }

    let expiredOneTimeInvites = xauXatOneTimeGroupInvites().filter {
        $0.state == .expired && $0.coreAccessDeletedAt == nil
    }
    for invite in expiredOneTimeInvites {
        do {
            try await apiDeleteChat(type: .contactConnection, id: invite.connectionId)
            _ = xauXatMarkOneTimeGroupInviteCoreDeleted(connectionId: invite.connectionId)
            await MainActor.run { ChatModel.shared.removeChat(":\(invite.connectionId)") }
        } catch {
            // The signed or encrypted public envelope rejects the expired access
            // even while deletion of the pending SimpleX connection is retried.
            logger.warning("Unable to remove expired one-time group access: \(responseError(error))")
        }
    }
}

func active(_ user: any UserLike) -> Bool {
    user.userId == ChatModel.shared.currentUser?.id
}

func chatItemSimpleUpdate(_ user: any UserLike, _ aChatItem: AChatItem) async {
    let m = ChatModel.shared
    let cInfo = aChatItem.chatInfo
    let cItem = aChatItem.chatItem
    if active(user) {
        if await MainActor.run(body: { m.upsertChatItem(cInfo, cItem) }) {
            if !cInfo.isSharedVault && cItem.showNotification {
                NtfManager.shared.notifyMessageReceived(user, cInfo, cItem)
            }
        }
    }
}

func groupChatItemsDeleted(_ user: UserRef, _ groupInfo: GroupInfo, _ chatItemIDs: Set<Int64>, _ member_: GroupMember?) async {
    let m = ChatModel.shared
    if !active(user) {
        do {
            let users = try listUsers()
            await MainActor.run {
                m.users = users
            }
        } catch {
            logger.error("Error loading users: \(error)")
        }
        return
    }
    let im = ItemsModel.shared
    let cInfo = ChatInfo.group(groupInfo: groupInfo, groupChatScope: nil)
    await MainActor.run {
        m.decreaseGroupReportsCounter(cInfo.id, by: chatItemIDs.count)
    }
    var notFound = chatItemIDs.count
    for ci in im.reversedChatItems {
        if chatItemIDs.contains(ci.id) {
            let deleted = if case let .groupRcv(groupMember) = ci.chatDir, let member_, groupMember.groupMemberId != member_.groupMemberId {
                CIDeleted.moderated(deletedTs: Date.now, byGroupMember: member_)
            } else {
                CIDeleted.deleted(deletedTs: Date.now)
            }
            await MainActor.run {
                var newItem = ci
                newItem.meta.itemDeleted = deleted
                _ = m.upsertChatItem(cInfo, newItem)
            }
            notFound -= 1
            if notFound == 0 { break }
        }
    }
}

func refreshCallInvitations() async throws {
    let m = ChatModel.shared
    let revision = await MainActor.run { m.callInvitationRevision }
    let callInvitations = try await apiGetCallInvitations()
    await MainActor.run {
        guard m.callInvitationRevision == revision else { return }
        m.callInvitations = callsByChat(callInvitations)
        callInvitations.filter { XauXatIncomingCallPolicy.filtered($0.callUUID) }.forEach(endFilteredCall)
        #if DEBUG
        XauXatDirectCallTest.shared.restoreIncomingInvitation()
        #endif
        if let (chatId, ntfAction) = m.ntfCallInvitationAction,
           let invitation = m.callInvitations[chatId] {
            m.ntfCallInvitationAction = nil
            CallController.shared.callAction(invitation: invitation, action: ntfAction)
        } else if let invitation = m.callInvitations.values.filter({ $0.user.showNotifications }).max(by: { $0.callTs < $1.callTs }) {
            scheduleIncomingCall(invitation)
        }
    }
}

func justRefreshCallInvitations() async throws {
    let revision = await MainActor.run { ChatModel.shared.callInvitationRevision }
    let callInvitations = try apiGetCallInvitationsSync()
    await MainActor.run {
        guard ChatModel.shared.callInvitationRevision == revision else { return }
        ChatModel.shared.callInvitations = callsByChat(callInvitations)
        callInvitations.filter { XauXatIncomingCallPolicy.filtered($0.callUUID) }.forEach(endFilteredCall)
        #if DEBUG
        XauXatDirectCallTest.shared.restoreIncomingInvitation()
        #endif
    }
}

private func callsByChat(_ callInvitations: [RcvCallInvitation]) -> [ChatId: RcvCallInvitation] {
    callInvitations.filter {
        xauXatContactInvitePermissions($0.contact).calls && !XauXatIncomingCallPolicy.filtered($0.callUUID)
    }.compactMap(CallController.shared.adoptInvitation).reduce(into: [ChatId: RcvCallInvitation]()) {
        result, inv in result[inv.contact.id] = inv
    }
}

/// iOS silenced this call, for example in Do Not Disturb. The caller would ring
/// until the limit, so end it for them. Here it stays a missed call.
@MainActor
private func endFilteredCall(_ invitation: RcvCallInvitation) {
    guard let uuid = (invitation.coreCallUUID ?? invitation.callUUID).flatMap(UUID.init(uuidString:)) else { return }
    CallController.shared.declineWhenReady(uuid, until: invitation.callTs.addingTimeInterval(180), unseen: true)
}

// PushKit reports directly in pushRegistry. Only coalesce app events and
// restored snapshots, without blocking the reader that must consume callEnded.
@MainActor private var pendingCallBanners: [ChatId: UUID] = [:]

@MainActor @discardableResult
func scheduleIncomingCall(_ invitation: RcvCallInvitation) -> Task<Void, Never> {
    let chatId = invitation.contact.id
    let token = UUID()
    let scope = xauXatStorageScope()
    pendingCallBanners[chatId] = token
    return Task { @MainActor in
        defer {
            if pendingCallBanners[chatId] == token { pendingCallBanners[chatId] = nil }
        }
        do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
        guard pendingCallBanners[chatId] == token, scope == xauXatStorageScope(),
              invitation.callTs.timeIntervalSinceNow >= -180,
              ChatModel.shared.callInvitations[chatId]?.matches(invitation) == true,
              CallController.shared.activeCallInvitation?.matches(invitation) != true else { return }
        activateCall(invitation)
    }
}

@MainActor
func activateCall(_ callInvitation: RcvCallInvitation) {
    let m = ChatModel.shared
    logger.debug("reportNewIncomingCall activeCallUUID \(String(describing: m.activeCall?.callUUID)) invitationUUID \(String(describing: callInvitation.callUUID))")
    guard !XauXatIncomingCallPolicy.filtered(callInvitation.callUUID),
          callInvitation.user.showNotifications, xauXatContactInvitePermissions(callInvitation.contact).calls,
          m.callInvitations[callInvitation.contact.id]?.matches(callInvitation) == true else { return }
    if let active = m.activeCall, active.callUUID == callInvitation.callUUID,
       active.callUUID != nil || active.contact.id == callInvitation.contact.id { return }
    CallController.shared.reportNewIncomingCall(invitation: callInvitation) { error in
        if let error = error {
            if XauXatIncomingCallPolicy.record(error, id: callInvitation.callUUID) {
                DispatchQueue.main.async {
                    let id = callInvitation.contact.id
                    guard m.callInvitations[id]?.matches(callInvitation) == true else { return }
                    m.callInvitations.removeValue(forKey: id)
                    endFilteredCall(callInvitation)
                }
            } else if CallController.allowsInAppFallback(after: error) {
                DispatchQueue.main.async {
                    let id = callInvitation.contact.id
                    guard m.callInvitations[id]?.matches(callInvitation) == true else { return }
                    guard !XauXatIncomingCallPolicy.filtered(callInvitation.callUUID) else { return }
                    var fallback = callInvitation
                    fallback.coreCallUUID = callInvitation.coreCallUUID ?? callInvitation.callUUID
                    fallback.callUUID = nil
                    m.callInvitations[id] = fallback
                    CallController.shared.presentIncomingCallInApp(fallback)
                }
            }
            logger.error("reportNewIncomingCall error: \(error.localizedDescription)")
        } else {
            logger.debug("reportNewIncomingCall success")
        }
    }
}

private struct UserResponse: Decodable {
    var user: User?
    var error: String?
}

private func showClientNotice(_ server: String, _ preset: Bool, _ expiresAt: Date?) {
    DispatchQueue.main.async {
        var message = String.localizedStringWithFormat(
            preset
                ? NSLocalizedString("Server: %@.\nConditions of use violation notice received from preset server.\nNo IDs shared, see How it works.", comment: "alert message")
                : NSLocalizedString("Server: %@.\nConditions of use violation notice received from this server.\nNo IDs shared, see How it works.", comment: "alert message"),
            server
        )
        if let expiresAt {
            message += "\n\n" + String.localizedStringWithFormat(
                NSLocalizedString("New addresses can be created after %@.", comment: "alert message"),
                expiresAt.formatted(date: .abbreviated, time: .shortened)
            )
        }
        showAlert(NSLocalizedString("Not allowed", comment: "alert title"), message: message) {
            let howItWorks = UIAlertAction(title: NSLocalizedString("How it works", comment: "alert button"), style: .default, handler: { _ in
                UIApplication.shared.open(contentModerationPostLink)
            })
            return preset
                    ? [
                        okAlertAction,
                        UIAlertAction(title: NSLocalizedString("Conditions of use", comment: "alert button"), style: .default, handler: { _ in
                            UIApplication.shared.open(conditionsURL)
                        }),
                        howItWorks
                    ]
                    : [okAlertAction, howItWorks]
        }
    }
}
