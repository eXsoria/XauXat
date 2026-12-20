//
//  XauXatHomeView.swift
//  XauXat
//
//  The native shell for the XauXat product. It intentionally exposes a
//  smaller surface than upstream SimpleX while reusing its real chat, invite,
//  profile and settings implementations underneath.
//

import SwiftUI
import SimpleXChat

private enum XauXatTab: String, CaseIterable, Identifiable {
    case chats
    case groups
    case contacts
    case notes
    case settings

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .chats: "Chats"
        case .groups: "Groups"
        case .contacts: "Contacts"
        case .notes: "Vault"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .chats: "bubble.left.and.bubble.right.fill"
        case .groups: "person.3.fill"
        case .contacts: "person.crop.circle.fill"
        case .notes: "lock.square.fill"
        case .settings: "gear"
        }
    }
}

private struct XauXatPalette {
    let selectedTab = Color(0xFF917140)
    let unselectedTabIcon = Color(0xFFDDD4C5)
    let background: Color
    let surface: Color
    let raised: Color
    let ink: Color
    let muted: Color
    let faint: Color
    let line: Color
    let ivory: Color
    let ivoryInk: Color
    let danger: Color
    let success: Color

    init(_ scheme: ColorScheme) {
        if scheme == .dark {
            background = xauXatDarkBackground
            surface = Color(0xFF1C1812)
            raised = Color(0xFF252018)
            ink = Color(red: 244 / 255, green: 240 / 255, blue: 232 / 255)
            muted = Color(red: 139 / 255, green: 135 / 255, blue: 127 / 255)
            faint = Color(red: 74 / 255, green: 72 / 255, blue: 67 / 255)
            line = Color(red: 37 / 255, green: 35 / 255, blue: 31 / 255)
            ivory = Color(red: 222 / 255, green: 206 / 255, blue: 175 / 255)
            ivoryInk = Color(red: 23 / 255, green: 19 / 255, blue: 14 / 255)
            danger = Color(red: 239 / 255, green: 89 / 255, blue: 89 / 255)
            success = Color(red: 116 / 255, green: 179 / 255, blue: 122 / 255)
        } else {
            background = Color(red: 244 / 255, green: 240 / 255, blue: 232 / 255)
            surface = Color(red: 234 / 255, green: 227 / 255, blue: 215 / 255)
            raised = Color(red: 221 / 255, green: 212 / 255, blue: 198 / 255)
            ink = Color(red: 23 / 255, green: 19 / 255, blue: 14 / 255)
            muted = Color(red: 105 / 255, green: 97 / 255, blue: 88 / 255)
            faint = Color(red: 148 / 255, green: 139 / 255, blue: 128 / 255)
            line = Color(red: 207 / 255, green: 196 / 255, blue: 180 / 255)
            ivory = Color(red: 23 / 255, green: 19 / 255, blue: 14 / 255)
            ivoryInk = Color(red: 244 / 255, green: 240 / 255, blue: 232 / 255)
            danger = Color(red: 184 / 255, green: 41 / 255, blue: 41 / 255)
            success = Color(red: 62 / 255, green: 120 / 255, blue: 71 / 255)
        }
    }
}

struct XauXatPrimaryButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: LocalizedStringKey
    let enabled: Bool
    var compactLabel = false
    let action: () -> Void

    var body: some View {
        let palette = XauXatPalette(colorScheme)
        Button(action: action) {
            Text(label)
                .font(.system(size: compactLabel ? 13 : 16, weight: .semibold, design: .default))
                .tracking(0.2)
                .foregroundStyle(enabled ? palette.ivoryInk : palette.faint)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(enabled ? palette.ivory : palette.surface)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

private enum XauXatOnboardingField: Hashable {
    case displayName
    case pin
}

struct XauXatWelcomeView: View {
    @EnvironmentObject private var chatModel: ChatModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var step = 0
    @State private var displayName = ""
    @State private var pin = ""
    @State private var isCompleting = false
    @State private var profileCreated = false
    @State private var errorMessage: String?
    @State private var notificationMode: NotificationsMode?
    @State private var proposedNotificationMode: NotificationsMode?
    @FocusState private var focusedField: XauXatOnboardingField?

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }
    private var compactName: String { displayName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validName: Bool { !compactName.isEmpty && mkValidName(compactName) == compactName }
    private var validPIN: Bool { pin.count == 6 }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                onboardingHeader

                Group {
                    switch step {
                    case 0:
                        welcomeStep(geometry)
                    case 1:
                        nameStep(geometry)
                    case 2:
                        pinStep(geometry)
                    default:
                        notificationsStep(geometry)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: 440, minHeight: geometry.size.height)
            .frame(maxWidth: .infinity)
        }
        .background(palette.background.ignoresSafeArea())
        .navigationBarHidden(true)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focusedField = nil }
            }
        }
        .onAppear {
            setLastVersionDefault()
            profileCreated = chatModel.currentUser != nil
        }
        .alert("Unable to finish setup", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .sheet(item: $proposedNotificationMode) { candidate in
            XauXatNotificationPrivacyNotice(
                mode: candidate,
                onCancel: { proposedNotificationMode = nil },
                onEnable: { acceptNotificationMode(candidate) }
            )
        }
    }

    private var onboardingHeader: some View {
        ZStack {
            HStack {
                if step > 0 && !isCompleting {
                    Button {
                        focusedField = nil
                        step -= 1
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.left")
                                .font(.system(size: 14, weight: .medium))
                            Text("Back")
                                .font(.system(size: 12, weight: .regular, design: .default))
                        }
                        .foregroundStyle(palette.muted)
                        .frame(minWidth: 82, minHeight: 44, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                } else {
                    Color.clear.frame(width: 82, height: 44)
                }

                Spacer()
            }

            HStack(spacing: 6) {
                ForEach(0..<4, id: \.self) { index in
                    Capsule(style: .continuous)
                        .fill(index == step ? palette.ink : palette.line)
                        .frame(width: index == step ? 18 : 5, height: 5)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(step + 1) of 4")
        }
        .frame(height: 58)
        .padding(.horizontal, 22)
    }

    private func welcomeStep(_ geometry: GeometryProxy) -> some View {
        let compact = geometry.size.height < 700

        return VStack(spacing: 0) {
            Spacer()
                .frame(height: compact ? 42 : 72)

            VStack(spacing: 14) {
                Image("xauxat-mask")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(colorScheme == .dark ? palette.ivory : palette.ink)
                    .frame(width: compact ? 96 : 112,
                           height: compact ? 76 : 88)
                    .accessibilityHidden(true)

                Text(verbatim: "xauxat")
                    .font(.custom("Courier", size: compact ? 24 : 27).weight(.bold))
                    .tracking(2.7)
                    .foregroundStyle(colorScheme == .dark ? palette.ivory : palette.ink)
                    .offset(x: 2)
                    .accessibilityLabel("XauXat")
            }
            .frame(maxWidth: .infinity, alignment: .center)

            Text("This is ***your*** space.")
                .font(.system(size: compact ? 21 : 23, weight: .medium))
                .foregroundStyle(palette.ink)
                .padding(.top, compact ? 38 : 50)

            Text("No phone number.\nNo email.\nNo global identity.")
                .font(.system(size: compact ? 13 : 14, weight: .regular, design: .default))
                .lineSpacing(compact ? 7 : 9)
                .multilineTextAlignment(.center)
                .foregroundStyle(palette.muted)
                .padding(.top, compact ? 20 : 26)

            Spacer(minLength: 26)

            VStack(spacing: compact ? 14 : 16) {
                Text("PRIVATE BY DEFAULT")
                    .font(.system(size: 10, weight: .semibold, design: .default))
                    .tracking(1.2)
                    .foregroundStyle(palette.muted)

                XauXatPrimaryButton(label: "CONTINUE PRIVATELY", enabled: true, compactLabel: true) {
                    step = 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        focusedField = .displayName
                    }
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 71)
    }

    private func nameStep(_ geometry: GeometryProxy) -> some View {
        let compact = geometry.size.height < 700

        return VStack(spacing: 0) {
            Spacer()
                .frame(height: compact ? 48 : 78)

            Text("What should\npeople call ***you***?")
                .font(.system(size: compact ? 24 : 27, weight: .medium))
                .foregroundStyle(palette.ink)
                .multilineTextAlignment(.center)

            TextField("Display name", text: $displayName)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .displayName)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(palette.ink)
                .tint(palette.ink)
                .padding(.horizontal, 18)
                .frame(height: compact ? 54 : 58)
                .background(
                    palette.surface.opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(
                            validName || displayName.isEmpty
                                ? palette.line
                                : palette.danger,
                            lineWidth: 1
                        )
                }
                .padding(.top, compact ? 30 : 38)
                .submitLabel(.continue)
                .onSubmit {
                    if validName {
                        advanceToPIN()
                    }
                }
                .accessibilityLabel("Display name")

            Text(
                validName || displayName.isEmpty
                    ? String(localized: "This doesn’t identify you.\nChange it whenever you want.")
                    : String(localized: "Use a name without unsupported characters.")
            )
                .font(.system(size: compact ? 12 : 13, weight: .regular))
                .lineSpacing(4)
                .multilineTextAlignment(.center)
                .foregroundStyle(
                    validName || displayName.isEmpty
                        ? palette.muted
                        : palette.danger
                )
                .padding(.top, compact ? 20 : 24)

            Spacer(minLength: 24)

            XauXatPrimaryButton(
                label: "Continue",
                enabled: validName,
                action: advanceToPIN
            )
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 71)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                EmptyView()
            }
        }
    }

    private func pinStep(_ geometry: GeometryProxy) -> some View {
        let compact = geometry.size.height < 700

        return VStack(spacing: 0) {
            Text("Create ***your*** PIN")
                .font(.system(size: compact ? 24 : 27, weight: .medium))
                .foregroundStyle(palette.ink)
                .padding(.top, compact ? 48 : 78)

            Text("This will protect your **xauxat**\non this device.")
                .font(.system(size: compact ? 13 : 14, weight: .regular))
                .multilineTextAlignment(.center)
                .foregroundStyle(palette.muted)
                .padding(.top, compact ? 24 : 44)

            ZStack {
                HStack(spacing: compact ? 16 : 20) {
                    ForEach(0..<6, id: \.self) { index in
                        Circle()
                            .fill(index < pin.count ? palette.ivory : Color.clear)
                            .overlay {
                                Circle().stroke(palette.ivory, lineWidth: 1)
                            }
                            .frame(width: 21, height: 21)
                    }
                }
                .accessibilityHidden(true)

                SecureField("", text: Binding(get: { pin }, set: { pin = Self.onboardingPIN($0) }))
                    .keyboardType(.numberPad)
                    .focused($focusedField, equals: .pin)
                    .foregroundColor(.clear)
                    .tint(.clear)
                    .frame(height: 44)
                    .accessibilityLabel("Six digit PIN")
            }
            .contentShape(Rectangle())
            .onTapGesture { focusedField = .pin }
            .padding(.top, compact ? 29 : 61)

            VStack(spacing: 0) {
                Image(systemName: "lock")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(palette.ink)

                VStack(spacing: 5) {
                    Text("Your PIN. Your responsibility.")
                        .font(.system(size: compact ? 12 : 13, weight: .semibold))

                    Text("It never leaves your device.")
                        .font(.system(size: compact ? 12 : 13, weight: .regular))

                    Text("We can’t recover it.")
                        .font(.system(size: compact ? 12 : 13, weight: .regular))
                }
                .multilineTextAlignment(.center)
                .foregroundStyle(palette.muted)
                .padding(.top, compact ? 10 : 14)
            }
            .padding(.top, compact ? 31 : 48)

            Spacer(minLength: 18)

            XauXatPrimaryButton(
                label: "Continue",
                enabled: validPIN,
                action: advanceToNotifications
            )


        }
        .padding(.horizontal, 22)
        .padding(.bottom, 71)
        .contentShape(Rectangle())
        .onTapGesture { focusedField = .pin }
    }

    private func notificationsStep(_ geometry: GeometryProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Choose your notifications")
                        .font(.system(size: 27, weight: .bold))
                        .foregroundStyle(palette.ink)

                    Text("Decide when XauXat should alert you to new messages.")
                        .font(.system(size: 15))
                        .foregroundStyle(palette.muted)
                }
                .fixedSize(horizontal: false, vertical: true)

                XauXatSettingsCard(palette: palette) {
                    ForEach([NotificationsMode.instant, .periodic, .off], id: \.self) { candidate in
                        Button { selectNotificationMode(candidate) } label: {
                            XauXatSelectionRow(
                                palette: palette,
                                title: candidate.label,
                                subtitle: ntfModeShortDescription(candidate),
                                selected: notificationMode == candidate
                            )
                        }
                        .disabled(isCompleting || (candidate != .off && !xauXatNotificationServerConfigured))
                        .accessibilityAddTraits(notificationMode == candidate ? .isSelected : [])
                    }
                }
                .buttonStyle(.plain)

                Text("Instant and Periodic require your agreement to the privacy notice and permission from iOS. With Off, open XauXat to check for messages. You can change this later in Settings.")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)

                if !xauXatNotificationServerConfigured {
                    Text("Push notifications are unavailable in this build. Choose Off to continue.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                XauXatPrimaryButton(
                    label: isCompleting ? "Finishing…" : "Finish",
                    enabled: notificationMode != nil && !isCompleting,
                    action: finishOnboarding
                )
            }
            .padding(.horizontal, 22)
            .padding(.top, geometry.size.height < 700 ? 24 : 48)
            .padding(.bottom, 32)
        }
    }

    private static func onboardingPIN(_ input: String) -> String {
        // The unlock keypad emits ASCII even when the setup keyboard uses local digits.
        input.unicodeScalars.lazy.compactMap { scalar -> String? in
            guard scalar.properties.numericType == .decimal,
                  let digit = scalar.properties.numericValue else { return nil }
            return String(Int(digit))
        }.prefix(6).joined()
    }

    private func advanceToNotifications() {
        guard validName, validPIN else { return }
        focusedField = nil
        step = 3
    }

    private func selectNotificationMode(_ mode: NotificationsMode) {
        guard !isCompleting else { return }
        if mode == .off {
            notificationMode = .off
            proposedNotificationMode = nil
        } else if xauXatNotificationServerConfigured {
            proposedNotificationMode = mode
        }
    }

    private func acceptNotificationMode(_ mode: NotificationsMode) {
        guard proposedNotificationMode == mode else { return }
        notificationMode = mode
        proposedNotificationMode = nil
    }

    private func advanceToPIN() {
        focusedField = nil
        step = 2
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            focusedField = .pin
        }
    }

    private func finishOnboarding() {
        guard validName, validPIN, notificationMode != nil, !isCompleting else { return }
        focusedField = nil
        isCompleting = true

        Task { @MainActor in
            do {
                // Setup is available while Tor starts. Never create a profile or
                // start its networking until this process verifies the route.
                _ = try await EmbeddedTorManager.shared.ensureReady(maxAge: 15)
                guard xauXatAppIsForeground(), chatModel.networkInfo.online, isXauXatTorReady() else {
                    throw RuntimeError(String(localized: "Open XauXat with a network connection to finish setup."))
                }
                // The empty setup store may have closed while setup was in the
                // background. It has no profile/session for activateChat to resume.
                guard isChatStoreOpen() || chatReopenStore() else {
                    throw RuntimeError(String(localized: "XauXat could not reopen its local database. Please retry."))
                }
                if !profileCreated {
                    // Profile startup reconciles tokens too. Keep an old saved
                    // intent from enabling push before this setup applies its choice.
                    xauXatSetNotificationModeIntent(.off)
                    chatModel.notificationMode = .off
                    AppChatState.shared.set(.active)
                    UserDefaults.standard.set(false, forKey: DEFAULT_XAUXAT_EMPTY_SETUP)
                    UserDefaults.standard.synchronize()
                    chatModel.currentUser = try apiCreateActiveUser(Profile(displayName: compactName, fullName: ""))
                    profileCreated = true
                    UserDefaults.standard.set(false, forKey: DEFAULT_PRIVACY_SHOW_FILE_ENCRYPTION)
                }
                // Also retry startup when profile creation previously succeeded
                // but starting the chat or saving the PIN did not.
                try startChat(onboarding: true)
                guard activateChat() else {
                    throw RuntimeError(String(localized: "XauXat could not activate its local database. Please retry."))
                }

                guard kcAppPassword.set(pin) else {
                    throw RuntimeError(String(localized: "The device Keychain did not save the XauXat PIN"))
                }
                privacyLocalAuthModeDefault.set(.passcode)
                appLocalAuthEnabledGroupDefault.set(true)
                UserDefaults.standard.set(true, forKey: DEFAULT_PERFORM_LA)
                UserDefaults.standard.set(true, forKey: DEFAULT_LA_NOTICE_SHOWN)
                chatModel.contentViewAccessAuthenticated = true

                applySimpleXOnboardingDefaults()
            } catch {
                isCompleting = false
                errorMessage = await xauXatConnectionErrorMessage(error)
            }
        }
    }

    private func applySimpleXOnboardingDefaults() {
        let selectedOperatorIds = Set(chatModel.conditions.serverOperators.filter(\.enabled).map(\.operatorId))
        Task {
            do {
                var updatedConditions = chatModel.conditions
                if !selectedOperatorIds.isEmpty {
                    updatedConditions = try await acceptConditions(
                        conditionsId: chatModel.conditions.currentConditions.conditionsId,
                        operatorIds: Array(selectedOperatorIds)
                    )
                    if let operators = xauXatEnabledOperators(updatedConditions.serverOperators, selectedOperatorIds: selectedOperatorIds) {
                        updatedConditions = try await setServerOperators(operators: operators)
                    }
                }

                await MainActor.run {
                    chatModel.conditions = updatedConditions
                    applySelectedNotificationMode {
                        onboardingStageDefault.set(.onboardingComplete)
                        dismissAllSheets(animated: false) {
                            DispatchQueue.main.async {
                                chatModel.onboardingStage = .onboardingComplete
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    isCompleting = false
                    errorMessage = responseError(error)
                }
            }
        }
    }

    private func applySelectedNotificationMode(_ completion: @escaping () -> Void) {
        guard let notificationMode else { return }
        xauXatApplyNotificationMode(notificationMode, onSuperseded: completion) { enabled in
            if enabled {
                completion()
            } else {
                // Denying the iOS prompt is an Off choice, not a setup failure.
                self.notificationMode = .off
                xauXatApplyNotificationMode(.off) { _ in completion() }
            }
        }
    }
}

private func xauXatEnabledOperators(_ operators: [ServerOperator], selectedOperatorIds: Set<Int64>) -> [ServerOperator]? {
    var operators = operators
    guard !operators.isEmpty else { return nil }

    for index in operators.indices {
        operators[index].enabled = selectedOperatorIds.contains(operators[index].operatorId)
    }

    let hasSMPStorage = operators.contains { $0.enabled && $0.smpRoles.storage }
    let hasSMPProxy = operators.contains { $0.enabled && $0.smpRoles.proxy }
    let hasXFTPStorage = operators.contains { $0.enabled && $0.xftpRoles.storage }
    let hasXFTPProxy = operators.contains { $0.enabled && $0.xftpRoles.proxy }

    if hasSMPStorage && hasSMPProxy && hasXFTPStorage && hasXFTPProxy {
        return operators
    }

    guard let firstEnabledIndex = operators.firstIndex(where: \.enabled) else { return nil }
    if !hasSMPStorage { operators[firstEnabledIndex].smpRoles.storage = true }
    if !hasSMPProxy { operators[firstEnabledIndex].smpRoles.proxy = true }
    if !hasXFTPStorage { operators[firstEnabledIndex].xftpRoles.storage = true }
    if !hasXFTPProxy { operators[firstEnabledIndex].xftpRoles.proxy = true }
    return operators
}

struct XauXatHomeView: View {
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    @EnvironmentObject private var chatModel: ChatModel
    @Environment(\.colorScheme) private var colorScheme
    @Binding var activeUserPickerSheet: UserPickerSheet?

    @State private var tab: XauXatTab = .chats
    @State private var showNewChatSheet = false
    @State private var showQRScanner = false
    @State private var parentSheet: SomeSheet<AnyView>?
    @State private var scrollToItemId: ChatItem.ID?
    @StateObject private var chatTagsModel = ChatTagsModel.shared
    @ObservedObject private var connectionRecovery = XauXatConnectionRecoveryManager.shared

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }

    private var relayNotice: XauXatRelayNotice.Level? {
        switch connectionRecovery.relayStatus {
        case .stable: nil
        case .connecting: .connecting
        case .unstable: .unstable
        }
    }

    var body: some View {
        NavStackCompat(
            isActive: Binding(
                get: { chatModel.chatId != nil },
                set: { if !$0 { chatModel.chatId = nil } }
            ),
            destination: chatView
        ) {
            XauXatBottomNavigation(
                palette: palette,
                selection: $tab,
                unreadCounts: chatModel.xauXatVisibleUnreadCountsForCurrentUser(excludingLocked: true)
            ) { tab in
                VStack(spacing: 0) {
                    XauXatHeader(
                        showsMask: tab != .settings,
                        palette: palette,
                        action: tab == .settings
                            ? nil
                            : { showNewChatSheet = true },
                        qrAction: tab == .settings
                            ? nil
                            : { showQRScanner = true }
                    )

                    Group {
                        switch tab {
                        case .chats:
                            XauXatChatsView(
                                palette: palette,
                                parentSheet: $parentSheet,
                                showNewChatSheet: $showNewChatSheet,
                                relayNotice: relayNotice
                            )
                        case .groups:
                            XauXatChatsView(
                                palette: palette,
                                parentSheet: $parentSheet,
                                showNewChatSheet: $showNewChatSheet,
                                relayNotice: relayNotice,
                                groupsOnly: true
                            )
                        case .contacts:
                            XauXatContactsView(
                                palette: palette,
                                parentSheet: $parentSheet,
                                showNewChatSheet: $showNewChatSheet
                            )
                        case .notes:
                            XauXatNotesView(palette: palette)
                                .safeAreaInset(edge: .bottom) {
                                    if !plusEntitlements.hasAccess {
                                        Text("Free includes one local vault with 5 files and unlimited text notes. Files stay on this iPhone.")
                                            .font(.footnote)
                                            .foregroundStyle(palette.muted)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 22)
                                            .padding(.bottom, 12)
                                    }
                                }
                        case .settings:
                            XauXatSettingsHome(
                                palette: palette,
                                activeUserPickerSheet: $activeUserPickerSheet
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(palette.background.ignoresSafeArea())
            }
            .navigationBarHidden(true)
        }
        .tint(palette.ink)
        .accentColor(palette.ink)
        .appSheet(isPresented: $showNewChatSheet) {
            XauXatNewChatSheet(palette: palette)
        }
        .appSheet(isPresented: $showQRScanner) {
            NavigationView {
                NewChatView(
                    selection: .connect,
                    showQRCodeScanner: true,
                    xauXatStyle: true
                )
                .modifier(ThemedBackground(grouped: true))
            }
        }
        .appSheet(
            item: $activeUserPickerSheet,
            onDismiss: { chatModel.laRequest = nil },
            content: { UserPickerSheetView(sheet: $0) }
        )
        .sheet(item: $parentSheet) { sheet in
            if #available(iOS 16.0, *) {
                sheet.content.presentationDetents([.fraction(sheet.fraction)])
            } else {
                sheet.content
            }
        }
        .environmentObject(chatTagsModel)
        .onChange(of: connectionRecovery.relayStatus) { status in
            // A status message has to reach VoiceOver without taking focus.
            guard status == .unstable, tab == .chats || tab == .groups, chatModel.chatId == nil else { return }
            UIAccessibility.post(
                notification: .announcement,
                argument: NSLocalizedString(
                    "Still connecting to relays. New messages may arrive late.",
                    comment: "VoiceOver announcement on the chat list"
                )
            )
        }
    }

    @ViewBuilder private func chatView() -> some View {
        if let chatId = chatModel.chatId, let chat = chatModel.getChat(chatId) {
            if chat.chatInfo.isSharedVault && !plusEntitlements.isAuthorized(for: .sharedVaults) {
                XauXatPlusView()
            } else {
                let itemsModel = ItemsModel.shared
                ChatView(
                    chat: chat,
                    im: itemsModel,
                    mergedItems: BoxedValue(MergedItems.create(itemsModel, [])),
                    floatingButtonModel: FloatingButtonModel(im: itemsModel),
                    scrollToItemId: $scrollToItemId
                )
            }
        }
    }
}

private struct XauXatNavigationSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let palette: XauXatPalette

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(palette.surface, in: Capsule())
                .overlay(Capsule().stroke(palette.muted, lineWidth: 1).allowsHitTesting(false))
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                content.glassEffect(.regular, in: Capsule())
            } else {
                content.background(.regularMaterial, in: Capsule())
            }
            #else
            content.background(.regularMaterial, in: Capsule())
            #endif
        }
    }
}

