//
//  LocalAuthView.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 10/04/2023.
//  Copyright © 2023 SimpleX Chat. All rights reserved.
//
// Spec: spec/architecture.md

import SwiftUI
import XauXatCore
import Combine

struct LocalAuthView: View {
    @EnvironmentObject var m: ChatModel
    var authRequest: LocalAuthRequest
    @State private var password = ""
    @State private var allowToReact = true
    @State private var failedAttempts = 0
    @State private var lockRemaining: TimeInterval?
    @State private var feedbackMessage: String?
    @State private var pendingFailure: Task<Void, Never>?

    var body: some View {
        PasscodeView(passcode: $password, title: authRequest.title ?? "Enter Passcode", reason: displayedReason, submitLabel: "Submit",
                     showsSubmitButton: false, expectedPasscodeLength: authRequest.password.count, buttonsEnabled: $allowToReact) {
            submitPasscode()
        } cancel: {
            m.laRequest = nil
            authRequest.completed(.failed(authError: NSLocalizedString("Authentication cancelled", comment: "PIN entry")))
        }
        .onChange(of: password) { enteredPassword in
            pendingFailure?.cancel()
            if allowToReact && matchesConfiguredPasscode(enteredPassword) {
                submitPasscode()
            } else if allowToReact && enteredPassword.count >= minimumConfiguredPasscodeLength {
                scheduleFailedAttempt(for: enteredPassword)
            }
        }
        .onAppear(perform: refreshAttemptStatus)
        .onDisappear { pendingFailure?.cancel() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if lockRemaining != nil { refreshAttemptStatus() }
        }
    }

    private var attempts: XauXatPINAttemptStore {
        authRequest.isDeletion ? .deletion : .shared
    }

    private var displayedReason: String {
        if let lockRemaining {
            return String(
                format: NSLocalizedString("Too many incorrect attempts. Try again in %@.", comment: "PIN lockout countdown"),
                lockDurationText(lockRemaining)
            )
        }
        if let feedbackMessage { return feedbackMessage }
        if authRequest.isAppUnlock || authRequest.isDeletion, failedAttempts > 0 {
            return String(
                format: NSLocalizedString("%d attempts remaining.", comment: "PIN attempts remaining"),
                XauXatPINAttemptState.maximumAttempts - failedAttempts
            )
        }
        return authRequest.reason
    }

    private var configuredPasscodes: [String] {
        var passcodes = [authRequest.password]
        if authRequest.selfDestruct {
            if UserDefaults.standard.bool(forKey: DEFAULT_LA_SELF_DESTRUCT),
               let password = kcSelfDestructPassword.get() { passcodes.append(password) }
            if let password = kcDecoyPassword.get() { passcodes.append(password) }
        }
        return passcodes
    }

    private var minimumConfiguredPasscodeLength: Int {
        configuredPasscodes.map(\.count).min() ?? authRequest.password.count
    }

    private func matchesConfiguredPasscode(_ enteredPassword: String) -> Bool {
        configuredPasscodes.contains(enteredPassword)
    }

