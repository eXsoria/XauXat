//
//  ContentView.swift
//  Shared
//
//  Created by Evgeny Poberezkin on 17/01/2022.
//
// Spec: spec/client/navigation.md

import SwiftUI
import Intents
import XauXatCore

private enum NoticesSheet: Identifiable {
    case updatedConditions

    var id: String {
        switch self {
        case .updatedConditions: return "updatedConditions"
        }
    }
}

// Spec: spec/client/navigation.md#ContentView
struct ContentView: View {
    @EnvironmentObject var chatModel: ChatModel
    @ObservedObject var alertManager = AlertManager.shared
    @ObservedObject var callController = CallController.shared
    @ObservedObject private var recovery = XauXatConnectionRecoveryManager.shared
    // Spec: spec/client/navigation.md#AppSheetState
    @ObservedObject var appSheetState = AppSheetState.shared
    @ObservedObject private var tor = EmbeddedTorManager.shared
    @Environment(\.colorScheme) var colorScheme
    @EnvironmentObject var theme: AppTheme
    @EnvironmentObject var sceneDelegate: SceneDelegate

    // Spec: spec/client/navigation.md#contentAccessAuthenticationExtended
    var contentAccessAuthenticationExtended: Bool
    var refreshConnection: @MainActor () async throws -> Void

    @Environment(\.scenePhase) var scenePhase
    @State private var automaticAuthenticationAttempted = false
    @State private var hasPresentedBaseScreen = false
    @State private var canConnectViewCall = false
    @State private var lastSuccessfulUnlock: TimeInterval? = nil

    @AppStorage(DEFAULT_SHOW_LA_NOTICE) private var prefShowLANotice = false
    @AppStorage(DEFAULT_LA_NOTICE_SHOWN) private var prefLANoticeShown = false
    @AppStorage(DEFAULT_PERFORM_LA) private var prefPerformLA = false
    @AppStorage(DEFAULT_PRIVACY_PROTECT_SCREEN) private var protectScreen = false
    @AppStorage(DEFAULT_NOTIFICATION_ALERT_SHOWN) private var notificationAlertShown = false
    @State private var noticesShown = false
    @State private var noticesSheetItem: NoticesSheet? = nil
    @State private var showChooseLAMode = false
    @State private var showSetPasscode = false
    @State private var waitingForOrPassedAuth = true
    @State private var chatListUserPickerSheet: UserPickerSheet? = nil

    private let callTopPadding: CGFloat = 40

    private var accessAuthenticated: Bool {
        chatModel.contentViewAccessAuthenticated || contentAccessAuthenticationExtended
    }

    private var waitingForChatSession: Bool {
        chatModel.onboardingStage == .onboardingComplete && chatModel.currentUser != nil
            && !recovery.openedChatSession
    }

    private var showsInitializationView: Bool {
        guard AppChatState.shared.value != .stopped, waitingForOrPassedAuth else { return false }
        if chatModel.chatDbStatus == nil { return true }
        // Opening the database is only the first part of initialization. Keep
        // the public opening animation until contentView can render a screen.
        // Database errors and migration screens must remain accessible.
        guard chatModel.chatDbStatus == .ok, chatModel.v3DBMigration.startChat else { return false }
        #if DEBUG
        if XauXatDirectCallTest.shared.canOpenLocalProfile {
            return chatModel.ctrlInitInProgress || chatModel.onboardingStage == nil
        }
        #endif
        guard !chatModel.ctrlInitInProgress, let stage = chatModel.onboardingStage else { return true }
        if stage == .onboardingComplete, chatModel.chatInitialized, chatModel.currentUser != nil {
            return false
        }
        if stage == .step1_SimpleXInfo, chatModel.chatInitialized, chatModel.currentUser == nil,
           !prefPerformLA, UserDefaults.standard.bool(forKey: DEFAULT_XAUXAT_EMPTY_SETUP) {
            // This local setup screen can be shown while finishOnboarding waits for verified Tor.
            return false
        }
        return !tor.hasVerifiedStartupRoute || waitingForChatSession
    }

    private var contentAuthenticationReady: Bool {
        guard scenePhase == .active, !chatModel.ctrlInitInProgress else { return false }
        // A decoy or duress PIN selects the store before local initialization.
        if xauXatRequiresUnlockBeforeInitialization() && !chatModel.chatInitialized { return true }
        // An already prepared local screen can be unlocked offline too. Relay
        // reconnection remains separate from authorization to read local data.
        guard let status = chatModel.chatDbStatus else { return false }
        #if DEBUG
        if XauXatDirectCallTest.shared.canOpenLocalProfile, chatModel.onboardingStage != nil { return true }
        #endif
        return status != .ok || !chatModel.v3DBMigration.startChat
            || (chatModel.chatInitialized && chatModel.onboardingStage != nil)
    }