private struct XauXatHeader: View {
    let showsMask: Bool
    let palette: XauXatPalette
    let action: (() -> Void)?
    let qrAction: (() -> Void)?

    var body: some View {
        HStack {
            if showsMask {
                XauXatMask(accent: palette.ivory, eyeColor: palette.ink, compact: true)
            }
            Spacer()

            if qrAction != nil || action != nil {
                HStack(spacing: 0) {
                    if let qrAction {
                        Button(action: qrAction) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 22, weight: .medium))
                                .foregroundStyle(palette.ink)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Scan QR code")
                    }

                    if let action {
                        Button(action: action) {
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(palette.ivoryInk)
                                .frame(width: 32, height: 32)
                                .background(palette.ivory, in: Circle())
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("New conversation")
                    }
                }
                .buttonStyle(.plain)
                .modifier(XauXatNavigationSurface(palette: palette))
            }
        }
        .frame(height: 48)
        .padding(.horizontal, 22)
        .background(palette.background)
    }
}

// Pin the owner's identity and the precise deletion semantics before the PIN prompt.
struct XauXatDeleteOwner: Equatable {
    let userID: Int64?
    let scope: XauXatStorageScope

    init(_ model: ChatModel) {
        userID = model.currentUser?.userId
        scope = xauXatStorageScope()
    }

    @MainActor
    func authorize(vaults: ArraySlice<Chat>, requireAppPIN: Bool, current: @escaping () -> Bool, perform: @escaping () -> Void) {
        let model = ChatModel.shared
        guard current(), userID != nil, self == XauXatDeleteOwner(model),
              model.laRequest == nil, model.vaultPINRequest == nil else { return }
        if let vault = vaults.first {
            guard let record = model.vaultLockRecord(for: vault.id), record.valid else {
                AlertManager.shared.showAlertMsg(title: "Open the vault to set its PIN first.")
                return
            }
            model.requestVaultPIN(vault.id) {
                // Commit nothing until every selected vault has been authenticated.
                DispatchQueue.main.async {
                    self.authorize(vaults: vaults.dropFirst(),
                                   requireAppPIN: requireAppPIN || record.lock == .faceID,
                                   current: current, perform: perform)
                }
            }
            return
        }
        guard requireAppPIN else { perform(); return }
        guard XauXatPINAttemptStore.shared.status().lockRemaining == nil else {
            AlertManager.shared.showAlertMsg(title: "Wait until the app PIN lockout ends.")
            return
        }
        let item = scope == .decoy ? kcDecoyPassword : kcAppPassword
        guard let pin = item.get(), !pin.isEmpty else {
            AlertManager.shared.showAlertMsg(title: "Set an app PIN in App Lock before deleting.")
            return
        }
        model.laRequest = LocalAuthRequest(
            title: "Enter PIN to delete",
            reason: NSLocalizedString("Confirm deletion with your app PIN.", comment: "Delete authorization"),
            password: pin, isAppUnlock: false, selfDestruct: false, isDeletion: true
        ) { result in
            guard case .success = result, item.get() == pin else { return }
            perform()
        }
    }

    @MainActor
    func clear(_ chat: Chat) async -> Alert? {
        do {
            let info = try await apiClearChat(type: chat.chatInfo.chatType, id: chat.chatInfo.apiId)
            let model = ChatModel.shared
            if self == XauXatDeleteOwner(model), model.getChat(chat.id) === chat { model.clearChat(info) }
            return nil
        } catch {
            return mkAlert(title: "Error clearing conversation", message: "\(responseError(error))")
        }
    }

    // Detail sheets cover the root PIN overlay. Dismiss them before starting
    // authentication, keeping the confirmed target and owner across dismissal.
    static func request(_ chat: Chat, action: @escaping @MainActor (XauXatDeleteOwner) async -> Void) {
        Task { @MainActor in
            let model = ChatModel.shared
            let owner = XauXatDeleteOwner(model)
            let id = chat.id
            let active = chat.chatInfo.contact?.active
            let hidden = xauXatIsChatHidden(id)
            let locked = xauXatIsChatLocked(id)
            @MainActor func current() -> Bool {
                UIApplication.shared.applicationState == .active &&
                owner == XauXatDeleteOwner(model) && model.chatRunning == true &&
                model.getChat(id) === chat && !model.deletedChats.contains(id) &&
                chat.chatInfo.contact?.active == active &&
                xauXatIsChatHidden(id) == hidden && xauXatIsChatLocked(id) == locked
            }
            guard current(), model.laRequest == nil, model.vaultPINRequest == nil else { return }
            let vault = chat.chatInfo.chatType == .local
            @MainActor func prompt() {
                let vaults: [Chat] = vault ? [chat] : []
                owner.authorize(vaults: vaults[...], requireAppPIN: !vault, current: current) {
                    Task { @MainActor in
                        guard current() else { return }
                        await action(owner)
                    }
                }
            }
            if SceneDelegate.windowStatic?.rootViewController?.presentedViewController != nil {
                dismissAllSheets(animated: false, completion: prompt)
            } else {
                prompt()
            }
        }
    }

