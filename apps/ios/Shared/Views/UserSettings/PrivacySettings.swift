//
//  PrivacySettings.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 29/05/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import SwiftUI
import XauXatCore

struct PrivacySettings: View {
    @EnvironmentObject var m: ChatModel
    @EnvironmentObject var theme: AppTheme
    @AppStorage(DEFAULT_PRIVACY_ACCEPT_IMAGES) private var autoAcceptImages = true
    @AppStorage(GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS_SHOW_ALERT, store: groupDefaults) private var askForLinkPreviews = true
    @AppStorage(GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS, store: groupDefaults) private var useLinkPreviews = true
    @AppStorage(GROUP_DEFAULT_PRIVACY_SANITIZE_LINKS, store: groupDefaults) private var privacySanitizeLinks = false
    @AppStorage(DEFAULT_PRIVACY_SHOW_CHAT_PREVIEWS) private var showChatPreviews = true
    @AppStorage(DEFAULT_PRIVACY_VERIFY_SIMPLEX_NAMES) private var verifySimplexNames = false
    @AppStorage(DEFAULT_PRIVACY_SAVE_LAST_DRAFT) private var saveLastDraft = true
    @AppStorage(DEFAULT_PRIVACY_SHOW_SIGNATURE) private var showSignature = true
    @AppStorage(DEFAULT_PRIVACY_SHOW_FILE_ENCRYPTION) private var showFileEncryption = true
    @AppStorage(GROUP_DEFAULT_PRIVACY_ENCRYPT_LOCAL_FILES, store: groupDefaults) private var encryptLocalFiles = true
    @AppStorage(GROUP_DEFAULT_PRIVACY_ASK_TO_APPROVE_RELAYS, store: groupDefaults) private var askToApproveRelays = true
    @AppStorage(DEFAULT_DEVELOPER_TOOLS) private var developerTools = false
    @AppStorage(DEFAULT_PRIVACY_PROTECT_SCREEN) private var protectScreen = false
    @AppStorage(DEFAULT_PERFORM_LA) private var prefPerformLA = false
    @State private var currentLAMode = privacyLocalAuthModeDefault.get()
    @AppStorage(DEFAULT_PRIVACY_MEDIA_BLUR_RADIUS) private var privacyMediaBlurRadius: Int = 0
    @State private var contactReceipts = false
    @State private var contactReceiptsReset = false
    @State private var contactReceiptsOverrides = 0
    @State private var contactReceiptsDialogue = false
    @State private var groupReceipts = false
    @State private var groupReceiptsReset = false
    @State private var groupReceiptsOverrides = 0
    @State private var groupReceiptsDialogue = false
    @State private var autoAcceptMemberContacts = false
    @State private var autoAcceptMemberContactsReset = false
    @State private var alert: PrivacySettingsViewAlert?

    enum PrivacySettingsViewAlert: Identifiable {
        case error(title: LocalizedStringKey, error: LocalizedStringKey = "")

        var id: String {
            switch self {
            case let .error(title, _): return "error \(title)"
            }
        }
    }

    var body: some View {
        VStack {
            XauXatSettingsList {
                Section(header: Text("Device").foregroundColor(theme.colors.secondary)) {
                    NavigationLink {
                        SimplexLockView(prefPerformLA: $prefPerformLA, currentLAMode: $currentLAMode)
                            .navigationTitle("App Lock")
                            .modifier(ThemedBackground(grouped: true))
                    } label: {
                        if prefPerformLA {
                            settingsRow("lock.fill", color: .green) {
                                simplexLockRow(currentLAMode.text)
                            }
                        } else {
                            settingsRow("lock", color: theme.colors.secondary) {
                                simplexLockRow("Off")
                            }
                        }
                    }
                    settingsRow("eye.slash", color: theme.colors.secondary) {
                        Toggle("Protect app screen", isOn: $protectScreen)
                    }
                }

                Section {
                    settingsRow("network", color: theme.colors.secondary) {
                        Toggle("Send link previews", isOn: Binding(
                            get: { useLinkPreviews && !askForLinkPreviews },
                            set: { enabled in
                                useLinkPreviews = enabled
                                askForLinkPreviews = false
                                UserDefaults.standard.set(enabled, forKey: DEFAULT_PRIVACY_LINK_PREVIEWS)
                            }
                        ))
                    }
                    settingsRow("link", color: theme.colors.secondary) {
                        Toggle("Remove link tracking", isOn: $privacySanitizeLinks)
                    }
                } header: {
                    Text("Chats")
                        .foregroundColor(theme.colors.secondary)
                } footer: {
                    Text("Creating a preview can contact the website outside Tor and reveal your IP address before you send a message.")
                }

                Section {
                    settingsRow("photo", color: theme.colors.secondary) {
                        Toggle("Auto-accept images", isOn: $autoAcceptImages)
                            .onChange(of: autoAcceptImages) {
                                privacyAcceptImagesGroupDefault.set($0)
                            }
                    }
                    settingsRow("circle.filled.pattern.diagonalline.rectangle", color: theme.colors.secondary) {
                        WrappedPicker("Blur media", selection: $privacyMediaBlurRadius) {
                            let values = [0, 12, 24, 48] + ([0, 12, 24, 48].contains(privacyMediaBlurRadius) ? [] : [privacyMediaBlurRadius])
                            ForEach(values, id: \.self) { radius in
                                let text: String = switch radius {
                                case 0: NSLocalizedString("Off", comment: "blur media")
                                case 12: NSLocalizedString("Soft", comment: "blur media")
                                case 24: NSLocalizedString("Medium", comment: "blur media")
                                case 48: NSLocalizedString("Strong", comment: "blur media")
                                default: "\(radius)"
                                }
                                Text(text)
                            }
                        }
                    }
                } header: {
                    Text("Files")
                        .foregroundColor(theme.colors.secondary)
                }

                Section {
                    settingsRow("checkmark", color: theme.colors.secondary) {
                        Toggle("Auto-accept", isOn: $autoAcceptMemberContacts)
                    }
                } header: {
                    Text("Contact requests from groups")
                        .foregroundColor(theme.colors.secondary)
                } footer: {
                    Text("This setting is for your current profile **\(m.currentUser?.displayName ?? "")**.")
                        .foregroundColor(theme.colors.secondary)
                }

                Section {
                    NavigationLink(destination: morePrivacyView) {
                        settingsRow("ellipsis", color: theme.colors.secondary) { Text("More privacy") }
                    }
                }
            }
        }
        .onChange(of: autoAcceptMemberContacts) { _ in
            if autoAcceptMemberContactsReset {
                autoAcceptMemberContactsReset = false
            } else {
                setAutoAcceptGrpDirectInvs(autoAcceptMemberContacts)
            }
        }
        .onAppear {
            if let u = m.currentUser {
                if autoAcceptMemberContacts != u.autoAcceptMemberContacts {
                    autoAcceptMemberContactsReset = true
                    autoAcceptMemberContacts = u.autoAcceptMemberContacts
                }
            }
        }
        .alert(item: $alert) { alert in
            switch alert {
            case let .error(title, error):
                return Alert(title: Text(title), message: Text(error))
            }
        }
    }