    var body: some View {
        Group {
            if #available(iOS 16.0, *) {
                allViews()
                    .scrollContentBackground(.hidden)
            } else {
                // on iOS 15 scroll view background disabled in SceneDelegate
                allViews()
            }
        }
        .modifier(XauXatAppSwitcherProtection(showsOpeningAnimation: true))
    }

    func allViews() -> some View {
        ZStack {
            let showCallArea = chatModel.activeCall != nil && chatModel.activeCall?.callState != .waitCapabilities && chatModel.activeCall?.callState != .invitationAccepted
            let isInitializing = showsInitializationView
            // contentView() has to be in a single branch, so that enabling authentication doesn't trigger re-rendering and close settings.
            // i.e. with separate branches like this settings are closed: `if prefPerformLA { ... contentView() ... } else { contentView() }
            // Keep an existing conversation and its draft mounted across controller restarts.
            if !isInitializing || hasPresentedBaseScreen {
                Group {
                    if !prefPerformLA || accessAuthenticated {
                        contentView()
                    } else {
                        ZStack {
                            XauXatOpeningView(showsProgress: false)
                            VStack {
                                Spacer()
                                lockButton().padding(.bottom, 40)
                            }
                        }
                    }
                }
                .padding(.top, showCallArea ? callTopPadding : 0)
                .disabled(isInitializing)
                .accessibilityHidden(isInitializing)
                .allowsHitTesting(!isInitializing)
                .onAppear { hasPresentedBaseScreen = true }
            }

            // Cover the mounted conversation, leaving calls and unlock above it.
            if isInitializing { initializationView() }

            // A received invitation must stay actionable above the loading
            // cover. Keep the same authentication and profile boundaries.
            if (!prefPerformLA || accessAuthenticated), chatModel.chatDbStatus == .ok,
               chatModel.v3DBMigration.startChat, chatModel.onboardingStage == .onboardingComplete,
               chatModel.currentUser != nil {
                IncomingCallView()
                    .frame(maxHeight: .infinity, alignment: .top)
            }

            if showCallArea, let call = chatModel.activeCall {
                VStack {
                    activeCallInteractiveArea(call)
                    Spacer()
                }
            }

            if chatModel.showCallView, let call = chatModel.activeCall {
                callView(call)
            }

            if chatListUserPickerSheet == nil, let la = chatModel.laRequest {
                LocalAuthView(authRequest: la)
                    .onDisappear {
                        // this flag is separate from accessAuthenticated to show initializationView while we wait for authentication
                        waitingForOrPassedAuth = accessAuthenticated
                    }
            } else if let request = chatModel.vaultPINRequest, request.ready,
                      !prefPerformLA || accessAuthenticated {
                VaultPINView(request: request)
                    .id(request.id)
            } else if showSetPasscode {
                SetAppPasscodeView {
                    chatModel.contentViewAccessAuthenticated = true
                    recoverXauXatSessionAfterAuthentication()
                    prefPerformLA = true
                    showSetPasscode = false
                    privacyLocalAuthModeDefault.set(.passcode)
                    alertManager.showAlert(laTurnedOnAlert())
                } cancel: {
                    prefPerformLA = false
                    showSetPasscode = false
                    alertManager.showAlert(laPasscodeNotSetAlert())
                }
            }
        }
        .background {
            Color.clear.alert(isPresented: Binding(
                get: { tor.presentsStartupAuthenticationRetry && showsInitializationView && !xauXatRequiresUnlockBeforeInitialization() },
                set: { tor.presentsStartupAuthenticationRetry = $0 }
            )) {
                Alert(
                    title: Text("Private connection unavailable"),
                    message: Text("XauXat is waiting for its local Tor controller and will retry while the app is open."),
                    primaryButton: .default(Text("Retry")) { tor.retryStartupAuthenticationNow() },
                    secondaryButton: .cancel { tor.cancelStartupAuthentication() }
                )
            }
        }
        .alert(isPresented: $alertManager.presentAlert) { alertManager.alertView! }
        .confirmationDialog("App Lock mode", isPresented: $showChooseLAMode, titleVisibility: .visible) {
            Button("System authentication") { initialEnableLA() }
            Button("Passcode entry") { showSetPasscode = true }
        }
        .onChange(of: scenePhase) { phase in
            logger.debug("scenePhase was \(String(describing: scenePhase)), now \(String(describing: phase))")
            switch (phase) {
            case .background:
                // also see .onChange(of: scenePhase) in SimpleXApp: on entering background
                // it remembers enteredBackgroundAuthenticated and sets chatModel.contentViewAccessAuthenticated to false
                if chatModel.laRequest?.isDeletion == true { chatModel.laRequest = nil }
                chatModel.lockProtectedChats()
                automaticAuthenticationAttempted = false
                canConnectViewCall = false
            case .active:
                canConnectViewCall = !prefPerformLA || contentAccessAuthenticationExtended || unlockedRecently()
                authenticateContentWhenReady()
            default:
                break
            }
        }
        .onAppear {
            reactOnDarkThemeChanges(systemInDarkThemeCurrently)
            authenticateContentWhenReady()
        }
        .onChange(of: chatModel.currentUser?.userId) { _ in
            chatModel.lockProtectedChats()
        }
        .onChange(of: tor.state) { _ in
            authenticateContentWhenReady()
        }
        .onChange(of: chatModel.ctrlInitInProgress) { _ in
            authenticateContentWhenReady()
        }
        .onChange(of: chatModel.chatDbStatus) { _ in
            authenticateContentWhenReady()
        }
        .onChange(of: colorScheme) { scheme in
            // It's needed to update UI colors when iOS wants to make screenshot after going to background,
            // so when a user changes his global theme from dark to light or back, the app will adapt to it
            reactOnDarkThemeChanges(scheme == .dark)
        }
        .onChange(of: theme.name) { _ in
            ThemeManager.adjustWindowStyle()
        }
        // Wide screens (an open iPhone Duo) would otherwise split every
        // NavigationView into a narrow column and an empty one.
        .navigationViewStyle(.stack)
    }


    // Spec: spec/client/navigation.md#contentView
    @ViewBuilder private func contentView() -> some View {
        if let status = chatModel.chatDbStatus, status != .ok {
            DatabaseErrorView(status: status)
        } else if !chatModel.v3DBMigration.startChat {
            MigrateToAppGroupView()
        } else if let step = chatModel.onboardingStage {
            if case .onboardingComplete = step,
               chatModel.currentUser != nil {
                mainView()
            } else {
                OnboardingView(onboarding: step)
            }
        }
    }

    // Spec: spec/client/navigation.md#callView
    @ViewBuilder private func callView(_ call: Call) -> some View {
        if call.usesCallKit {
            ActiveCallView(call: call, canConnectCall: Binding.constant(true))
                .onDisappear {
                    if prefPerformLA && !accessAuthenticated { authenticateContentViewAccess() }
                }
        } else {
            ActiveCallView(call: call, canConnectCall: $canConnectViewCall)
                .id(ObjectIdentifier(call))
            if prefPerformLA && !accessAuthenticated {
                Rectangle()
                    .fill(colorScheme == .dark ? .black : .white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                lockButton()
            }
        }
    }

    // Spec: spec/client/navigation.md#callBanner
    private func activeCallInteractiveArea(_ call: Call) -> some View {
        HStack {
            Text(call.contact.displayName).font(.body).foregroundColor(.white)
            Spacer()
            CallDuration(call: call)
        }
        .padding(.horizontal)
        .frame(height: callTopPadding)
        .background(Color(uiColor: UIColor(red: 47/255, green: 208/255, blue: 88/255, alpha: 1)))
        .onTapGesture {
            chatModel.activeCallViewIsCollapsed = false
        }
    }

    struct CallDuration: View {
        let call: Call
        @State var text: String = ""
        @State var timer: Timer? = nil

        var body: some View {
            Text(text).frame(minWidth: text.count <= 5 ? 52 : 77, alignment: .leading).offset(x: 4).font(.body).foregroundColor(.white)
            .onAppear {
                timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { timer in
                    if let connectedAt = call.connectedAt {
                        text = durationText(Int(Date.now.timeIntervalSince1970 - connectedAt.timeIntervalSince1970))
                    }
                }
            }
            .onDisappear {
                _ = timer?.invalidate()
            }
        }
    }

    // Spec: spec/client/navigation.md#lockButton
    private func lockButton() -> some View {
        Button(action: authenticateContentViewAccess) { Label("Unlock", systemImage: "lock") }
            .disabled(!contentAuthenticationReady)
    }

    private func initializationView() -> some View {
        XauXatOpeningView(waitingForChatSession: waitingForChatSession, refreshConnection: refreshConnection)
    }

    private func mainView() -> some View {
        ZStack(alignment: .top) {
            XauXatConnectionStatusLayout(
                status: shownConnectionStatus,
                retrying: retryingPrivateConnection,
                covered: homeScreenCovered,
                retry: retryPrivateConnection
            ) {
                XauXatHomeView(activeUserPickerSheet: $chatListUserPickerSheet)
                    .tint(
                        colorScheme == .dark
                            ? Color(
                                red: 222 / 255,
                                green: 206 / 255,
                                blue: 175 / 255
                            )
                            : Color(
                                red: 23 / 255,
                                green: 19 / 255,
                                blue: 14 / 255
                            )
                    )
                    .accentColor(
                        colorScheme == .dark
                            ? Color(
                                red: 222 / 255,
                                green: 206 / 255,
                                blue: 175 / 255
                            )
                            : Color(
                                red: 23 / 255,
                                green: 19 / 255,
                                blue: 14 / 255
                            )
                    )
                    .redacted(reason: appSheetState.redactionReasons(protectScreen))
            }
            .onAppear {
                shownConnectionStatus = XauXatConnectionStatus.remounted(shown: shownConnectionStatus, current: connectionStatus)
            }
            .task(id: connectionStatus) { await presentConnectionStatus(connectionStatus) }
            .onAppear { prepareOnlineFeatures() }
            .onChange(of: chatModel.chatRunning) { running in
                if running == true { prepareOnlineFeatures() }
            }
            .onChange(of: chatModel.appOpenUrl) { _ in
                if chatModel.chatRunning == true { connectViaUrl() }
            }
            .onChange(of: chatModel.reRegisterTknStatus) { _ in showReRegisterTokenAlert() }
            .sheet(item: $noticesSheetItem) { item in
                switch item {
                case .updatedConditions:
                    UsageConditionsView(
                        currUserServers: Binding.constant([]),
                        userServers: Binding.constant([])
                    )
                    .modifier(ThemedBackground(grouped: true))
                    .task { await setConditionsNotified_() }
                }
            }
            if chatModel.setDeliveryReceipts {
                SetDeliveryReceiptsView()
            }
        }
        .onContinueUserActivity("INStartCallIntent", perform: processUserActivity)
        .onContinueUserActivity("INStartAudioCallIntent", perform: processUserActivity)
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { userActivity in
            if let url = userActivity.webpageURL {
                logger.debug("onContinueUserActivity.NSUserActivityTypeBrowsingWeb: \(url)")
                chatModel.appOpenUrl = url
            }
        }
    }

    private func prepareOnlineFeatures() {
        guard chatModel.chatRunning == true else { return }
        // Connect only after the notifications prompt is resolved: the system prompt suspends
        // the app (scene .inactive), which kills an in-flight connect and makes
        // getTopViewController() nil. Deferring keeps the URL until the app is active again.
        let openingViaLink = pendingConnectUrl != nil
        let notificationMode = xauXatNotificationModeIntent() ?? chatModel.notificationMode
        if notificationMode == .off {
            connectViaUrl()
        } else {
            requestNtfAuthorization(showDeniedAlert: !openingViaLink) {
                connectViaUrl()
            }
        }
        if !openingViaLink {
            // Local Authentication notice is to be shown on next start after onboarding is complete
            if (!prefLANoticeShown && prefShowLANotice && chatModel.chats.count > 2) {
                prefLANoticeShown = true
                alertManager.showAlert(laNoticeAlert())
            } else if !chatModel.showCallView && CallController.shared.activeCallInvitation == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if !noticesShown {
                        let showUpdatedConditions = chatModel.conditions.conditionsAction?.showNotice ?? false
                        noticesShown = showUpdatedConditions
                        if showUpdatedConditions {
                            noticesSheetItem = .updatedConditions
                        }
                    }
                }
            }
            showReRegisterTokenAlert()
        }
        prefShowLANotice = true
    }

    @State private var retryingPrivateConnection = false
    @State private var shownConnectionStatus: XauXatConnectionStatus?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var connectionStatus: XauXatConnectionStatus? {
        let engine: XauXatConnectionStatus.Engine
        switch tor.state {
        case .stopped: engine = .stopped
        case .starting, .bootstrapping, .verifying: engine = .working
        case .ready: engine = .ready
        case .failed: engine = .failed
        }
        return XauXatConnectionStatus.current(
            connected: chatModel.chatRunning == true && tor.hasCurrentRoute,
            online: chatModel.networkInfo.online,
            requiresRelaunch: tor.requiresRelaunch,
            route: XauXatConnectionStatus.route(engine: engine, refreshing: tor.refreshingConnection),
            retrying: retryingPrivateConnection
        )
    }

    // A full-screen view of this screen's own is drawn over the home screen: the row is
    // mounted but cannot be seen. Sheets presented by other views are not tracked.
    private var homeScreenCovered: Bool {
        showsInitializationView
            || (chatModel.showCallView && chatModel.activeCall != nil)
            || (chatListUserPickerSheet == nil && chatModel.laRequest != nil)
            || (chatModel.vaultPINRequest?.ready == true && (!prefPerformLA || accessAuthenticated))
            || showSetPasscode
    }

    @MainActor
    private func presentConnectionStatus(_ status: XauXatConnectionStatus?) async {
        await XauXatConnectionStatus.present(
            status,
            over: shownConnectionStatus,
            wait: { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
        ) { status in
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { shownConnectionStatus = status }
        }
    }

    private func retryPrivateConnection() {
        guard !retryingPrivateConnection else { return }
        retryingPrivateConnection = true
        Task { @MainActor in
            defer { retryingPrivateConnection = false }
            tor.allowStartupAuthentication()
            tor.retryStartupAuthenticationNow()
            try? await refreshConnection()
        }
    }

    private func setConditionsNotified_() async {
        do {
            let conditionsId = ChatModel.shared.conditions.currentConditions.conditionsId
            try await setConditionsNotified(conditionsId: conditionsId)
        } catch let error {
            logger.error("setConditionsNotified error: \(responseError(error))")
        }
    }

    private func processUserActivity(_ activity: NSUserActivity) {
        let intent = activity.interaction?.intent
        if let intent = intent as? INStartCallIntent {
            callToRecentContact(intent.contacts)
        } else if let intent = intent as? INStartAudioCallIntent {
            callToRecentContact(intent.contacts)
        }
    }

    private func callToRecentContact(_ contacts: [INPerson]?) {
        logger.debug("callToRecentContact")
        if let contactId = contacts?.first?.personHandle?.value,
           let chat = chatModel.getChat(contactId),
           case let .direct(contact) = chat.chatInfo {
            let activeCall = chatModel.activeCall
            if activeCall == nil {
                logger.debug("callToRecentContact: schedule call")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    CallController.shared.startCall(contact, .audio)
                }
            }
        }
    }

    // Spec: spec/client/navigation.md#unlockedRecently
    private func unlockedRecently() -> Bool {
        if let lastSuccessfulUnlock = lastSuccessfulUnlock {
            return ProcessInfo.processInfo.systemUptime - lastSuccessfulUnlock < 2
        } else {
            return false
        }
    }

    private func authenticateContentWhenReady() {
        guard scenePhase == .active, prefPerformLA, !chatModel.contentViewAccessAuthenticated else { return }
        if AppChatState.shared.value == .stopped {
            chatModel.contentViewAccessAuthenticated = contentAccessAuthenticationExtended
        } else if contentAccessAuthenticationExtended {
            chatModel.contentViewAccessAuthenticated = true
            recoverXauXatSessionAfterAuthentication()
        } else if contentAuthenticationReady && !automaticAuthenticationAttempted &&
                    !(chatModel.showCallView && chatModel.activeCall?.usesCallKit == true) {
            authenticateContentViewAccess()
        }
    }

    private func authenticateContentViewAccess() {
        guard contentAuthenticationReady else { return }
        automaticAuthenticationAttempted = true
        logger.debug("DEBUGGING: authenticateContentViewAccess")
        dismissAllSheets(animated: false) {
            guard contentAuthenticationReady else {
                automaticAuthenticationAttempted = false
                return
            }
            logger.debug("DEBUGGING: authenticateContentViewAccess, in dismissAllSheets callback")
            chatModel.chatId = nil
            waitingForOrPassedAuth = true

            authenticate(reason: NSLocalizedString("Unlock app", comment: "authentication reason"), selfDestruct: true) { laResult in
                logger.debug("DEBUGGING: authenticate callback: \(String(describing: laResult))")
                switch (laResult) {
                case .success:
                    waitingForOrPassedAuth = true
                    chatModel.contentViewAccessAuthenticated = true
                    canConnectViewCall = true
                    lastSuccessfulUnlock = ProcessInfo.processInfo.systemUptime
                    if xauXatRequiresUnlockBeforeInitialization() && !chatModel.chatInitialized {
                        // PIN selection already initializes its chosen store.
                        // System authentication may instead release a deferred
                        // primary-store startup after successful verification.
                        initChatAndMigrate(start: false)
                    }
                    // Deferred startup may only now have a profile to resume.
                    recoverXauXatSessionAfterAuthentication()
                case .failed:
                    // System Face ID has no LocalAuthView.onDisappear event.
                    // Restore the retry button on cancellation/failure too.
                    waitingForOrPassedAuth = false
                    chatModel.contentViewAccessAuthenticated = false
                    if privacyLocalAuthModeDefault.get() == .passcode {
                        AlertManager.shared.showAlert(laFailedAlert())
                    }
                case .unavailable:
                    waitingForOrPassedAuth = true
                    prefPerformLA = false
                    canConnectViewCall = true
                    AlertManager.shared.showAlert(laUnavailableTurningOffAlert())
                }
            }
        }
    }

    func requestNtfAuthorization(showDeniedAlert: Bool = true, whenDone: (() -> Void)? = nil) {
        NtfManager.shared.requestAuthorization(
            onDeny: {
                if showDeniedAlert, !notificationAlertShown {
                    notificationAlertShown = true
                    alertManager.showAlert(notificationAlert())
                }
            },
            onAuthorized: {
                notificationAlertShown = false
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            },
            whenDone: { if let whenDone { DispatchQueue.main.async(execute: whenDone) } }
        )
    }

    func laNoticeAlert() -> Alert {
        Alert(
            title: Text("App Lock"),
            message: Text("To protect your information, turn on App Lock.\nYou will be prompted to complete authentication before this feature is enabled."),
            primaryButton: .default(Text("Turn on")) { showChooseLAMode = true },
            secondaryButton: .cancel()
         )
    }

    private func initialEnableLA () {
        privacyLocalAuthModeDefault.set(.system)
        authenticate(reason: NSLocalizedString("Enable App Lock", comment: "authentication reason")) { laResult in
            switch laResult {
            case .success:
                chatModel.contentViewAccessAuthenticated = true
                recoverXauXatSessionAfterAuthentication()
                prefPerformLA = true
                alertManager.showAlert(laTurnedOnAlert())
            case .failed:
                prefPerformLA = false
                alertManager.showAlert(laFailedAlert())
            case .unavailable:
                prefPerformLA = false
                alertManager.showAlert(laUnavailableInstructionAlert())
            }
        }
    }

    func notificationAlert() -> Alert {
        Alert(
            title: Text("Notifications are disabled!"),
            message: Text("The app can notify you when you receive messages or contact requests - please open settings to enable."),
            primaryButton: .default(Text("Open Settings")) {
                DispatchQueue.main.async {
                    UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!, options: [:], completionHandler: nil)
                }
            },
            secondaryButton: .cancel()
        )
    }

    // Spec: spec/client/navigation.md#connectViaUrl
    // a URL opened via link that is ready to be connected now (appOpenUrl immediately, or
    // appOpenUrlLater once the app is active — see .onChange(of: scenePhase) in SimpleXApp)
    private var pendingConnectUrl: URL? {
        let m = ChatModel.shared
        if let url = m.appOpenUrl { return url }
        if let url = m.appOpenUrlLater, AppChatState.shared.value == .active, scenePhase == .active { return url }
        return nil
    }

    func connectViaUrl() {
        let m = ChatModel.shared
        guard let url = pendingConnectUrl else { return }
        if m.appOpenUrl != nil { m.appOpenUrl = nil } else { m.appOpenUrlLater = nil }
        connectViaUrl_(url)
    }

    func connectViaUrl_(_ url: URL) {
        dismissAllSheets() {
            var path = url.path
            if path == "/r" {
                showAlert(
                    NSLocalizedString("Relay address", comment: "alert title"),
                    message: NSLocalizedString("This is a chat relay address, it cannot be used to connect.", comment: "alert message")
                )
            } else if xauXatIsProtectedGroupInviteLink(url.absoluteString) {
                planAndConnect(url.absoluteString, theme: theme, dismiss: false)
            } else if (path == "/contact" || path == "/invitation" || path == "/a" || path == "/c" || path == "/g" || path == "/i") {
                path.removeFirst()
                let link = url.absoluteString.replacingOccurrences(of: "///\(path)", with: "/\(path)")
                planAndConnect(
                    link,
                    theme: theme,
                    dismiss: false
                )
            } else {
                AlertManager.shared.showAlert(Alert(title: Text("Error: URL is invalid")))
            }
        }
    }

    func showReRegisterTokenAlert() {
        dismissAllSheets() {
            let m = ChatModel.shared
            if let errorTknStatus = m.reRegisterTknStatus, let token = chatModel.deviceToken {
                chatModel.reRegisterTknStatus = nil
                AlertManager.shared.showAlert(Alert(
                    title: Text("Notifications error"),
                    message: Text(tokenStatusInfo(errorTknStatus, register: true)),
                    primaryButton: .default(Text("Register")) { reRegisterToken(token: token) },
                    secondaryButton: .cancel()
                ))
            }
        }
    }
}