    static func requestClear(_ chat: Chat) {
        request(chat) { owner in
            if let error = await owner.clear(chat), owner == XauXatDeleteOwner(.shared) {
                AlertManager.shared.showAlert(error)
            }
        }
    }

    static func requestGroupDeletion(_ chat: Chat) {
        request(chat) { owner in
            guard case .group = chat.chatInfo else { return }
            let model = ChatModel.shared
            let id = chat.id
            do {
                try await apiDeleteChat(type: .group, id: chat.chatInfo.apiId)
                guard owner == XauXatDeleteOwner(model), model.getChat(id) === chat else { return }
                if model.chatId == id { model.chatId = nil }
                model.removeChat(id)
            } catch {
                if owner == XauXatDeleteOwner(model) {
                    AlertManager.shared.showAlertMsg(title: "Error deleting chat!", message: "Error: \(responseError(error))")
                }
            }
        }
    }
}

private struct XauXatChatsView: View {
    @StateObject private var deletion = XauXatDeletion()
    @EnvironmentObject private var chatModel: ChatModel
    let palette: XauXatPalette
    @Binding var parentSheet: SomeSheet<AnyView>?
    @Binding var showNewChatSheet: Bool
    var relayNotice: XauXatRelayNotice.Level? = nil
    var groupsOnly = false

    @State private var searchText = ""
    @State private var searchRevealed = false
    @State private var hiddenAccess: HiddenGroupAccess?
    @State private var searchTask: Task<Void, Never>?
    @State private var chatSwipeActive = false

    private var chats: [Chat] {
        guard let hidden = try? xauXatReadHiddenChats() else { return [] }
        let availableChats = chatModel.chats.filter { chat in
            guard !chat.chatInfo.chatDeleted,
                  !chat.chatInfo.contactCard,
                  !chat.chatInfo.isSharedVault,
                  !hidden.contains(chat.id) else {
                return false
            }

            switch chat.chatInfo {
            case let .group(info, nil):
                return groupsOnly ? !info.isChannel : info.isChannel
            case .group, .local:
                // Support and reports belong to their parent. Local vaults have their own tab.
                return false
            default:
                return !groupsOnly
            }
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !query.isEmpty else {
            return availableChats
        }

        return availableChats.filter {
            $0.chatInfo.chatViewName.localizedCaseInsensitiveContains(query)
        }
    }

    private func closeHiddenSearch() {
        searchTask?.cancel()
        searchTask = nil
        hiddenAccess = nil
        if searchText.allSatisfy({ $0.isNumber }) { searchText = "" }
    }

    private func submitSearch() {
        // Only explicit submission counts as an attempt, never intermediate keystrokes.
        guard groupsOnly, searchText.utf8.count == 6, searchText.allSatisfy({ $0.isNumber }) else { return }
        searchTask?.cancel()
        let query = searchText
        searchTask = Task { @MainActor in
            guard let access = await HiddenGroupAccess.search(query), !Task.isCancelled,
                  query == searchText, access.current else { return }
            searchText = ""
            hiddenAccess = access
        }
    }

    private func hiddenResults(_ access: HiddenGroupAccess) -> some View {
        let archived = chatModel.chats.filter { chat in
            guard case .group(_, nil) = chat.chatInfo, !chat.chatInfo.isSharedVault else { return false }
            return access.contains(chat.id) && !chat.chatInfo.chatDeleted
        }
        return VStack(spacing: 0) {
            HStack {
                Label("Hidden groups", systemImage: "archivebox")
                    .font(.headline)
                Spacer()
                Button("Close") { closeHiddenSearch() }
            }
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 22)
            .padding(.bottom, 12)
            ScrollView {
                LazyVStack(spacing: 0) {
                    if archived.isEmpty {
                        Text("No groups yet.")
                            .foregroundStyle(palette.muted)
                            .padding(.top, 30)
                    }
                    ForEach(archived, id: \.viewId) { chat in
                        Button {
                            closeHiddenSearch()
                            ItemsModel.shared.openHiddenGroup(chat, access: access)
                        } label: {
                            XauXatChatRow(chat: chat, palette: palette, contactStyle: false,
                                         isHorizontallyRevealed: false, isConversationLocked: xauXatIsChatLocked(chat.id))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("xauxat.hiddenGroup.\(chat.id)")
                    }
                }
                .padding(.horizontal, 22)
            }
        }
        .privacySensitive()
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(palette.muted)

            TextField(groupsOnly ? LocalizedStringKey("Search groups") : "Search conversations", text: $searchText)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(palette.ink)
                .tint(palette.ink)
                .autocorrectionDisabled()
                .privacySensitive()
                .submitLabel(.search)
                .onSubmit { submitSearch() }
                .onChange(of: searchText) { _ in searchTask?.cancel() }

            if groupsOnly && HiddenGroupAccess.usesAppPIN {
                Button {
                    closeHiddenSearch()
                    HiddenGroupAccess.openLinkedArchive { archive in
                        searchText = ""
                        hiddenAccess = archive
                    }
                } label: {
                    Image(systemName: "archivebox")
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hidden groups")
                .accessibilityIdentifier("xauxat.search.archive")
            }

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(
            palette.surface,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .padding(.horizontal, 22)
        .padding(.bottom, 12)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(groupsOnly ? LocalizedStringKey("Groups") : "Chats")
                .accessibilityAddTraits(.isHeader)
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(palette.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, searchRevealed || relayNotice != nil ? 18 : 6)

            if let access = hiddenAccess, access.current {
                hiddenResults(access)
            } else {
                visibleChats
            }
        }
        .onDisappear { closeHiddenSearch() }
        .onChange(of: chatModel.currentUser?.userId) { _ in closeHiddenSearch() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            closeHiddenSearch()
        }
        .animation(.easeOut(duration: 0.20), value: relayNotice)
    }

    private var visibleChats: some View {
        Group {
            XauXatDeletionBar(deletion: deletion, kind: .conversations, visible: chats)
            if let relayNotice {
                XauXatRelayNotice(level: relayNotice, palette: palette)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }

            if searchRevealed {
                searchBar
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .top).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)
                        )
                    )
            }

            if chats.isEmpty && searchText.isEmpty {
                XauXatEmptyState(
                    palette: palette,
                    title: groupsOnly ? "No groups yet." : "No conversations yet.",
                    subtitle: groupsOnly ? "Use + to create a group or scan a group QR code to join." : "Your private space starts here.",
                    actionTitle: groupsOnly ? "New group or invitation" : "Start a conversation",
                    action: { showNewChatSheet = true }
                )
                .contentShape(Rectangle())
                .modifier(searchPull)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if chats.isEmpty {
                            VStack(spacing: 8) {
                                Text("No results")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(palette.ink)

                                Text(groupsOnly ? LocalizedStringKey("No groups match your search.") : "No conversations match your search.")
                                    .font(.system(size: 14, weight: .regular))
                                    .foregroundStyle(palette.muted)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 30)
                        } else {
                            ForEach(chats, id: \.viewId) { chat in
                                XauXatSelectableRow(deletion: deletion, chat: chat, kind: .conversations) {
                                    XauXatChatDestination(
                                        deletion: deletion,
                                        chat: chat,
                                        palette: palette,
                                        parentSheet: $parentSheet,
                                        contactStyle: false,
                                        chatSwipeActive: $chatSwipeActive
                                    )
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 22)
                }
                .modifier(searchPull)
                .refreshable {
                    do {
                        try await reconnectAllServers()
                    } catch {
                        let message = await xauXatConnectionErrorMessage(error)
                        AlertManager.shared.showAlertMsg(title: "Error reconnecting servers", message: "\(message)")
                    }
                }
            }
        }
    }

    private var searchPull: XauXatListPan {
        XauXatListPan(horizontal: false) { distance in
            guard !chatSwipeActive && searchText.isEmpty else { return }
            if !searchRevealed && distance >= 38 {
                withAnimation(.easeOut(duration: 0.20)) { searchRevealed = true }
            } else if searchRevealed && distance <= -28 {
                withAnimation(.easeOut(duration: 0.20)) { searchRevealed = false }
            }
        } ended: { _ in }
    }
}

/// Explains a missing message before the user starts pulling to refresh:
/// relay sessions are not ready yet, or have not become ready in a long time.
private struct XauXatRelayNotice: View {
    enum Level { case connecting, unstable }
    let level: Level
    let palette: XauXatPalette

    var body: some View {
        switch level {
        case .connecting:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(palette.muted)
                Text("Connecting to relays…")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(palette.muted)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("xauxat.relayNotice.connecting")
        case .unstable:
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Still connecting to relays")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    Text("New messages may arrive late. Keep XauXat open while it reconnects.")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                palette.surface,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("xauxat.relayNotice.unstable")
        }
    }
}

private enum VaultTint: String, CaseIterable {
    case blue, green, orange, purple, pink, teal

    var color: Color {
        switch self {
        case .blue: .blue
        case .green: .green
        case .orange: .orange
        case .purple: .purple
        case .pink: .pink
        case .teal: .teal
        }
    }

    var label: LocalizedStringKey {
        switch self {
        case .blue: "Blue"
        case .green: "Green"
        case .orange: "Orange"
        case .purple: "Purple"
        case .pink: "Pink"
        case .teal: "Teal"
        }
    }
}

private struct VaultEditSession: Identifiable {
    let id = UUID()
    let userID: Int64
    let scope: XauXatStorageScope
    let chatID: ChatId
    let storage: XauXatVaultStorage
    let original: Data
    let record: VaultPINRecord
}

private struct VaultEditor: View {
    @EnvironmentObject private var model: ChatModel
    @EnvironmentObject private var plus: XauXatPlusEntitlements
    @Binding var editing: VaultEditSession?
    let session: VaultEditSession
    @State private var name = ""
    @State private var tint = VaultTint.blue
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Vault name", text: $name)
                        .autocorrectionDisabled()
                        .onChange(of: name) { name = String($0.prefix(40)) }
                    Picker("Icon color", selection: $tint) {
                        ForEach(VaultTint.allCases, id: \.self) { choice in
                            Label { Text(choice.label) } icon: {
                                Image(systemName: "lock.square.fill").foregroundColor(choice.color)
                            }
                            .tag(choice)
                        }
                    }
                }
                .disabled(!plus.isAuthorized(for: .multipleVaults))
            }
            .navigationTitle("Edit vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { editing = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(saving)
                }
            }
            .disabled(saving)
            .alert("Could not save vault settings.", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            }
            .onAppear {
                name = session.record.vaultName ?? ""
                tint = VaultTint(rawValue: session.record.vaultColor ?? "") ?? .blue
            }
        }
        .navigationViewStyle(.stack)
    }

    private func save() {
        saving = true
        defer { saving = false }
        guard editing?.id == session.id, model.currentUser?.userId == session.userID,
              session.scope == xauXatStorageScope(), model.chatRunning == true,
              model.getChat(session.chatID)?.chatInfo.chatType == .local,
              UIApplication.shared.applicationState != .background else { editing = nil; return }
        var record = session.record
        if plus.isAuthorized(for: .multipleVaults) {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            record.vaultName = trimmed.isEmpty ? nil : trimmed
            record.vaultColor = tint.rawValue
        } else {
            failed = true
            return
        }
        do {
            try session.storage.replace(session.original, with: JSONEncoder().encode(record))
            model.objectWillChange.send()
            editing = nil
        } catch { failed = true }
    }
}

private struct SharedVaultRow: View {
    @EnvironmentObject private var plus: XauXatPlusEntitlements
    let showPlus: () -> Void
    @ObservedObject var chat: Chat
    let palette: XauXatPalette
    @State private var joining = false
    @State private var confirmJoin = false

    var body: some View {
        if let group = chat.chatInfo.groupInfo {
            let invited = group.membership.memberStatus == .memInvited
            Button {
                guard plus.isAuthorized(for: .sharedVaults) else { showPlus(); return }
                if invited { confirmJoin = true }
                else { ItemsModel.shared.loadOpenChat(chat.id) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.2.fill")
                        .foregroundStyle(palette.ink)
                        .frame(width: 44, height: 44)
                        .background(palette.raised, in: Circle())
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.displayName).font(.headline).foregroundStyle(palette.ink).lineLimit(1)
                        Text(invited ? LocalizedStringKey("Join shared vault") : "Shared vault")
                            .font(.caption).foregroundStyle(palette.muted)
                    }
                    Spacer()
                    if joining { ProgressView() }
                    else { Image(systemName: invited ? "person.badge.plus" : "lock.fill").foregroundStyle(palette.muted) }
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .disabled(joining)
            .accessibilityIdentifier("xauxat.vault.shared.\(chat.id)")
            .alert("Join shared vault", isPresented: $confirmJoin) {
                Button("Join shared vault") {
                    guard ChatModel.shared.getChat(chat.id) === chat, invited else { return }
                    joining = true
                    joinGroup(group.groupId, sharedVault: true) { await MainActor.run { joining = false } }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text(sharedVaultNotice) }
        }
    }
}

private struct XauXatNotesView: View {
    @StateObject private var deletion = XauXatDeletion()
    @EnvironmentObject private var chatModel: ChatModel
    @EnvironmentObject private var plus: XauXatPlusEntitlements
    @Environment(\.scenePhase) private var phase
    @State private var editing: VaultEditSession?
    @State private var creatingSharedVault = false
    @State private var creating = false
    @State private var showPlus = false
    let palette: XauXatPalette

    private var sharedVaults: [Chat] {
        chatModel.chats.filter { chat in
            guard case .group(_, nil) = chat.chatInfo else { return false }
            return chat.chatInfo.isSharedVault && !chat.chatInfo.chatDeleted && !xauXatIsChatHidden(chat.id)
        }
    }

    private var folders: [NoteFolder] {
        chatModel.chats.compactMap { chat -> NoteFolder? in
            guard case let .local(folder) = chat.chatInfo, folder.ready,
                  !chat.chatInfo.chatDeleted else { return nil }
            return folder
        }.sorted { $0.noteFolderId < $1.noteFolderId }
    }

