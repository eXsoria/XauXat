//
//  SimpleXApp.swift
//  Shared
//
//  Created by Evgeny Poberezkin on 17/01/2022.
//
// Spec: spec/architecture.md

import SwiftUI
import OSLog
import StoreKit
import SimpleXChat

let logger = Logger()

@main
// Spec: spec/architecture.md#SimpleXApp
struct SimpleXApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var chatModel = ChatModel.shared
    @StateObject private var plusEntitlements = XauXatPlusEntitlements.shared
    @ObservedObject var alertManager = AlertManager.shared

    @Environment(\.scenePhase) var scenePhase
    @State private var enteredBackgroundAuthenticated: TimeInterval? = nil

    init() {
        DispatchQueue.global(qos: .background).sync {
            haskell_init()
//            hs_init(0, nil)
        }
        UserDefaults.standard.register(defaults: appDefaults)
        migrateXauXatAppLockDelay()
        setGroupDefaults()
        registerGroupDefaults()
        if xauXatStoragePromotionPending() {
            let model = chatModel
            model.ctrlInitInProgress = true
            Task { @MainActor in
                defer { model.ctrlInitInProgress = false }
                do {
                    try await xauXatPrepareLocalStorageChange()
                    guard xauXatResumeStoragePromotion() else {
                        throw RuntimeError("Unable to complete pending local profile promotion")
                    }
                    xauXatClearDuressSettings()
                } catch {
                    model.chatDbStatus = .errorKeychain
                    logger.error("Unable to complete pending local profile promotion")
                }
            }
        }
        if kcSelfDestructPassword.get() == nil {
            xauXatClearDuressSettings()
        }
        // The real store is the neutral launch default. When a decoy PIN is
        // configured, neither store is opened until the user enters a PIN.
        setXauXatStorageScope(.primary)
        // A SOCKS port persisted by a previous process is never trusted.
        // Every launch remains offline until this process boots embedded Tor.
        setXauXatTorSocksPort(nil)
        setDbContainer()
        BGManager.shared.register()
        NtfManager.shared.registerCategories()
    }

    var body: some Scene {
        WindowGroup {
            // contentAccessAuthenticationExtended has to be passed to ContentView on view initialization,
            // so that it's computed by the time view renders, and not on event after rendering
            ContentView(contentAccessAuthenticationExtended: !authenticationExpired(), refreshConnection: {
                guard xauXatAppIsForeground(), chatModel.networkInfo.online else { throw CancellationError() }
                _ = try await EmbeddedTorManager.shared.refreshConnection()
                guard xauXatAppIsForeground() else { return }
                resumeChatAfterTor()
            })
                .environmentObject(chatModel)
                .environmentObject(plusEntitlements)
                .environmentObject(AppTheme.shared)
                .onOpenURL { url in
                    logger.debug("ContentView.onOpenURL: \(url)")
                    if AppChatState.shared.value == .active {
                        chatModel.appOpenUrl = url
                    } else {
                        chatModel.appOpenUrlLater = url
                    }
                }
                .onAppear() {
                    AppSheetState.shared.scenePhaseActive = UIApplication.shared.applicationState == .active
                    NetworkObserver.shared.startMonitor()
                    plusEntitlements.start()
                    // Present screen for continue migration if it wasn't finished yet
                    if chatModel.migrationState != nil {
                        // It's important, otherwise, user may be locked in undefined state
                        onboardingStageDefault.set(.step1_SimpleXInfo)
                        chatModel.onboardingStage = onboardingStageDefault.get()
                    }
                    initializeNewInstallation()
                    startEmbeddedTor(showError: true) { resumeChatAfterTor() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    initializeNewInstallation()
                    #if DEBUG
                    prepareDirectCallTest()
                    #endif
                }
                .onChange(of: chatModel.networkInfo.online) { online in
                    guard online, xauXatAppIsForeground(), chatModel.chatRunning != true else { return }
                    startEmbeddedTor { resumeChatAfterTor() }
                }
                #if DEBUG
                .onChange(of: chatModel.onboardingStage) { _ in
                    XauXatDirectCallTest.shared.start()
                }
                .onChange(of: chatModel.contentViewAccessAuthenticated) { authenticated in
                    if authenticated { XauXatDirectCallTest.shared.start() }
                }
                #endif
// Spec: spec/architecture.md#scenePhaseHandling
                .onChange(of: scenePhase) { phase in
                    logger.debug("scenePhase was \(String(describing: scenePhase)), now \(String(describing: phase))")
                    AppSheetState.shared.scenePhaseActive = phase == .active
                    switch (phase) {
                    case .background:
                        EmbeddedTorManager.shared.pauseStartupAuthenticationRecovery()
                        // Cancel applies to the current foreground visit.
                        EmbeddedTorManager.shared.allowStartupAuthentication()
                        XauXatConnectionRecoveryManager.shared.pause()
                        // --- authentication
                        // see ContentView .onChange(of: scenePhase) for remaining authentication logic
                        if chatModel.contentViewAccessAuthenticated {
                            enteredBackgroundAuthenticated = ProcessInfo.processInfo.systemUptime
                        }
                        chatModel.contentViewAccessAuthenticated = false
                        // authentication ---

                        if chatModel.activeCall?.usesCallKit == true {
                            CallController.shared.shouldSuspendChat = true
                        } else {
                            suspendChat()
                            BGManager.shared.schedule()
                        }
                        NtfManager.shared.setNtfBadgeCount(chatModel.totalUnreadCountForAllUsers())
                    case .inactive:
                        EmbeddedTorManager.shared.pauseStartupAuthenticationRecovery()
                    case .active:
                        CallController.shared.shouldSuspendChat = false
                        initializeNewInstallation()
                        startEmbeddedTor {
                            guard xauXatAppIsForeground() else { return }
                            resumeChatAfterTor()
                        }
                    default:
                        break
                    }
                }
        }
    }

    private func initializeNewInstallation() {
        xauXatRecordStartup("local_setup", capturedScene: String(describing: scenePhase))
        // Only stores known to have no profile can open before Tor, including
        // after relaunching an empty setup database. Clear this marker before
        // profile creation; existing profiles keep their startup boundary.
        guard xauXatAppIsForeground(), AppChatState.shared.value != .stopped,
              (!hasDatabase() || (UserDefaults.standard.bool(forKey: DEFAULT_XAUXAT_EMPTY_SETUP)
                  && onboardingStageDefault.get() == .step1_SimpleXInfo)), !chatModel.chatInitialized,
              !chatModel.ctrlInitInProgress, chatModel.migrationState == nil,
              !xauXatRequiresUnlockBeforeInitialization() else { return }
        UserDefaults.standard.set(true, forKey: DEFAULT_XAUXAT_EMPTY_SETUP)
        initChatAndMigrate(start: false)
    }

    private func initializeAfterTor() {
        guard chatModel.migrationState == nil, !xauXatRequiresUnlockBeforeInitialization() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [self] in
            xauXatRecordStartup("after_tor", capturedScene: String(describing: scenePhase))
            guard xauXatAppIsForeground(), isXauXatTorReady(), !chatModel.chatInitialized, !chatModel.ctrlInitInProgress,
                  chatModel.migrationState == nil, !xauXatRequiresUnlockBeforeInitialization() else { return }
            initChatAndMigrate()
        }
    }

    private func startEmbeddedTor(showError: Bool = false, _ completion: @escaping () -> Void) {
        #if DEBUG
        prepareDirectCallTest()
        if XauXatDirectCallTest.shared.holdsTorForTest { return }
        #endif
        EmbeddedTorManager.shared.startRetrying(whileAvailable: {
            xauXatAppIsForeground() && ChatModel.shared.networkInfo.online
        }) { result in
            switch result {
            case .success:
                completion()
            case let .failure(error):
                guard !(error is CancellationError) else { return }
                XauXatConnectionRecoveryManager.shared.routeUnavailable()
                #if DEBUG
                if XauXatDirectCallTest.shared.canOpenLocalProfile { return }
                #endif
                if showError {
                    AlertManager.shared.showAlert(Alert(
                        title: Text("Private connection unavailable"),
                        message: Text("XauXat could not establish its private connection. No chat traffic was sent directly.\n\n\(EmbeddedTorManager.shared.failureMessage(for: error))"),
                        primaryButton: .default(Text("Retry")) {
                            startEmbeddedTor(showError: true, completion)
                        },
                        secondaryButton: .cancel()
                    ))
                }
            }
        }
    }

    #if DEBUG
    private func prepareDirectCallTest() {
        guard XauXatDirectCallTest.shared.canOpenLocalProfile, xauXatAppIsForeground(),
              AppChatState.shared.value != .stopped, chatModel.migrationState == nil else { return }
        if !chatModel.chatInitialized, !chatModel.ctrlInitInProgress {
            initChatAndMigrate(start: false)
            XauXatCallTiming.mark("direct.local_profile_prepared")
        }
        XauXatDirectCallTest.shared.start()
    }
    #endif

    private func resumeChatAfterTor() {
        guard xauXatAppIsForeground() else { return }
        // With a decoy PIN configured, the unlock PIN must select the storage
        // scope before the native core is allowed to open either database.
        if kcDecoyPassword.get() != nil && !chatModel.contentViewAccessAuthenticated {
            return
        }
        let appState = AppChatState.shared.value
        guard appState != .stopped else { return }
        guard chatModel.chatInitialized else { initializeAfterTor(); return }
        var startedMessaging = false
        if chatModel.chatRunning != true, chatModel.currentUser != nil {
            do {
                guard isChatStoreOpen() || chatReopenStore() else { throw RuntimeError("Chat storage is unavailable") }
                try startChat()
                startedMessaging = true
                if let id = chatModel.chatId, let chat = chatModel.getChat(id) {
                    Task { await loadChat(chat: chat, im: ItemsModel.shared, clearItems: false) }
                }
            } catch {
                logger.error("XauXat could not start messaging after verifying Tor")
                return
            }
        }

        var configurationReconnected = false
        if hasChatCtrl(), chatModel.currentUser != nil {
            do { configurationReconnected = try applyXauXatRecoveryConfiguration() }
            catch {
                logger.error("XauXat could not apply its verified Tor route before resuming")
                XauXatConnectionRecoveryManager.shared.sessionUnavailable()
                return
            }
        }

        let userId = chatModel.currentUser?.userId
        let storageScope = xauXatStorageScope()
        startChatAndActivate(ifAllowed: {
            xauXatAppIsForeground() && isXauXatTorReady()
                && chatModel.currentUser?.userId == userId
                && xauXatStorageScope() == storageScope
                && AppChatState.shared.value != .stopped
                && (kcDecoyPassword.get() == nil || chatModel.contentViewAccessAuthenticated)
        }) {
            guard xauXatAppIsForeground(), chatModel.currentUser?.userId == userId,
                  xauXatStorageScope() == storageScope else { return }
            guard xauXatRecoverySessionState() == .running else {
                XauXatConnectionRecoveryManager.shared.sessionUnavailable()
                return
            }
            guard isXauXatTorReady() else {
                XauXatConnectionRecoveryManager.shared.routeUnavailable()
                return
            }
            if configurationReconnected || startedMessaging { XauXatConnectionRecoveryManager.shared.configurationApplied() }
            XauXatConnectionRecoveryManager.shared.subscriptionsNeedRecovery()
            XauXatConnectionRecoveryManager.shared.resume()
            if let ntfResponse = chatModel.notificationResponse {
                chatModel.notificationResponse = nil
                NtfManager.shared.processNotificationResponse(ntfResponse)
            }
            if appState.inactive {
                Task { await updateChats() }
                Task {
                    do {
                        if !configurationReconnected && !startedMessaging { try await reconnectAllServers(reason: .foreground) }
                        logger.notice("XauXat foreground recovery reconnected relay sessions")
                    } catch {
                        logger.error("XauXat foreground recovery failed: \(responseError(error), privacy: .public)")
                    }
                    if !chatModel.showCallView && !CallController.shared.hasActiveCalls() {
                        await updateCallInvitations()
                    }
                    if let url = chatModel.appOpenUrlLater {
                        await MainActor.run {
                            chatModel.appOpenUrlLater = nil
                            chatModel.appOpenUrl = url
                        }
                    }
                }
            } else if let url = chatModel.appOpenUrlLater {
                chatModel.appOpenUrlLater = nil
                chatModel.appOpenUrl = url
            }
        }
    }

    private func setDbContainer() {
// Uncomment and run once to open DB in app documents folder:
//         dbContainerGroupDefault.set(.documents)
//         v3DBMigrationDefault.set(.offer)
// to create database in app documents folder also uncomment:
//         let legacyDatabase = true
        let legacyDatabase = hasLegacyDatabase()
        if legacyDatabase, case .documents = dbContainerGroupDefault.get() {
            dbContainerGroupDefault.set(.documents)
            setMigrationState(.offer)
            logger.debug("SimpleXApp init: using legacy DB in documents folder: \(getAppDatabasePath())*.db")
        } else {
            dbContainerGroupDefault.set(.group)
            setMigrationState(.ready)
            logger.debug("SimpleXApp init: using DB in app group container: \(getAppDatabasePath())*.db")
            logger.debug("SimpleXApp init: legacy DB\(legacyDatabase ? "" : " not") present")
        }
    }

    private func setMigrationState(_ state: V3DBMigrationState) {
        if case .migrated = v3DBMigrationDefault.get() { return }
        v3DBMigrationDefault.set(state)
    }

    private func authenticationExpired() -> Bool {
        if let enteredBackgroundAuthenticated = enteredBackgroundAuthenticated {
            let delay = Double(UserDefaults.standard.integer(forKey: DEFAULT_LA_LOCK_DELAY))
            return ProcessInfo.processInfo.systemUptime - enteredBackgroundAuthenticated >= delay
        } else {
            return true
        }
    }

    @MainActor private func updateChats() async {
        guard await refreshXauXatChatList() else { return }
        await expirePendingXauXatContactInvites()
        await expirePendingXauXatGroupAccesses()
        if let id = chatModel.chatId,
           let chat = chatModel.getChat(id),
           !NtfManager.shared.navigatingToChat {
            Task { await loadChat(chat: chat, im: ItemsModel.shared, clearItems: false) }
        }
        if let ncr = chatModel.ntfContactRequest {
            await MainActor.run { chatModel.ntfContactRequest = nil }
            if case let .contactRequest(contactRequest) = chatModel.getChat(ncr.chatId)?.chatInfo {
                Task { await acceptContactRequest(incognito: false, contactRequestId: contactRequest.apiId) }
            }
        }
    }

    private func updateCallInvitations() async {
        do {
            try await refreshCallInvitations()
        } catch let error {
            logger.error("apiGetCallInvitations: cannot update call invitations \(responseError(error))")
        }
    }
}