final class AlertManager: ObservableObject {
    static let shared = AlertManager()
    @Published var presentAlert = false
    @Published var alertView: Alert?

    func showAlert(_ alert: Alert) {
        logger.debug("AlertManager.showAlert")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.alertView = alert
            self.presentAlert = true
        }
    }

    func showAlertMsg(title: LocalizedStringKey, message: LocalizedStringKey? = nil) {
        showAlert(mkAlert(title: title, message: message))
    }
}

func mkAlert(title: LocalizedStringKey, message: LocalizedStringKey? = nil) -> Alert {
    if let message = message {
        return Alert(title: Text(title), message: Text(message))
    } else {
        return Alert(title: Text(title))
    }
}

//struct ContentView_Previews: PreviewProvider {
//    static var previews: some View {
//        ContentView(text: "Hello!")
//    }
//}

// What the home screen says about the private connection. It is derived from the
// app's network, chat and Tor state; nothing here starts or times a connection.
enum XauXatConnectionStatus: Equatable {
    case offline
    case relaunchRequired
    case unavailable
    case connecting(attempting: Bool)

    enum Route { case idle, attempting, failed }

    // What the Tor manager reports, without its details.
    enum Engine { case stopped, working, ready, failed }

    // Only an attempt that is running counts as one. An engine that is ready without a
    // usable route, or stopped, is waiting for the next attempt unless a refresh is under way.
    static func route(engine: Engine, refreshing: Bool) -> Route {
        switch engine {
        case .failed: return .failed
        case .working: return .attempting
        case .stopped, .ready: return refreshing ? .attempting : .idle
        }
    }

