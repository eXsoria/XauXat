//
//  ChatInfoView.swift
//  SimpleX
//
//  Created by Evgeny Poberezkin on 05/02/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/client/chat-view.md

import SwiftUI
@preconcurrency import SimpleXChat

func infoRow(_ title: LocalizedStringKey, _ value: String) -> some View {
    HStack {
        Text(title)
        Spacer()
        Text(value)
            .foregroundStyle(.secondary)
    }
}

func infoRow(_ title: Text, _ value: String) -> some View {
    HStack {
        title
        Spacer()
        Text(value)
            .foregroundStyle(.secondary)
    }
}

func localizedInfoRow(_ title: LocalizedStringKey, _ value: LocalizedStringKey) -> some View {
    HStack {
        Text(title)
        Spacer()
        Text(value)
            .foregroundStyle(.secondary)
    }
}

struct XauXatConversationLockButton: View {
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    let chatID: ChatId
    @State private var locked: Bool

    init(chatID: ChatId) {
        self.chatID = chatID
        _locked = State(initialValue: xauXatIsChatLocked(chatID))
    }

    var body: some View {
        if plusEntitlements.isAuthorized(for: .conversationLock) {
            Button {
                authenticate(
                    title: locked ? "Unlock conversation" : "Lock conversation",
                    reason: NSLocalizedString("Authenticate to change conversation protection", comment: "conversation lock")
                ) { result in
                    guard case .success = result else { return }
                    let next = !locked
                    if xauXatSetChatLocked(chatID, locked: next) {
                        locked = next
                        if next {
                            dismissAllSheets(animated: false) {
                                ChatModel.shared.chatId = nil
                            }
                        }
                    }
                }
            } label: {
                Label(locked ? "Remove conversation lock" : "Lock conversation", systemImage: locked ? "lock.open" : "lock")
            }
        } else {
            NavigationLink {
                XauXatPlusView()
                    .navigationTitle("XauXat Plus")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                XauXatPlusLockedLabel(title: "Lock conversation", systemImage: "lock")
            }
        }
    }
}

struct XauXatHiddenChatButton: View {
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    let chatID: ChatId
    @State private var hidden: Bool

    init(chatID: ChatId) {
        self.chatID = chatID
        _hidden = State(initialValue: xauXatIsChatHidden(chatID))
    }

    var body: some View {
        if plusEntitlements.isAuthorized(for: .hiddenChats) {
            Button {
                authenticate(
                    title: hidden ? "Show conversation" : "Hide conversation",
                    reason: NSLocalizedString("Authenticate to change conversation visibility", comment: "hidden conversation")
                ) { result in
                    guard case .success = result else { return }
                    let next = !hidden
                    if ChatModel.shared.setXauXatChatHidden(chatID, hidden: next) {
                        hidden = next
                        if next {
                            dismissAllSheets(animated: false)
                        }
                    }
                }
            } label: {
                Label(hidden ? "Show conversation" : "Hide conversation", systemImage: hidden ? "eye" : "eye.slash")
            }
        } else {
            NavigationLink {
                XauXatPlusView()
                    .navigationTitle("XauXat Plus")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                XauXatPlusLockedLabel(title: "Hide conversation", systemImage: "eye.slash")
            }
        }
    }
}

@ViewBuilder func smpServers(_ title: LocalizedStringKey, _ servers: [String], _ secondaryColor: Color) -> some View {
    if servers.count > 0 {
        HStack {
            Text(title).frame(width: 120, alignment: .leading)
            Button(serverHost(servers[0])) {
                UIPasteboard.general.string = servers.joined(separator: ";")
            }
            .foregroundColor(secondaryColor)
            .lineLimit(1)
        }
    }
}

func serverHost(_ s: String) -> String {
    if let i = s.range(of: "@")?.lowerBound {
        return String(s[i...].dropFirst())
    } else {
        return s
    }
}

enum SendReceipts: Identifiable, Hashable {
    case yes
    case no
    case userDefault(Bool)

    var id: Self { self }

    var text: LocalizedStringKey {
        switch self {
        case .yes: return "yes"
        case .no: return "no"
        case let .userDefault(on): return on ? "default (yes)" : "default (no)"
        }
    }

    func bool() -> Bool? {
        switch self {
        case .yes: return true
        case .no: return false
        case .userDefault: return nil
        }
    }

    static func fromBool(_ enable: Bool?, userDefault def: Bool) -> SendReceipts {
        if let enable = enable {
            return enable ? .yes : .no
        }
        return .userDefault(def)
    }
}

// Spec: spec/client/chat-view.md#ChatInfoView
struct ChatInfoView: View {
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject var theme: AppTheme
    @Environment(\.dismiss) var dismiss: DismissAction
    @ObservedObject var chat: Chat
    @State var contact: Contact
    @State var localAlias: String
    @State var featuresAllowed: ContactFeaturesAllowed
    @State var currentFeaturesAllowed: ContactFeaturesAllowed
    var onSearch: () -> Void
    var retentionQuery = ChatRetentionQuery()
    @State private var connectionStats: ConnectionStats? = nil
    @State private var customUserProfile: Profile? = nil
    @State private var connectionCode: String? = nil
    @FocusState private var aliasTextFieldFocused: Bool
    @State private var alert: ChatInfoViewAlert? = nil
    @State private var safetyReport: XauXatSafetyReport? = nil
    @State private var actionSheet: SomeActionSheet? = nil
    @State private var sheet: SomeSheet<AnyView>? = nil
    @State private var showConnectContactViaAddressDialog = false
    @State private var sendReceipts = SendReceipts.userDefault(true)
    @State private var sendReceiptsUserDefault = true
    @State private var progressIndicator = false
    @AppStorage(DEFAULT_DEVELOPER_TOOLS) private var developerTools = false

    enum ChatInfoViewAlert: Identifiable {
        case clearChatAlert
        case blockContactAlert
        case subStatusAlert(status: SubscriptionStatus)
        case switchAddressAlert
        case abortSwitchAddressAlert
        case syncConnectionForceAlert
        case queueInfo(info: String)
        case someAlert(alert: SomeAlert)
        case error(title: LocalizedStringKey, error: LocalizedStringKey?)

        var id: String {
            switch self {
            case .clearChatAlert: return "clearChatAlert"
            case .blockContactAlert: return "blockContactAlert"
            case let .subStatusAlert(status): return "subStatusAlert \(status)"
            case .switchAddressAlert: return "switchAddressAlert"
            case .abortSwitchAddressAlert: return "abortSwitchAddressAlert"
            case .syncConnectionForceAlert: return "syncConnectionForceAlert"
            case let .queueInfo(info): return "queueInfo \(info)"
            case let .someAlert(alert): return "chatInfoSomeAlert \(alert.id)"
            case let .error(title, _): return "error \(title)"
            }
        }
    }