enum XauXatPlusFeature: String, CaseIterable {
    case decoyPIN
    case duressPIN
    case conversationLock
    case hiddenChats
    case protectedProfiles
    case pressToPreview
    case codeLockedContent
    case advancedVoiceMasking
    case realTimeVoiceMasking
    case advancedContactInvites
    case multipleIdentities
    case multipleVaults
    case largeGroups
    case secureGroupAccess
    case oneTimeGroupInvites
}

@MainActor
protocol XauXatPlusAuthorizing: AnyObject {
    func isAuthorized(for feature: XauXatPlusFeature) -> Bool
}

enum XauXatPlusStatus: Equatable {
    case checking
    case notPurchased
    case active(expiresAt: Date?, willAutoRenew: Bool)
    case expired(expiresAt: Date?)
    case revoked(at: Date?)
    case unverified
    case unavailable

    // Lack of authorization during a refresh is not proof of a downgrade.
    func shouldEnforceFreeDefaults(includedInBuild: Bool) -> Bool {
        guard !includedInBuild else { return false }
        switch self {
        case .notPurchased, .expired, .revoked:
            return true
        case .checking, .unverified, .unavailable, .active:
            return false
        }
    }

    var hasAccess: Bool {
        if case .active = self { true } else { false }
    }
}

enum XauXatPlusConfiguration {
    static let fallbackProductID = "pt.exsoria.xauxat.plus.monthly"
    // Build 3 ships with Plus enabled for every installation while the
    // subscription product is not yet configured in App Store Connect.
    // StoreKit remains wired underneath so paid access can be restored later
    // by changing this single release policy.
    static let includedInBuild = true