    static func current(connected: Bool, online: Bool, requiresRelaunch: Bool, route: Route, retrying: Bool) -> XauXatConnectionStatus? {
        if !online { return .offline }
        if connected { return nil }
        if requiresRelaunch { return .relaunchRequired }
        if retrying { return .connecting(attempting: true) }
        switch route {
        case .failed: return .unavailable
        case .attempting: return .connecting(attempting: true)
        case .idle: return .connecting(attempting: false)
        }
    }

    // A reconnection that completes at once should not flash a row in and out. Only a
    // "connecting" row that would appear from nothing waits; a failure never does.
    static func presentationDelay(from shown: XauXatConnectionStatus?, to next: XauXatConnectionStatus?) -> TimeInterval {
        if shown == nil, case .connecting = next { return 0.4 }
        return 0
    }

    // Shows `next` once the delay it calls for has passed. A wait that is cancelled,
    // because the status changed again, shows nothing.
    @MainActor
    static func present(
        _ next: XauXatConnectionStatus?,
        over shown: XauXatConnectionStatus?,
        wait: (TimeInterval) async throws -> Void,
        show: (XauXatConnectionStatus?) -> Void
    ) async {
        let delay = presentationDelay(from: shown, to: next)
        if delay > 0 {
            do { try await wait(delay) } catch { return }
        }
        show(next)
    }