    var body: some View {
        VStack(spacing: 0) {
            XauXatDeletionBar(deletion: deletion, kind: .vault,
                               visible: folders.compactMap { chatModel.getChat($0.id) },
                               selectedName: { chat in
                                   guard case let .local(folder) = chat.chatInfo else { return chat.chatInfo.chatViewName }
                                   return folder.vaultTitle(try? chatModel.vaultRecord(folder))
                               })
            Text("Vault")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(palette.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, 18)
            ScrollView {
                LazyVStack(spacing: 4) {
                    if folders.isEmpty {
                        Text("Vault unavailable").foregroundStyle(palette.muted)
                    } else {
                        ForEach(folders) { folder in
                            if let chat = chatModel.getChat(folder.id) {
                                let record = try? chatModel.vaultRecord(folder)
                                XauXatSelectableRow(deletion: deletion, chat: chat, kind: .vault,
                                                   selectionLabel: folder.vaultTitle(record)) {
                                    vaultRow(folder, record: record)
                                }
                            }
                        }
                        Button {
                            if plus.isAuthorized(for: .multipleVaults) {
                                beginVaultSetup()
                            } else {
                                showPlus = true
                            }
                        } label: {
                            Label("Add vault", systemImage: "plus.circle")
                                .font(.headline)
                                .foregroundStyle(palette.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 16)
                        }
                        .disabled(deletion.selection != nil)
                    }
                    if deletion.selection == nil {
                        Divider().padding(.vertical, 10)
                        Text("Shared vaults")
                            .font(.headline)
                            .foregroundStyle(palette.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(sharedVaults, id: \.viewId) { chat in
                            SharedVaultRow(showPlus: { showPlus = true }, chat: chat, palette: palette)
                        }
                        Button {
                            if plus.isAuthorized(for: .sharedVaults) { creatingSharedVault = true }
                            else { showPlus = true }
                        } label: {
                            HStack {
                                Label("Create shared vault", systemImage: "person.2.badge.plus")
                                Spacer()
                                Text(verbatim: "Plus").font(.caption.bold()).foregroundStyle(palette.muted)
                            }
                            .font(.headline)
                            .foregroundStyle(palette.ink)
                            .padding(.vertical, 16)
                        }
                        .accessibilityIdentifier("xauxat.vault.createShared")
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 22)
                .disabled(creating || chatModel.vaultPINRequest != nil || chatModel.chatRunning != true)
            }
        }
        .sheet(isPresented: $creatingSharedVault) {
            NavigationView {
                AddGroupView(sharedVault: true)
                    .navigationTitle("Create shared vault")
                    .navigationBarTitleDisplayMode(.inline)
            }
            .navigationViewStyle(.stack)
        }
        .sheet(item: $editing) { session in VaultEditor(editing: $editing, session: session) }
        .sheet(isPresented: $showPlus) { NavigationView { XauXatPlusView() } }
        .onChange(of: chatModel.currentUser?.userId) { _ in
            editing = nil
            creatingSharedVault = false
        }
        .onChange(of: phase) { if $0 == .background { editing = nil } }
    }

    private func vaultRow(_ folder: NoteFolder, record: VaultPINRecord?) -> some View {
        HStack(spacing: 12) {
            Button {
                ItemsModel.shared.loadOpenChat(folder.id)
            } label: {
                HStack(spacing: 14) {
                    let tint = record?.vaultColor.flatMap(VaultTint.init(rawValue:))?.color
                    Image(systemName: "lock.square.fill")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(tint ?? palette.ivoryInk)
                        .frame(width: 50, height: 50)
                        .background(tint?.opacity(0.16) ?? palette.ivory, in: Circle())
                    VStack(alignment: .leading, spacing: 5) {
                        Text(folder.vaultTitle(record))
                            .font(.headline)
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                        if folder.additionalFolderID == nil && folders.count > 1 {
                            Text("Primary vault")
                                .font(.subheadline)
                                .foregroundStyle(palette.muted)
                        }
                        if record?.lock == .faceID {
                            Label("Face ID", systemImage: "faceid")
                                .font(.subheadline)
                                .foregroundStyle(palette.muted)
                        } else {
                            Text("Only you can access this vault.")
                                .font(.subheadline)
                                .foregroundStyle(palette.muted)
                        }
                    }
                    Spacer()
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            Menu {
                Button {
                    if plus.isAuthorized(for: .multipleVaults) {
                        edit(folder)
                    } else { showPlus = true }
                } label: { Label("Edit vault", systemImage: "pencil") }
                if record?.lock == .separatePIN {
                    Button {
                        chatModel.requestVaultPIN(folder.id, change: true) {}
                    } label: { Label("Change vault PIN", systemImage: "key") }
                }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(palette.ink).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Vault options")
        }
    }

    @MainActor private func beginVaultSetup() {
        guard !creating, let userID = chatModel.currentUser?.userId,
              let primary = folders.first(where: { $0.additionalFolderID == nil }) else { return }
        let scope = xauXatStorageScope()
        do {
            // Recover a folder from an interrupted write in a previous session.
            for folder in folders where folder.additionalFolderID != nil {
                if try chatModel.vaultRecord(folder) == nil { edit(folder); return }
            }
        } catch { chatModel.showVaultError(); return }

        // Cancellation at either the app prompt or PIN confirmation leaves
        // the database and all existing vault credentials untouched.
        chatModel.requestVaultPIN(primary.id, prepareNewVault: { record in
            creating = true
            Task { @MainActor in
                defer { creating = false }
                guard record.valid, phase == .active, plus.isAuthorized(for: .multipleVaults) else { return }
                do {
                    let data = try JSONEncoder().encode(record)
                    let chat = try await apiCreateVault(userID: userID, scope: scope)
                    guard chatModel.currentUser?.userId == userID, xauXatStorageScope() == scope,
                          chatModel.chatRunning == true, case let .local(folder) = chat.chatInfo,
                          let folderID = folder.additionalFolderID else { return }
                    if chatModel.getChat(chat.id) == nil { chatModel.addChat(chat) }
                    let storage = try XauXatVaultStorage(userID: userID, scope: scope, additionalFolderID: folderID)
                    try storage.replace(nil, with: data)
                    if phase == .active { openEditor(folder) }
                } catch {
                    AlertManager.shared.showAlert(mkAlert(title: "Could not create vault."))
                }
            }
        }) {}
    }

    private func edit(_ folder: NoteFolder) {
        chatModel.requestVaultPIN(folder.id) { openEditor(folder) }
    }

    private func openEditor(_ folder: NoteFolder) {
        guard let userID = chatModel.currentUser?.userId else { return }
        let scope = xauXatStorageScope()
        do {
            let storage = try XauXatVaultStorage(userID: userID, scope: scope,
                                                additionalFolderID: folder.additionalFolderID)
            guard let original = try storage.read() else { throw CancellationError() }
            let record = try JSONDecoder().decode(VaultPINRecord.self, from: original)
            editing = VaultEditSession(userID: userID, scope: scope, chatID: folder.id,
                                       storage: storage, original: original, record: record)
        } catch { chatModel.showVaultError() }
    }
}

private struct XauXatContactsView: View {
    @StateObject private var deletion = XauXatDeletion()
    @EnvironmentObject private var chatModel: ChatModel
    let palette: XauXatPalette
    @Binding var parentSheet: SomeSheet<AnyView>?
    @Binding var showNewChatSheet: Bool

    @State private var searchText = ""
    @State private var searchRevealed = false

    private var contacts: [Chat] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
        return chatModel.chats.filter { chat in
            guard case let .direct(contact) = chat.chatInfo,
                  contact.active,
                  !contact.isContactCard,
                  !xauXatIsChatLocked(chat.id),
                  !xauXatIsChatHidden(chat.id) else { return false }

            return query.isEmpty || contact.chatViewName.localizedLowercase.contains(query)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(palette.muted)

            TextField("Search contacts", text: $searchText)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(palette.ink)
                .tint(palette.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(
            palette.surface,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .padding(.horizontal, 22)
        .padding(.bottom, 12)
    }

    var body: some View {
        VStack(spacing: 0) {
            XauXatDeletionBar(deletion: deletion, kind: .contacts, visible: contacts)
            Text("Contacts")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(palette.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, searchRevealed ? 18 : 6)

            if searchRevealed {
                searchBar
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .top).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)
                        )
                    )
            }

            if contacts.isEmpty && searchText.isEmpty {
                XauXatEmptyState(
                    palette: palette,
                    title: "No contacts yet.",
                    subtitle: "Create a private QR code to connect.",
                    action: { showNewChatSheet = true }
                )
                .offset(y: -5)
                .contentShape(Rectangle())
                .modifier(searchPull)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if contacts.isEmpty {
                            VStack(spacing: 8) {
                                Text("No matching contacts.")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(palette.ink)

                                Text("Try a different name.")
                                    .font(.system(size: 14, weight: .regular))
                                    .foregroundStyle(palette.muted)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 30)
                        } else {
                            ForEach(contacts, id: \.viewId) { chat in
                                XauXatSelectableRow(deletion: deletion, chat: chat, kind: .contacts) {
                                    XauXatChatDestination(
                                        deletion: deletion,
                                        chat: chat,
                                        palette: palette,
                                        parentSheet: $parentSheet,
                                        contactStyle: true,
                                        chatSwipeActive: .constant(false)
                                    )
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 22)
                }
                .modifier(searchPull)
            }
        }
    }

    private var searchPull: XauXatListPan {
        XauXatListPan(horizontal: false) { distance in
            guard searchText.isEmpty else { return }
            if !searchRevealed && distance >= 38 {
                withAnimation(.easeOut(duration: 0.20)) { searchRevealed = true }
            } else if searchRevealed && distance <= -28 {
                withAnimation(.easeOut(duration: 0.20)) { searchRevealed = false }
            }
        } ended: { _ in }
    }
}

private enum XauXatDeleteKind {
    case conversations, contacts, vault

    var warning: LocalizedStringKey {
        switch self {
        case .conversations: return "Chat history is cleared only for you. Active contacts are kept. Inactive contacts are removed with their messages."
        case .contacts: return "The selected contacts and their conversations will be permanently deleted."
        case .vault: return "All messages and files in the selected vaults will be permanently deleted. The vaults and their locks will remain."
        }
    }

    func allows(_ chat: Chat) -> Bool {
        guard !xauXatIsChatHidden(chat.id), self == .contacts || !chat.chatInfo.chatDeleted else { return false }
        switch chat.chatInfo {
        case let .direct(contact):
            return self != .vault && !contact.isContactCard
        case .group: return self == .conversations && !chat.chatInfo.isSharedVault
        case .local: return self == .vault
        default: return false
        }
    }
}

private struct XauXatDeleteTarget {
    let chat: Chat
    let id: String
    let active: Bool?
    let locked: Bool

    init(_ chat: Chat) {
        self.chat = chat
        id = chat.id
        active = chat.chatInfo.contact?.active
        locked = xauXatIsChatLocked(chat.id)
    }

    func valid(_ kind: XauXatDeleteKind, _ model: ChatModel) -> Bool {
        model.chatRunning == true && !model.deletedChats.contains(id)
            && model.chats.contains(where: { $0 === chat && $0.id == id })
            && chat.chatInfo.contact?.active == active && kind.allows(chat)
            && xauXatIsChatLocked(id) == locked
    }
}

@MainActor
private final class XauXatDeletion: ObservableObject {
    @Published var selection: Set<String>?
    @Published var error: SomeAlert?
    @Published var busy = false
    private var generation = UUID()

    func cancel() {
        generation = UUID()
        selection = nil
        busy = false
    }

    func toggle(_ chat: Chat) {
        if selection?.contains(chat.viewId) == true {
            selection?.remove(chat.viewId)
        } else {
            selection?.insert(chat.viewId)
        }
    }

    func request(_ targets: [XauXatDeleteTarget], kind: XauXatDeleteKind) {
        let model = ChatModel.shared
        guard !busy, !targets.isEmpty,
              targets.allSatisfy({ $0.valid(kind, model) }) else { return }
        let owner = XauXatDeleteOwner(model)
        generation = UUID()
        let token = generation
        let vaults = kind == .vault ? targets.map(\.chat) : []
        owner.authorize(vaults: vaults[...], requireAppPIN: kind != .vault, current: { [weak self] in
            self?.generation == token && targets.allSatisfy { $0.valid(kind, model) }
        }) { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token, !self.busy else { return }
                @MainActor func current() -> Bool {
                    self.generation == token && owner == XauXatDeleteOwner(model)
                        && UIApplication.shared.applicationState == .active
                }
                self.busy = true
                defer { if self.generation == token { self.cancel() } }
                for target in targets {
                    guard current(), target.valid(kind, model) else { return }
                    let failure: Alert?
                    if let active = target.active {
                        let mode: ChatDeleteMode = kind == .contacts || !active
                            ? .full(notify: false) : .messages
                        failure = await deleteContactChat(target.chat, chatDeleteMode: mode,
                                                          stillCurrent: { owner == XauXatDeleteOwner(model) })
                    } else {
                        failure = await owner.clear(target.chat)
                    }
                    if let failure {
                        if current() { self.error = SomeAlert(alert: failure, id: "deleteHomeConversation") }
                        return
                    }
                }
            }
        }
    }
}

private struct XauXatDeletionBar: View {
    @EnvironmentObject private var model: ChatModel
    @ObservedObject var deletion: XauXatDeletion
    let kind: XauXatDeleteKind
    let visible: [Chat]
    var selectedName: ((Chat) -> String)? = nil
    @State private var pending: [XauXatDeleteTarget] = []
    @State private var confirming = false

    private var eligible: [Chat] {
        visible.filter { kind.allows($0) && !model.deletedChats.contains($0.id) }
    }

    var body: some View {
        VStack {
            if let selected = deletion.selection {
                HStack {
                    Button("Cancel") { deletion.cancel() }
                    Spacer()
                    Button("Select all") { deletion.selection = Set(eligible.map(\.viewId)) }
                    Spacer()
                    let targets = eligible.filter { selected.contains($0.viewId) }
                    Button(role: .destructive) {
                        pending = targets.map(XauXatDeleteTarget.init)
                        confirming = true
                    } label: {
                        Label("Delete (\(targets.count))", systemImage: "trash")
                    }
                    .disabled(targets.isEmpty || model.chatRunning != true)
                }
                .font(.subheadline)
                .padding(.horizontal, 22)
                .frame(minHeight: 44)
                .disabled(deletion.busy)
                .overlay { if deletion.busy { ProgressView() } }
            }
        }
        .onChange(of: eligible.map(\.viewId)) { ids in
            deletion.selection?.formIntersection(ids)
        }
        .onChange(of: XauXatDeleteOwner(model)) { _ in reset() }
        // Face ID may temporarily deactivate the scene during a vault challenge.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in reset() }
        .onDisappear { reset() }
        .alert("Delete selected items?", isPresented: $confirming) {
            Button("Delete", role: .destructive) {
                guard pending.allSatisfy({ target in eligible.contains(where: { $0 === target.chat }) }) else { return }
                deletion.request(pending, kind: kind)
                pending = []
            }
            Button("Cancel", role: .cancel) { pending = [] }
        } message: {
            if kind == .conversations && pending.allSatisfy({ $0.active == nil }) {
                Text("All messages will be deleted - this cannot be undone! The messages will be deleted ONLY for you.")
            } else if let selectedName {
                Text(kind.warning) + Text(verbatim: "\n\n" + pending.map { selectedName($0.chat) }.joined(separator: "\n"))
            } else {
                Text(kind.warning)
            }
        }
        .alert(item: $deletion.error) { $0.alert }
    }

    private func reset() {
        confirming = false
        pending = []
        deletion.cancel()
    }
}

private struct XauXatSelectableRow<Content: View>: View {
    @ObservedObject var deletion: XauXatDeletion
    let chat: Chat
    let kind: XauXatDeleteKind
    var selectionLabel: String? = nil
    @ViewBuilder let content: () -> Content

    @ViewBuilder var body: some View {
        if let selected = deletion.selection {
            let checked = selected.contains(chat.viewId)
            HStack(spacing: 8) {
                if kind.allows(chat) {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                }
                content().allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture { deletion.toggle(chat) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: selectionLabel ?? chat.chatInfo.chatViewName))
            .accessibilityAddTraits(checked ? [.isButton, .isSelected] : [.isButton])
            .disabled(!kind.allows(chat) || deletion.busy)
        } else if kind.allows(chat) {
            content()
                .contextMenu {
                    Button { deletion.selection = [chat.viewId] } label: {
                        Label("Select more", systemImage: "checkmark.circle")
                    }
                }
                .disabled(deletion.busy)
        } else {
            content().disabled(deletion.busy)
        }
    }
}

// Reject the other axis before recognition. Filtering in DragGesture.onChanged
// alone can leave a row holding a vertical pan that belongs to the scroll view.
private struct XauXatListPan: ViewModifier {
    let horizontal: Bool
    let changed: (CGFloat) -> Void
    let ended: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.gesture(DirectionalPan(horizontal: horizontal, changed: changed, ended: ended))
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: horizontal ? 24 : 8)
                    .onChanged { value in
                        let delta = value.translation
                        guard horizontal == (abs(delta.width) > abs(delta.height) * 1.15) else { return }
                        changed(horizontal ? delta.width : delta.height)
                    }
                    .onEnded { value in ended(horizontal ? value.predictedEndTranslation.width : 0) }
            )
        }
    }