    static var productID: String {
        if let override = ProcessInfo.processInfo.environment["XAUXAT_PLUS_PRODUCT_ID"],
           !override.isEmpty {
            return override
        }
        if let configured = Bundle.main.object(forInfoDictionaryKey: "XauXatPlusProductID") as? String,
           !configured.isEmpty,
           !configured.contains("$(") {
            return configured
        }
        return fallbackProductID
    }
}

@MainActor
final class XauXatPlusEntitlements: ObservableObject, XauXatPlusAuthorizing {
    static let shared = XauXatPlusEntitlements()

    @Published private(set) var status: XauXatPlusStatus = .checking
    @Published private(set) var product: Product?
    @Published private(set) var isPurchasing = false
    @Published private(set) var isRestoring = false
    @Published var presentedError: String?

    private var updatesTask: Task<Void, Never>?
    private var enforceFreeDefaultsTask: Task<Void, Never>?
    private var started = false

    var productID: String { XauXatPlusConfiguration.productID }

    var displayPrice: String {
        product.map { "\($0.displayPrice) / month" } ?? "€2.99 / month"
    }

    var hasAccess: Bool {
        XauXatPlusConfiguration.includedInBuild || status.hasAccess
    }

    var hasIncludedAccess: Bool {
        XauXatPlusConfiguration.includedInBuild
    }