    private func scheduleFailedAttempt(for candidate: String) {
        pendingFailure = Task {
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard allowToReact, password == candidate, !matchesConfiguredPasscode(candidate) else { return }
                submitPasscode()
            }
        }
    }

    private func submitPasscode() {
        pendingFailure?.cancel()
        if !authRequest.isAppUnlock, let setup = m.vaultPINRequest, !setup.ready {
            // Initial vault configuration verifies the same app PIN. Recheck
            // the scope and credential before consuming this authorization.
            let item = setup.scope == .decoy ? kcDecoyPassword : kcAppPassword
            let result: LAResult
            do {
                guard setup.isCurrent(m), item.get() == authRequest.password else { throw CancellationError() }
                let failure = try VaultAppPIN.validate(password, expected: authRequest.password, storage: setup.storage)
                switch failure {
                case nil: result = .success
                case .some(.locked(let remaining)):
                    result = .failed(authError: String(format: NSLocalizedString("Too many incorrect attempts. Try again in %@.", comment: "PIN lockout countdown"), lockDurationText(remaining)))
                default: result = .failed(authError: NSLocalizedString("Incorrect passcode", comment: "PIN entry"))
                }
            } catch { result = .unavailable(authError: nil) }
            m.laRequest = nil
            authRequest.completed(result)
            return
        }
        if let sdPassword = kcSelfDestructPassword.get(),
           UserDefaults.standard.bool(forKey: DEFAULT_LA_SELF_DESTRUCT),
           authRequest.selfDestruct && password == sdPassword {
            resetAttemptProtection()
            allowToReact = false
            promoteDecoyAndRestart(sdPassword) { r in
                m.laRequest = nil
                authRequest.completed(r)
            }
            return
        }
        if let decoyPassword = kcDecoyPassword.get(), authRequest.selfDestruct && password == decoyPassword {
            resetAttemptProtection()
            allowToReact = false
            openStorageAndRestart(.decoy) { result in
                m.laRequest = nil
                authRequest.completed(result)
            }
            return
        }
        let r: LAResult
        if password == authRequest.password {
            resetAttemptProtection()
            if authRequest.selfDestruct &&
                (xauXatStorageScope() != .primary ||
                 (!m.chatInitialized && (kcSelfDestructPassword.get() != nil || kcDecoyPassword.get() != nil))) {
                allowToReact = false
                openStorageAndRestart(.primary) { result in
                    m.laRequest = nil
                    authRequest.completed(result)
                }
                return
            }
            r = .success
        } else {
            if authRequest.isAppUnlock || authRequest.isDeletion {
                handleFailedAppUnlock()
                return
            }
            r = .failed(authError: NSLocalizedString("Incorrect passcode", comment: "PIN entry"))
        }
        m.laRequest = nil
        authRequest.completed(r)
    }

    private func handleFailedAppUnlock() {
        let destructivePolicyEnabled = authRequest.isAppUnlock &&
            UserDefaults.standard.bool(forKey: DEFAULT_LA_DESTROY_AFTER_FAILED_ATTEMPTS) &&
            XauXatPlusEntitlements.shared.isAuthorized(for: .duressPIN)
        let policy: XauXatPINFailurePolicy = destructivePolicyEnabled ? .destroy : .lock

        switch attempts.recordFailure(policy: policy) {
        case let .retry(remainingAttempts):
            failedAttempts = XauXatPINAttemptState.maximumAttempts - remainingAttempts
            feedbackMessage = String(
                format: NSLocalizedString("Incorrect passcode. %d attempts remaining.", comment: "PIN attempts remaining"),
                remainingAttempts
            )
            password = ""
        case let .locked(remaining):
            failedAttempts = XauXatPINAttemptState.maximumAttempts
            feedbackMessage = nil
            password = ""
            lockRemaining = remaining
            allowToReact = false
        case .destroy:
            failedAttempts = XauXatPINAttemptState.maximumAttempts
            feedbackMessage = NSLocalizedString("Security reset in progress…", comment: "PIN failed-attempt destruction")
            password = ""
            allowToReact = false
            deleteStorageAndRestart(authRequest.password, duressScopeOverride: .all) { result in
                if case .success = result { XauXatPINAttemptStore.shared.reset() }
                m.laRequest = nil
                authRequest.completed(result)
            }
        }
    }

    private func refreshAttemptStatus() {
        guard authRequest.isAppUnlock || authRequest.isDeletion else { return }
        let status = attempts.status()
        failedAttempts = status.failedAttempts
        lockRemaining = status.lockRemaining
        allowToReact = status.lockRemaining == nil
        if status.lockRemaining == nil, failedAttempts == 0 {
            feedbackMessage = nil
        }
    }

    private func resetAttemptProtection() {
        attempts.reset()
        failedAttempts = 0
        lockRemaining = nil
        feedbackMessage = nil
    }

    private func lockDurationText(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(ceil(duration)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func openStorageAndRestart(_ scope: XauXatStorageScope, completed: @escaping (LAResult) -> Void) {
        Task {
            do {
                while m.ctrlInitInProgress {
                    try await Task.sleep(nanoseconds: 50_000_000)
                }

                if xauXatStoragePromotionPending() {
                    try await xauXatPrepareLocalStorageChange()
                    guard xauXatResumeStoragePromotion() else {
                        throw RuntimeError("Unable to resume local profile promotion")
                    }
                    xauXatClearDuressSettings()
                    let currentPIN = scope == .primary ? kcAppPassword.get() : kcDecoyPassword.get()
                    guard password == currentPIN else { throw RuntimeError("Passcode changed during promotion") }
                }

                if m.chatInitialized && xauXatStorageScope() == scope {
                    completed(.success)
                    return
                }

                if m.chatRunning == true {
                    try await stopChatAsync()
                }
                try await xauXatPrepareLocalStorageChange()
                if m.chatInitialized {
                    chatCloseStore()
                }

                clearVisibleChatData()
                setXauXatStorageScope(scope)
                XauXatCallWakeManager.shared.scopeChanged()
                try prepareXauXatStorageScope()
                m.chatDbChanged = true
                m.chatInitialized = false
                resetChatCtrl()
                try initializeChat(start: false)
                m.chatDbChanged = false
                AppChatState.shared.set(.active)

                if scope == .decoy, m.chatInitialized, m.currentUser == nil {
                    let configuredName = UserDefaults.standard.string(forKey: DEFAULT_LA_DECOY_DISPLAY_NAME)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayName = configuredName?.isEmpty == false ? configuredName! : "Alex"
                    m.currentUser = try apiCreateActiveUser(
                        Profile(displayName: displayName, fullName: ""),
                        pastTimestamp: true
                    )
                    onboardingStageDefault.set(.onboardingComplete)
                    m.onboardingStage = .onboardingComplete
                    try getUserChatData()
                }

                await NtfManager.shared.removeAllNotifications()
                completed(.success)
            } catch {
                logger.error("Unable to open selected local profile: \(error.localizedDescription)")
                completed(.failed(authError: NSLocalizedString("Incorrect passcode", comment: "PIN entry")))
            }
        }
    }

    private func clearVisibleChatData() {
        m.chatId = nil
        m.currentUser = nil
        ItemsModel.shared.reversedChatItems = []
        ItemsModel.shared.chatState.clear()
        ChatModel.shared.secondaryIM?.reversedChatItems = []
        ChatModel.shared.secondaryIM?.chatState.clear()
        m.updateChats([])
        m.users = []
    }

    private func promoteDecoyAndRestart(_ appPIN: String, completed: @escaping (LAResult) -> Void) {
        Task { @MainActor in
            do {
                while m.ctrlInitInProgress {
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                if m.chatRunning == true { try await stopChatAsync() }
                // Keep extensions suspended throughout both local-store changes.
                try await xauXatPrepareLocalStorageChange()
                closeLocalProfile()
                m.chatDbChanged = true

                if xauXatStoragePromotionPending() {
                    guard xauXatResumeStoragePromotion() else {
                        throw RuntimeError("Unable to resume local profile promotion")
                    }
                } else {
                    // Older installations may have a duress PIN without a
                    // configured decoy. Prepare that profile before erasing any
                    // primary data; the former main PIN opens the empty decoy.
                    let decoyPIN = kcDecoyPassword.get() ?? authRequest.password
                    try initializeLocalProfile(.decoy, createIfEmpty: true)
                    closeLocalProfile()
                    guard xauXatPromoteDecoyStorage(appPIN: appPIN, decoyPIN: decoyPIN) else {
                        throw RuntimeError("Unable to promote local profile")
                    }
                }

                xauXatClearDuressSettings()
                XauXatPINAttemptStore.shared.reset()
                await NtfManager.shared.removeAllNotifications()

                // Create the replacement's ordinary profile now, without
                // starting its network session or copying the erased identity.
                try initializeLocalProfile(.decoy, createIfEmpty: true)
                closeLocalProfile()
                try initializeLocalProfile(.primary, createIfEmpty: false)
                // Messaging starts after successful authentication and Tor verification.
                m.chatDbChanged = false
                AppChatState.shared.set(.active)
                completed(.success)
            } catch {
                // Never leave a failed replacement-store initialization visible
                // as an authenticated primary profile.
                if kcSelfDestructPassword.get() == nil { xauXatClearDuressSettings() }
                closeLocalProfile()
                setXauXatStorageScope(.primary)
                XauXatCallWakeManager.shared.scopeChanged()
                m.chatDbChanged = false
                completed(.failed(authError: NSLocalizedString("Unable to open local profile. Please try again.", comment: "Local profile promotion failed")))
            }
        }
    }

    @MainActor
    private func closeLocalProfile() {
        if isChatStoreOpen() { chatCloseStore() }
        resetChatCtrl()
        clearVisibleChatData()
        m.chatInitialized = false
        m.chatRunning = false
    }

    @MainActor
    private func initializeLocalProfile(_ scope: XauXatStorageScope, createIfEmpty: Bool) throws {
        setXauXatStorageScope(scope)
        XauXatCallWakeManager.shared.scopeChanged()
        try prepareXauXatStorageScope()
        try initializeChat(start: false)
        guard m.chatInitialized, m.chatDbStatus == .ok else {
            throw RuntimeError("Unable to initialize local profile")
        }
        if m.currentUser == nil {
            guard createIfEmpty else { throw RuntimeError("Promoted profile is unavailable") }
            let name = UserDefaults.standard.string(forKey: DEFAULT_LA_DECOY_DISPLAY_NAME)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            m.currentUser = try apiCreateActiveUser(
                Profile(displayName: name?.isEmpty == false ? name! : "Alex", fullName: ""),
                pastTimestamp: true
            )
        }
        onboardingStageDefault.set(.onboardingComplete)
        m.onboardingStage = .onboardingComplete
    }

    private func deleteStorageAndRestart(
        _ password: String,
        duressScopeOverride: XauXatDuressScope? = nil,
        completed: @escaping (LAResult) -> Void
    ) {
        Task {
            do {
                let requestedScope = duressScopeOverride ?? XauXatDuressScope.configured
                let duressScope: XauXatDuressScope =
                    (requestedScope == .decoy || requestedScope == .all) && kcDecoyPassword.get() == nil
                    ? .primary
                    : requestedScope
                let replacementScope: XauXatStorageScope = duressScope == .decoy ? .decoy : .primary

                /** Waiting until [initializeChat] finishes */
                while (m.ctrlInitInProgress) {
                    try await Task.sleep(nanoseconds: 50_000000)
                }
                if m.chatRunning == true {
                    try await stopChatAsync()
                }
                if m.chatInitialized {
                    /**
                     * The following sequence can bring a user here:
                     * the user opened the app, entered app passcode, went to background, returned back, entered self-destruct code.
                     * In this case database should be closed to prevent possible situation when OS can deny database removal command
                     * */
                    chatCloseStore()
                }

                // Destroy the encryption keys first. Deleting encrypted files
                // afterwards is defense in depth and is not the erasure boundary.
                for scope in duressScope.storageScopes {
                    guard destroyXauXatStorage(scope) else {
                        throw RuntimeError("Unable to destroy selected database key")
                    }
                }

                // Clear sensitive data on screen just in case app fails to hide its views while new database is created
                clearVisibleChatData()
                setXauXatStorageScope(replacementScope)
                XauXatCallWakeManager.shared.scopeChanged()
                try prepareXauXatStorageScope()

                if replacementScope == .decoy {
                    guard kcDecoyPassword.set(password) else {
                        throw RuntimeError("Unable to persist replacement decoy PIN")
                    }
                } else {
                    guard kcAppPassword.set(password) else {
                        throw RuntimeError("Unable to persist replacement app PIN")
                    }
                    if duressScope == .all {
                        _ = kcDecoyPassword.remove()
                    }
                }
                _ = kcSelfDestructPassword.remove()
                await NtfManager.shared.removeAllNotifications()
                let displayName = UserDefaults.standard.string(forKey: DEFAULT_LA_SELF_DESTRUCT_DISPLAY_NAME)
                UserDefaults.standard.removeObject(forKey: DEFAULT_LA_SELF_DESTRUCT)
                UserDefaults.standard.removeObject(forKey: DEFAULT_LA_SELF_DESTRUCT_DISPLAY_NAME)
                UserDefaults.standard.removeObject(forKey: DEFAULT_LA_DURESS_SCOPE)
                await MainActor.run {
                    m.chatDbChanged = true
                    m.chatInitialized = false
                }
                resetChatCtrl()
                try initializeChat(start: false)
                m.chatDbChanged = false
                AppChatState.shared.set(.active)
                guard m.chatInitialized else {
                    throw RuntimeError("Unable to initialize replacement profile")
                }
                if m.currentUser != nil {
                    completed(.success)
                    return
                }
                var profile: Profile? = nil
                if let displayName = displayName, displayName != "" {
                    profile = Profile(displayName: displayName, fullName: "")
                }
                m.currentUser = try apiCreateActiveUser(profile, pastTimestamp: true)
                onboardingStageDefault.set(.onboardingComplete)
                m.onboardingStage = .onboardingComplete
                try getUserChatData()
                completed(.success)
            } catch {
                completed(.failed(authError: NSLocalizedString("Incorrect passcode", comment: "PIN entry")))
            }
        }
    }
}

struct LocalAuthView_Previews: PreviewProvider {
    static var previews: some View {
        LocalAuthView(authRequest: LocalAuthRequest.sample)
    }
}