    @available(iOS 18.0, *)
    private struct DirectionalPan: UIGestureRecognizerRepresentable {
        let horizontal: Bool
        let changed: (CGFloat) -> Void
        let ended: (CGFloat) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
            Coordinator(horizontal: horizontal)
        }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let pan = UIPanGestureRecognizer()
            pan.maximumNumberOfTouches = 1
            pan.delegate = context.coordinator
            return pan
        }

        func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
            let delta = pan.translation(in: nil)
            switch pan.state {
            case .began, .changed:
                changed(horizontal ? delta.x : delta.y)
            case .ended:
                ended(horizontal ? delta.x + pan.velocity(in: nil).x * 0.2 : 0)
            case .cancelled, .failed:
                ended(0)
            default: break
            }
        }

        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            let horizontal: Bool
            init(horizontal: Bool) { self.horizontal = horizontal }

            func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
                guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
                let delta = pan.translation(in: nil)
                let direction = delta == .zero ? pan.velocity(in: nil) : delta
                return horizontal == (abs(direction.x) > abs(direction.y) * 1.15)
            }

            func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                   shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
                // Search observes vertical movement without consuming scrolling or refresh.
                !horizontal && other is UIPanGestureRecognizer
            }
        }
    }
}

private struct XauXatChatDestination: View {
    @ObservedObject var deletion: XauXatDeletion
    @EnvironmentObject private var chatModel: ChatModel
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    @ObservedObject var chat: Chat
    let palette: XauXatPalette
    @Binding var parentSheet: SomeSheet<AnyView>?
    let contactStyle: Bool
    @Binding var chatSwipeActive: Bool

    @State private var swipeOffset: CGFloat = 0
    @State private var swipeStartOffset: CGFloat = 0
    @State private var isSwiping = false
    @State private var suppressNextOpen = false
    @State private var showMoreActions = false
    @State private var showDeleteConfirmation = false
    @State private var deleteTarget: XauXatDeleteTarget?
    @State private var showDeleteContactConfirmation = false
    @State private var showPlus = false
    private enum PendingAction { case lock, archive }
    @State private var afterDismiss: PendingAction?
    private var locked: Bool { xauXatIsChatLocked(chat.id) }

    private var canArchive: Bool {
        switch chat.chatInfo {
        case .direct, .group(_, nil): return true
        default: return false
        }
    }

    // Four actions must fit a 320 pt screen with 22 pt margins.
    private var actionWidth: CGFloat { canArchive ? 68 : 78 }
    private var actionCount: CGFloat { canArchive ? 4 : (chat.chatInfo.chatType == .local ? 2 : 3) }

    private var actionsWidth: CGFloat {
        actionWidth * actionCount
    }

    var body: some View {
        switch chat.chatInfo {
        // Native List swipeActions do not work in this screen's ScrollView.
        // Keep inactive contacts on the same removable row as active contacts.
        case let .direct(contact) where !contact.isContactCard:
            destination
        case .group, .local:
            destination
        default:
            ChatListNavLink(chat: chat, parentSheet: $parentSheet)
                .frame(minHeight: 76)
        }
    }

    @ViewBuilder
    private var destination: some View {
        if contactStyle {
            rowButton
        } else {
            swipeableRow
                .alert(
                    chat.chatInfo.contact == nil ? "Clear conversation?" : "Delete chat?",
                    isPresented: $showDeleteConfirmation
                ) {
                    Button(chat.chatInfo.contact == nil ? "Clear" : "Delete chat", role: .destructive) {
                        closeSwipe()
                        if let deleteTarget { deletion.request([deleteTarget], kind: .conversations) }
                    }

                    Button("Cancel", role: .cancel) {}
                } message: {
                    if chat.chatInfo.contact == nil {
                        Text("All messages will be deleted - this cannot be undone! The messages will be deleted ONLY for you.")
                    } else if inactiveContact {
                        Text("This contact and its conversation will be permanently deleted.")
                    } else {
                        Text("The conversation will be deleted. The contact will remain in Contacts.")
                    }
                }
                .alert(
                    "Delete contact?",
                    isPresented: $showDeleteContactConfirmation
                ) {
                    Button("Delete contact", role: .destructive) {
                        closeSwipe()
                        if let deleteTarget { deletion.request([deleteTarget], kind: .contacts) }
                    }

                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This contact and its conversation will be permanently deleted.")
                }
                .sheet(isPresented: $showMoreActions, onDismiss: {
                    let action = afterDismiss
                    afterDismiss = nil
                    switch action {
                    case .lock: toggleConversationLock()
                    case .archive: archiveChat()
                    case nil: break
                    }
                }) {
                    XauXatChatMoreSheet(
                        chat: chat,
                        palette: palette,
                        locked: locked,
                        onToggleNotifications: {
                            if let nextMode = chat.chatInfo.nextNtfMode {
                                toggleNotifications(
                                    chat,
                                    enableNtfs: nextMode
                                )
                            }
                        },
                        onArchive: canArchive ? {
                            afterDismiss = .archive
                            showMoreActions = false
                        } : nil,
                        onLock: {
                            afterDismiss = .lock
                            showMoreActions = false
                        },
                        onDeleteChat: {
                            showMoreActions = false

                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                deleteTarget = XauXatDeleteTarget(chat)
                                showDeleteConfirmation = true
                            }
                        },
                        onDeleteContact: {
                            showMoreActions = false

                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                deleteTarget = XauXatDeleteTarget(chat)
                                showDeleteContactConfirmation = true
                            }
                        }
                    )
                }
                .sheet(isPresented: $showPlus) {
                    NavigationView {
                        XauXatPlusView()
                            .navigationTitle("XauXat Plus")
                            .navigationBarTitleDisplayMode(.inline)
                    }
                    .navigationViewStyle(.stack)
                }
        }
    }

    private var inactiveContact: Bool {
        if case let .direct(contact) = chat.chatInfo { return !contact.active }
        return false
    }

    private var swipeableRow: some View {
        rowButton
            .background(palette.background)
            .offset(x: swipeOffset)
            .contentShape(Rectangle())
            .modifier(XauXatListPan(horizontal: true, changed: trackSwipe, ended: finishSwipe))
            .accessibilityAction(named: Text("More")) { showMoreActions = true }
            .overlay(alignment: .trailing) {
                if swipeOffset < -1 {
                    swipeActions
                        .frame(width: min(actionsWidth, abs(swipeOffset)))
                        .clipped()
                        .allowsHitTesting(swipeOffset <= -(actionsWidth * 0.85))
                }
            }
            .clipped()
    }

    private var rowButton: some View {
        Button {
            if isSwiping || suppressNextOpen {
                suppressNextOpen = false
                return
            }

            if swipeOffset < -1 {
                closeSwipe()
                return
            }

            ItemsModel.shared.loadOpenChat(chat.id)
        } label: {
            XauXatChatRow(
                chat: chat,
                palette: palette,
                contactStyle: contactStyle,
                isHorizontallyRevealed: swipeOffset < -1,
                isConversationLocked: locked
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("xauxat.chat.\(chat.id)")
        .disabled(
            (chatModel.chatRunning != true && !isDirectCallTestContact) ||
            chatModel.deletedChats.contains(chat.id)
        )
    }

    private var isDirectCallTestContact: Bool {
        #if DEBUG
        if case let .direct(contact) = chat.chatInfo {
            return XauXatDirectCallTest.shared.usesDirectSignaling(for: contact)
        }
        #endif
        return false
    }

    private var swipeActions: some View {
        HStack(spacing: 0) {
            swipeAction(
                title: "More",
                systemImage: "ellipsis",
                foreground: palette.ink,
                background: palette.raised
            ) {
                showMoreActions = true
                closeSwipe()
            }
            .accessibilityIdentifier("xauxat.chatAction.more.\(chat.id)")

            if canArchive {
                swipeAction(
                    title: "Hide chat",
                    systemImage: "archivebox.fill",
                    foreground: palette.ink,
                    background: palette.surface
                ) {
                    closeSwipe()
                    archiveChat()
                }
                .accessibilityIdentifier("xauxat.chatAction.archive.\(chat.id)")
            }

            if chat.chatInfo.chatType != .local {
                swipeAction(
                    title: locked ? "Unlock chat" : "Lock",
                    systemImage: locked ? "lock.open.fill" : "lock.fill",
                    foreground: palette.ivoryInk,
                    background: palette.ivory
                ) {
                    toggleConversationLock()
                    closeSwipe()
                }
            }

            swipeAction(
                title: chat.chatInfo.contact == nil ? "Clear" : "Delete",
                systemImage: "trash.fill",
                foreground: .white,
                background: .red
            ) {
                deleteTarget = XauXatDeleteTarget(chat)
                showDeleteConfirmation = true
                closeSwipe()
            }
            .accessibilityIdentifier("xauxat.chatAction.destructive.\(chat.id)")
        }
        .frame(width: actionsWidth)
        .frame(maxHeight: .infinity)
    }

    private func swipeAction(
        title: LocalizedStringKey,
        systemImage: String,
        foreground: Color,
        background: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))

                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(foreground)
            .frame(width: actionWidth)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(background)
    }

    private func trackSwipe(_ horizontal: CGFloat) {
        if !isSwiping {
            isSwiping = true
            chatSwipeActive = true
        }
        swipeOffset = min(0, max(-actionsWidth, swipeStartOffset + horizontal))
    }

    private func finishSwipe(_ projected: CGFloat) {
        guard isSwiping else { return }
        let predicted = swipeStartOffset + projected
        let shouldOpen: Bool
        if swipeStartOffset < 0 {
            shouldOpen = predicted < -(actionsWidth * 0.65)
        } else {
            shouldOpen =
                swipeOffset < -(actionsWidth * 0.30) ||
                predicted < -(actionsWidth * 0.45)
        }

        let target: CGFloat = shouldOpen ? -actionsWidth : 0

        swipeStartOffset = target
        suppressNextOpen = isSwiping

        withAnimation(.easeOut(duration: 0.18)) {
            swipeOffset = target
        }

        DispatchQueue.main.async {
            isSwiping = false
            chatSwipeActive = false
        }

        if suppressNextOpen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                suppressNextOpen = false
            }
        }
    }

    private func closeSwipe() {
        swipeStartOffset = 0

        withAnimation(.easeOut(duration: 0.16)) {
            swipeOffset = 0
        }
    }

    private func archiveChat() {
        guard canArchive, chatModel.getChat(chat.id) === chat else { return }
        guard plusEntitlements.isAuthorized(for: .hiddenChats) else {
            showPlus = true
            return
        }
        ConversationAccess.present(.hide, chatID: chat.id)
    }

    private func toggleConversationLock() {
        guard locked || plusEntitlements.isAuthorized(for: .conversationLock) else {
            showPlus = true
            return
        }
        ConversationAccess.present(locked ? .remove : .setup, chatID: chat.id)
    }
}

private struct XauXatChatMoreSheet: View {
    @Environment(\.dismiss) private var dismiss

    @ObservedObject var chat: Chat
    let palette: XauXatPalette
    let locked: Bool
    let onToggleNotifications: () -> Void
    let onArchive: (() -> Void)?
    let onLock: () -> Void
    let onDeleteChat: () -> Void
    let onDeleteContact: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                ChatInfoImage(
                    chat: chat,
                    size: 48,
                    color: palette.raised,
                    radiusOverride: 48
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(chat.chatInfo.chatViewName)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)

                    Text("Conversation options")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.muted)
                }

                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 16)

            divider

            if let nextMode = chat.chatInfo.nextNtfMode {
                Button {
                    onToggleNotifications()
                } label: {
                    moreRow(
                        title: nextMode.text(
                            mentions: chat.chatInfo.hasMentions
                        ),
                        systemImage: nextMode.icon
                    )
                }
                .buttonStyle(.plain)

                insetDivider
            }

            if let onArchive {
                Button(action: onArchive) {
                    moreRow(
                        title: chat.chatInfo.chatType == .group
                            ? String(localized: "Hide group")
                            : String(localized: "Hide conversation"),
                        systemImage: "archivebox"
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("xauxat.more.archive.\(chat.id)")

                insetDivider
            }

            if chat.chatInfo.chatType != .local {
                Button {
                    onLock()
                } label: {
                    moreRow(
                        title: locked
                            ? String(localized: "Remove conversation lock")
                            : String(localized: "Lock conversation"),
                        systemImage: locked
                            ? "lock.open"
                            : "lock"
                    )
                }
                .buttonStyle(.plain)

                insetDivider
            }

            Button {
                onDeleteChat()
            } label: {
                moreRow(
                    title: chat.chatInfo.contact == nil ? String(localized: "Clear conversation") : String(localized: "Delete chat"),
                    systemImage: "bubble.left",
                    destructive: true
                )
            }
            .buttonStyle(.plain)

            if chat.chatInfo.contact != nil {
                insetDivider

                Button {
                    onDeleteContact()
                } label: {
                    moreRow(
                        title: String(localized: "Delete contact"),
                        systemImage: "person.crop.circle.badge.xmark",
                        destructive: true
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 8)

            Button {
                dismiss()
            } label: {
                Text("Cancel")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(
                        palette.raised,
                        in: RoundedRectangle(
                            cornerRadius: 15,
                            style: .continuous
                        )
                    )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 22)
            .padding(.bottom, 12)
        }
        .background(palette.background.ignoresSafeArea())
    }

    private var divider: some View {
        Rectangle()
            .fill(palette.line.opacity(0.45))
            .frame(height: 0.5)
    }

    private var insetDivider: some View {
        Rectangle()
            .fill(palette.line.opacity(0.45))
            .frame(height: 0.5)
            .padding(.leading, 58)
    }

    private func moreRow(
        title: String,
        systemImage: String,
        destructive: Bool = false
    ) -> some View {
        HStack(spacing: 15) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 22)

            Text(title)
                .font(.system(size: 15, weight: .medium))

            Spacer()

            if !destructive {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(0.45)
            }
        }
        .foregroundStyle(
            destructive ? Color.red : palette.ink
        )
        .padding(.horizontal, 22)
        .frame(height: 58)
        .contentShape(Rectangle())
    }
}