    func isAuthorized(for feature: XauXatPlusFeature) -> Bool {
        hasAccess
    }

    func start() {
        guard !started else { return }
        started = true
        updatesTask = Task { [weak self] in
            guard let self else { return }
            for await verification in Transaction.updates {
                guard !Task.isCancelled else { return }
                if case let .verified(transaction) = verification,
                   transaction.productID == self.productID {
                    await self.refresh()
                    await transaction.finish()
                } else if case let .unverified(transaction, _) = verification,
                          transaction.productID == self.productID {
                    self.updateStatus(.unverified)
                }
            }
        }
        Task { await refresh() }
    }

    func refresh() async {
        updateStatus(.checking)
        do {
            let candidate = try await Product.products(for: [productID]).first
            if candidate?.type == .autoRenewable,
               let period = candidate?.subscription?.subscriptionPeriod,
               period.unit == .month,
               period.value == 1 {
                product = candidate
            } else {
                product = nil
            }
        } catch {
            product = nil
        }

        var foundUnverified = false
        for await verification in Transaction.currentEntitlements {
            switch verification {
            case let .verified(transaction) where transaction.productID == productID:
                // StoreKit includes subscriptions in billing grace period in
                // currentEntitlements, so presence here is the source of truth
                // even when the original expiration date has passed.
                if transaction.revocationDate == nil {
                    let willAutoRenew = await renewalWillAutoRenew(for: transaction.id) ?? true
                    updateStatus(.active(expiresAt: transaction.expirationDate, willAutoRenew: willAutoRenew))
                    return
                }
            case let .unverified(transaction, _) where transaction.productID == productID:
                foundUnverified = true
            default:
                break
            }
        }

        if foundUnverified {
            updateStatus(.unverified)
            return
        }

        if let latest = await Transaction.latest(for: productID) {
            switch latest {
            case let .verified(transaction):
                if let revokedAt = transaction.revocationDate {
                    updateStatus(.revoked(at: revokedAt))
                } else if let expiresAt = transaction.expirationDate, expiresAt <= Date() {
                    updateStatus(.expired(expiresAt: expiresAt))
                } else {
                    updateStatus(.notPurchased)
                }
            case .unverified:
                updateStatus(.unverified)
            }
        } else {
            updateStatus(product == nil ? .unavailable : .notPurchased)
        }
    }