    // The row to start from when the home screen is mounted again, as after unlocking.
    // A row that was showing is brought up to date at once; nothing else appears early.
    static func remounted(shown: XauXatConnectionStatus?, current: XauXatConnectionStatus?) -> XauXatConnectionStatus? {
        shown == nil ? nil : current
    }

    // A problem is spoken when it appears, not each time a retry fails into it again.
    func isAnnounced(after last: XauXatConnectionStatus?) -> Bool {
        if case .connecting = self { return false }
        return self != last
    }

    // The border moves only for a connection attempt that is running and can be seen.
    func animatesBorder(onScreen: Bool, sceneActive: Bool, reduceMotion: Bool) -> Bool {
        self == .connecting(attempting: true) && onScreen && sceneActive && !reduceMotion
    }

    var canRetry: Bool {
        switch self {
        case .connecting, .unavailable: return true
        case .offline, .relaunchRequired: return false
        }
    }

    var message: String {
        switch self {
        case .offline: return NSLocalizedString("Offline", comment: "connection status")
        case .relaunchRequired: return NSLocalizedString("The embedded Tor process stopped. Close XauXat completely and reopen it.", comment: "connection status")
        case .unavailable: return NSLocalizedString("Private connection unavailable", comment: "connection status")
        case .connecting: return NSLocalizedString("Connecting to Tor", comment: "connection status")
        }
    }
}