private struct XauXatChatRow: View {
    @ObservedObject var chat: Chat
    let palette: XauXatPalette
    let contactStyle: Bool
    let isHorizontallyRevealed: Bool
    let isConversationLocked: Bool

    private var timestamp: Date {
        chat.chatItems.last?.meta.itemTs ?? chat.chatInfo.chatTs
    }

    private var detail: String {
        if isConversationLocked {
            return String(localized: "Locked conversation")
        }
        if contactStyle {
            return chat.chatInfo.shortDescr?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? String(localized: "No bio info")
        }
        return chat.chatItems.last?.text(isChannel: chat.chatInfo.isChannel).nonEmpty ?? String(localized: "No messages yet")
    }

    var body: some View {
        HStack(spacing: 14) {
            ChatInfoImage(
                chat: chat,
                size: 50,
                color: palette.raised,
                radiusOverride: 50
            )

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(chat.chatInfo.chatViewName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)

                    Spacer(minLength: 10)

                    if !contactStyle && !isHorizontallyRevealed {
                        formatTimestampText(timestamp)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(palette.faint)
                    }
                }

                HStack(spacing: 7) {
                    if isConversationLocked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.faint)
                    }

                    Text(detail)
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                        .privacySensitive(!contactStyle)

                    Spacer(minLength: 8)

                    if contactStyle {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.faint)
                    } else if chat.chatStats.unreadCount > 0 {
                        Text(verbatim: "\(chat.chatStats.unreadCount)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.ivoryInk)
                            .frame(minWidth: 21, minHeight: 21)
                            .background(palette.ivory, in: Circle())
                    }
                }
            }
            .offset(y: 1)
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(palette.line.opacity(0.40))
                .frame(height: 0.5)
                .padding(.leading, 64)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens this conversation")
    }
}

private struct XauXatEmptyState: View {
    let palette: XauXatPalette
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    var actionTitle: LocalizedStringKey = "Start a conversation"
    let action: (() -> Void)?

    var body: some View {
        VStack(spacing: 9) {
            Text(title)
                .font(.system(size: 18, weight: .bold, design: .default))
                .foregroundStyle(palette.ink)
            Text(subtitle)
                .font(.system(size: 14, weight: .regular, design: .default))
                .foregroundStyle(palette.muted)
                .multilineTextAlignment(.center)
            if let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 14, weight: .bold, design: .default))
                        .foregroundStyle(palette.ivoryInk)
                        .frame(maxWidth: 250, minHeight: 52)
                        .background(palette.ivory)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                }
                .padding(.top, 18)
            }
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct XauXatSettingsHome: View {
    @EnvironmentObject private var chatModel: ChatModel
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    let palette: XauXatPalette
    @Binding var activeUserPickerSheet: UserPickerSheet?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let user = chatModel.currentUser {
                    Button { activeUserPickerSheet = .currentProfile } label: {
                        HStack(spacing: 14) {
                            ProfileImage(imageStr: user.image, size: 64, color: palette.raised)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(user.displayName)
                                    .font(.system(size: 18, weight: .bold, design: .default))
                                    .foregroundStyle(palette.ink)
                                    .lineLimit(1)
                                Text(user.shortDescr?.nonEmpty ?? String(localized: "Your private identity"))
                                    .font(.system(size: 13, weight: .regular, design: .default))
                                    .foregroundStyle(palette.muted)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "arrow.right")
                                .foregroundStyle(palette.faint)
                        }
                        .padding(16)
                        .background(palette.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open your profile")
                }

                XauXatSectionTitle("PLAN", palette: palette)
                    .padding(.top, 26)
                XauXatSettingsCard(palette: palette) {
                    NavigationLink {
                        XauXatPlusView()
                            .navigationTitle("XauXat Plus")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        XauXatSettingsRow(
                            palette: palette,
                            symbol: "plus.circle",
                            title: "XauXat Plus",
                            value: plusStatusLabel,
                            showSeparator: false
                        )
                    }
                    .accessibilityHint("View subscription details, subscribe, or restore purchases")
                }

                XauXatSectionTitle("APP", palette: palette)
                    .padding(.top, 26)
                XauXatSettingsCard(palette: palette) {
                    if canCreateIdentities || chatModel.users.count > 1 {
                        NavigationLink {
                            UserProfilesView(
                                allowsProfileCreation: canCreateIdentities,
                                creationLockedByPlan: !canCreateIdentities,
                                title: "XauXat identities"
                            )
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "person.2",
                                title: "Identities",
                                value: identitiesStatusLabel
                            )
                        }
                        .accessibilityHint(canCreateIdentities
                            ? "Create, switch and protect separate XauXat identities"
                            : "Manage existing identities; creating new identities requires XauXat Plus")
                    } else {
                        NavigationLink {
                            XauXatPlusView()
                                .navigationTitle("XauXat Plus")
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "person.2",
                                title: "Identities",
                                value: "Plus"
                            )
                        }
                        .accessibilityHint("Unlock multiple separate identities with XauXat Plus")
                    }
                    NavigationLink {
                        XauXatPrivacyView()
                    } label: {
                        XauXatSettingsRow(palette: palette, symbol: "lock", title: "Privacy & Security")
                    }
                    NavigationLink {
                        XauXatNotificationsView()
                    } label: {
                        XauXatSettingsRow(palette: palette, symbol: "bell", title: "Notifications")
                    }
                    NavigationLink {
                        XauXatAppearanceView()
                    } label: {
                        XauXatSettingsRow(palette: palette, symbol: "paintpalette", title: "Appearance", showSeparator: false)
                    }
                }

                XauXatSectionTitle("CONNECTION", palette: palette)
                    .padding(.top, 26)
                XauXatSettingsCard(palette: palette) {
                    NavigationLink {
                        XauXatTorDiagnosticsView()
                    } label: {
                        XauXatSettingsRow(
                            palette: palette,
                            symbol: "network",
                            title: "Private connection",
                            value: isXauXatManagedTorConfig(getNetCfg()) ? String(localized: "Tor active") : String(localized: "Checking"),
                            showSeparator: false
                        )
                    }
                }

                XauXatSectionTitle("SUPPORT", palette: palette)
                    .padding(.top, 26)
                XauXatSettingsCard(palette: palette) {
                    NavigationLink {
                        XauXatHelpDestination()
                            .navigationTitle("XauXat support")
                            .modifier(ThemedBackground())
                    } label: {
                        XauXatSettingsRow(palette: palette, symbol: "questionmark.circle", title: "Help & Support")
                    }
                    NavigationLink {
                        XauXatAboutView()
                    } label: {
                        XauXatSettingsRow(
                            palette: palette,
                            symbol: "info.circle",
                            title: "About XauXat",
                            value: appVersion.map { "v\($0)" },
                            showSeparator: false
                        )
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .buttonStyle(.plain)
    }

    private var plusStatusLabel: String {
        if plusEntitlements.hasIncludedAccess { return String(localized: "Included") }
        switch plusEntitlements.status {
        case .active: return String(localized: "Active")
        case .checking: return String(localized: "Checking")
        case .notPurchased, .expired, .revoked, .unverified, .unavailable: return String(localized: "Free")
        }
    }

    private var canCreateIdentities: Bool {
        plusEntitlements.isAuthorized(for: .multipleIdentities)
    }

    private var identitiesStatusLabel: String {
        canCreateIdentities ? "\(chatModel.users.count)" : String(localized: "Existing")
    }
}

private struct XauXatHelpDestination: View {
    @Environment(\.colorScheme) private var colorScheme

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Help with XauXat")
                    .font(.system(size: 26, weight: .bold, design: .default))
                    .foregroundStyle(palette.ink)
                    .padding(.bottom, 8)

                Text("Create private connections, exchange messages and keep your local data under your control.")
                    .font(.system(size: 13, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 30)

                XauXatSectionTitle("START A CONVERSATION", palette: palette)
                XauXatHelpCard(palette: palette) {
                    XauXatHelpStep(
                        palette: palette,
                        number: "01",
                        title: "Open the + menu",
                        detail: "Use the button at the top of Chats or Contacts."
                    )
                    XauXatHelpStep(
                        palette: palette,
                        number: "02",
                        title: "Choose how to connect",
                        detail: "Create a private QR code, scan one, or choose a QR image from your photo library."
                    )
                    XauXatHelpStep(
                        palette: palette,
                        number: "03",
                        title: "Share privately",
                        detail: "Only share invitation QR codes with people you intend to connect with."
                    )
                }

                XauXatSectionTitle("MESSAGE FORMATTING", palette: palette)
                    .padding(.top, 28)
                XauXatHelpCard(palette: palette) {
                    MarkdownHelp()
                        .foregroundStyle(palette.ink)
                        .padding(16)
                }

                XauXatSectionTitle("SUPPORT & SAFETY", palette: palette)
                    .padding(.top, 28)
                XauXatHelpCard(palette: palette) {
                    NavigationLink { XauXatSupportHomeView() } label: {
                        Label("Contact XauXat support", systemImage: "bubble.left.and.bubble.right")
                            .padding(16)
                    }
                }

                XauXatSectionTitle("BETA SUPPORT", palette: palette)
                    .padding(.top, 28)
                XauXatHelpCard(palette: palette) {
                    Text("For beta support, open XauXat in TestFlight and choose Send Beta Feedback.")
                        .font(.system(size: 13, weight: .regular, design: .default))
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(16)
                }
            }
            .padding(22)
        }
        .background(palette.background.ignoresSafeArea())
    }
}

private struct XauXatHelpCard<Content: View>: View {
    let palette: XauXatPalette
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

private struct XauXatHelpStep: View {
    let palette: XauXatPalette
    let number: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(number)
                .font(.system(size: 12, weight: .bold, design: .default))
                .foregroundStyle(palette.muted)
                .frame(width: 24, alignment: .leading)

            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.system(size: 14, weight: .bold, design: .default))
                    .foregroundStyle(palette.ink)
                Text(detail)
                    .font(.system(size: 12, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct XauXatPrivacyView: View {
    @EnvironmentObject private var chatModel: ChatModel
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(DEFAULT_PERFORM_LA) private var appLock = false
    @State private var localAuthMode = privacyLocalAuthModeDefault.get()
    @State private var showHiddenConversations = false

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                XauXatSectionTitle("DEVICE", palette: palette)
                XauXatSettingsCard(palette: palette) {
                    NavigationLink {
                        SimplexLockView(prefPerformLA: $appLock, currentLAMode: $localAuthMode)
                            .navigationTitle("App Lock")
                            .modifier(ThemedBackground(grouped: true))
                    } label: {
                        XauXatSettingsRow(
                            palette: palette,
                            symbol: appLock ? "lock.fill" : "lock",
                            title: "App Lock",
                            value: appLock ? (localAuthMode == .system ? String(localized: "System") : String(localized: "Passcode")) : String(localized: "Off")
                        )
                    }
                    if canManageHiddenConversations {
                        Button {
                            ConversationAccess.present(.manageHidden) {
                                showHiddenConversations = true
                            }
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "archivebox",
                                title: "Hidden conversations"
                            )
                        }
                        .background {
                            NavigationLink(
                                destination: XauXatHiddenChatsView(),
                                isActive: $showHiddenConversations,
                                label: { EmptyView() }
                            )
                            .hidden()
                        }
                    } else {
                        NavigationLink {
                            XauXatPlusView()
                                .navigationTitle("XauXat Plus")
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "archivebox",
                                title: "Hidden conversations",
                                value: "Plus"
                            )
                        }
                    }
                    if plusEntitlements.isAuthorized(for: .hiddenChats) || hasArchivePIN {
                        Button {
                            ConversationAccess.present(.configureArchivePIN) {
                                showAlert(NSLocalizedString("Settings were changed.", comment: "Archive PIN saved"))
                            }
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "number",
                                title: "Hidden groups PIN"
                            )
                        }
                        .accessibilityIdentifier("xauxat.settings.archivePIN")
                    } else {
                        NavigationLink {
                            XauXatPlusView()
                                .navigationTitle("XauXat Plus")
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "number",
                                title: "Hidden groups PIN",
                                value: "Plus"
                            )
                        }
                    }
                    if canManageProtectedProfiles {
                        NavigationLink {
                            UserProfilesView(
                                allowsProfileCreation: false,
                                title: "Protected profiles"
                            )
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "person.crop.circle.badge.checkmark",
                                title: "Protected profiles",
                                showSeparator: false
                            )
                        }
                    } else {
                        NavigationLink {
                            XauXatPlusView()
                                .navigationTitle("XauXat Plus")
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "person.crop.circle.badge.checkmark",
                                title: "Protected profiles",
                                value: "Plus",
                                showSeparator: false
                            )
                        }
                    }
                }

                LegacyDesktopRevocation()

                Text("XauXat always hides its content in the App Switcher. Your security settings stay on this device.")
                    .font(.system(size: 11, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.top, 18)
            }
            .padding(22)
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("Privacy & Security")
        .navigationBarTitleDisplayMode(.inline)
        .buttonStyle(.plain)
        .onChange(of: chatModel.currentUser?.userId) { _ in showHiddenConversations = false }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            showHiddenConversations = false
        }
    }

    private var canManageHiddenConversations: Bool {
        plusEntitlements.isAuthorized(for: .hiddenChats) || !xauXatSettingsHiddenChatIDs().isEmpty
    }

    private var hasArchivePIN: Bool {
        guard let userID = chatModel.currentUser?.userId else { return false }
        return (try? xauXatHiddenGroups(userID: userID)) != nil
    }

    private var canManageProtectedProfiles: Bool {
        plusEntitlements.isAuthorized(for: .protectedProfiles)
    }
}