    func purchase() async {
        guard let product else {
            presentedError = NSLocalizedString("XauXat Plus is not available from the App Store in this build.", comment: "StoreKit product unavailable")
            return
        }
        guard AppStore.canMakePayments else {
            presentedError = NSLocalizedString("Purchases are disabled on this device.", comment: "StoreKit payments unavailable")
            return
        }

        isPurchasing = true
        defer { isPurchasing = false }
        do {
            switch try await product.purchase() {
            case let .success(.verified(transaction)):
                guard transaction.productID == productID else {
                    presentedError = NSLocalizedString("The App Store returned an unexpected product.", comment: "StoreKit wrong product")
                    return
                }
                await refresh()
                await transaction.finish()
            case .success(.unverified):
                updateStatus(.unverified)
                presentedError = NSLocalizedString("The purchase could not be verified by the App Store.", comment: "StoreKit unverified transaction")
            case .pending:
                presentedError = NSLocalizedString("The purchase is pending approval. Access will unlock automatically when the App Store confirms it.", comment: "StoreKit pending purchase")
            case .userCancelled:
                break
            @unknown default:
                await refresh()
            }
        } catch {
            presentedError = error.localizedDescription
            await refresh()
        }
    }

    func restorePurchases() async {
        isRestoring = true
        defer { isRestoring = false }
        do {
            try await AppStore.sync()
            await refresh()
        } catch {
            presentedError = error.localizedDescription
        }
    }