    var body: some View {
        NavigationView {
            ZStack {
                List {
                    contactInfoHeader()
                        .listRowBackground(Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            aliasTextFieldFocused = false
                        }

                    localAliasTextEdit()
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .padding(.bottom, 18)

                    GeometryReader { g in
                        HStack(alignment: .center, spacing: 8) {
                            let actionCount: CGFloat = chat.chatInfo.nextNtfMode == nil ? 2 : 3
                            let buttonWidth = g.size.width / actionCount
                            searchButton(width: buttonWidth)
                            AudioCallButton(chat: chat, contact: contact, connectionStats: $connectionStats, width: buttonWidth) { alert = .someAlert(alert: $0) }
                            if let nextNtfMode = chat.chatInfo.nextNtfMode {
                                muteButton(width: buttonWidth, nextNtfMode: nextNtfMode)
                            }
                        }
                    }
                    .padding(.trailing)
                    .frame(maxWidth: .infinity)
                    .frame(height: infoViewActionButtonHeight)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 8))

                    if let customUserProfile = customUserProfile {
                        Section(header: Text("Incognito").foregroundColor(theme.colors.secondary)) {
                            HStack {
                                Text("Your random profile")
                                Spacer()
                                Text(customUserProfile.chatViewName)
                                    .foregroundStyle(.brown)
                            }
                        }
                    }

                    Section {
                        if let code = connectionCode { verifyCodeButton(code) }
                        contactPreferencesButton()
                        sendReceiptsOption()
                        if let connStats = connectionStats,
                           connStats.ratchetSyncAllowed {
                            synchronizeConnectionButton()
                        }
                        // } else if developerTools {
                        //     synchronizeConnectionButtonForce()
                        // }

                        NavigationLink {
                            ChatWallpaperEditorSheet(chat: chat)
                        } label: {
                            Label("Chat theme", systemImage: "photo")
                        }
                        //                    } else if developerTools {
                        //                        synchronizeConnectionButtonForce()
                        //                    }
                    }
                    .disabled(!contact.ready || !contact.active)

                    Section {
                        XauXatConversationLockButton(chatID: chat.id)
                    } footer: {
                        Text("Locked conversations hide message previews and require the authentication mode selected in App Lock.")
                    }

                    Section {
                        XauXatHiddenChatButton(chatID: chat.id)
                    } footer: {
                        Text("Hidden conversations are removed from lists, search, sharing destinations and notification badges.")
                    }

                    Section {
                        ChatTTLOption(chat: chat, progressIndicator: $progressIndicator, retentionQuery: retentionQuery)
                    } footer: {
                        Text("Delete chat messages from your device.")
                    }

                    if let conn = contact.activeConn {
                        Section {
                            infoRow(Text(String("E2E encryption")), conn.connPQEnabled ? "Quantum resistant" : "Standard")
                        }
                    }

                    if contact.connectedViaCreatedOneTimeInvite {
                        Section {
                            infoRow("Status", "Used")
                        } header: {
                            Text("One-time invite")
                        } footer: {
                            Text("This contact consumed the invite. The link cannot be used again.")
                        }
                    }

                    if let contactLink = contact.contactLink {
                        Section {
                            SimpleXLinkQRCode(uri: contactLink)
                            Button {
                                showShareSheet(items: [simplexChatLink(contactLink)])
                            } label: {
                                Label("Share address", systemImage: "square.and.arrow.up")
                            }
                        } header: {
                            Text("Address")
                                .foregroundColor(theme.colors.secondary)
                        } footer: {
                            Text("You can share this address with your contacts to let them connect with **\(contact.displayName)**.")
                                .foregroundColor(theme.colors.secondary)
                        }
                    }

                    if contact.ready && contact.active {
                        Section(header: Text("Servers").foregroundColor(theme.colors.secondary)) {
                            if let chatSubStatus = chatModel.chatSubStatus {
                                SubStatusRow(status: chatSubStatus)
                                    .onTapGesture {
                                        alert = .subStatusAlert(status: chatSubStatus)
                                    }
                            }
                            if let connStats = connectionStats {
                                Button("Change receiving address") {
                                    alert = .switchAddressAlert
                                }
                                .disabled(
                                    connStats.rcvQueuesInfo.contains { $0.rcvSwitchStatus != nil }
                                    || connStats.ratchetSyncSendProhibited
                                )
                                if connStats.rcvQueuesInfo.contains(where: { $0.rcvSwitchStatus != nil }) {
                                    Button("Abort changing address") {
                                        alert = .abortSwitchAddressAlert
                                    }
                                    .disabled(
                                        connStats.rcvQueuesInfo.contains { $0.rcvSwitchStatus != nil && !$0.canAbortSwitch }
                                        || connStats.ratchetSyncSendProhibited
                                    )
                                }
                                smpServers("Receiving via", connStats.rcvQueuesInfo.map { $0.rcvServer }, theme.colors.secondary)
                                smpServers("Sending via", connStats.sndQueuesInfo.map { $0.sndServer }, theme.colors.secondary)
                            }
                        }
                    }

                    Section {
                        if contact.ready && contact.active {
                            reportContactButton()
                            blockContactButton()
                        }
                        clearChatButton()
                        deleteContactButton()
                    }

                    if developerTools {
                        Section(header: Text("For console").foregroundColor(theme.colors.secondary)) {
                            infoRow("Local name", chat.chatInfo.localDisplayName)
                            infoRow("Database ID", "\(chat.chatInfo.apiId)")
                            Button ("Debug delivery") {
                                Task {
                                    do {
                                        if let info = try await apiContactQueueInfo(chat.chatInfo.apiId) {
                                            await MainActor.run { alert = .queueInfo(info: queueInfoText(info)) }
                                        }
                                    } catch let e {
                                        logger.error("apiContactQueueInfo error: \(responseError(e))")
                                        await MainActor.run {
                                            showErrorAlert(e, NSLocalizedString("Error", comment: ""))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .modifier(ThemedBackground(grouped: true))
                .navigationBarHidden(true)
                .disabled(progressIndicator)
                .opacity(progressIndicator ? 0.6 : 1)

                if progressIndicator {
                    ProgressView().scaleEffect(2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            if let currentUser = chatModel.currentUser {
                sendReceiptsUserDefault = currentUser.sendRcptsContacts
            }
            sendReceipts = SendReceipts.fromBool(contact.chatSettings.sendRcpts, userDefault: sendReceiptsUserDefault)

            Task {
                do {
                    let (stats, profile) = try await apiContactInfo(chat.chatInfo.apiId)
                    let (ct, code) = try await apiGetContactCode(chat.chatInfo.apiId)
                    await MainActor.run {
                        connectionStats = stats
                        customUserProfile = profile
                        connectionCode = code
                        if contact.activeConn?.connectionCode != ct.activeConn?.connectionCode {
                            chat.chatInfo = .direct(contact: ct)
                        }
                    }
                } catch let error {
                    logger.error("apiContactInfo or apiGetContactCode error: \(responseError(error))")
                }
            }
        }
        .alert(item: $alert) { alertItem in
            switch(alertItem) {
            case .clearChatAlert: return clearChatAlert()
            case .blockContactAlert: return blockContactAlert()
            case let .subStatusAlert(status): return subStatusAlert(status)
            case .switchAddressAlert: return switchAddressAlert(switchContactAddress)
            case .abortSwitchAddressAlert: return abortSwitchAddressAlert(abortSwitchContactAddress)
            case .syncConnectionForceAlert:
                return syncConnectionForceAlert({
                    Task {
                        if let stats = await syncContactConnection(contact, force: true) {
                            connectionStats = stats
                            dismiss()
                        }
                    }
                })
            case let .queueInfo(info): return queueInfoAlert(info)
            case let .someAlert(a): return a.alert
            case let .error(title, error): return mkAlert(title: title, message: error)
            }
        }
        .actionSheet(item: $actionSheet) { $0.actionSheet }
        .sheet(item: $safetyReport) { report in
            NavigationView { XauXatSupportComposeView(report: report) }.navigationViewStyle(.stack)
        }
        .sheet(item: $sheet) {
            if #available(iOS 16.0, *) {
                $0.content
                    .presentationDetents([.fraction($0.fraction)])
            } else {
                $0.content
            }
        }
        .onDisappear {
            if currentFeaturesAllowed != featuresAllowed {
                showAlert(
                    title: NSLocalizedString("Save preferences?", comment: "alert title"),
                    buttonTitle: NSLocalizedString("Save and notify contact", comment: "alert button"),
                    buttonAction: { savePreferences() },
                    cancelButton: true
                )
            }
        }
    }

    private func contactInfoHeader() -> some View {
        VStack(spacing: 8) {
            let cInfo = chat.chatInfo
            ChatInfoImage(chat: chat, size: 192, color: Color(uiColor: .tertiarySystemFill))
                .padding(.vertical, 12)
            // show actual display name, alias can be edited in this view
            let displayName = contact.profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let fullName = cInfo.fullName.trimmingCharacters(in: .whitespacesAndNewlines)
            let badge = cInfo.nameBadge
            // the shield is smaller (.title2) than the name (.largeTitle), so on the shared baseline it
            // sits low; raise it by half the cap-height difference to center it with the capitals
            let shieldRaise = (UIFont.preferredFont(forTextStyle: .largeTitle).capHeight - UIFont.preferredFont(forTextStyle: .title2).capHeight) / 2
            let nameText = contact.verified
                ? Text(Image(systemName: "checkmark.shield")).foregroundColor(theme.colors.secondary).font(.title2).baselineOffset(shieldRaise) + textSpace + Text(displayName).font(.largeTitle)
                : Text(displayName).font(.largeTitle)
            NameWithBadge(nameText, badge, .largeTitle) { if let badge { showBadgeInfoAlert(displayName, badge) } }
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.bottom, 2)
            if fullName != "" && fullName != displayName && fullName != cInfo.displayName.trimmingCharacters(in: .whitespacesAndNewlines)  {
                Text(cInfo.fullName)
                    .font(.title2)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.bottom, 2)
            }
            contactSimplexNameView(contact) { contact = $0 }
            ProfileDescriptionView(shortDescr: cInfo.shortDescr, description: cInfo.profileDescription)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func localAliasTextEdit() -> some View {
        TextField("Set contact name…", text: $localAlias)
            .disableAutocorrection(true)
            .focused($aliasTextFieldFocused)
            .submitLabel(.done)
            .onChange(of: aliasTextFieldFocused) { focused in
                if !focused {
                    setContactAlias()
                }
            }
            .onSubmit {
                setContactAlias()
            }
            .multilineTextAlignment(.center)
            .foregroundColor(theme.colors.secondary)
    }

    private func setContactAlias() {
        Task {
            do {
                if let contact = try await apiSetContactAlias(contactId: chat.chatInfo.apiId, localAlias: localAlias) {
                    await MainActor.run {
                        chatModel.updateContact(contact)
                    }
                }
            } catch {
                logger.error("setContactAlias error: \(responseError(error))")
            }
        }
    }

    private func searchButton(width: CGFloat) -> some View {
        InfoViewButton(image: "magnifyingglass", title: "search", width: width) {
            dismiss()
            onSearch()
        }
        .disabled(!contact.ready || chat.chatItems.isEmpty)
    }

    private func muteButton(width: CGFloat, nextNtfMode: MsgFilter) -> some View {
        return InfoViewButton(
            image: nextNtfMode.iconFilled,
            title: "\(nextNtfMode.text(mentions: false))",
            width: width
        ) {
            toggleNotifications(chat, enableNtfs: nextNtfMode)
        }
        .disabled(!contact.ready || !contact.active)
    }

    private func verifyCodeButton(_ code: String) -> some View {
        NavigationLink {
            VerifyCodeView(
                displayName: contact.displayName,
                connectionCode: code,
                connectionVerified: contact.verified,
                verify: { code in
                    if let r = apiVerifyContact(chat.chatInfo.apiId, connectionCode: code) {
                        let (verified, existingCode) = r
                        contact.activeConn?.connectionCode = verified ? SecurityCode(securityCode: existingCode, verifiedAt: .now) : nil
                        connectionCode = existingCode
                        DispatchQueue.main.async {
                            chat.chatInfo = .direct(contact: contact)
                        }
                        return r
                    }
                    return nil
                }
            )
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle("Security code")
            .modifier(ThemedBackground(grouped: true))
        } label: {
            Label(
                contact.verified ? "View security code" : "Verify security code",
                systemImage: contact.verified ? "checkmark.shield" : "shield"
            )
        }
    }

    private func contactPreferencesButton() -> some View {
        NavigationLink {
            ContactPreferencesView(
                contact: $contact,
                featuresAllowed: $featuresAllowed,
                currentFeaturesAllowed: $currentFeaturesAllowed,
                savePreferences: savePreferences
            )
            .navigationBarTitle("Contact preferences")
            .modifier(ThemedBackground(grouped: true))
            .navigationBarTitleDisplayMode(.large)
        } label: {
            Label("Contact preferences", systemImage: "switch.2")
        }
    }

    private func sendReceiptsOption() -> some View {
        WrappedPicker(selection: $sendReceipts) {
            ForEach([.yes, .no, .userDefault(sendReceiptsUserDefault)]) { (opt: SendReceipts) in
                Text(opt.text)
            }
        } label: {
            Label("Send receipts", systemImage: "checkmark.message")
        }
        .onChange(of: sendReceipts) { _ in
            setSendReceipts()
        }
    }

    private func setSendReceipts() {
        var chatSettings = chat.chatInfo.chatSettings ?? ChatSettings.defaults
        chatSettings.sendRcpts = sendReceipts.bool()
        updateChatSettings(chat, chatSettings: chatSettings)
    }

    private func synchronizeConnectionButton() -> some View {
        Button {
            Task {
                if let stats = await syncContactConnection(contact, force: false) {
                    connectionStats = stats
                    dismiss()
                }
            }
        } label: {
            Label("Fix connection", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                .foregroundColor(.orange)
        }
    }

    private func synchronizeConnectionButtonForce() -> some View {
        Button {
            alert = .syncConnectionForceAlert
        } label: {
            Label("Renegotiate encryption", systemImage: "exclamationmark.triangle")
                .foregroundColor(.red)
        }
    }

    private func deleteContactButton() -> some View {
        Button(role: .destructive) {
            deleteContactDialog(
                chat,
                contact,
                dismissToChatList: true,
                showActionSheet: { actionSheet = $0 },
                showSheetContent: { sheet = $0 }
            )
        } label: {
            Label("Delete contact", systemImage: "person.badge.minus")
                .foregroundColor(Color.red)
        }
    }

    private func reportContactButton() -> some View {
        Button(role: .destructive) {
            var buttons = ReportReason.supportedReasons.map { reason in
                ActionSheet.Button.default(Text(reason.text)) {
                    safetyReport = xauXatContactSafetyReport(reason: reason)
                }
            }
            buttons.append(.cancel())
            actionSheet = SomeActionSheet(
                actionSheet: ActionSheet(
                    title: Text("Report contact"),
                    message: Text("Choose a reason. Blocking is a separate action."),
                    buttons: buttons
                ),
                id: "reportContact"
            )
        } label: {
            Label("Report contact", systemImage: "flag")
                .foregroundColor(.red)
        }
    }

    private func blockContactButton() -> some View {
        Button(role: .destructive) {
            alert = .blockContactAlert
        } label: {
            Label("Block contact", systemImage: "hand.raised")
                .foregroundColor(.red)
        }
    }

    private func blockContactAlert() -> Alert {
        Alert(
            title: Text("Block contact?"),
            message: Text("This revokes the current connection without notifying the contact and keeps the conversation on your device. Because the network has no global contact IDs, a new invitation can create a new connection."),
            primaryButton: .destructive(Text("Block")) {
                deleteContactMaybeErrorAlert(chat, contact, chatDeleteMode: .entity(notify: false), true)
            },
            secondaryButton: .cancel()
        )
    }

    private func clearChatButton() -> some View {
        Button() {
            alert = .clearChatAlert
        } label: {
            Label("Clear conversation", systemImage: "gobackward")
                .foregroundColor(Color.orange)
        }
    }

    private func clearChatAlert() -> Alert {
        Alert(
            title: Text("Clear conversation?"),
            message: Text(chat.chatInfo.displayName + "\n\n") + Text("All messages will be deleted - this cannot be undone! The messages will be deleted ONLY for you."),
            primaryButton: .destructive(Text("Clear")) {
                XauXatDeleteOwner.requestClear(chat)
            },
            secondaryButton: .cancel()
        )
    }

    private func subStatusAlert(_ status: SubscriptionStatus) -> Alert {
        Alert(
            title: Text("Network status"),
            message: Text(status.statusExplanation)
        )
    }

    private func switchContactAddress() {
        Task {
            do {
                let stats = try apiSwitchContact(contactId: contact.apiId)
                connectionStats = stats
                await MainActor.run {
                    chatModel.updateContactConnectionStats(contact, stats)
                    dismiss()
                }
            } catch let error {
                logger.error("switchContactAddress apiSwitchContact error: \(responseError(error))")
                await MainActor.run {
                    showErrorAlert(error, NSLocalizedString("Error changing address", comment: ""))
                }
            }
        }
    }

    private func abortSwitchContactAddress() {
        Task {
            do {
                let stats = try apiAbortSwitchContact(contact.apiId)
                connectionStats = stats
                await MainActor.run {
                    chatModel.updateContactConnectionStats(contact, stats)
                }
            } catch let error {
                logger.error("abortSwitchContactAddress apiAbortSwitchContact error: \(responseError(error))")
                await MainActor.run {
                    showErrorAlert(error, NSLocalizedString("Error aborting address change", comment: ""))
                }
            }
        }
    }

    private func savePreferences() {
        Task {
            do {
                let prefs = contactFeaturesAllowedToPrefs(featuresAllowed)
                if let toContact = try await apiSetContactPrefs(contactId: contact.contactId, preferences: prefs) {
                    await MainActor.run {
                        contact = toContact
                        chatModel.updateContact(toContact)
                        currentFeaturesAllowed = featuresAllowed
                    }
                }
            } catch {
                logger.error("ContactPreferencesView apiSetContactPrefs error: \(responseError(error))")
            }
        }
    }
}

struct SubStatusRow: View {
    @EnvironmentObject var theme: AppTheme
    var status: SubscriptionStatus

    var body: some View {
        HStack {
            Text("Network status")
            Image(systemName: "info.circle")
                .foregroundColor(theme.colors.primary)
                .font(.system(size: 14))
            Spacer()
            Text(status.statusString)
                .foregroundColor(theme.colors.secondary)
            serverImage(status)
        }
    }

    private func serverImage(_ status: SubscriptionStatus) -> some View {
        return Image(systemName: status.imageName)
            .foregroundColor(status == .active ? .green : theme.colors.secondary)
            .font(.system(size: 12))
    }
}

// Both the overflow sheet and the contact/group details retain the original
// conversation search, independently of any member search in the details.
struct ChatRetentionQuery {
    var contentTag: MsgContentTag? = nil
    var search = ""

    static func canChange(historyDeleted: Bool, activeContact: Bool?, deleting: Bool) -> Bool {
        !deleting && (!historyDeleted || activeContact == true)
    }

    @MainActor
    func refreshAndShouldClearPreview(chatId: ChatId, items: ItemsModel) async -> Bool {
        let loaded = await loadChat(chatId: chatId, im: items, contentTag: contentTag, search: search, clearItems: true)
        // No matches is not evidence that the whole history is empty.
        return loaded && contentTag == nil && search.isEmpty && items.reversedChatItems.isEmpty
    }
}

struct ChatAutoDeleteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var chat: Chat
    let retentionQuery: ChatRetentionQuery
    @State private var changing = false
    @State private var original: ChatTTL
    @State private var selection: ChatTTL
    @State private var choices: [ChatTTL]

    init(chat: Chat, retentionQuery: ChatRetentionQuery) {
        self.chat = chat
        self.retentionQuery = retentionQuery
        let global = ChatModel.shared.chatItemTTL
        let current = chat.chatInfo.ttl(global)
        let options = ChatTTL.timerOptions(defaultTTL: global)
        _original = State(initialValue: current)
        _selection = State(initialValue: current)
        // Keep a legacy duration visible until replaced, without offering custom input.
        _choices = State(initialValue: options.contains(current) ? options : options + [current])
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            timer
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(370), .large])
                .presentationDragIndicator(.visible)
        } else {
            timer
        }
    }

    private var timer: some View {
        NavigationView {
            VStack(spacing: 8) {
                Text("Delete messages after")
                    .font(.headline)
                Picker("Delete messages after", selection: $selection) {
                    ForEach(choices) { option in
                        Text(option.text).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.wheel)
                .disabled(changing)
                Text("Delete chat messages from your device.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            .navigationTitle("Auto-delete")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(changing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { confirm(selection) }
                        .disabled(changing || selection == original)
                }
            }
            .overlay { if changing { ProgressView() } }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(changing)
    }

    private func confirm(_ ttl: ChatTTL) {
        let m = ChatModel.shared
        let userID = m.currentUser?.userId
        let scope = xauXatStorageScope()
        // The confirmation may outlive this sheet after a notification or profile change.
        @MainActor func current() -> Bool {
            userID != nil && m.currentUser?.userId == userID && xauXatStorageScope() == scope
                && m.chatId == chat.id && m.getChat(chat.id) === chat
                && ChatRetentionQuery.canChange(
                    historyDeleted: chat.chatInfo.chatDeleted,
                    activeContact: chat.chatInfo.contact?.active,
                    deleting: m.deletedChats.contains(chat.id)
                )
        }
        guard !changing, ttl != original else { return }
        confirmChatTTL(ttl, hasPreviousTTL: !original.neverExpires) {
            changing = true
            Task { @MainActor in
                defer { changing = false }
                guard current(), UIApplication.shared.applicationState == .active else { return }
                guard chat.chatInfo.ttl(m.chatItemTTL) == original,
                      ChatTTL.timerOptions(defaultTTL: m.chatItemTTL).contains(ttl) else {
                    dismiss()
                    return
                }
                do {
                    try await setChatTTL(chatType: chat.chatInfo.chatType, id: chat.chatInfo.apiId, ttl)
                    guard current() else { return }
                    // Refresh may be interrupted. Record the accepted value first.
                    switch chat.chatInfo {
                    case var .direct(contact):
                        contact.chatItemTTL = ttl.value
                        chat.chatInfo = .direct(contact: contact)
                    case let .group(group, groupScope):
                        var updated = group
                        updated.chatItemTTL = ttl.value
                        chat.chatInfo = .group(groupInfo: updated, groupChatScope: groupScope)
                    default: return
                    }
                    if await retentionQuery.refreshAndShouldClearPreview(chatId: chat.id, items: ItemsModel.shared), current() {
                        chat.chatItems = []
                        m.replaceChat(chat.id, chat)
                    }
                    if current() { dismiss() }
                } catch {
                    logger.error("setChatTTL error \(responseError(error))")
                    guard current() else { return }
                    AlertManager.shared.showAlertMsg(title: "Could not change automatic deletion")
                }
            }
        }
    }
}

struct ChatTTLOption: View {
    @ObservedObject var chat: Chat
    @Binding var progressIndicator: Bool
    var retentionQuery: ChatRetentionQuery
    @State private var showingTimer = false

    var body: some View {
        Button {
            showingTimer = true
        } label: {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Delete messages after")
                        Text(chat.chatInfo.ttl(ChatModel.shared.chatItemTTL).text)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "timer")
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .disabled(progressIndicator)
        .appSheet(isPresented: $showingTimer) {
            ChatAutoDeleteSheet(chat: chat, retentionQuery: retentionQuery)
        }
    }
}

func syncContactConnection(_ contact: Contact, force: Bool) async -> ConnectionStats? {
    do {
        let stats = try apiSyncContactRatchet(contact.apiId, force)
        await MainActor.run {
            ChatModel.shared.updateContactConnectionStats(contact, stats)
        }
        return stats
    } catch let error {
        logger.error("syncContactConnection apiSyncContactRatchet error: \(responseError(error))")
        await MainActor.run {
            showErrorAlert(error, NSLocalizedString("Error synchronizing connection", comment: ""))
        }
        return nil
    }
}

struct AudioCallButton: View {
    var chat: Chat
    var contact: Contact
    @Binding var connectionStats: ConnectionStats?
    var width: CGFloat
    var showAlert: (SomeAlert) -> Void

    var body: some View {
        CallButton(
            chat: chat,
            contact: contact,
            connectionStats: $connectionStats,
            image: "phone.fill",
            title: "call",
            mediaType: .audio,
            width: width,
            showAlert: showAlert
        )
    }
}

struct VideoButton: View {
    var chat: Chat
    var contact: Contact
    @Binding var connectionStats: ConnectionStats?
    var width: CGFloat
    var showAlert: (SomeAlert) -> Void

    var body: some View {
        CallButton(
            chat: chat,
            contact: contact,
            connectionStats: $connectionStats,
            image: "video.fill",
            title: "video",
            mediaType: .video,
            width: width,
            showAlert: showAlert
        )
    }
}

private struct CallButton: View {
    var chat: Chat
    var contact: Contact
    @Binding var connectionStats: ConnectionStats?
    var image: String
    var title: LocalizedStringKey
    var mediaType: CallMediaType
    var width: CGFloat
    var showAlert: (SomeAlert) -> Void

    var body: some View {
        let canCall = xauXatContactInvitePermissions(contact).calls && contact.ready && contact.active && chat.chatInfo.featureEnabled(.calls) && ChatModel.shared.activeCall == nil

        InfoViewButton(image: image, title: title, disabledLook: !canCall, width: width) {
            if canCall {
                if let connStats = connectionStats {
                    if connStats.ratchetSyncState == .ok {
                        if CallController.useCallKit() {
                            CallController.shared.startCall(contact, mediaType)
                        } else {
                            // When CallKit is not used, colorscheme will be changed and it will be visible if not hiding sheets first
                            dismissAllSheets(animated: true) {
                                CallController.shared.startCall(contact, mediaType)
                            }
                        }
                    } else if connStats.ratchetSyncAllowed {
                        showAlert(SomeAlert(
                            alert: Alert(
                                title: Text("Fix connection?"),
                                message: Text("Connection requires encryption renegotiation."),
                                primaryButton: .default(Text("Fix")) {
                                    Task {
                                        if let stats = await syncContactConnection(contact, force: false) {
                                            connectionStats = stats
                                        }
                                    }
                                },
                                secondaryButton: .cancel()
                            ),
                            id: "can't call contact, fix connection"
                        ))
                    } else {
                        showAlert(SomeAlert(
                            alert: mkAlert(
                                title: "Can't call contact",
                                message: "Encryption renegotiation in progress."
                            ),
                            id: "can't call contact, encryption renegotiation in progress"
                        ))
                    }
                }
            } else if contact.sendMsgToConnect {
                showAlert(SomeAlert(
                    alert: mkAlert(
                        title: "Can't call contact",
                        message: "Send message to enable calls."
                    ),
                    id: "can't call contact, send message"
                ))
            } else if !contact.active {
                showAlert(SomeAlert(
                    alert: mkAlert(
                        title: "Can't call contact",
                        message: "Contact is deleted."
                    ),
                    id: "can't call contact, contact deleted"
                ))
            } else if !contact.ready {
                showAlert(SomeAlert(
                    alert: mkAlert(
                        title: "Can't call contact",
                        message: "Connecting to contact, please wait or check later!"
                    ),
                    id: "can't call contact, contact not ready"
                ))
            } else if !chat.chatInfo.featureEnabled(.calls) {
                switch chat.chatInfo.showEnableCallsAlert {
                case .userEnable:
                    showAlert(SomeAlert(
                        alert: Alert(
                            title: Text("Allow calls?"),
                            message: Text("You need to allow your contact to call to be able to call them."),
                            primaryButton: .default(Text("Allow")) {
                                allowFeatureToContact(contact, .calls)
                            },
                            secondaryButton: .cancel()
                        ),
                        id: "allow calls"
                    ))
                case .askContact:
                    showAlert(SomeAlert(
                        alert: mkAlert(
                            title: "Calls prohibited!",
                            message: "Please ask your contact to enable calls."
                        ),
                        id: "calls prohibited, ask contact"
                    ))
                case .other:
                    showAlert(SomeAlert(
                        alert: mkAlert(
                            title: "Calls prohibited!",
                            message: "Please check yours and your contact preferences."
                        )
                        , id: "calls prohibited, other"
                    ))
                }
            } else {
                showAlert(SomeAlert(
                    alert: mkAlert(title: "Can't call contact"),
                    id: "can't call contact"
                ))
            }
        }
        .disabled(ChatModel.shared.activeCall != nil)
    }
}

let infoViewActionButtonHeight: CGFloat = 60

struct InfoViewButton: View {
    var image: String
    var title: LocalizedStringKey
    var disabledLook: Bool = false
    var width: CGFloat
    var action: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: image)
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
            Text(title)
                .font(.caption)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundColor(.accentColor)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(10.0)
        .frame(width: width, height: infoViewActionButtonHeight)
        .disabled(disabledLook)
        .onTapGesture(perform: action)
    }
}

struct ChatWallpaperEditorSheet: View {
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var theme: AppTheme
    @State private var globalThemeUsed: Bool = false
    @State var chat: Chat
    @State private var themes: ThemeModeOverrides

    init(chat: Chat) {
        self.chat = chat
        self.themes = if case let ChatInfo.direct(contact) = chat.chatInfo, let uiThemes = contact.uiThemes {
            uiThemes
        } else if case let ChatInfo.group(groupInfo, _) = chat.chatInfo, let uiThemes = groupInfo.uiThemes {
            uiThemes
        } else {
            ThemeModeOverrides()
        }
    }

    var body: some View {
        let preferred = themes.preferredMode(!theme.colors.isLight)
        let initialTheme = preferred ?? ThemeManager.defaultActiveTheme(ChatModel.shared.currentUser?.uiThemes, themeOverridesDefault.get())
        ChatWallpaperEditor(
            initialTheme: initialTheme,
            themeModeOverride: initialTheme,
            applyToMode: themes.light == themes.dark ? nil : initialTheme.mode,
            globalThemeUsed: $globalThemeUsed,
            save: { applyToMode, newTheme in
                await save(applyToMode, newTheme, $chat)
            }
        )
        .navigationTitle("Chat theme")
        .modifier(ThemedBackground(grouped: true))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            globalThemeUsed = preferred == nil
        }
        .onChange(of: theme.base.mode) { _ in
            globalThemeUsed = themesFromChat(chat).preferredMode(!theme.colors.isLight) == nil
        }
        .onChange(of: ChatModel.shared.chatId) { _ in
            dismiss()
        }
    }

    private func themesFromChat(_ chat: Chat) -> ThemeModeOverrides {
        if case let ChatInfo.direct(contact) = chat.chatInfo, let uiThemes = contact.uiThemes {
            uiThemes
        } else if case let ChatInfo.group(groupInfo, _) = chat.chatInfo, let uiThemes = groupInfo.uiThemes {
            uiThemes
        } else {
            ThemeModeOverrides()
        }
    }

    private static var updateBackendTask: Task = Task {}
    private func save(
        _ applyToMode: DefaultThemeMode?,
        _ newTheme: ThemeModeOverride?,
        _ chat: Binding<Chat>
    ) async {
        let unchangedThemes: ThemeModeOverrides = themesFromChat(chat.wrappedValue)
        var wallpaperFiles = Set([unchangedThemes.light?.wallpaper?.imageFile, unchangedThemes.dark?.wallpaper?.imageFile])
        var changedThemes: ThemeModeOverrides? = unchangedThemes
        let light: ThemeModeOverride? = if let newTheme {
            ThemeModeOverride(mode: DefaultThemeMode.light, colors: newTheme.colors, wallpaper: newTheme.wallpaper?.withFilledWallpaperPath())
        } else {
            nil
        }
        let dark: ThemeModeOverride? = if let newTheme {
            ThemeModeOverride(mode: DefaultThemeMode.dark, colors: newTheme.colors, wallpaper: newTheme.wallpaper?.withFilledWallpaperPath())
        } else {
            nil
        }

        if let applyToMode {
            switch applyToMode {
            case DefaultThemeMode.light:
                changedThemes?.light = light
            case DefaultThemeMode.dark:
                changedThemes?.dark = dark
            }
        } else {
            changedThemes?.light = light
            changedThemes?.dark = dark
        }
        if changedThemes?.light != nil || changedThemes?.dark != nil {
            let light = changedThemes?.light
            let dark = changedThemes?.dark
            let currentMode = CurrentColors.base.mode
            // same image file for both modes, copy image to make them as different files
            if var light, var dark, let lightWallpaper = light.wallpaper, let darkWallpaper = dark.wallpaper, let lightImageFile = lightWallpaper.imageFile, let darkImageFile = darkWallpaper.imageFile, lightWallpaper.imageFile == darkWallpaper.imageFile {
                let imageFile = if currentMode == DefaultThemeMode.light {
                    darkImageFile
                } else {
                    lightImageFile
                }
                let filePath = saveWallpaperFile(url: getWallpaperFilePath(imageFile))
                if currentMode == DefaultThemeMode.light {
                    dark.wallpaper?.imageFile = filePath
                    changedThemes = ThemeModeOverrides(light: changedThemes?.light, dark: dark)
                } else {
                    light.wallpaper?.imageFile = filePath
                    changedThemes = ThemeModeOverrides(light: light, dark: changedThemes?.dark)
                }
            }
        } else {
            changedThemes = nil
        }
        wallpaperFiles.remove(changedThemes?.light?.wallpaper?.imageFile)
        wallpaperFiles.remove(changedThemes?.dark?.wallpaper?.imageFile)
        wallpaperFiles.forEach(removeWallpaperFile)

        let changedThemesConstant = changedThemes
        ChatWallpaperEditorSheet.updateBackendTask.cancel()
        ChatWallpaperEditorSheet.updateBackendTask = Task {
            do {
                try await Task.sleep(nanoseconds: 300_000000)
                if await apiSetChatUIThemes(chatId: chat.id, themes: changedThemesConstant) {
                    if case var ChatInfo.direct(contact) = chat.wrappedValue.chatInfo {
                        contact.uiThemes = changedThemesConstant
                        await MainActor.run {
                            ChatModel.shared.updateChatInfo(ChatInfo.direct(contact: contact))
                            chat.wrappedValue = Chat.init(chatInfo: ChatInfo.direct(contact: contact))
                            themes = themesFromChat(chat.wrappedValue)
                        }
                    } else if case var ChatInfo.group(groupInfo, _) = chat.wrappedValue.chatInfo {
                        groupInfo.uiThemes = changedThemesConstant

                        await MainActor.run {
                            ChatModel.shared.updateChatInfo(ChatInfo.group(groupInfo: groupInfo, groupChatScope: nil))
                            chat.wrappedValue = Chat.init(chatInfo: ChatInfo.group(groupInfo: groupInfo, groupChatScope: nil))
                            themes = themesFromChat(chat.wrappedValue)
                        }
                    }
                }
            } catch {
                // canceled task
            }
        }
    }
}

func switchAddressAlert(_ switchAddress: @escaping () -> Void) -> Alert {
    Alert(
        title: Text("Change receiving address?"),
        message: Text("Receiving address will be changed to a different server. Address change will complete after sender comes online."),
        primaryButton: .default(Text("Change"), action: switchAddress),
        secondaryButton: .cancel()
    )
}

func abortSwitchAddressAlert(_ abortSwitchAddress: @escaping () -> Void) -> Alert {
    Alert(
        title: Text("Abort changing address?"),
        message: Text("Address change will be aborted. Old receiving address will be used."),
        primaryButton: .destructive(Text("Abort"), action: abortSwitchAddress),
        secondaryButton: .cancel()
    )
}

func syncConnectionForceAlert(_ syncConnectionForce: @escaping () -> Void) -> Alert {
    Alert(
        title: Text("Renegotiate encryption?"),
        message: Text("The encryption is working and the new encryption agreement is not required. It may result in connection errors!"),
        primaryButton: .destructive(Text("Renegotiate"), action: syncConnectionForce),
        secondaryButton: .cancel()
    )
}

func queueInfoText(_ info: (RcvMsgInfo?, ServerQueueInfo)) -> String {
    let (rcvMsgInfo, qInfo) = info
    var msgInfo: String
    if let rcvMsgInfo { msgInfo = encodeJSON(rcvMsgInfo) } else { msgInfo = "none" }
    return String.localizedStringWithFormat(NSLocalizedString("server queue info: %@\n\nlast received msg: %@", comment: "queue info"), encodeJSON(qInfo), msgInfo)
}

func queueInfoAlert(_ info: String) -> Alert {
    Alert(
        title: Text("Message queue info"),
        message: Text(info),
        primaryButton: .default(Text("Ok")),
        secondaryButton: .default(Text("Copy")) { UIPasteboard.general.string = info }
    )
}

func deleteContactDialog(
    _ chat: Chat,
    _ contact: Contact,
    dismissToChatList: Bool,
    showActionSheet: @escaping (SomeActionSheet) -> Void,
    showSheetContent: @escaping (SomeSheet<AnyView>) -> Void
) {
    if contact.sndReady && contact.active && !contact.chatDeleted {
        deleteContactOrConversationDialog(chat, contact, dismissToChatList, showActionSheet, showSheetContent)
    } else if contact.sndReady && contact.active && contact.chatDeleted {
        deleteContactWithoutConversation(chat, contact, dismissToChatList, showActionSheet)
    } else { // !(contact.sndReady && contact.active)
        deleteNotReadyContact(chat, contact, dismissToChatList, showActionSheet)
    }
}

private func confirmChatTTL(_ ttl: ChatTTL, hasPreviousTTL: Bool, onConfirm: @escaping () -> Void) {
    let title = if ttl.neverExpires {
        NSLocalizedString("Disable automatic message deletion?", comment: "alert title")
    } else if ttl.usingDefault || hasPreviousTTL {
        NSLocalizedString("Change automatic message deletion?", comment: "alert title")
    } else {
        NSLocalizedString("Enable automatic message deletion?", comment: "alert title")
    }

    let message = if ttl.neverExpires {
        NSLocalizedString("Messages in this chat will never be deleted.", comment: "alert message")
    } else {
        NSLocalizedString("This action cannot be undone - the messages sent and received in this chat earlier than selected will be deleted.", comment: "alert message")
    }

    showAlert(title, message: "\(ttl.text)\n\n\(message)") {
        [
            UIAlertAction(
                title: ttl.neverExpires ?  NSLocalizedString("Disable delete messages", comment: "alert button") : NSLocalizedString("Delete messages", comment: "alert button"),
                style: .destructive,
                handler: { _ in onConfirm() }
            ),
            UIAlertAction(title: NSLocalizedString("Cancel", comment: "alert button"), style: .cancel)
        ]
    }
}

private func deleteContactOrConversationDialog(
    _ chat: Chat,
    _ contact: Contact,
    _ dismissToChatList: Bool,
    _ showActionSheet: @escaping (SomeActionSheet) -> Void,
    _ showSheetContent: @escaping (SomeSheet<AnyView>) -> Void
) {
    showActionSheet(SomeActionSheet(
        actionSheet: ActionSheet(
            title: Text("Delete contact?"),
            message: Text(contact.displayName),
            buttons: [
                .destructive(Text("Only delete conversation")) {
                    deleteContactMaybeErrorAlert(chat, contact, chatDeleteMode: .messages, dismissToChatList)
                },
                .destructive(Text("Delete contact")) {
                    showSheetContent(SomeSheet(
                        content: { AnyView(
                            DeleteActiveContactDialog(
                                chat: chat,
                                contact: contact,
                                dismissToChatList: dismissToChatList
                            )
                        ) },
                        id: "DeleteActiveContactDialog"
                    ))
                },
                .cancel()
            ]
        ),
        id: "deleteContactOrConversationDialog"
    ))
}

private func deleteContactMaybeErrorAlert(
    _ chat: Chat,
    _ contact: Contact,
    chatDeleteMode: ChatDeleteMode,
    _ dismissToChatList: Bool
) {
    XauXatDeleteOwner.request(chat) { owner in
        let model = ChatModel.shared
        let failure = await deleteContactChat(chat, chatDeleteMode: chatDeleteMode,
                                              stillCurrent: { owner == XauXatDeleteOwner(model) })
        guard owner == XauXatDeleteOwner(model) else { return }
        // The confirmation sheet has gone away to reveal the root PIN prompt.
        if let failure {
            AlertManager.shared.showAlert(failure)
            return
        }
        if dismissToChatList && model.chatId == chat.id { model.chatId = nil }
        if case .messages = chatDeleteMode, showDeleteConversationNoticeDefault.get() {
            AlertManager.shared.showAlert(deleteConversationNotice(contact))
        } else if chatDeleteMode.isEntity, showDeleteContactNoticeDefault.get() {
            AlertManager.shared.showAlert(deleteContactNotice(contact))
        }
    }
}

private func deleteConversationNotice(_ contact: Contact) -> Alert {
    return Alert(
        title: Text("Conversation deleted!"),
        message: Text("You can send messages to \(contact.displayName) from Archived contacts."),
        primaryButton: .default(Text("Don't show again")) {
            showDeleteConversationNoticeDefault.set(false)
        },
        secondaryButton: .default(Text("Ok"))
    )
}

private func deleteContactNotice(_ contact: Contact) -> Alert {
    return Alert(
        title: Text("Contact deleted!"),
        message: Text("You can still view conversation with \(contact.displayName) in the list of chats."),
        primaryButton: .default(Text("Don't show again")) {
            showDeleteContactNoticeDefault.set(false)
        },
        secondaryButton: .default(Text("Ok"))
    )
}

enum ContactDeleteMode {
    case full
    case entity

    public func toChatDeleteMode(notify: Bool) -> ChatDeleteMode {
        switch self {
        case .full: .full(notify: notify)
        case .entity: .entity(notify: notify)
        }
    }
}

struct DeleteActiveContactDialog: View {
    @EnvironmentObject var theme: AppTheme
    var chat: Chat
    var contact: Contact
    var dismissToChatList: Bool
    @State private var keepConversation = false

    var body: some View {
        NavigationView {
            List {
                Section {
                    Toggle("Keep conversation", isOn: $keepConversation)

                    Button(role: .destructive) {
                        deleteContactMaybeErrorAlert(chat, contact, chatDeleteMode: contactDeleteMode.toChatDeleteMode(notify: false), dismissToChatList)
                    } label: {
                        Text("Delete without notification")
                    }

                    Button(role: .destructive) {
                        deleteContactMaybeErrorAlert(chat, contact, chatDeleteMode: contactDeleteMode.toChatDeleteMode(notify: true), dismissToChatList)
                    } label: {
                        Text("Delete and notify contact")
                    }
                } footer: {
                    Text("Contact will be deleted - this cannot be undone!")
                        .foregroundColor(theme.colors.secondary)
                }
            }
            .modifier(ThemedBackground(grouped: true))
        }
    }

    var contactDeleteMode: ContactDeleteMode {
        keepConversation ? .entity : .full
    }
}

private func deleteContactWithoutConversation(
    _ chat: Chat,
    _ contact: Contact,
    _ dismissToChatList: Bool,
    _ showActionSheet: @escaping (SomeActionSheet) -> Void
) {
    showActionSheet(SomeActionSheet(
        actionSheet: ActionSheet(
            title: Text("Confirm contact deletion?"),
            message: Text(contact.displayName),
            buttons: [
                .destructive(Text("Delete and notify contact")) {
                    deleteContactMaybeErrorAlert(chat, contact, chatDeleteMode: .full(notify: true), dismissToChatList)
                },
                .destructive(Text("Delete without notification")) {
                    deleteContactMaybeErrorAlert(chat, contact, chatDeleteMode: .full(notify: false), dismissToChatList)
                },
                .cancel()
            ]
        ),
        id: "deleteContactWithoutConversation"
    ))
}

private func deleteNotReadyContact(
    _ chat: Chat,
    _ contact: Contact,
    _ dismissToChatList: Bool,
    _ showActionSheet: @escaping (SomeActionSheet) -> Void
) {
    showActionSheet(SomeActionSheet(
        actionSheet: ActionSheet(
            title: Text("Confirm contact deletion?"),
            message: Text(contact.displayName),
            buttons: [
                .destructive(Text("Confirm")) {
                    deleteContactMaybeErrorAlert(chat, contact, chatDeleteMode: .full(notify: false), dismissToChatList)
                },
                .cancel()
            ]
        ),
        id: "deleteNotReadyContact"
    ))
}

@ViewBuilder func contactSimplexNameView(_ contact: Contact, verifiable: Bool = true, onUpdate: ((Contact) -> Void)? = nil) -> some View {
    if let domain = contact.profile.contactDomain,
       contact.profile.contactDomainVerified != nil || domain.proof != nil {
        SimplexNameView(
            simplexName: "@\(domain.domain)",
            verified: contact.profile.contactDomainVerified,
            verify: {
                do {
                    let (ct, reason) = try await apiVerifyContactDomain(contact.contactId)
                    await MainActor.run {
                        ChatModel.shared.updateContact(ct)
                        onUpdate?(ct)
                    }
                    return (ct.profile.contactDomainVerified, reason)
                } catch {
                    logger.error("apiVerifyContactDomain: \(responseError(error))")
                    return nil
                }
            },
            verifiable: verifiable
        )
    }
}

@ViewBuilder func groupSimplexNameView(_ groupInfo: GroupInfo, verifiable: Bool = true, onUpdate: ((GroupInfo) -> Void)? = nil) -> some View {
    if groupInfo.businessChat == nil {
        if let access = groupInfo.groupProfile.publicGroup?.publicGroupAccess,
           let domain = access.groupDomainClaim?.shortName,
           groupInfo.groupDomainVerified != nil || access.groupDomainClaim?.proof != nil {
            SimplexNameView(
                simplexName: "#\(domain)",
                verified: groupInfo.groupDomainVerified,
                verify: {
                    do {
                        let (gInfo, reason) = try await apiVerifyGroupDomain(groupInfo.groupId)
                        await MainActor.run {
                            ChatModel.shared.updateGroup(gInfo)
                            onUpdate?(gInfo)
                        }
                        return (gInfo.groupDomainVerified, reason)
                    } catch {
                        logger.error("apiVerifyGroupDomain: \(responseError(error))")
                        return nil
                    }
                },
                verifiable: verifiable
            )
        }
    } else if let claim = groupInfo.businessChat?.businessDomain,
              groupInfo.groupDomainVerified != nil || claim.proof != nil {
        // A business presents as a contact, so the name retains its .simplex suffix; it cannot be re-verified.
        SimplexNameView(
            simplexName: "@\(claim.domain)",
            verified: groupInfo.groupDomainVerified,
            verify: { nil },
            verifiable: false
        )
    }
}

struct SimplexNameView: View {
    @EnvironmentObject var theme: AppTheme
    @AppStorage(DEFAULT_PRIVACY_VERIFY_SIMPLEX_NAMES) var autoVerify = false
    let simplexName: String
    let verified: Bool?
    let verify: () async -> (Bool?, String?)?
    var verifiable: Bool = true
    @State private var inFlight = false
    @State private var showSpinner = false

    var body: some View {
        content
            .padding(.bottom, 2)
            .onAppear { if verifiable && autoVerify && verified == nil { runVerify(manual: false) } }
    }

    private var nameText: Text {
        Text(simplexName)
            .font(.subheadline)
            .foregroundColor(verified == true ? theme.colors.primary : theme.colors.secondary)
    }

    // Size the inline check/cross to the name's cap height so it reads like a capital letter, not an oversized glyph.
    private var iconFont: Font { .system(size: UIFont.preferredFont(forTextStyle: .subheadline).capHeight) }

    @ViewBuilder private var content: some View {
        if showSpinner {
            HStack(spacing: 6) {
                nameText
                ProgressView()
            }
        } else if verified == true {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                nameText
                Image(systemName: "checkmark").font(iconFont).foregroundColor(theme.colors.primary)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - $0.height * 0.15 }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                UIPasteboard.general.string = simplexName
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            }
        } else if !verifiable {
            nameText
        } else if verified == false {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                nameText
                Image(systemName: "xmark").font(iconFont).foregroundColor(.red)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - $0.height * 0.15 }
            }
            .contentShape(Rectangle())
            .onTapGesture { runVerify(manual: true) }
        } else {
            HStack(spacing: 6) {
                nameText
                Button { runVerify(manual: true) } label: {
                    Text("Verify name").font(.subheadline).foregroundColor(theme.colors.primary)
                }
            }
        }
    }

    private func runVerify(manual: Bool) {
        if inFlight { return }
        inFlight = true
        // delay the spinner so a fast result on appear doesn't flash it
        Task {
            try? await Task.sleep(nanoseconds: 300_000000)
            await MainActor.run { if inFlight { showSpinner = true } }
        }
        Task {
            let res = await verify()
            await MainActor.run {
                inFlight = false
                showSpinner = false
                // show the reason on a manual run, or on an inconclusive auto run (state stayed nil)
                if let (newV, reason) = res, let reason, manual || newV == nil {
                    showAlert(NSLocalizedString("Public name not verified", comment: "alert title"), message: reason)
                }
            }
        }
    }
}

struct ChatInfoView_Previews: PreviewProvider {
    static var previews: some View {
        ChatInfoView(
            chat: Chat(chatInfo: ChatInfo.sampleData.direct, chatItems: []),
            contact: Contact.sampleData,
            localAlias: "",
            featuresAllowed: contactUserPrefsToFeaturesAllowed(Contact.sampleData.mergedPreferences),
            currentFeaturesAllowed: contactUserPrefsToFeaturesAllowed(Contact.sampleData.mergedPreferences),
             onSearch: {}
        )
    }
}