// The status is a row of its own above the home screen. A top safe-area inset added
// outside the navigation stack does not move the header inside it, so the row used
// to be drawn over the logo and the header buttons.
struct XauXatConnectionStatusLayout<Content: View>: View {
    let status: XauXatConnectionStatus?
    let retrying: Bool
    var covered = false
    let retry: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            if let status {
                XauXatConnectionBanner(status: status, retrying: retrying, covered: covered, retry: retry)
                    .transition(.opacity)
            }
            content()
        }
    }
}

struct XauXatConnectionBanner: View {
    let status: XauXatConnectionStatus
    let retrying: Bool
    var covered = false
    let retry: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var onScreen = false
    @State private var announced: XauXatConnectionStatus?

    var body: some View {
        let palette = XauXatPalette(colorScheme)
        let accent = xauXatChampagne(colorScheme)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let solid = reduceTransparency || contrast == .increased
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 0) {
                    message(palette, accent).padding(.trailing, 14)
                    if status.canRetry { retryButton(palette).padding(.leading, -14) }
                }
                .padding(.bottom, status.canRetry ? 4 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 4) {
                    message(palette, accent)
                    Spacer(minLength: 0)
                    if status.canRetry { retryButton(palette) } else { Color.clear.frame(width: 12, height: 1) }
                }
            }
        }
        .frame(minHeight: 44)
        .padding(.leading, 16)
        .padding(.trailing, 2)
        .background {
            if solid { shape.fill(palette.surface) } else { shape.fill(.thinMaterial) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("xauxat.connection.banner")
        .overlay {
            shape.strokeBorder(accent.opacity(solid ? 0.8 : 0.34), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .overlay {
            if status.animatesBorder(onScreen: onScreen && !covered, sceneActive: scenePhase == .active, reduceMotion: reduceMotion) {
                XauXatBorderHighlight(color: accent, shape: shape)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(palette.background.ignoresSafeArea(edges: [.top, .horizontal]))
        .onAppear {
            onScreen = true
            announce(status)
        }
        .onDisappear { onScreen = false }
        .onChange(of: status) { announce($0) }
    }

    private func message(_ palette: XauXatPalette, _ accent: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: status == .offline ? "wifi.slash" : "lock.shield")
                .font(.footnote.weight(.medium))
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            Text(verbatim: status.message)
                .font(.footnote)
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("xauxat.connection.status")
        }
        .padding(.vertical, 12)
    }

    private func retryButton(_ palette: XauXatPalette) -> some View {
        Button(action: retry) {
            Text("Retry")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(palette.ivory)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(retrying ? 0.45 : 1)
        .disabled(retrying)
        .layoutPriority(1)
        .accessibilityIdentifier("xauxat.connection.retry")
    }

    // The row appears without the user asking; say so when it reports a problem.
    private func announce(_ status: XauXatConnectionStatus) {
        guard status.isAnnounced(after: announced) else { return }
        announced = status
        UIAccessibility.post(notification: .announcement, argument: status.message)
    }
}

// A soft band of the accent colour that crosses the border from left to right.
// Only its offset is animated, and it exists only while its owner shows it.
private struct XauXatBorderHighlight<S: InsettableShape>: View {
    let color: Color
    let shape: S
    @State private var crossed = false

    var body: some View {
        GeometryReader { proxy in
            let band = min(max(proxy.size.width * 0.45, 110), 240)
            LinearGradient(
                stops: [
                    .init(color: color.opacity(0), location: 0),
                    .init(color: color.opacity(0.22), location: 0.28),
                    .init(color: color.opacity(0.95), location: 0.5),
                    .init(color: color.opacity(0.22), location: 0.72),
                    .init(color: color.opacity(0), location: 1)
                ],
                startPoint: UnitPoint(x: 0, y: 0.5),
                endPoint: UnitPoint(x: 1, y: 0.5)
            )
            .frame(width: band, height: proxy.size.height)
            .offset(x: crossed ? proxy.size.width : -band)
            .animation(.linear(duration: 1.9).repeatForever(autoreverses: false), value: crossed)
        }
        .mask { shape.strokeBorder(lineWidth: 1) }
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { crossed = true }
    }
}


struct XauXatOpeningView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var tor = EmbeddedTorManager.shared
    @ObservedObject private var chatModel = ChatModel.shared
    var showsProgress = true
    var waitingForChatSession = false
    var refreshConnection: (@MainActor () async throws -> Void)? = nil

    @State private var offersConnectionRefresh = false
    @State private var refreshTask: Task<Void, Never>?
    @State private var refreshInProgress = false
    @State private var refreshError: String?

    private var canRefreshConnection: Bool {
        showsProgress && refreshConnection != nil && scenePhase == .active && !tor.requiresRelaunch
            && chatModel.networkInfo.online && (!isXauXatTorReady() || waitingForChatSession)
    }

    private var refreshTitle: LocalizedStringKey {
        waitingForChatSession && isXauXatTorReady() ? "Retry" : "Refresh Tor connection"
    }

    private var connectionFailed: Bool {
        if case .failed = tor.state { return true }
        return false
    }

    // Keep an actionable result on screen across automatic retry attempts.
    // The opening artwork is also used as a privacy cover and must stay neutral there.
    private var openingIssue: String? {
        guard showsProgress, refreshConnection != nil, scenePhase == .active else { return nil }
        if tor.requiresRelaunch {
            return NSLocalizedString("The embedded Tor process stopped. Close XauXat completely and reopen it.", comment: "Tor runtime ended")
        }
        guard chatModel.networkInfo.online, !refreshInProgress else { return nil }
        if case let .failed(reason) = tor.state { return NSLocalizedString(reason, comment: "Private connection failure") }
        if let refreshError, !isXauXatTorReady() { return refreshError }
        guard offersConnectionRefresh && canRefreshConnection else { return nil }
        if isXauXatTorReady() {
            return NSLocalizedString("Tor is connected, but the chat session has not opened yet.", comment: "Slow chat activation")
        }
        return NSLocalizedString("The private connection is taking longer than usual. You can retry now.", comment: "Slow Tor connection")
    }

    private var connectionStatus: LocalizedStringKey {
        guard chatModel.networkInfo.online else { return "Waiting for Wi-Fi or mobile data…" }
        switch tor.state {
        case .stopped, .starting, .bootstrapping: return "Connecting to the Tor network…"
        case .verifying: return "Checking the connection to a messaging relay…"
        case .ready: return "Opening XauXat…"
        case .failed: return "Private connection unavailable."
        }
    }

    @State private var loadingMessageIndex = 0
    @State private var messageTask: Task<Void, Never>?

    private let champagne = Color(
        red: 222 / 255,
        green: 206 / 255,
        blue: 175 / 255
    )

    private var openingBackground: Color {
        colorScheme == .dark
            ? Color.black
            : Color(
                red: 244 / 255,
                green: 240 / 255,
                blue: 232 / 255
            )
    }

    private var openingAccent: Color {
        colorScheme == .dark
            ? champagne
            : Color(
                red: 23 / 255,
                green: 19 / 255,
                blue: 14 / 255
            )
    }

    private var openingEye: Color {
        colorScheme == .dark
            ? Color.white
            : Color(
                red: 23 / 255,
                green: 19 / 255,
                blue: 14 / 255
            )
    }

    private var loadingGray: Color {
        colorScheme == .dark
            ? Color(
                red: 145 / 255,
                green: 142 / 255,
                blue: 136 / 255
            )
            : Color(
                red: 105 / 255,
                green: 97 / 255,
                blue: 88 / 255
            )
    }

    private let loadingMessages: [LocalizedStringKey] = [
        "Connecting to the Tor network…\nthis may take a few seconds.",

        "Fun fact: did you know some messaging apps\nuse your data to train robots?",

        "We know nothing about you.\nAnd we don't want to.",

        "This is the only ad you'll see around here.",

        "Like XauXat? Plus is €2.99.\nYes, this was an ad too.",

        "You can do everything with Free.\nNo ads. No selling your data.",

        "Your XauXat may take a little longer.\nBut it's yours.",

        "Fun fact: with Plus, you can have a second PIN\nthat makes everything disappear.",

        "No email. No phone number.\nWe don't know who you are either.",

        "Your message doesn't need to know your name\nto reach its destination.",

        "We don't have personalized ads.\nWe'd have to know you for that.",

        "Plus: €2.99.\nBecause servers still don't accept privacy as currency.",

        "If you're reading this, Tor is taking its time.\nAt least we gave you something to read."
    ]

    var body: some View {
        ZStack {
            openingBackground
                .ignoresSafeArea()

            VStack(spacing: 22) {
                XauXatMask(accent: openingAccent, eyeColor: openingEye)

                Text(verbatim: "xauxat")
                    .font(.custom("Courier", size: 25).weight(.bold))
                    .tracking(2.7)
                    .foregroundStyle(openingAccent)
                    .offset(x: 2)

                if let issue = openingIssue {
                    VStack(spacing: 14) {
                        Text(verbatim: issue)
                            .font(.subheadline)
                            .foregroundStyle(loadingGray)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 330)
                            .accessibilityIdentifier("openingConnectionIssue")
                        if canRefreshConnection {
                            Button(action: refreshTorConnection) {
                                Text(refreshTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 12)
                            }
                            .foregroundStyle(openingAccent)
                            .disabled(refreshInProgress || tor.refreshingConnection)
                            .accessibilityIdentifier("refreshTorConnection")
                        }
                    }
                    .padding(.horizontal, 24)
                } else {
                    progressStatus
                }
            }
        }
        .task(id: canRefreshConnection) {
            offersConnectionRefresh = false
            guard canRefreshConnection else { return }
            do { try await Task.sleep(nanoseconds: 10_000_000_000) }
            catch { return }
            guard !Task.isCancelled, canRefreshConnection else { return }
            offersConnectionRefresh = true
        }
        .onChange(of: tor.state) { state in
            if case .ready = state { refreshError = nil }
        }
        .onAppear {
            if showsProgress { startLoadingMessages() }
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
            messageTask?.cancel()
            messageTask = nil
        }
    }

    private var progressLabel: LocalizedStringKey {
        guard chatModel.networkInfo.online else { return connectionStatus }
        if refreshInProgress { return "Refreshing…" }
        if loadingMessageIndex == 0 || connectionFailed { return connectionStatus }
        return loadingMessages[loadingMessageIndex]
    }

    private var progressStatus: some View {
        VStack(spacing: 12) {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(openingAccent)
                .scaleEffect(0.72)
                .frame(width: 20, height: 20)

            Text(progressLabel)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(loadingGray)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(
                    width: 330,
                    height: 42,
                    alignment: .top
                )
                .lineLimit(2)
                .minimumScaleFactor(0.92)
        }
        .frame(height: 78, alignment: .top)
        .padding(.top, 4)
        .opacity(showsProgress ? 1 : 0)
        .accessibilityHidden(!showsProgress)
    }

    private func refreshTorConnection() {
        guard canRefreshConnection, !refreshInProgress, let refreshConnection else { return }
        refreshError = nil
        refreshInProgress = true
        refreshTask = Task { @MainActor in
            defer { refreshInProgress = false; refreshTask = nil }
            do { try await refreshConnection() }
            catch {
                guard !Task.isCancelled, !(error is CancellationError), scenePhase == .active else { return }
                let reason = EmbeddedTorManager.shared.failureMessage(for: error)
                refreshError = NSLocalizedString(reason, comment: "Manual connection recovery failed")
            }
        }
    }

    private func startLoadingMessages() {
        messageTask?.cancel()

        loadingMessageIndex = 0

        messageTask = Task { @MainActor in
            // Num arranque rápido só aparece o estado da ligação Tor.
            try? await Task.sleep(nanoseconds: 3_000_000_000)

            while !Task.isCancelled {
                loadingMessageIndex =
                    (loadingMessageIndex + 1) % loadingMessages.count

                // Tempo para ler antes da próxima mensagem.
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }
}

// Both sizes use the original opening artwork and pupil coordinates.
struct XauXatMask: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let accent: Color
    let eyeColor: Color
    var compact = false
    // Drawn width of the mask, when it is neither the opening nor the compact size.
    var width: CGFloat?

    @State private var gazeX: CGFloat = 0
    @State private var gazeY: CGFloat = 0
    @State private var blinking = false

    var body: some View {
        let scale: CGFloat = width.map { $0 / 132 } ?? (compact ? 0.30 : 1)
        let animate = scenePhase == .active && !reduceMotion
        ZStack {
            // Os olhos são desenhados primeiro para ficarem
            // fisicamente atrás da máscara.
            HStack(spacing: 39) {
                // Olho do lado esquerdo do ecrã.
                eye
                    .offset(
                        x: adjustedLeftEyeX,
                        y: gazeY
                    )

                // Olho do lado direito do ecrã.
                // Movimento para dentro ligeiramente limitado
                // para acompanhar melhor a abertura da máscara.
                eye
                    .offset(
                        x: adjustedRightEyeX,
                        y: gazeY
                    )
            }
            .offset(y: -2)

            // A máscara fica à frente dos olhos.
            Image("xauxat-mask")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(accent)
                .frame(width: 132, height: 104)
        }
        .frame(width: 150, height: 116)
        .scaleEffect(scale)
        .frame(width: 150 * scale, height: 116 * scale)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task(id: animate) {
            await animateEyes(enabled: animate)
        }
    }

    private var eye: some View {
        Capsule()
            .fill(eyeColor)
            .frame(
                width: 9,
                height: blinking ? 2 : 9
            )
    }

    // As aberturas da máscara não são caixas horizontais perfeitas.
    // Ajustamos ligeiramente cada pupila para evitar o efeito estrábico.
    private var adjustedLeftEyeX: CGFloat {
        if gazeX > 0 {
            // Quando olha para a direita, este olho aproxima-se do nariz.
            // Reduzimos ligeiramente esse movimento.
            return gazeX * 0.72
        }

        return gazeX
    }

    private var adjustedRightEyeX: CGFloat {
        if gazeX < 0 {
            // Quando olha para a esquerda, este olho aproxima-se do nariz.
            // Reduzimos ligeiramente esse movimento.
            return gazeX * 0.72
        }

        return gazeX
    }

    @MainActor
    private func animateEyes(enabled: Bool) async {
        gazeX = 0
        gazeY = 0
        blinking = false
        guard enabled else { return }
        // Alterna a direção em cada ciclo.
        var startsLeft = true
        // A primeira piscadela da máscara do canto surge mais cedo.
        var compactBlinkDelay: UInt64 = 1_500_000_000

        while !Task.isCancelled {

            // Olhar em frente.
            try? await Task.sleep(nanoseconds: compact ? compactBlinkDelay : 900_000_000)
            if Task.isCancelled { break }
            compactBlinkDelay = 4_800_000_000

            // Blink normal no centro.
            await blink()
            if Task.isCancelled { break }

            // Continua imóvel durante algum tempo.
            try? await Task.sleep(nanoseconds: compact ? 1_000_000_000 : 1_250_000_000)
            if Task.isCancelled { break }

            // Primeiro lado deste ciclo.
            let firstX: CGFloat = startsLeft ? -4 : 4
            let firstY: CGFloat = startsLeft ? -0.5 : 0.4

            withAnimation(.easeInOut(duration: 0.28)) {
                gazeX = firstX
                gazeY = firstY
            }

            try? await Task.sleep(nanoseconds: 620_000_000)
            if Task.isCancelled { break }

            // Cruza diretamente para o lado oposto.
            let secondX: CGFloat = startsLeft ? 4 : -4
            let secondY: CGFloat = startsLeft ? 0.4 : -0.5

            withAnimation(.easeInOut(duration: 0.34)) {
                gazeX = secondX
                gazeY = secondY
            }

            try? await Task.sleep(nanoseconds: 700_000_000)
            if Task.isCancelled { break }

            // Blink enquanto olha para o segundo lado.
            await blink()
            if Task.isCancelled { break }

            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { break }

            // Volta suavemente ao centro.
            withAnimation(.easeInOut(duration: 0.28)) {
                gazeX = 0
                gazeY = 0
            }

            // Pausa ao centro antes de piscar.
            try? await Task.sleep(nanoseconds: compact ? 8_000_000_000 : 1_450_000_000)
            if Task.isCancelled { break }

            // Novo blink no centro.
            await blink()
            if Task.isCancelled { break }

            try? await Task.sleep(nanoseconds: compact ? 880_000_000 : 1_100_000_000)
            if Task.isCancelled { break }

            // Próximo ciclo começa pelo lado oposto.
            startsLeft.toggle()
        }
    }

    @MainActor
    private func blink() async {
        withAnimation(.easeIn(duration: 0.07)) {
            blinking = true
        }

        try? await Task.sleep(nanoseconds: 105_000_000)

        if Task.isCancelled { return }

        withAnimation(.easeOut(duration: 0.09)) {
            blinking = false
        }

        try? await Task.sleep(nanoseconds: 90_000_000)
    }
}