    private func renewalWillAutoRenew(for transactionID: UInt64) async -> Bool? {
        guard let subscription = product?.subscription,
              let statuses = try? await subscription.status else { return nil }
        for subscriptionStatus in statuses {
            guard case let .verified(transaction) = subscriptionStatus.transaction,
                  transaction.id == transactionID,
                  case let .verified(renewalInfo) = subscriptionStatus.renewalInfo else { continue }
            return renewalInfo.willAutoRenew
        }
        return nil
    }

    private func updateStatus(_ nextStatus: XauXatPlusStatus) {
        status = nextStatus
#if !DEBUG
        enforceFreeDefaultsTask?.cancel()
        enforceFreeDefaultsTask = nil
        guard nextStatus.shouldEnforceFreeDefaults(includedInBuild: hasIncludedAccess) else { return }
        enforceFreeDefaultsTask = Task { [weak self] in
            await self?.enforceFreeDefaults()
        }
#endif
    }

    private func enforceFreeDefaults() async {
        guard !Task.isCancelled, status.shouldEnforceFreeDefaults(includedInBuild: hasIncludedAccess) else { return }

        _ = xauXatRemoveConversationLocks(.primary)
        _ = xauXatRemoveConversationLocks(.decoy)
        _ = xauXatRemoveHiddenChats(.primary)
        _ = xauXatRemoveHiddenChats(.decoy)
        _ = kcSelfDestructPassword.remove()
        UserDefaults.standard.removeObject(forKey: DEFAULT_LA_SELF_DESTRUCT)
        UserDefaults.standard.removeObject(forKey: DEFAULT_LA_SELF_DESTRUCT_DISPLAY_NAME)
        UserDefaults.standard.removeObject(forKey: DEFAULT_LA_DURESS_SCOPE)
        UserDefaults.standard.removeObject(forKey: DEFAULT_LA_DESTROY_AFTER_FAILED_ATTEMPTS)

        if xauXatStorageScope() == .primary {
            deleteDecoyStorage()
        }
        _ = kcDecoyPassword.remove()
        UserDefaults.standard.removeObject(forKey: DEFAULT_LA_DECOY_DISPLAY_NAME)

        let chatModel = ChatModel.shared
        chatModel.objectWillChange.send()
        await NtfManager.shared.removeAllNotifications()

        for _ in 0..<120 {
            if chatModel.chatRunning == true { break }
            guard !Task.isCancelled, !hasAccess else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard chatModel.chatRunning == true, !Task.isCancelled, !hasAccess else { return }

        // Protected group invites must not survive a Plus downgrade. Deleting
        // the underlying SimpleX link invalidates every encrypted copy without
        // removing the group or any existing member.
        let policyScope = xauXatStorageScope()
        for policy in xauXatGroupAccessPolicies() where policy.pendingOwner == nil {
            guard !Task.isCancelled, !hasAccess else { return }
            do {
                guard xauXatStorageScope() == policyScope else { return }
                try await apiDeleteGroupLink(policy.groupId)
                _ = xauXatReplaceGroupAccessPolicy(policy, with: nil, scope: policyScope)
            } catch {
                logger.warning("Unable to revoke protected group invite for Free downgrade: \(error.localizedDescription)")
            }
        }
        // Keep pending rotations and unconfirmed revocations hidden until recovery.

        for invite in xauXatOneTimeGroupInvites() where invite.state == .active || invite.state == .failed {
            guard !Task.isCancelled, !hasAccess else { return }
            try? await apiDeleteChat(type: .contactConnection, id: invite.connectionId)
            await MainActor.run { chatModel.removeChat(":\(invite.connectionId)") }
        }
        _ = xauXatRemoveOneTimeGroupInvites(.primary)
        _ = xauXatRemoveOneTimeGroupInvites(.decoy)

        for userInfo in chatModel.users where userInfo.user.hidden {
            guard let password = xauXatProtectedProfilePassword(userInfo.user.userId) else { continue }
            do {
                let user = try await apiUnhideUser(userInfo.user.userId, viewPwd: password)
                chatModel.updateUser(user)
                _ = xauXatSetProtectedProfilePassword(user.userId, password: nil)
            } catch {
                logger.error("Unable to restore Free profile visibility: \(error.localizedDescription)")
            }
        }
        _ = xauXatRemoveProtectedProfiles(.primary)
        _ = xauXatRemoveProtectedProfiles(.decoy)
        _ = xauXatRemoveProtectedProfilePasswords(.decoy)
        NtfManager.shared.setNtfBadgeCount(chatModel.totalUnreadCountForAllUsers())
    }
}