    @ViewBuilder
    private func morePrivacyView() -> some View {
        XauXatSettingsList {
            Section {
                settingsRow("message", color: theme.colors.secondary) {
                    Toggle("Show last messages", isOn: $showChatPreviews)
                }
                settingsRow("rectangle.and.pencil.and.ellipsis", color: theme.colors.secondary) {
                    Toggle("Message draft", isOn: $saveLastDraft)
                }
                .onChange(of: saveLastDraft) { saveDraft in
                    if !saveDraft {
                        m.draft = nil
                        m.draftChatId = nil
                    }
                }
                settingsRow("number", color: theme.colors.secondary) {
                    Toggle("Verify public names", isOn: $verifySimplexNames)
                }
                // hidden until message signing is user-facing (recipient-only stage)
//                settingsRow("checkmark.seal", color: theme.colors.secondary) {
//                    Toggle("Show signature", isOn: $showSignature)
//                }
            } header: {
                Text("Chats")
                    .foregroundColor(theme.colors.secondary)
            }

            Section {
                settingsRow("lock.doc", color: theme.colors.secondary) {
                    Toggle("Encrypt local files", isOn: $encryptLocalFiles)
                        .onChange(of: encryptLocalFiles) {
                            setEncryptLocalFiles($0)
                        }
                }
                settingsRow("network.badge.shield.half.filled", color: theme.colors.secondary) {
                    Toggle("Protect IP address", isOn: $askToApproveRelays)
                }
                settingsRow("lock", color: theme.colors.secondary) {
                    Toggle("Show encryption", isOn: $showFileEncryption)
                }
            } header: {
                Text("Files")
                    .foregroundColor(theme.colors.secondary)
            } footer: {
                if askToApproveRelays {
                    Text("Files use XauXat's private connection. The app will ask before downloading from unknown file servers.")
                        .foregroundColor(theme.colors.secondary)
                } else {
                    Text("Files use XauXat's private connection.")
                        .foregroundColor(theme.colors.secondary)
                }
            }

            Section {
                settingsRow("person", color: theme.colors.secondary) {
                    Toggle("Contacts", isOn: $contactReceipts)
                }
                settingsRow("person.2", color: theme.colors.secondary) {
                    Toggle("Small groups (max 20)", isOn: $groupReceipts)
                }
            } header: {
                Text("Send delivery receipts to")
                    .foregroundColor(theme.colors.secondary)
            } footer: {
                VStack(alignment: .leading) {
                    Text("These settings are for your current profile **\(m.currentUser?.displayName ?? "")**.")
                    Text("They can be overridden in contact and group settings.")
                }
                .foregroundColor(theme.colors.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .confirmationDialog(contactReceiptsDialogTitle, isPresented: $contactReceiptsDialogue, titleVisibility: .visible) {
                Button(contactReceipts ? "Enable (keep overrides)" : "Disable (keep overrides)") {
                    setSendReceiptsContacts(contactReceipts, clearOverrides: false)
                }
                Button(contactReceipts ? "Enable for all" : "Disable for all", role: .destructive) {
                    setSendReceiptsContacts(contactReceipts, clearOverrides: true)
                }
                Button("Cancel", role: .cancel) {
                    contactReceiptsReset = true
                    contactReceipts.toggle()
                }
            }
            .confirmationDialog(groupReceiptsDialogTitle, isPresented: $groupReceiptsDialogue, titleVisibility: .visible) {
                Button(groupReceipts ? "Enable (keep overrides)" : "Disable (keep overrides)") {
                    setSendReceiptsGroups(groupReceipts, clearOverrides: false)
                }
                Button(groupReceipts ? "Enable for all" : "Disable for all", role: .destructive) {
                    setSendReceiptsGroups(groupReceipts, clearOverrides: true)
                }
                Button("Cancel", role: .cancel) {
                    groupReceiptsReset = true
                    groupReceipts.toggle()
                }
            }
        }
        .onChange(of: contactReceipts) { _ in
            if contactReceiptsReset {
                contactReceiptsReset = false
            } else {
                setOrAskSendReceiptsContacts(contactReceipts)
            }
        }
        .onChange(of: groupReceipts) { _ in
            if groupReceiptsReset {
                groupReceiptsReset = false
            } else {
                setOrAskSendReceiptsGroups(groupReceipts)
            }
        }
        .onAppear {
            if let u = m.currentUser {
                if contactReceipts != u.sendRcptsContacts {
                    contactReceiptsReset = true
                    contactReceipts = u.sendRcptsContacts
                }
                if groupReceipts != u.sendRcptsSmallGroups {
                    groupReceiptsReset = true
                    groupReceipts = u.sendRcptsSmallGroups
                }
            }
        }
        .navigationTitle("More privacy")
        .modifier(ThemedBackground(grouped: true))
    }

    private func setEncryptLocalFiles(_ enable: Bool) {
        do {
            try apiSetEncryptLocalFiles(enable)
        } catch let error {
            let err = responseError(error)
            logger.error("apiSetEncryptLocalFiles \(err)")
            alert = .error(title: "Error", error: "\(err)")
        }
    }

    private func setOrAskSendReceiptsContacts(_ enable: Bool) {
        contactReceiptsOverrides = m.chats.reduce(0) { count, chat in
            let sendRcpts = chat.chatInfo.contact?.chatSettings.sendRcpts
            return count + (sendRcpts == nil || sendRcpts == enable ? 0 : 1)
        }
        if contactReceiptsOverrides == 0 {
            setSendReceiptsContacts(enable, clearOverrides: false)
        } else {
            contactReceiptsDialogue = true
        }
    }

    private var contactReceiptsDialogTitle: LocalizedStringKey {
        contactReceipts
        ? "Sending receipts is disabled for \(contactReceiptsOverrides) contacts"
        : "Sending receipts is enabled for \(contactReceiptsOverrides) contacts"
    }

    private func setSendReceiptsContacts(_ enable: Bool, clearOverrides: Bool) {
        Task {
            do {
                if let currentUser = m.currentUser {
                    let userMsgReceiptSettings = UserMsgReceiptSettings(enable: enable, clearOverrides: clearOverrides)
                    try await apiSetUserContactReceipts(currentUser.userId, userMsgReceiptSettings: userMsgReceiptSettings)
                    privacyDeliveryReceiptsSet.set(true)
                    await MainActor.run {
                        var updatedUser = currentUser
                        updatedUser.sendRcptsContacts = enable
                        m.updateUser(updatedUser)
                        if clearOverrides {
                            m.chats.forEach { chat in
                                if var contact = chat.chatInfo.contact {
                                    let sendRcpts = contact.chatSettings.sendRcpts
                                    if sendRcpts != nil && sendRcpts != enable {
                                        contact.chatSettings.sendRcpts = nil
                                        m.updateContact(contact)
                                    }
                                }
                            }
                        }
                    }
                }
            } catch let error {
                alert = .error(title: "Error setting delivery receipts!", error: "Error: \(responseError(error))")
            }
        }
    }

    private func setOrAskSendReceiptsGroups(_ enable: Bool) {
        groupReceiptsOverrides = m.chats.reduce(0) { count, chat in
            let sendRcpts = chat.chatInfo.groupInfo?.chatSettings.sendRcpts
            return count + (sendRcpts == nil || sendRcpts == enable ? 0 : 1)
        }
        if groupReceiptsOverrides == 0 {
            setSendReceiptsGroups(enable, clearOverrides: false)
        } else {
            groupReceiptsDialogue = true
        }
    }

    private var groupReceiptsDialogTitle: LocalizedStringKey {
        groupReceipts
        ? "Sending receipts is disabled for \(groupReceiptsOverrides) groups"
        : "Sending receipts is enabled for \(groupReceiptsOverrides) groups"
    }

    private func setSendReceiptsGroups(_ enable: Bool, clearOverrides: Bool) {
        Task {
            do {
                if let currentUser = m.currentUser {
                    let userMsgReceiptSettings = UserMsgReceiptSettings(enable: enable, clearOverrides: clearOverrides)
                    try await apiSetUserGroupReceipts(currentUser.userId, userMsgReceiptSettings: userMsgReceiptSettings)
                    privacyDeliveryReceiptsSet.set(true)
                    await MainActor.run {
                        var updatedUser = currentUser
                        updatedUser.sendRcptsSmallGroups = enable
                        m.updateUser(updatedUser)
                        if clearOverrides {
                            m.chats.forEach { chat in
                                if var groupInfo = chat.chatInfo.groupInfo {
                                    let sendRcpts = groupInfo.chatSettings.sendRcpts
                                    if sendRcpts != nil && sendRcpts != enable {
                                        groupInfo.chatSettings.sendRcpts = nil
                                        m.updateGroup(groupInfo)
                                    }
                                }
                            }
                        }
                    }
                }
            } catch let error {
                alert = .error(title: "Error setting delivery receipts!", error: "Error: \(responseError(error))")
            }
        }
    }

    private func setAutoAcceptGrpDirectInvs(_ enable: Bool) {
        Task {
            do {
                if let currentUser = m.currentUser {
                    try await apiSetUserAutoAcceptMemberContacts(currentUser.userId, enable: enable)
                    await MainActor.run {
                        var updatedUser = currentUser
                        updatedUser.autoAcceptMemberContacts = enable
                        m.updateUser(updatedUser)
                    }
                }
            } catch let error {
                alert = .error(title: "Error setting auto-accept", error: "Error: \(responseError(error))")
            }
        }
    }

    private func simplexLockRow(_ value: LocalizedStringKey) -> some View {
        HStack {
            Text("App Lock")
            Spacer()
            Text(value)
        }
    }
}

enum LAMode: String, Identifiable, CaseIterable {
    case system
    case passcode

    public var id: Self { self }

    var text: LocalizedStringKey {
        switch self {
        case .system: return "System"
        case .passcode: return "Passcode"
        }
    }
}

struct SimplexLockView: View {
    @Binding var prefPerformLA: Bool
    @Binding var currentLAMode: LAMode
    @EnvironmentObject var m: ChatModel
    @EnvironmentObject var theme: AppTheme
    @EnvironmentObject var plusEntitlements: XauXatPlusEntitlements
    @AppStorage(DEFAULT_LA_NOTICE_SHOWN) private var prefLANoticeShown = false
    @State private var laMode: LAMode = privacyLocalAuthModeDefault.get()
    @AppStorage(DEFAULT_LA_LOCK_DELAY) private var laLockDelay = 0
    @AppStorage(XauXatPINKeypadSession.shufflePreferenceKey) private var shufflePIN = false
    @State private var performLA: Bool = UserDefaults.standard.bool(forKey: DEFAULT_PERFORM_LA)
    @AppStorage(DEFAULT_LA_SELF_DESTRUCT) private var selfDestruct = false
    @State private var currentSelfDestruct: Bool = UserDefaults.standard.bool(forKey: DEFAULT_LA_SELF_DESTRUCT)
    @AppStorage(DEFAULT_LA_DESTROY_AFTER_FAILED_ATTEMPTS) private var destroyAfterFailedAttempts = false
    @AppStorage(DEFAULT_LA_DECOY_DISPLAY_NAME) private var decoyDisplayName = "Alex"
    @AppStorage(GROUP_DEFAULT_ALLOW_SHARE_EXTENSION, store: groupDefaults) private var allowShareExtension = false
    @State private var performLAToggleReset = false
    @State private var performLAModeReset = false
    @State private var performLASelfDestructReset = false
    @State private var showPasswordAction: PasswordAction? = nil
    @State private var showChangePassword = false
    @State private var decoyEnabled = kcDecoyPassword.get() != nil
    @State private var continuingDuressSetup = false
    @State private var vaultNeedsAppPIN = true
    @State private var conversationNeedsAppPIN = true
    @State private var archiveNeedsAppPIN = true
    private var requiresPINMode: Bool {
        decoyEnabled || vaultNeedsAppPIN || conversationNeedsAppPIN || archiveNeedsAppPIN
    }
    @State var laAlert: LASettingViewAlert? = nil

    enum LASettingViewAlert: Identifiable {
        case laTurnedOnAlert
        case laFailedAlert
        case laUnavailableInstructionAlert
        case laUnavailableTurningOffAlert
        case laPasscodeSetAlert
        case laPasscodeChangedAlert
        case laSelfDestructPasscodeSetAlert
        case laSelfDestructPasscodeChangedAlert
        case laPasscodeNotChangedAlert
        case decoyPasscodeSetAlert
        case decoyPasscodeChangedAlert
        case removeDecoyConfirmation
        case decoyRemovedAlert
        case enableFailedAttemptDestruction

        var id: Self { self }
    }

    enum PasswordAction: Identifiable {
        case enableAuth
        case toggleMode
        case changePasscode
        case enableSelfDestruct
        case changeSelfDestructPasscode
        case selfDestructInfo
        case enableDecoy
        case changeDecoyPasscode

        var id: Self { self }
    }

    let laDelays: [Int] = [0, 30, 60, 180, 600]

    func laDelayText(_ t: Int) -> LocalizedStringKey {
        let m = t / 60
        let s = t % 60
        return t == 0
            ? "Immediately"
            : m == 0 || s != 0
            ? "\(s) seconds" // there are no options where both minutes and seconds are needed
            : "\(m) minutes"
    }

    var body: some View {
        XauXatSettingsPage {
            XauXatSettingsSection {
                Toggle("Enable lock", isOn: $performLA)
                    .disabled(requiresPINMode)
                    .xauXatSettingsField()
                XauXatSettingsDivider()
                HStack {
                    Text("Lock mode")
                    Spacer()
                    Picker("Lock mode", selection: $laMode) {
                        ForEach(LAMode.allCases) { mode in
                            Text(mode.text)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                .xauXatSettingsField()
                .disabled(requiresPINMode)
                if performLA {
                    XauXatSettingsDivider()
                    HStack {
                        Text("Lock after")
                        Spacer()
                        Picker("Lock after", selection: $laLockDelay) {
                            let delays = laDelays.contains(laLockDelay) ? laDelays : [laLockDelay] + laDelays
                            ForEach(delays, id: \.self) { t in
                                Text(laDelayText(t))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    }
                    .xauXatSettingsField()
                }
                if performLA && showChangePassword && laMode == .passcode {
                    XauXatSettingsDivider()
                    Button("Change passcode") { changeLAPassword() }
                        .accessibilityIdentifier("xauxat.settings.changeAppPIN")
                        .buttonStyle(XauXatSettingsActionStyle())
                } else if !performLA || laMode == .system {
                    XauXatSettingsDivider()
                    Button("Set app PIN") {
                        if performLA {
                            // The existing mode change authenticates the device owner first.
                            laMode = .passcode
                        } else {
                            showPasswordAction = .enableAuth
                        }
                    }
                    .disabled(requiresPINMode)
                    .accessibilityIdentifier("xauxat.settings.setAppPIN")
                    .buttonStyle(XauXatSettingsActionStyle())
                }
            } footer: {
                Text("Changing this PIN updates everything that uses the app PIN. Separate PINs stay the same.")
                if archiveNeedsAppPIN {
                    Text("Set a separate PIN for hidden groups before changing the lock mode.")
                }
                if conversationNeedsAppPIN {
                    Text("Remove conversation locks that use the app PIN before changing the lock mode.")
                }
            }

            if plusEntitlements.isAuthorized(for: .scrambledPIN) {
                XauXatSettingsSection {
                    Toggle("Shuffle PIN keypad", isOn: $shufflePIN)
                        .xauXatSettingsField()
                        .accessibilityIdentifier("xauxat.settings.shufflePIN")
                } footer: {
                    Text("Each PIN entry opens with the digits in a random order.")
                }
            }

            VaultLockSection(needsAppPIN: vaultNeedsAppPIN)

            if performLA && laMode == .passcode {
                XauXatSettingsSection {
                    if plusEntitlements.isAuthorized(for: .duressPIN) {
                        Toggle("Erase all XauXat data on this device", isOn: destroyAfterFailedAttemptsBinding)
                            .xauXatSettingsField()
                    } else {
                        NavigationLink {
                            XauXatPlusView()
                                .navigationTitle("XauXat Plus")
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            XauXatPlusLockedLabel(title: "Erase all XauXat data on this device", systemImage: "exclamationmark.shield")
                                .xauXatSettingsField()
                        }
                    }
                } header: {
                    Text("After 3 incorrect app PINs")
                } footer: {
                    if XauXatPINFailurePolicy.appUnlock(
                        eraseRequested: destroyAfterFailedAttempts,
                        eraseAllowed: plusEntitlements.isAuthorized(for: .duressPIN)
                    ) == .destroy {
                        Text("Erasing is on. The third incorrect PIN permanently destroys all local encryption keys, including those for the decoy profile. This cannot be undone.")
                    } else {
                        Text("By default, XauXat blocks PIN entry for 1 hour and keeps your data.")
                    }
                }
            }

            if performLA {
                XauXatSettingsSection {
                    Toggle("Allow sharing with App Lock enabled", isOn: $allowShareExtension)
                        .xauXatSettingsField()
                } header: {
                    Text("Share from other apps")
                } footer: {
                    Text("Turning this off blocks sharing even when XauXat is unlocked.")
                    Text("When enabled, anyone using this iPhone can choose a conversation and send text, links, photos or files from the iOS share sheet without unlocking XauXat. Hidden and locked chats stay out of the list.")
                }
            }

            if performLA && laMode == .passcode {
                if xauXatStorageScope() == .primary {
                    if decoyEnabled || plusEntitlements.isAuthorized(for: .decoyPIN) {
                        XauXatSettingsSection {
                            TextField("Decoy profile display name", text: $decoyDisplayName)
                                .disabled(hasDecoyDatabase())
                                .xauXatSettingsField()
                            if decoyEnabled {
                                XauXatSettingsDivider()
                                Button("Change decoy PIN") {
                                    changeDecoyPassword()
                                }
                                .buttonStyle(XauXatSettingsActionStyle())
                                XauXatSettingsDivider()
                                Button("Remove decoy environment", role: .destructive) {
                                    laAlert = .removeDecoyConfirmation
                                }
                                .buttonStyle(XauXatSettingsActionStyle())
                            } else {
                                XauXatSettingsDivider()
                                Button("Set up decoy PIN") {
                                    showPasswordAction = .enableDecoy
                                }
                                .buttonStyle(XauXatSettingsActionStyle())
                            }
                        } header: {
                            Text("Decoy environment")
                        } footer: {
                            Text("Entering this PIN at app unlock opens a separate local profile. While it is configured, app unlock always uses PIN entry so biometrics cannot select the real environment.")
                        }
                    } else {
                        XauXatSettingsSection {
                            NavigationLink {
                                XauXatPlusView()
                                    .navigationTitle("XauXat Plus")
                                    .navigationBarTitleDisplayMode(.inline)
                            } label: {
                                XauXatPlusLockedLabel(title: "Set up decoy PIN", systemImage: "person.crop.circle.badge.questionmark")
                                    .xauXatSettingsField()
                            }
                        } header: {
                            Text("Decoy environment")
                        } footer: {
                            Text("Open XauXat Plus to use an alternate PIN that opens a separate local profile.")
                        }
                    }
                }

                if xauXatStorageScope() == .primary {
                    if currentSelfDestruct || plusEntitlements.isAuthorized(for: .duressPIN) {
                        XauXatSettingsSection {
                            Toggle(isOn: $selfDestruct) {
                                HStack(spacing: 6) {
                                    Text("Enable Duress PIN")
                                    Image(systemName: "info.circle")
                                        .foregroundColor(theme.colors.primary)
                                        .font(.system(size: 14))
                                }
                                .onTapGesture {
                                    showPasswordAction = .selfDestructInfo
                                }
                            }
                            .disabled(!decoyEnabled && !selfDestruct)
                            .xauXatSettingsField()
                            if selfDestruct {
                                XauXatSettingsDivider()
                                Button("Change Duress PIN") {
                                    changeSelfDestructPassword()
                                }
                                .buttonStyle(XauXatSettingsActionStyle())
                            }
                        } header: {
                            Text("Duress PIN")
                        } footer: {
                            Text("Entering this PIN deletes the main environment, makes the current decoy your main environment and creates an empty decoy. The Duress PIN then switches off. Set up a decoy PIN first.")
                        }
                    } else {
                        XauXatSettingsSection {
                            NavigationLink {
                                XauXatPlusView()
                                    .navigationTitle("XauXat Plus")
                                    .navigationBarTitleDisplayMode(.inline)
                            } label: {
                                XauXatPlusLockedLabel(title: "Enable Duress PIN", systemImage: "exclamationmark.shield")
                                    .xauXatSettingsField()
                            }
                        } header: {
                            Text("Duress PIN")
                        } footer: {
                            Text("Open XauXat Plus to configure a PIN that destroys the selected encryption keys under coercion.")
                        }
                    }
                }
            }
        }
        .onChange(of: performLA) { performLAToggle in
            appLocalAuthEnabledGroupDefault.set(performLAToggle)
            prefLANoticeShown = true
            if performLAToggleReset {
                performLAToggleReset = false
            } else if performLAToggle {
                switch currentLAMode {
                case .system:
                    enableLA()
                case .passcode:
                    resetLA()
                    showPasswordAction = .enableAuth
                }
            } else {
                disableLA()
            }
        }
        .onChange(of: laMode) { _ in
            if performLAModeReset {
                performLAModeReset = false
            } else if prefPerformLA {
                toggleLAMode()
            } else {
                updateLAMode()
            }
        }
        .onChange(of: selfDestruct) { _ in
            if performLASelfDestructReset {
                performLASelfDestructReset = false
            } else if !selfDestruct && kcSelfDestructPassword.get() == nil {
                currentSelfDestruct = false
            } else if prefPerformLA {
                toggleSelfDestruct()
            }
        }
        .alert(item: $laAlert) { alertItem in
            switch alertItem {
            case .laTurnedOnAlert: return laTurnedOnAlert()
            case .laFailedAlert: return laFailedAlert()
            case .laUnavailableInstructionAlert: return laUnavailableInstructionAlert()
            case .laUnavailableTurningOffAlert: return laUnavailableTurningOffAlert()
            case .laPasscodeSetAlert: return passcodeAlert("Passcode set!")
            case .laPasscodeChangedAlert: return passcodeAlert("Passcode changed!")
            case .laSelfDestructPasscodeSetAlert: return selfDestructPasscodeAlert("Duress PIN enabled!")
            case .laSelfDestructPasscodeChangedAlert: return selfDestructPasscodeAlert("Duress PIN changed!")
            case .laPasscodeNotChangedAlert: return mkAlert(title: "Passcode not changed!")
            case .decoyPasscodeSetAlert: return passcodeAlert("Decoy PIN set!")
            case .decoyPasscodeChangedAlert: return passcodeAlert("Decoy PIN changed!")
            case .removeDecoyConfirmation:
                return Alert(
                    title: Text("Remove decoy environment?"),
                    message: Text("The separate decoy profile, its conversations and local files will be permanently deleted. Your main environment is not affected."),
                    primaryButton: .destructive(Text("Remove")) { removeDecoy() },
                    secondaryButton: .cancel()
                )
            case .decoyRemovedAlert: return mkAlert(title: "Decoy environment removed")
            case .enableFailedAttemptDestruction:
                return Alert(
                    title: Text("Destroy all data after 3 failed PINs?"),
                    message: Text("The third incorrect PIN will permanently destroy every local encryption key, including any decoy environment. XauXat cannot recover the data."),
                    primaryButton: .destructive(Text("Enable automatic erasure")) {
                        guard performLA, laMode == .passcode, plusEntitlements.isAuthorized(for: .duressPIN) else { return }
                        destroyAfterFailedAttempts = true
                    },
                    secondaryButton: .cancel()
                )
            }
        }
        .sheet(item: $showPasswordAction) { a in
            switch a {
            case .enableAuth:
                SetAppPasscodeView {
                    m.contentViewAccessAuthenticated = true
                    laLockDelay = 0
                    if laMode != .passcode {
                        performLAModeReset = true
                        laMode = .passcode
                        updateLAMode()
                    }
                    if performLA { prefPerformLA = true }
                    else { resetLAEnabled(true) }
                    showChangePassword = true
                    showLAAlert(.laPasscodeSetAlert)
                } cancel: {
                    if performLA { resetLAEnabled(false) }
                }
            case .toggleMode:
                SetAppPasscodeView {
                    laLockDelay = 0
                    updateLAMode()
                    showChangePassword = true
                    showLAAlert(.laPasscodeSetAlert)
                } cancel: {
                    revertLAMode()
                }
            case .changePasscode:
                SetAppPasscodeView {
                    showLAAlert(.laPasscodeChangedAlert)
                } cancel: {
                    showLAAlert(.laPasscodeNotChangedAlert)
                }
            case .enableSelfDestruct:
                SetAppPasscodeView(
                    passcodeKeychain: kcSelfDestructPassword,
                    prohibitedPasscodeKeychain: kcAppPassword,
                    additionalProhibitedPasscodeKeychains: [kcDecoyPassword],
                    title: "Set passcode",
                    reason: NSLocalizedString("Enable Duress PIN", comment: "set passcode view")
                ) {
                    updateSelfDestruct()
                    showLAAlert(.laSelfDestructPasscodeSetAlert)
                } cancel: {
                    revertSelfDestruct()
                }
            case .changeSelfDestructPasscode:
                SetAppPasscodeView(
                    passcodeKeychain: kcSelfDestructPassword,
                    prohibitedPasscodeKeychain: kcAppPassword,
                    additionalProhibitedPasscodeKeychains: [kcDecoyPassword],
                    reason: NSLocalizedString("Change Duress PIN", comment: "set passcode view")
                ) {
                    showLAAlert(.laSelfDestructPasscodeChangedAlert)
                } cancel: {
                    showLAAlert(.laPasscodeNotChangedAlert)
                }
            case .selfDestructInfo:
                selfDestructInfoView()
            case .enableDecoy:
                SetAppPasscodeView(
                    passcodeKeychain: kcDecoyPassword,
                    prohibitedPasscodeKeychain: kcAppPassword,
                    additionalProhibitedPasscodeKeychains: [kcSelfDestructPassword],
                    title: "Set decoy PIN",
                    reason: NSLocalizedString("Create a separate decoy environment", comment: "set passcode view")
                ) {
                    decoyEnabled = true
                    showLAAlert(.decoyPasscodeSetAlert)
                } cancel: {}
            case .changeDecoyPasscode:
                SetAppPasscodeView(
                    passcodeKeychain: kcDecoyPassword,
                    prohibitedPasscodeKeychain: kcAppPassword,
                    additionalProhibitedPasscodeKeychains: [kcSelfDestructPassword],
                    title: "New decoy PIN",
                    reason: NSLocalizedString("Change decoy PIN", comment: "set passcode view")
                ) {
                    showLAAlert(.decoyPasscodeChangedAlert)
                } cancel: {
                    showLAAlert(.laPasscodeNotChangedAlert)
                }
            }
        }
        .onChange(of: m.vaultPINRequest?.id) { _ in vaultNeedsAppPIN = m.vaultNeedsAppPIN }
        .onChange(of: m.currentUser?.userId) { _ in vaultNeedsAppPIN = m.vaultNeedsAppPIN }
        .onAppear {
            vaultNeedsAppPIN = m.vaultNeedsAppPIN
            archiveNeedsAppPIN = (try? xauXatArchivePINsContain(where: VaultPINRecord.usesAppPIN)) ?? true
            conversationNeedsAppPIN = (try? xauXatConversationLocks().values.contains { data in
                guard !data.isEmpty else { return false }
                return try VaultPINRecord.usesAppPIN(data)
            }) ?? true
            showChangePassword = prefPerformLA && currentLAMode == .passcode
            decoyEnabled = kcDecoyPassword.get() != nil
            if kcSelfDestructPassword.get() == nil { selfDestruct = false }
        }
        .onDisappear() {
            m.laRequest = nil
        }
    }

    private func selfDestructInfoView() -> some View {
        VStack(alignment: .leading) {
            Text("Duress PIN")
                .font(.largeTitle)
                .bold()
                .padding(.vertical)
            ScrollView {
                VStack(alignment: .leading) {
                    Group {
                        Text("Use this only if you understand that recovery is impossible. When the Duress PIN is entered at app unlock:")
                        VStack(spacing: 8) {
                            textListItem("1.", "Your main environment and its encryption key are deleted permanently.")
                            textListItem("2.", "There is no confirmation on the lock screen and the action cannot be undone.")
                            textListItem("3.", "XauXat has no automatic iCloud backup. Only an export you created earlier could contain a separate copy.")
                            textListItem("4.", "Your current decoy becomes the main environment with its conversations and files intact. An empty decoy is created.")
                            textListItem("5.", "This PIN becomes your main PIN. Your decoy PIN opens the empty decoy. The Duress PIN switches off until you enable it again.")
                        }
                    }
                    .padding(.bottom)
                    if selfDestruct && kcSelfDestructPassword.get() == nil {
                        Button("I understand, set Duress PIN") {
                            continuingDuressSetup = true
                            showPasswordAction = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                showPasswordAction = .enableSelfDestruct
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Cancel") {
                            revertSelfDestruct()
                            showPasswordAction = nil
                        }
                        .padding(.top, 4)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
        .onDisappear {
            if selfDestruct && kcSelfDestructPassword.get() == nil && !continuingDuressSetup {
                revertSelfDestruct()
            }
        }
    }

    private func  showLAAlert(_ a: LASettingViewAlert) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            laAlert = a
        }
    }

    private func toggleLAMode() {
        authenticate(reason: NSLocalizedString("Change lock mode", comment: "authentication reason")) { laResult in
            switch laResult {
            case .failed:
                revertLAMode()
                laAlert = .laFailedAlert
            case .success:
                switch laMode {
                case .system:
                    updateLAMode()
                    authenticate(reason: NSLocalizedString("Enable App Lock", comment: "authentication reason")) { laResult in
                        switch laResult {
                        case .success:
                            _ = kcAppPassword.remove()
                            resetSelfDestruct()
                            laAlert = .laTurnedOnAlert
                        case .failed, .unavailable:
                            currentLAMode = .passcode
                            privacyLocalAuthModeDefault.set(.passcode)
                            revertLAMode()
                            laAlert = .laFailedAlert
                        }
                    }
                case .passcode:
                    showPasswordAction = .toggleMode
                }
            case .unavailable:
                disableUnavailableLA()
            }
        }
    }

    private func toggleSelfDestruct() {
        if selfDestruct && !plusEntitlements.isAuthorized(for: .duressPIN) {
            revertSelfDestruct()
            return
        }
        authenticate(reason: NSLocalizedString("Change Duress PIN mode", comment: "authentication reason")) { laResult in
            switch laResult {
            case .failed:
                revertSelfDestruct()
                laAlert = .laFailedAlert
            case .success:
                if selfDestruct {
                    continuingDuressSetup = false
                    showPasswordAction = .selfDestructInfo
                } else {
                    resetSelfDestruct()
                }
            case .unavailable:
                disableUnavailableLA()
            }
        }
    }

    private func changeLAPassword() {
        authenticate(title: "Current Passcode", reason: NSLocalizedString("Change passcode", comment: "authentication reason")) { laResult in
            switch laResult {
            case .failed: laAlert = .laFailedAlert
            case .success: showPasswordAction = .changePasscode
            case .unavailable: laAlert = .laUnavailableInstructionAlert
            }
        }
    }

    private func changeSelfDestructPassword() {
        authenticate(reason: NSLocalizedString("Change Duress PIN", comment: "authentication reason")) { laResult in
            switch laResult {
            case .failed: laAlert = .laFailedAlert
            case .success: showPasswordAction = .changeSelfDestructPasscode
            case .unavailable: disableUnavailableLA()
            }
        }
    }

    private func changeDecoyPassword() {
        authenticate(reason: NSLocalizedString("Change decoy PIN", comment: "authentication reason")) { laResult in
            switch laResult {
            case .failed: laAlert = .laFailedAlert
            case .success: showPasswordAction = .changeDecoyPasscode
            case .unavailable: disableUnavailableLA()
            }
        }
    }

    private func removeDecoy() {
        authenticate(reason: NSLocalizedString("Remove decoy environment", comment: "authentication reason")) { laResult in
            switch laResult {
            case .failed:
                laAlert = .laFailedAlert
            case .success:
                deleteDecoyStorage()
                _ = kcDecoyPassword.remove()
                decoyEnabled = false
                decoyDisplayName = "Alex"
                resetSelfDestruct()
                showLAAlert(.decoyRemovedAlert)
            case .unavailable:
                laAlert = .laUnavailableInstructionAlert
            }
        }
    }

    private func enableLA() {
        resetLA()
        authenticate(reason: NSLocalizedString("Enable App Lock", comment: "authentication reason")) { laResult in
            switch laResult {
            case .success:
                m.contentViewAccessAuthenticated = true
                prefPerformLA = true
                laAlert = .laTurnedOnAlert
            case .failed:
                resetLAEnabled(false)
                laAlert = .laFailedAlert
            case .unavailable:
                disableUnavailableLA()
            }
        }
    }

    private func disableUnavailableLA() {
        resetLAEnabled(false)
        laMode = .system
        updateLAMode()
        laAlert = .laUnavailableInstructionAlert
    }

    private func disableLA() {
        authenticate(reason: NSLocalizedString("Disable App Lock", comment: "authentication reason")) { laResult in
            switch (laResult) {
            case .success:
                prefPerformLA = false
                resetLA()
            case .failed:
                resetLAEnabled(true)
                laAlert = .laFailedAlert
            case .unavailable:
                prefPerformLA = false
                laAlert = .laUnavailableTurningOffAlert
            }
        }
    }

    private func resetLA() {
        _ = kcAppPassword.remove()
        XauXatPINAttemptStore.shared.reset()
        destroyAfterFailedAttempts = false
        laLockDelay = 0
        showChangePassword = false
        resetSelfDestruct()
    }

    private var destroyAfterFailedAttemptsBinding: Binding<Bool> {
        Binding(
            get: { destroyAfterFailedAttempts },
            set: { enabled in
                if enabled {
                    laAlert = .enableFailedAttemptDestruction
                } else {
                    destroyAfterFailedAttempts = false
                }
            }
        )
    }

    private func resetLAEnabled(_ onOff: Bool) {
        prefPerformLA = onOff
        performLAToggleReset = true
        withAnimation { performLA = onOff }
    }

    private func revertLAMode() {
        performLAModeReset = true
        withAnimation { laMode = currentLAMode }
    }

    private func updateLAMode() {
        currentLAMode = laMode
        privacyLocalAuthModeDefault.set(laMode)
    }

    private func resetSelfDestruct() {
        _ = kcSelfDestructPassword.remove()
        selfDestruct = false
        UserDefaults.standard.removeObject(forKey: DEFAULT_LA_DURESS_SCOPE)
        UserDefaults.standard.removeObject(forKey: DEFAULT_LA_SELF_DESTRUCT_DISPLAY_NAME)
        updateSelfDestruct()
    }

    private func revertSelfDestruct() {
        performLASelfDestructReset = true
        withAnimation { selfDestruct = currentSelfDestruct }
    }

    private func updateSelfDestruct() {
        UserDefaults.standard.set(selfDestruct, forKey: DEFAULT_LA_SELF_DESTRUCT)
        currentSelfDestruct = selfDestruct
    }

    private func passcodeAlert(_ title: LocalizedStringKey) -> Alert {
        mkAlert(title: title, message: "Please remember or store it securely - there is no way to recover a lost passcode!")
    }

    private func selfDestructPasscodeAlert(_ title: LocalizedStringKey) -> Alert {
        mkAlert(title: title, message: "Entering this PIN permanently deletes your main environment, promotes the decoy and creates an empty decoy without confirmation. This PIN then becomes your main PIN and the Duress PIN switches off.")
    }
}

struct PrivacySettings_Previews: PreviewProvider {
    static var previews: some View {
        PrivacySettings()
    }
}