private struct XauXatHiddenChatsView: View {
    @EnvironmentObject private var chatModel: ChatModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var hiddenIDs = xauXatSettingsHiddenChatIDs()

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }
    private var chats: [Chat] {
        chatModel.chats.filter { hiddenIDs.contains($0.id) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if chats.isEmpty {
                    Text("No hidden conversations.")
                        .font(.system(size: 14, weight: .regular, design: .default))
                        .foregroundStyle(palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    XauXatSettingsCard(palette: palette) {
                        ForEach(chats, id: \.viewId) { chat in
                            Button {
                                if chatModel.setXauXatChatHidden(chat.id, hidden: false) {
                                    hiddenIDs.remove(chat.id)
                                } else {
                                    showAlert(NSLocalizedString("Authentication unavailable", comment: "Hidden conversations"))
                                }
                            } label: {
                                HStack(spacing: 13) {
                                    ChatInfoImage(chat: chat, size: 42, color: palette.raised)
                                    Text(chat.chatInfo.chatViewName)
                                        .font(.system(size: 14, weight: .bold, design: .default))
                                        .foregroundStyle(palette.ink)
                                        .lineLimit(1)
                                    Spacer(minLength: 12)
                                    Text("Show")
                                        .font(.system(size: 12, weight: .bold, design: .default))
                                        .foregroundStyle(palette.muted)
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 64)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Text("Showing a conversation returns it to the normal list without deleting messages or changing the contact.")
                        .font(.system(size: 11, weight: .regular, design: .default))
                        .foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 5)
                        .padding(.top, 18)
                }
            }
            .padding(22)
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("Hidden conversations")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { hiddenIDs = xauXatSettingsHiddenChatIDs() }
    }
}

private struct XauXatNotificationsView: View {
    @EnvironmentObject private var chatModel: ChatModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var mode = ChatModel.shared.notificationMode
    @State private var errorMessage: String?
    @State private var proposedMode: NotificationsMode?

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }
    private let modes: [NotificationsMode] = [.off, .instant, .periodic]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                XauXatSectionTitle("DELIVERY", palette: palette)
                XauXatSettingsCard(palette: palette) {
                    ForEach(modes, id: \.self) { candidate in
                        Button { select(candidate) } label: {
                            XauXatSelectionRow(
                                palette: palette,
                                title: candidate.label,
                                subtitle: ntfModeShortDescription(candidate),
                                selected: mode == candidate
                            )
                        }
                        .disabled(chatModel.notificationRegistrationInFlight)
                    }
                }

                Text("Notifications are off by default. Enabling them uses Apple Push Notification service, even though message content stays encrypted.")
                    .font(.system(size: 11, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.top, 18)

                Text(registrationStatus)
                    .font(.system(size: 11, weight: .regular, design: .default))
                    .foregroundStyle(chatModel.notificationRegistrationError == nil ? palette.muted : palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.top, 10)

                if chatModel.notificationRegistrationError != nil && !chatModel.notificationRegistrationInFlight {
                    Button("Try again") {
                        reconcileXauXatNotificationRegistration(token: chatModel.deviceToken)
                    }
                    .padding(.horizontal, 5)
                    .padding(.top, 10)
                }
            }
            .padding(22)
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .buttonStyle(.plain)
        .overlay {
            if chatModel.notificationRegistrationInFlight {
                ProgressView()
                    .tint(palette.ivory)
            }
        }
        .onAppear {
            (chatModel.savedToken, chatModel.tokenStatus, chatModel.notificationMode, chatModel.notificationServer) = apiGetNtfToken()
            xauXatMigrateNotificationModeIntentIfNeeded(chatModel.notificationMode)
            mode = xauXatNotificationModeIntent() ?? chatModel.notificationMode
            reconcileXauXatNotificationRegistration(token: chatModel.deviceToken)
        }
        .onChange(of: chatModel.notificationRegistrationInFlight) { inFlight in
            if !inFlight {
                mode = xauXatNotificationModeIntent() ?? chatModel.notificationMode
            }
        }
        .alert("Notification error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .sheet(item: $proposedMode) { candidate in
            XauXatNotificationPrivacyNotice(
                mode: candidate,
                onCancel: { proposedMode = nil },
                onEnable: {
                    proposedMode = nil
                    enable(candidate)
                }
            )
        }
    }

    private func select(_ newMode: NotificationsMode) {
        guard newMode != mode || (newMode == .off && chatModel.notificationModeRequest != nil) else { return }
        if newMode == .off {
            xauXatApplyNotificationMode(.off) { _ in mode = .off }
        } else if !xauXatNotificationServerConfigured {
            errorMessage = String(localized: "This build has no XauXat notification server. No third-party server will be used as a fallback.")
        } else {
            proposedMode = newMode
        }
    }

    private func enable(_ newMode: NotificationsMode) {
        xauXatApplyNotificationMode(newMode) { enabled in
            if enabled {
                mode = newMode
                errorMessage = nil
            } else {
                mode = xauXatNotificationModeIntent() ?? chatModel.notificationMode
                errorMessage = String(localized: "The notification mode was not changed. Allow notifications in iOS Settings, then try again in XauXat.")
            }
        }
    }

    private var registrationStatus: String {
        if let errorMessage = chatModel.notificationRegistrationError { return String(localized: "Registration failed: \(errorMessage)") }
        if chatModel.notificationRegistrationInFlight { return String(localized: "Updating notification registration…") }
        if mode == .off { return String(localized: "Notifications are off.") }
        if chatModel.deviceToken == nil { return String(localized: "Waiting for an APNs token from iOS. This choice will be applied automatically.") }
        if let status = chatModel.tokenStatus { return String(localized: "APNs token status: \(status.text).") }
        return String(localized: "Waiting for notification registration.")
    }
}

private struct XauXatNotificationPrivacyNotice: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let mode: NotificationsMode
    let onCancel: () -> Void
    let onEnable: () -> Void

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Before you enable notifications")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(mode == .instant ? String(localized: "Faster alerts add metadata and Apple infrastructure to the delivery path.") : String(localized: "Periodic checks share less activity data, but still rely on Apple infrastructure."))
                        .font(.system(size: 17))
                        .foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(Array(notificationPrivacyPoints(mode).enumerated()), id: \.offset) { index, point in
                            HStack(alignment: .top, spacing: 14) {
                                Text("\(index + 1)")
                                    .font(.custom("Courier", size: 13).weight(.bold))
                                    .foregroundStyle(palette.muted)
                                    .frame(width: 20, alignment: .leading)

                                Text(point)
                                    .font(.system(size: 15))
                                    .foregroundStyle(palette.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    Text("You can turn notifications off again at any time. XauXat will then remove its registered push token.")
                        .font(.custom("Courier", size: 11))
                        .foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        onEnable()
                        dismiss()
                    } label: {
                        Text(mode == .instant
                            ? String(localized: "I understand, enable instant notifications")
                            : String(localized: "I understand, enable periodic notifications"))
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.ivoryInk)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background(palette.ivory)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
                .padding(22)
            }
            .background(palette.background.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") {
                        onCancel()
                        dismiss()
                    }
                    .foregroundStyle(palette.ink)
                }
            }
        }
    }
}

private enum XauXatThemeMode: String, CaseIterable, Identifiable {
    case dark
    case light
    case system

    var id: Self { self }
    var label: String {
        switch self {
        case .dark: String(localized: "Dark")
        case .light: String(localized: "Light")
        case .system: String(localized: "System")
        }
    }

    static var current: Self {
        switch currentThemeDefault.get() {
        case DefaultTheme.SYSTEM_THEME_NAME: .system
        case DefaultTheme.LIGHT.themeName: .light
        default: .dark
        }
    }
}

private enum XauXatAppIconMode: String, CaseIterable, Identifiable {
    case dark
    case light
    case system

    var id: Self { self }
    var label: String {
        switch self {
        case .dark: String(localized: "Dark")
        case .light: String(localized: "Light")
        case .system: String(localized: "System")
        }
    }
}

private struct XauXatAppearanceView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var selection = XauXatThemeMode.current
    @State private var iconSelection: XauXatAppIconMode = {
        switch UserDefaults.standard.string(forKey: "xauxat.appIconMode") {
        case "light": return .light
        case "system": return .system
        default: return .dark
        }
    }()

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {

                XauXatSectionTitle("THEME", palette: palette)

                HStack(spacing: 8) {
                    ForEach(XauXatThemeMode.allCases) { mode in
                        Button { apply(mode) } label: {
                            themeCard(mode)
                        }
                        .accessibilityLabel("\(mode.label) theme")
                        .accessibilityAddTraits(selection == mode ? .isSelected : [])
                    }
                }

                Text("XauXat keeps the same private, low-contrast palette across light and dark mode.")
                    .font(.system(size: 11, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.top, 18)

                XauXatSectionTitle("APP ICON", palette: palette)
                    .padding(.top, 34)

                HStack(spacing: 8) {
                    ForEach(XauXatAppIconMode.allCases) { mode in
                        Button { applyIcon(mode) } label: {
                            iconCard(mode)
                        }
                        .accessibilityLabel("\(mode.label) app icon")
                        .accessibilityAddTraits(iconSelection == mode ? .isSelected : [])
                    }
                }

                Text("Choose whether the XauXat icon stays dark, stays light, or follows the system appearance.")
                    .font(.system(size: 11, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.top, 18)
            }
            .padding(22)
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .buttonStyle(.plain)
    }

    private func themeCard(_ mode: XauXatThemeMode) -> some View {
        VStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                Capsule()
                    .fill(mode == .light
                          ? Color(red: 200 / 255, green: 195 / 255, blue: 187 / 255)
                          : Color(red: 52 / 255, green: 52 / 255, blue: 52 / 255))
                    .frame(width: 54, height: 10)

                Capsule()
                    .fill(mode == .light
                          ? Color(red: 217 / 255, green: 212 / 255, blue: 204 / 255)
                          : Color(red: 32 / 255, green: 32 / 255, blue: 32 / 255))
                    .frame(width: 42, height: 10)
            }
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .padding(9)
            .background(mode == .light
                        ? Color(red: 238 / 255, green: 234 / 255, blue: 227 / 255)
                        : .black)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            Text(mode.label)
                .font(.system(size: 10, weight: .regular))
                .foregroundStyle(palette.ink)
        }
        .padding(7)
        .background(palette.surface)
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(
                    selection == mode ? palette.ivory : palette.line,
                    lineWidth: selection == mode ? 2 : 1
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func iconCard(_ mode: XauXatAppIconMode) -> some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)

                if mode == .system {
                    HStack(spacing: 0) {
                        iconPreview(light: true)
                            .frame(maxWidth: .infinity)

                        iconPreview(light: false)
                            .frame(maxWidth: .infinity)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    iconPreview(light: mode == .light)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 90, maxHeight: 90)

            Text(mode.label)
                .font(.system(size: 10, weight: .regular))
                .foregroundStyle(palette.ink)
        }
        .padding(7)
        .background(palette.surface)
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(
                    iconSelection == mode ? palette.ivory : palette.line,
                    lineWidth: iconSelection == mode ? 2 : 1
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func iconPreview(light: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(
                    light
                    ? Color(red: 244 / 255, green: 240 / 255, blue: 232 / 255)
                    : Color.black
                )

            Image("xauxat-mask")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(
                    light
                    ? Color.black
                    : Color(red: 222 / 255, green: 206 / 255, blue: 175 / 255)
                )
                .frame(width: 46, height: 46)
        }
    }

    private func apply(_ mode: XauXatThemeMode) {
        selection = mode

        switch mode {
        case .system:
            ThemeManager.applyTheme(DefaultTheme.SYSTEM_THEME_NAME)
        case .light:
            ThemeManager.applyTheme(DefaultTheme.LIGHT.themeName)
        case .dark:
            ThemeManager.applyTheme(DefaultTheme.BLACK.themeName)
        }
    }

    private func applyIcon(_ mode: XauXatAppIconMode) {
        iconSelection = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "xauxat.appIconMode")

        switch mode {
        case .light:
            UIApplication.shared.setAlternateIconName("LightAppIcon") { error in
                if let error {
                    logger.error("XauXat light icon: \(error.localizedDescription)")
                }
            }

        case .dark:
            UIApplication.shared.setAlternateIconName("DarkAppIcon") { error in
                if let error {
                    logger.error("XauXat dark icon: \(error.localizedDescription)")
                }
            }

        case .system:
            /*
             AppIcon contains light + dark luminosity appearances.
             Returning to the primary icon lets iOS follow the system.
            */
            UIApplication.shared.setAlternateIconName(nil) { error in
                if let error {
                    logger.error("XauXat system icon: \(error.localizedDescription)")
                }
            }
        }
    }
}

private struct XauXatAboutView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var coreVersion: CoreVersionInfo?

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                XauXatAboutAnimatedLogo()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 34)

                XauXatSettingsCard(palette: palette) {
                    XauXatValueRow(palette: palette, title: "App version", value: appVersion.map { "v\($0)" } ?? String(localized: "Unknown"))
                    XauXatValueRow(palette: palette, title: "Build", value: appBuild ?? String(localized: "Unknown"))
                    if let coreVersion {
                        XauXatValueRow(palette: palette, title: "Messaging core", value: "v\(coreVersion.version)")
                    }
                }
            }
            .padding(22)
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("About XauXat")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { coreVersion = try? apiGetVersion() }
    }
}

private struct XauXatAboutAnimatedLogo: View {
    @Environment(\.colorScheme) private var colorScheme

    @State private var gazeX: CGFloat = 0
    @State private var gazeY: CGFloat = 0
    @State private var blinking = false
    @State private var animationTask: Task<Void, Never>?

    private let champagne = Color(
        red: 222 / 255,
        green: 206 / 255,
        blue: 175 / 255
    )

    private var accent: Color {
        colorScheme == .dark
            ? champagne
            : Color(
                red: 23 / 255,
                green: 19 / 255,
                blue: 14 / 255
            )
    }

    private var eyeColor: Color {
        colorScheme == .dark
            ? Color.white
            : Color(
                red: 23 / 255,
                green: 19 / 255,
                blue: 14 / 255
            )
    }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                HStack(spacing: 39) {
                    eye
                        .offset(
                            x: adjustedLeftEyeX,
                            y: gazeY
                        )

                    eye
                        .offset(
                            x: adjustedRightEyeX,
                            y: gazeY
                        )
                }
                .offset(y: -2)

