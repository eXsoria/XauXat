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
import XauXatCore

let logger = Logger()

@main
// Spec: spec/architecture.md#SimpleXApp
struct XauXatApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var chatModel = ChatModel.shared
    @StateObject private var plusEntitlements = XauXatPlusEntitlements.shared
    @ObservedObject var alertManager = AlertManager.shared

    @Environment(\.scenePhase) var scenePhase
    @State private var enteredBackgroundAuthenticated: TimeInterval? = nil

    @State private var localStoreRequest: UUID?
    @State private var pendingNetworkStart: Task<Void, Never>?
    @State private var networkApproved = XauXatNetworkAgreement.canConnect
    @State private var localHistoryOnly = false
    @State private var reviewTerms = false

    init() {
        XauXatCaptureShield.shared.start() // A recording may already be running.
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
        XauXatCallWakeManager.shared.scopeChanged()
        // A SOCKS port persisted by a previous process is never trusted.
        // Every launch remains offline until this process boots embedded Tor.
        setXauXatTorSocksPort(nil)
        setDbContainer()
        BGManager.shared.register()
        NtfManager.shared.registerCategories()
    }

    var body: some Scene {
        WindowGroup {
            if networkApproved || localHistoryOnly {
                appContent
                    .safeAreaInset(edge: .top) {
                        if !networkApproved {
                            Button("Offline · Review network terms") { reviewTerms = true }
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(.regularMaterial)
                        }
                    }
                    .sheet(isPresented: $reviewTerms) {
                        XauXatNetworkAgreementView(
                            onAccept: {
                                reviewTerms = false
                                networkApproved = true
                                CallController.shared.registerAfterNetworkAgreement()
                                plusEntitlements.start()
                                startEmbeddedTor(showError: true) { resumeChatAfterTor() }
                            },
                            onDecline: { reviewTerms = false }
                        )
                    }
            } else {
                XauXatNetworkAgreementView(
                    onAccept: {
                        networkApproved = true
                        CallController.shared.registerAfterNetworkAgreement()
                    },
                    onDecline: { localHistoryOnly = true }
                )
                .background(XauXatCaptureShieldAnchor())
            }
        }
    }

    private var appContent: some View {
            // contentAccessAuthenticationExtended has to be passed to ContentView on view initialization,
            // so that it's computed by the time view renders, and not on event after rendering
            ContentView(contentAccessAuthenticationExtended: !authenticationExpired(), refreshConnection: {
                guard xauXatAppIsForeground(), chatModel.networkInfo.online else { throw CancellationError() }
                if !EmbeddedTorManager.shared.hasCurrentRoute {
                    do {
                        _ = try await EmbeddedTorManager.shared.refreshConnection()
                    } catch {
                        guard !(error is CancellationError), !Task.isCancelled,
                              xauXatAppIsForeground(), chatModel.networkInfo.online else { throw CancellationError() }
                        if !EmbeddedTorManager.shared.hasCurrentRoute {
                            XauXatConnectionRecoveryManager.shared.routeUnavailable(afterManualRefresh: true)
                            throw error
                        }
                    }
                }
                guard !Task.isCancelled, xauXatAppIsForeground(), EmbeddedTorManager.shared.hasCurrentRoute else { return }
                resumeChatAfterTor()
            })
                .background(XauXatCaptureShieldAnchor())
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
                    if XauXatNetworkAgreement.canConnect { plusEntitlements.start() }
                    // Present screen for continue migration if it wasn't finished yet
                    if chatModel.migrationState != nil {
                        // It's important, otherwise, user may be locked in undefined state
                        onboardingStageDefault.set(.step1_SimpleXInfo)
                        chatModel.onboardingStage = onboardingStageDefault.get()
                    }
                    prepareLocalAccess()
                    startEmbeddedTor(showError: true) { resumeChatAfterTor() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    prepareLocalAccess()
                    #if DEBUG
                    prepareDirectCallTest()
                    #endif
                }
                .onReceive(NotificationCenter.default.publisher(for: .xauXatStoreDidSuspend)) { _ in
                    prepareLocalAccess()
                }
                .onChange(of: chatModel.networkInfo.online) { online in
                    guard online, xauXatAppIsForeground(), chatModel.chatRunning != true else { return }
                    startEmbeddedTor { resumeChatAfterTor() }
                }
                .onChange(of: chatModel.contentViewAccessAuthenticated) { authenticated in
                    guard authenticated else { return }
                    prepareLocalAccess()
                    startPreparedProfileIfReady()
                }
                .onChange(of: chatModel.chatInitialized) { initialized in
                    if initialized { startPreparedProfileIfReady() }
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
                        localStoreRequest = nil
                        pendingNetworkStart?.cancel()
                        pendingNetworkStart = nil
                        EmbeddedTorManager.shared.pauseStartupAuthenticationRecovery()
                        // Cancel applies to the current foreground visit.
                        EmbeddedTorManager.shared.allowStartupAuthentication()
                        XauXatConnectionRecoveryManager.shared.pause()
                        XauXatCallWakeManager.shared.enteredBackground()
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
                        if XauXatNetworkAgreement.canConnect { plusEntitlements.start() }
                        CallController.shared.shouldSuspendChat = false
                        prepareLocalAccess()
                        startEmbeddedTor {
                            guard xauXatAppIsForeground() else { return }
                            resumeChatAfterTor()
                        }
                    default:
                        break
                    }
                }
    }

    // Local storage and messaging have separate lifetimes. Claim the store
    // before opening it and give an active notification extension time to yield.
    private func prepareLocalAccess() {
        guard xauXatAppIsForeground(), AppChatState.shared.value != .stopped,
              !chatModel.ctrlInitInProgress, chatModel.migrationState == nil,
              !xauXatStoragePromotionPending(), localStoreRequest == nil,
              !xauXatRequiresUnlockBeforeInitialization() || chatModel.contentViewAccessAuthenticated else { return }
        if !chatModel.chatInitialized {
            initializeNewInstallation()
            guard !chatModel.chatInitialized, onboardingStageDefault.get() == .onboardingComplete,
                  hasDatabase(), chatModel.chatDbStatus == nil || chatModel.chatDbStatus == .ok else { return }
        } else if chatModel.currentUser == nil || isChatStoreOpen() {
            return
        }
        let scope = xauXatStorageScope()
        let userID = chatModel.currentUser?.userId
        if !nseStateGroupDefault.get().inactive {
            let request = UUID()
            localStoreRequest = request
            setAppState(.activating)
            waitNSESuspended(timeout: nseSuspendTimeout) { [self] ok in
                guard localStoreRequest == request else { return }
                localStoreRequest = nil
                guard xauXatAppIsForeground(), AppChatState.shared.value == .activating,
                      xauXatStorageScope() == scope, chatModel.currentUser?.userId == userID else { return }
                // Follow the same stale extension recovery as startChatAndActivate.
                if !ok { nseStateGroupDefault.set(.suspended) }
                if nseStateGroupDefault.get().inactive {
                    setAppState(.suspended)
                    prepareLocalAccess()
                    if isXauXatTorReady() { resumeChatAfterTor() }
                }
            }
        } else if !chatModel.chatInitialized {
            setAppState(.activating)
            initChatAndMigrate(start: false)
        } else if reopenChatStoreForHistory() {
            chatModel.objectWillChange.send()
        }
    }

    private func startPreparedProfileIfReady() {
        guard xauXatAppIsForeground(), chatModel.chatInitialized, chatModel.currentUser != nil,
              chatModel.chatRunning != true, chatModel.onboardingStage == .onboardingComplete,
              chatModel.networkInfo.online, EmbeddedTorManager.shared.hasCurrentRoute else { return }
        resumeChatAfterTor()
    }

    private func initializeNewInstallation() {
        xauXatRecordStartup("local_setup", capturedScene: String(describing: scenePhase))
        // Only mark a new or known-empty installation as eligible for setup.
        // Completed profiles use the separate local-store path above.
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
            guard xauXatAppIsForeground(), isXauXatTorReady(), localStoreRequest == nil,
                  AppChatState.shared.value != .stopped, !chatModel.chatInitialized, !chatModel.ctrlInitInProgress,
                  chatModel.migrationState == nil, !xauXatRequiresUnlockBeforeInitialization() else { return }
            initChatAndMigrate()
            // The previous process can leave the shared app state suspended
            // even though the newly initialized core has started.
            if chatModel.chatInitialized, chatModel.chatRunning == true, chatModel.currentUser != nil {
                resumeChatAfterTor()
            }
        }
    }

    private func startEmbeddedTor(showError: Bool = false, _ completion: @escaping () -> Void) {
        guard XauXatNetworkAgreement.canConnect else { return }
        #if DEBUG
        prepareDirectCallTest()
        if XauXatDirectCallTest.shared.holdsTorForTest { return }
        #endif
        guard chatModel.networkInfo.online else { return }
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
                if chatModel.onboardingStage == .onboardingComplete || xauXatRequiresUnlockBeforeInitialization() {
                    scheduleNetworkStart()
                } else if showError {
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

    // The usual recovery loop requires an already started agent. Cover the
    // first connection separately while a local profile is usable offline.
    private func scheduleNetworkStart() {
        guard pendingNetworkStart == nil, xauXatAppIsForeground(), chatModel.networkInfo.online,
              chatModel.chatRunning != true, !EmbeddedTorManager.shared.requiresRelaunch else { return }
        pendingNetworkStart = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            pendingNetworkStart = nil
            guard xauXatAppIsForeground(), chatModel.chatRunning != true,
                  AppChatState.shared.value != .stopped else { return }
            startEmbeddedTor { resumeChatAfterTor() }
        }
    }

    private func resumeChatAfterTor() {
        guard xauXatAppIsForeground(), EmbeddedTorManager.shared.hasCurrentRoute, localStoreRequest == nil,
              !chatModel.ctrlInitInProgress, chatModel.migrationState == nil,
              !xauXatStoragePromotionPending() else { return }
        // With a decoy PIN configured, the unlock PIN must select the storage
        // scope before the native core is allowed to open either database.
        if (kcDecoyPassword.get() != nil || xauXatRequiresUnlockBeforeInitialization()) && !chatModel.contentViewAccessAuthenticated {
            return
        }
        let appState = AppChatState.shared.value
        guard appState != .stopped else { return }
        guard chatModel.chatInitialized else { initializeAfterTor(); return }
        guard chatModel.v3DBMigration.startChat, chatModel.currentUser != nil else { return }
        var startedMessaging = false
        if chatModel.chatRunning != true {
            do {
                guard isChatStoreOpen() || chatReopenStore() else { throw RuntimeError("Chat storage is unavailable") }
                try startChat()
                startedMessaging = true
                if let id = chatModel.chatId, ItemsModel.shared.messageLoadError == id, let chat = chatModel.getChat(id) {
                    Task { await loadChat(chat: chat, im: ItemsModel.shared, clearItems: false) }
                }
            } catch {
                logger.error("XauXat could not start messaging after verifying Tor")
                scheduleNetworkStart()
                return
            }
        }

        pendingNetworkStart?.cancel()
        pendingNetworkStart = nil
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
            resumePendingNotificationRegistration()
            if let ntfResponse = chatModel.notificationResponse {
                chatModel.notificationResponse = nil
                NtfManager.shared.processNotificationResponse(ntfResponse)
            }
            if appState.inactive || appState == .activating {
                // The core already has invitations received by the extension.
                // Reading them does not require the relay reconnect to finish.
                if !chatModel.showCallView && !CallController.shared.hasActiveCalls() {
                    Task { await updateCallInvitations() }
                }
                if startedMessaging && appState == .activating {
                    // Local startup already loaded the list. Do not replace it
                    // or interrupt a vault PIN prompt when Tor becomes ready.
                    Task {
                        await expirePendingXauXatContactInvites()
                        await expirePendingXauXatGroupAccesses()
                    }
                } else {
                    Task { await updateChats() }
                }
                Task {
                    do {
                        if !configurationReconnected && !startedMessaging { try await reconnectAllServers(reason: .foreground) }
                        logger.notice("XauXat foreground recovery reconnected relay sessions")
                    } catch {
                        logger.error("XauXat foreground recovery failed: \(responseError(error), privacy: .public)")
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
            logger.debug("XauXat startup: using legacy DB in documents folder")
        } else {
            dbContainerGroupDefault.set(.group)
            setMigrationState(.ready)
            logger.debug("XauXat startup: using DB in app group container")
            logger.debug("XauXat startup: legacy DB\(legacyDatabase ? "" : " not") present")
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
    case scrambledPIN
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
    case sharedVaults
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
    case active(expiresAt: Date?, willAutoRenew: Bool?)
    case expired(expiresAt: Date?)
    case revoked(at: Date?)
    case unverified
    case unavailable

    var hasAccess: Bool {
        if case .active = self { true } else { false }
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
    private var expiryTask: Task<Void, Never>?
    private var entitlementRevision = 0
    private var catalogRevision = 0
    @Published private(set) var isLoadingCatalog = false

    var productID: String { XauXatPlusConfiguration.productID }

    var displayPrice: String {
        guard let price = product?.displayPrice else {
            return isLoadingCatalog ? NSLocalizedString("Checking App Store…", comment: "Subscription price")
                                    : NSLocalizedString("Unavailable", comment: "Subscription price")
        }
        return String.localizedStringWithFormat(NSLocalizedString("%@ / month", comment: "XauXat Plus price"), price)
    }

    var hasAccess: Bool {
        XauXatPlusConfiguration.includedInBuild || status.hasAccess
    }

    var hasIncludedAccess: Bool {
        XauXatPlusConfiguration.includedInBuild
    }

    func isAuthorized(for feature: XauXatPlusFeature) -> Bool {
        return hasAccess
    }

    // Called at startup and when returning to the foreground. Listen once.
    // Product prices and renewal info are requested only from the Plus screen.
    func start() {
        guard XauXatNetworkAgreement.canConnect else { return }
        if updatesTask == nil {
            updatesTask = Task { [weak self] in
                for await result in Transaction.updates {
                    guard !Task.isCancelled, let self else { return }
                    switch result {
                    case let .verified(transaction) where transaction.productID == self.productID:
                        await self.deliver(transaction)
                    case let .unverified(transaction, _) where transaction.productID == self.productID:
                        // An unverified update cannot override a verified current grant.
                        await self.refresh()
                    default: break
                    }
                }
            }
        }
        Task { await refresh() }
    }

    func loadOffer() async {
        guard XauXatNetworkAgreement.canConnect else { return }
        catalogRevision += 1
        let request = catalogRevision
        product = nil
        isLoadingCatalog = true
        let candidate = try? await Product.products(for: [productID]).first
        guard catalogRevision == request else { return }
        isLoadingCatalog = false
        guard !Task.isCancelled, XauXatNetworkAgreement.canConnect else { return }
        if let candidate, candidate.id == productID, candidate.type == .autoRenewable,
           let period = candidate.subscription?.subscriptionPeriod,
           period.unit == .month, period.value == 1 {
            product = candidate
        }
        // Closing the sheet must not cancel an in-flight entitlement check.
        await Task { await refresh(showRenewal: true) }.value
    }

    // Publish only a settled entitlement snapshot. Publishing .checking during
    // revalidation would temporarily lock open vaults for active subscribers.
    private func refresh(showRenewal: Bool = false) async {
        guard XauXatNetworkAgreement.canConnect else { return }
        entitlementRevision += 1
        let revision = entitlementRevision
        var foundUnverified = false
        for await verification in Transaction.currentEntitlements {
            guard revision == entitlementRevision, !Task.isCancelled else { return }
            switch verification {
            case let .verified(transaction) where transaction.productID == productID:
                // StoreKit still includes subscribers in billing grace after
                // the original expiration date. Never compare dates to grant.
                guard transaction.revocationDate == nil else { continue }
                let expiration = transaction.expirationDate
                updateStatus(.active(expiresAt: expiration, willAutoRenew: nil))
                scheduleRecheck(expiration)
                if showRenewal, let expiration, expiration > Date(),
                   let renews = await renewalWillAutoRenew(for: transaction.id),
                   revision == entitlementRevision, !Task.isCancelled {
                    updateStatus(.active(expiresAt: expiration, willAutoRenew: renews))
                }
                return
            case let .unverified(transaction, _) where transaction.productID == productID:
                foundUnverified = true
            default: break
            }
        }

        guard revision == entitlementRevision, !Task.isCancelled else { return }
        expiryTask?.cancel()
        if foundUnverified {
            updateStatus(.unverified)
            return
        }
        // Access ends as soon as the current snapshot has no verified grant.
        // Checking historical information must never prolong an entitlement.
        updateStatus(.notPurchased)
        let latest = await Transaction.latest(for: productID)
        guard revision == entitlementRevision, !Task.isCancelled else { return }
        switch latest {
        case let .verified(transaction):
            if let revokedAt = transaction.revocationDate {
                updateStatus(.revoked(at: revokedAt))
            } else if let expiresAt = transaction.expirationDate, expiresAt <= Date() {
                updateStatus(.expired(expiresAt: expiresAt))
            }
        case .unverified: updateStatus(.unverified)
        case nil: break
        }
    }

    private func scheduleRecheck(_ expiration: Date?) {
        expiryTask?.cancel()
        let remaining = expiration?.timeIntervalSinceNow ?? 0
        // Recheck local StoreKit state at expiry and during grace, even
        // if the app stays open and the store sends no new transaction.
        let delay = remaining > 0 ? min(remaining + 1, 86_400) : 60
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            self?.expiryTask = nil
            await self?.refresh()
        }
    }

    private func deliver(_ transaction: StoreKit.Transaction) async {
        guard XauXatNetworkAgreement.canConnect else { return }
        await refresh()
        if status.hasAccess || transaction.revocationDate != nil ||
            (transaction.expirationDate.map { $0 <= Date() } ?? false) {
            await transaction.finish()
        }
    }

    func purchase() async {
        guard XauXatNetworkAgreement.canConnect, !isRestoring, !isPurchasing,
              !hasAccess, status != .checking, let product else { return }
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
                await deliver(transaction)
                if !status.hasAccess {
                    presentedError = NSLocalizedString("Your purchase is being checked. Try restoring purchases if Plus stays locked.", comment: "StoreKit delivery")
                }
            case .success(.unverified):
                await refresh()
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
        guard XauXatNetworkAgreement.canConnect, !isPurchasing, !isRestoring else { return }
        isRestoring = true
        defer { isRestoring = false }
        do {
            try await AppStore.sync()
            await refresh(showRenewal: true)
            if !hasAccess {
                presentedError = NSLocalizedString("No active XauXat Plus subscription could be verified.", comment: "StoreKit restore")
            }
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

    // StoreKit controls access to new Plus operations. A plan transition is
    // never consent to delete data, remove a PIN or change profile visibility.
    private func updateStatus(_ nextStatus: XauXatPlusStatus) {
        status = nextStatus
        if !hasAccess, let id = ChatModel.shared.chatId, ChatModel.shared.getChat(id)?.chatInfo.isSharedVault == true {
            ChatModel.shared.lockProtectedChats()
        }
    }
}