                Image("xauxat-mask")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(accent)
                    .frame(width: 132, height: 104)
            }
            .frame(width: 150, height: 116)

            Text(verbatim: "xauxat")
                .font(.custom("Courier", size: 25).weight(.bold))
                .tracking(2.7)
                .foregroundStyle(accent)
                .offset(x: 2)
        }
        .onAppear {
            startEyeAnimation()
        }
        .onDisappear {
            animationTask?.cancel()
            animationTask = nil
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

    private var adjustedLeftEyeX: CGFloat {
        gazeX > 0 ? gazeX * 0.72 : gazeX
    }

    private var adjustedRightEyeX: CGFloat {
        gazeX < 0 ? gazeX * 0.72 : gazeX
    }

    private func startEyeAnimation() {
        animationTask?.cancel()

        gazeX = 0
        gazeY = 0
        blinking = false

        animationTask = Task { @MainActor in
            var startsLeft = true

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 900_000_000)
                if Task.isCancelled { break }

                await blink()
                if Task.isCancelled { break }

                try? await Task.sleep(nanoseconds: 1_250_000_000)
                if Task.isCancelled { break }

                let firstX: CGFloat = startsLeft ? -4.5 : 4.5
                let secondX: CGFloat = startsLeft ? 4.5 : -4.5

                withAnimation(.easeInOut(duration: 0.42)) {
                    gazeX = firstX
                    gazeY = 0
                }

                try? await Task.sleep(nanoseconds: 1_050_000_000)
                if Task.isCancelled { break }

                withAnimation(.easeInOut(duration: 0.50)) {
                    gazeX = secondX
                    gazeY = 0
                }

                try? await Task.sleep(nanoseconds: 1_150_000_000)
                if Task.isCancelled { break }

                withAnimation(.easeInOut(duration: 0.42)) {
                    gazeX = 0
                    gazeY = 0
                }

                try? await Task.sleep(nanoseconds: 650_000_000)
                if Task.isCancelled { break }

                await blink()
                startsLeft.toggle()

                try? await Task.sleep(nanoseconds: 1_600_000_000)
            }
        }
    }

    @MainActor
    private func blink() async {
        withAnimation(.easeIn(duration: 0.08)) {
            blinking = true
        }

        try? await Task.sleep(nanoseconds: 115_000_000)
        if Task.isCancelled { return }

        withAnimation(.easeOut(duration: 0.10)) {
            blinking = false
        }
    }
}

private struct XauXatSectionTitle: View {
    let title: LocalizedStringKey
    let palette: XauXatPalette

    init(_ title: LocalizedStringKey, palette: XauXatPalette) {
        self.title = title
        self.palette = palette
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .bold, design: .default))
            .foregroundStyle(palette.muted)
            .padding(.leading, 5)
            .padding(.bottom, 8)
    }
}

private struct XauXatSettingsCard<Content: View>: View {
    let palette: XauXatPalette
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) { content() }
            .background(palette.surface)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

private struct XauXatSettingsRow: View {
    let palette: XauXatPalette
    let symbol: String
    let title: LocalizedStringKey
    var value: String? = nil
    var showSeparator: Bool = true

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(palette.muted)
                .frame(width: 24)
            Text(title)
                .font(.system(size: 14, weight: .regular, design: .default))
                .foregroundStyle(palette.ink)
            Spacer()
            if let value {
                Text(value)
                    .font(.system(size: 11, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.faint)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 59)
        .overlay(alignment: .bottom) {
            if showSeparator {
                Rectangle()
                    .fill(palette.line)
                    .frame(height: 1)
                    .padding(.leading, 54)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct XauXatToggleRow: View {
    let palette: XauXatPalette
    let symbol: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey?
    @Binding var isOn: Bool
    var showSeparator: Bool = true

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(palette.muted)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 14, weight: .regular, design: .default))
                        .foregroundStyle(palette.ink)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 10, weight: .regular, design: .default))
                            .foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .toggleStyle(.switch)
        .tint(palette.ivory)
        .padding(.horizontal, 16)
        .frame(minHeight: 66)
        .overlay(alignment: .bottom) {
            if showSeparator {
                Rectangle().fill(palette.line).frame(height: 1).padding(.leading, 54)
            }
        }
    }
}

private struct XauXatSelectionRow: View {
    let palette: XauXatPalette
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let selected: Bool
    var showSeparator: Bool = true

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: .regular, design: .default))
                    .foregroundStyle(palette.ink)
                Text(subtitle)
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
            }
            Spacer(minLength: 12)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(selected ? palette.success : palette.faint)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 66)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            if showSeparator {
                Rectangle().fill(palette.line).frame(height: 1).padding(.leading, 16)
            }
        }
    }
}

private struct XauXatValueRow: View {
    let palette: XauXatPalette
    let title: LocalizedStringKey
    let value: String
    var showSeparator: Bool = true

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .regular, design: .default))
                .foregroundStyle(palette.ink)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .default))
                .foregroundStyle(palette.muted)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 59)
        .overlay(alignment: .bottom) {
            if showSeparator {
                Rectangle().fill(palette.line).frame(height: 1).padding(.leading, 16)
            }
        }
    }
}

private struct XauXatBottomNavigation<Content: View>: View {
    let palette: XauXatPalette
    @Binding var selection: XauXatTab
    let unreadCounts: (chats: Int, groups: Int)
    let content: (XauXatTab) -> Content

    private func unreadCount(for tab: XauXatTab) -> Int {
        switch tab {
        case .chats: unreadCounts.chats
        case .groups: unreadCounts.groups
        default: 0
        }
    }

    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if #available(iOS 26.0, *) {
            // The system owns the glass lens, interactive drag and scroll edge.
            TabView(selection: $selection) {
                ForEach(XauXatTab.allCases) { tab in
                    Tab(value: tab) {
                        content(tab)
                            .tint(palette.ink)
                    } label: {
                        Label {
                            Text(tab.title)
                        } icon: {
                            tabIcon(tab)
                        }
                    }
                    .badge(unreadCount(for: tab))
                    .accessibilityIdentifier("xauxat.tab.\(tab.rawValue)")
                }
            }
            .tint(palette.selectedTab)
        } else {
            content(selection)
                .safeAreaInset(edge: .bottom, spacing: 0) { floatingBar }
        }
    }

    private func tabIcon(_ tab: XauXatTab) -> Image {
        // Preserve the symbol's color when the native tab bar applies its own tint.
        let color = selection == tab ? palette.selectedTab : palette.unselectedTabIcon
        guard let symbol = UIImage(systemName: tab.symbol) else { return Image(systemName: tab.symbol) }
        return Image(uiImage: symbol.withTintColor(UIColor(color), renderingMode: .alwaysOriginal))
            .renderingMode(.original)
    }

    private var floatingBar: some View {
        HStack(spacing: 0) {
            ForEach(XauXatTab.allCases) { tab in
                let selected = selection == tab
                let count = unreadCount(for: tab)
                Button {
                    selection = tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol)
                            .foregroundStyle(selected ? palette.selectedTab : palette.unselectedTabIcon)
                            .font(.system(size: 22))
                            .frame(height: 25)
                            .overlay(alignment: .topTrailing) {
                                if count > 0 {
                                    Text(verbatim: count > 99 ? "99+" : String(count))
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .frame(minWidth: 18, minHeight: 18)
                                        .background(Color(uiColor: .systemRed), in: Capsule())
                                        .fixedSize()
                                        .offset(x: 12, y: -4)
                                }
                            }
                        Text(tab.title)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .font(.system(size: 10, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? palette.selectedTab : Color.primary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.black.opacity(colorScheme == .dark ? 0.48 : 0.09))
                                .matchedGeometryEffect(id: "selection", in: indicator)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityValue(Text(verbatim: count > 0 ? String(count) : ""))
                .accessibilityIdentifier("xauxat.tab.\(tab.rawValue)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.78), value: selection)
        .padding(4)
        .modifier(XauXatNavigationSurface(palette: palette))
        .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 0.5).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
    }
}

private struct XauXatNewChatSheet: View {
    @Environment(\.dismiss) private var dismiss
    let palette: XauXatPalette

    @State private var destination: Destination?

    enum Destination: Int, Identifiable {
        case conversation
        case privateLink
        case qrCode

        var id: Int { rawValue }
    }

    var body: some View {
        ZStack {
            NavigationView {
                VStack(spacing: 0) {
                    XauXatSettingsCard(palette: palette) {
                        Button {
                            destination = .conversation
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "bubble.left",
                                title: "New conversation",
                                value: String(localized: "Private chat")
                            )
                        }

                        NavigationLink {
                            AddGroupView()
                                .navigationTitle("Create group")
                                .navigationBarTitleDisplayMode(.inline)
                                .modifier(ThemedBackground(grouped: true))
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "person.3",
                                title: "Create group",
                                value: String(localized: "Invite members")
                            )
                        }
                        .accessibilityIdentifier("xauxat.newGroup")

                        Button {
                            destination = .privateLink
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "qrcode",
                                title: "Create private QR code",
                                value: String(localized: "Share to connect")
                            )
                        }

                        Button {
                            destination = .qrCode
                        } label: {
                            XauXatSettingsRow(
                                palette: palette,
                                symbol: "qrcode.viewfinder",
                                title: "Scan QR code",
                                value: String(localized: "Connect instantly"),
                                showSeparator: false
                            )
                        }
                    }

                    Spacer()
                }
                .padding(.top, 88)
                .padding(.horizontal, 22)
                .background(palette.background.ignoresSafeArea())
                .navigationTitle("New conversation")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .foregroundStyle(palette.ink)
                        }
                        .accessibilityLabel("Close")
                    }
                }
            }
        }
        .fullScreenCover(item: $destination) { destination in
            XauXatNewChatDestination(
                destination: destination,
                palette: palette
            )
        }
    }
}

private struct XauXatNewChatDestination: View {
    let destination: XauXatNewChatSheet.Destination
    let palette: XauXatPalette

    var body: some View {
        NavigationView {
            Group {
                switch destination {
                case .conversation:
                    NewChatView(
                        selection: .connect,
                        xauXatStyle: true
                    )

                case .privateLink:
                    NewChatView(
                        selection: .invite,
                        xauXatStyle: true
                    )

                case .qrCode:
                    NewChatView(
                        selection: .connect,
                        showQRCodeScanner: true,
                        xauXatStyle: true
                    )
                }
            }
        }
        .tint(palette.ink)
        .accentColor(palette.ink)
    }
}

struct XauXatTorDiagnosticsView: View {
    @ObservedObject private var tor = EmbeddedTorManager.shared
    @ObservedObject private var recovery = XauXatConnectionRecoveryManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var verification: Verification = .idle

    private enum Verification: Equatable {
        case idle
        case checking
        case verified
        case blocked(String)
        case failed(String)
    }

    private var palette: XauXatPalette { XauXatPalette(colorScheme) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("XauXat uses its built-in Tor connection to reach messaging servers. When chat is running, this check also requests a reconnection.")
                    .font(.system(size: 15, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)

                XauXatSettingsCard(palette: palette) {
                    statusRow("Embedded Tor", value: torState)
                    statusRow("Messaging configuration", value: routeState)
                    statusRow("Last connection check", value: verificationState)
                }

                Button {
                    Task { await verify() }
                } label: {
                    HStack(spacing: 10) {
                        if verification == .checking {
                            ProgressView().tint(palette.ivoryInk)
                        }
                        Text(checkButtonTitle)
                            .font(.system(size: 14, weight: .bold, design: .default))
                    }
                    .foregroundStyle(palette.ivoryInk)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(palette.ivory)
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                }
                .disabled(verification == .checking)

                if let message = verificationMessage {
                    Text(message)
                        .font(.system(size: 12, weight: .regular, design: .default))
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }

                XauXatSettingsCard(palette: palette) {
                    XauXatSettingsRow(palette: palette, symbol: "point.3.connected.trianglepath.dotted",
                                     title: "Intermediate message relay", value: SMPProxyMode.always.messageRelayTitle,
                                     showSeparator: false)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(Text("Intermediate message relay"))
                        .accessibilityValue(Text(verbatim: SMPProxyMode.always.messageRelayTitle))
                        .accessibilityIdentifier("privateConnection.smpRelay")
                }
                Text("Messages always use an intermediate relay, over Tor. This is fixed for every profile on this installation.")
                    .font(.system(size: 12, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)

                Text("The probe uses Tor to connect to two preset messaging relays at their onion addresses. The first successful connection completes the probe. It sends no chat content and does not look up an exit IP. Message delivery and call audio require separate tests.")
                    .font(.system(size: 12, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Copy connection diagnostics") {
                    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                    let model = ChatModel.shared
                    UIPasteboard.general.string = "XauXat \(version) (\(build))\nstore_open=\(isChatStoreOpen())\n"
                        + "startup_initialized=\(model.chatInitialized) startup_initializing=\(model.ctrlInitInProgress) onboarding_stage=\(model.onboardingStage?.rawValue ?? "none")\n"
                        + recovery.diagnosticText + "\n\n" + tor.diagnosticText
                        + "\n\n" + XauXatCallSetupTimeline.latestDiagnosticText
                }
                .font(.system(size: 14, weight: .bold, design: .default))
                .foregroundStyle(palette.ink)

                Text("Copies connection states, recovery blockers and Tor failure stages from this app session. No messages, contacts, server addresses or keys are included. Nothing is uploaded automatically.")
                    .font(.system(size: 12, weight: .regular, design: .default))
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(22)
        }
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("Private connection")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func statusRow(_ title: LocalizedStringKey, value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .regular, design: .default))
                .foregroundStyle(palette.ink)
            Spacer()
            Text(LocalizedStringKey(value))
                .font(.system(size: 12, weight: .bold, design: .default))
                .foregroundStyle(value == "Ready" || value == "Tor proxy configured" || value == "Passed" ? palette.success : palette.muted)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 59)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.line).frame(height: 1).padding(.leading, 16)
        }
    }

    private var checkButtonTitle: LocalizedStringKey {
        if verification == .checking { return "Checking connection" }
        return isXauXatManagedTorConfig(getNetCfg()) ? "Check private connection" : "Retry private connection"
    }

    private var torState: String {
        switch tor.state {
        case .stopped: "Stopped"
        case .starting: "Starting"
        case let .bootstrapping(progress): "\(progress)%"
        case .verifying: "Verifying route"
        case .ready: "Ready"
        case .failed: "Failed"
        }
    }

    private var routeState: String {
        isXauXatManagedTorConfig(getNetCfg()) ? "Tor proxy configured" : "Not ready"
    }

    private var verificationState: String {
        switch verification {
        case .idle: "Not run"
        case .checking: "Checking"
        case .verified: "Passed"
        case .blocked: "Blocked"
        case .failed: "Failed"
        }
    }

    private var verificationMessage: String? {
        switch verification {
        case let .blocked(message), let .failed(message): message
        default: nil
        }
    }

    @MainActor private func verify() async {
        verification = .checking
        do {
            if hasChatCtrl(), ChatModel.shared.currentUser != nil,
               ChatModel.shared.chatRunning == true, AppChatState.shared.value != .stopped {
                // Reconnection verifies Tor and applies a replacement dynamic
                // port to the core before reconnecting any relay sessions.
                try await reconnectAllServers()
            } else {
                try await recovery.verifyRouteOnly()
            }
            verification = .verified
        } catch let error as XauXatConnectionRecoveryManager.RecoveryError {
            if case .blocked = error { verification = .blocked(error.localizedDescription) }
            else { verification = .failed(error.localizedDescription) }
        } catch {
            verification = .failed(EmbeddedTorManager.shared.failureMessage(for: error))
        }
    }
}

private extension SMPProxyMode {
    var messageRelayTitle: String {
        switch self {
        case .always: return String(localized: "Always use an intermediate relay")
        case .unknown: return String(localized: "For unknown servers")
        case .unprotected: return String(localized: "For unknown servers when the IP address is exposed")
        case .never: return String(localized: "Never use an intermediate relay")
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
