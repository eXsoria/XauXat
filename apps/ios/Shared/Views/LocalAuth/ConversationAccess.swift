import SwiftUI
import CryptoKit
import LocalAuthentication
import SimpleXChat

// An authorization is valid only for the profile, store and group list that
// were checked. It is held by the search view, never saved as an unlock flag.
struct HiddenGroupAccess {
    fileprivate let userID: Int64
    fileprivate let scope: XauXatStorageScope
    fileprivate let groups: XauXatHiddenGroups

    @MainActor var current: Bool {
        let model = ChatModel.shared
        return model.currentUser?.userId == userID && scope == xauXatStorageScope()
            && model.chatRunning == true && model.laRequest == nil && model.vaultPINRequest == nil
            && UIApplication.shared.applicationState != .background
            && (try? xauXatHiddenGroups(userID: userID)) == groups
    }

    func contains(_ id: String) -> Bool { groups.ids.contains(id) }

    // The app PIN is entered on the protected keypad, never in the search field.
    @MainActor static var usesAppPIN: Bool { linkedArchive != nil }

    @MainActor static func openLinkedArchive(_ authorized: @escaping (Self) -> Void) {
        guard let archive = linkedArchive, archive.current else { return }
        ConversationAccess.present(.openArchive) {
            guard archive.current else { return }
            authorized(archive)
        }
    }

    @MainActor private static var linkedArchive: Self? {
        guard let userID = ChatModel.shared.currentUser?.userId,
              let groups = try? xauXatHiddenGroups(userID: userID),
              VaultPINRecord.isLinkedArchive(groups.pin, userID: userID) else { return nil }
        return Self(userID: userID, scope: xauXatStorageScope(), groups: groups)
    }

    @MainActor static func search(_ query: String) async -> Self? {
        guard VaultPINRecord.accepts(query, excluding: []),
              let userID = ChatModel.shared.currentUser?.userId,
              let groups = try? xauXatHiddenGroups(userID: userID) else { return nil }
        var attempt = Self(userID: userID, scope: xauXatStorageScope(), groups: groups)
        do {
            guard try await attempt.verify(query) == nil else { return nil }
            return attempt
        } catch { return nil }
    }

    // Search, hiding another group and showing a group share one attempt limit.
    @MainActor fileprivate mutating func verify(_ pin: String) async throws -> XauXatPINFailureOutcome? {
        guard current else { throw CancellationError() }
        var record = try JSONDecoder().decode(VaultPINRecord.self, from: groups.pin)
        guard record.valid, record.lock == .separatePIN, record.conversationUserID == userID else {
            throw CancellationError()
        }
        if let remaining = record.attempts.lockRemaining() { return .locked(remaining: remaining) }
        let salt = record.salt
        let candidate = try await Task.detached(priority: .userInitiated) {
            try XauXatVaultStorage.verifier(pin: pin, salt: salt)
        }.value
        guard current, !Task.isCancelled else { throw CancellationError() }
        let failure: XauXatPINFailureOutcome?
        if SymmetricKey(data: candidate) == SymmetricKey(data: record.verifier) {
            if record.attempts.failedAttempts == 0 { return nil }
            record.attempts.reset()
            failure = nil
        } else {
            failure = record.attempts.recordFailure(policy: .lock)
        }
        var next = groups
        next.pin = try JSONEncoder().encode(record)
        try xauXatReplaceHiddenGroups(userID: userID, scope: scope, previous: groups, with: next)
        self = Self(userID: userID, scope: scope, groups: next)
        return failure
    }
}

// Present above the originating sheet. The root App Lock overlay can be
// covered by contact/group details and the privacy settings navigation stack.
@MainActor
final class ConversationAccess {
    enum Action { case setup, remove, open, hide, show, manageHidden, configureArchivePIN, openArchive }

    let action: Action
    let chat: Chat?
    let scope: XauXatStorageScope
    let userID: Int64
    let storage: XauXatVaultStorage
    let hidden: Bool
    var hiddenGroups: XauXatHiddenGroups?
    var groupVisibility: Bool {
        chat?.chatInfo.chatType == .group && (action == .hide || action == .show)
    }
    var usesArchivePIN: Bool {
        if action == .show, let chat { return hiddenGroups?.ids.contains(chat.id) == true }
        return groupVisibility || action == .configureArchivePIN || action == .openArchive
    }
    var archiveUsesAppPIN: Bool {
        guard let hiddenGroups else { return false }
        return VaultPINRecord.isLinkedArchive(hiddenGroups.pin, userID: userID)
    }
    private(set) var original: Data?
    private weak var host: UIViewController?
    private let completion: () -> Void
    private var finished = false
    private static weak var active: ConversationAccess?

    static func present(_ action: Action, chatID: ChatId? = nil, completion: @escaping () -> Void = {}) {
        guard active == nil, let presenter = getTopViewController() else { return }
        if presenter.isBeingDismissed, let transition = presenter.transitionCoordinator {
            transition.animate(alongsideTransition: nil) { _ in
                present(action, chatID: chatID, completion: completion)
            }
            return
        }
        do {
            let request = try ConversationAccess(action, chatID: chatID, completion: completion)
            let controller = UIHostingController(rootView: ConversationAccessView(request: request)
                .modifier(XauXatAppSwitcherProtection()))
            controller.modalPresentationStyle = .overFullScreen
            controller.isModalInPresentation = true
            request.host = controller
            active = request
            presenter.present(controller, animated: true)
        } catch {
            showAlert(NSLocalizedString("Authentication unavailable", comment: "Conversation protection"))
        }
    }

    private init(_ action: Action, chatID: ChatId?, completion: @escaping () -> Void) throws {
        let model = ChatModel.shared
        guard let userID = model.currentUser?.userId, model.chatRunning == true,
              model.laRequest == nil, model.vaultPINRequest == nil else { throw CancellationError() }
        self.userID = userID
        scope = xauXatStorageScope()
        storage = try XauXatVaultStorage(userID: userID, scope: scope)
        self.action = action
        self.completion = completion
        let hiddenIDs = try xauXatReadHiddenChats()
        if let chatID {
            guard let target = model.getChat(chatID), !model.deletedChats.contains(chatID),
                  target.chatInfo.chatType == .direct || target.chatInfo.chatType == .group else { throw CancellationError() }
            guard !target.chatInfo.isSharedVault || XauXatPlusEntitlements.shared.isAuthorized(for: .sharedVaults) else { throw CancellationError() }
            chat = target
            hidden = hiddenIDs.contains(chatID)
            original = try xauXatConversationLocks()[chatID]
            if target.chatInfo.chatType == .group, action == .hide || action == .show {
                hiddenGroups = try xauXatHiddenGroups(userID: userID)
            }
            switch action {
            case .setup: guard original == nil else { throw CancellationError() }
            case .remove: guard original != nil else { throw CancellationError() }
            case .open: guard original != nil || hidden || target.chatInfo.isSharedVault else { throw CancellationError() }
            case .hide: guard !hidden else { throw CancellationError() }
            case .show: guard hidden else { throw CancellationError() }
            case .manageHidden, .configureArchivePIN, .openArchive: throw CancellationError()
            }
        } else {
            guard action == .manageHidden || action == .configureArchivePIN || action == .openArchive else { throw CancellationError() }
            chat = nil
            hidden = false
            if action == .configureArchivePIN || action == .openArchive {
                hiddenGroups = try xauXatHiddenGroups(userID: userID)
                if action == .openArchive && !archiveUsesAppPIN { throw CancellationError() }
            }
        }
    }

    var current: Bool {
        let model = ChatModel.shared
        guard !finished, Self.active === self, host?.presentingViewController != nil,
              UIApplication.shared.applicationState != .background,
              model.currentUser?.userId == userID, xauXatStorageScope() == scope,
              model.chatRunning == true, model.laRequest == nil, model.vaultPINRequest == nil else { return false }
        guard let chat else {
            if action == .manageHidden { return true }
            do { return try xauXatHiddenGroups(userID: userID) == hiddenGroups }
            catch { return false }
        }
        guard model.getChat(chat.id) === chat, !model.deletedChats.contains(chat.id),
              let ids = try? xauXatReadHiddenChats(), hidden == ids.contains(chat.id),
              let locks = try? xauXatConversationLocks() else { return false }
        return locks[chat.id] == original
            && (!chat.chatInfo.isSharedVault || XauXatPlusEntitlements.shared.isAuthorized(for: .sharedVaults))
    }

    func replace(_ record: VaultPINRecord?) throws {
        guard current, let chat, record?.valid != false else { throw CancellationError() }
        var record = record
        record?.conversationUserID = userID
        let next = try record.map { try JSONEncoder().encode($0) }
        try xauXatReplaceConversationLock(chat.id, scope: scope, previous: original, with: next)
        original = next
    }

    func complete(groupPIN: Data? = nil) throws {
        guard current else { throw CancellationError() }
        if let chat {
            switch action {
            case .setup:
                guard original?.isEmpty == false else { throw CancellationError() }
                ChatModel.shared.objectWillChange.send()
                Task { await NtfManager.shared.removeNotifications(for: chat.id) }
            case .remove:
                let old = original.flatMap { try? JSONDecoder().decode(VaultPINRecord.self, from: $0) }
                try replace(nil)
                if let id = old?.faceIDItem { storage.removeFaceID(id) }
                ChatModel.shared.objectWillChange.send()
            case .hide, .show:
                if groupVisibility, let groupPIN {
                    var next = hiddenGroups ?? XauXatHiddenGroups(ids: [], pin: groupPIN)
                    if action == .hide { next.ids.insert(chat.id) } else { next.ids.remove(chat.id) }
                    try xauXatReplaceHiddenGroups(userID: userID, scope: scope, previous: hiddenGroups,
                                                  with: next)
                    ChatModel.shared.chatVisibilityChanged(chat.id, hidden: action == .hide)
                } else {
                    guard !groupVisibility || (action == .show && xauXatSettingsHiddenChatIDs().contains(chat.id)),
                          ChatModel.shared.setXauXatChatHidden(chat.id, hidden: action == .hide) else {
                        throw CancellationError()
                    }
                }
            case .open, .manageHidden: break
            case .configureArchivePIN, .openArchive: throw CancellationError()
            }
        } else if action == .configureArchivePIN {
            guard let groupPIN else { throw CancellationError() }
            let updated = XauXatHiddenGroups(ids: hiddenGroups?.ids ?? [], pin: groupPIN)
            try xauXatReplaceHiddenGroups(userID: userID, scope: scope, previous: hiddenGroups, with: updated)
            ChatModel.shared.objectWillChange.send()
        }
        close(authorized: true)
    }

    func close(authorized: Bool = false) {
        guard !finished else { return }
        finished = true
        host?.dismiss(animated: authorized) { [self] in
            if Self.active === self { Self.active = nil }
            let model = ChatModel.shared
            guard authorized, model.currentUser?.userId == userID, scope == xauXatStorageScope(),
                  UIApplication.shared.applicationState != .background, model.chatRunning == true else { return }
            if let chat {
                guard model.getChat(chat.id) === chat, !model.deletedChats.contains(chat.id),
                      let locks = try? xauXatConversationLocks(),
                      !chat.chatInfo.isSharedVault || XauXatPlusEntitlements.shared.isAuthorized(for: .sharedVaults),
                      locks[chat.id] == original else { return }
                if (action == .setup || action == .hide), model.chatId == chat.id {
                    // Close the chat and its detail sheet after dismissing our own controller.
                    model.lockProtectedChats()
                }
                if action == .open {
                    guard let ids = try? xauXatReadHiddenChats(), hidden == ids.contains(chat.id),
                          model.laRequest == nil, model.vaultPINRequest == nil else { return }
                }
            }
            completion()
        }
    }
}

struct XauXatArchivePINOptions: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: LocalizedStringKey
    let hasAppPIN: Bool
    let linked: Bool
    let useAppPIN: () -> Void
    let setManually: () -> Void
    let close: () -> Void

    var body: some View {
        let palette = XauXatPalette(colorScheme)
        XauXatSettingsOptionsPage(title: title, close: close) {
            XauXatSettingsCard(palette: palette) {
                Button(action: useAppPIN) {
                    XauXatSettingsRow(palette: palette, symbol: "lock", title: "Use app PIN", selected: linked)
                }
                .disabled(!hasAppPIN || linked)
                .accessibilityIdentifier("xauxat.archive.useAppPIN")
                Button(action: setManually) {
                    XauXatSettingsRow(palette: palette, symbol: "number", title: "Set a PIN manually", showSeparator: false)
                }
                .accessibilityIdentifier("xauxat.archive.manualPIN")
            }
            XauXatSettingsFooter {
                Text("To open groups with the app PIN, tap the archive button in group search.")
                Text("Create one PIN for all hidden groups in this profile. Three wrong attempts lock access for one hour.")
                Text("Enter your hidden groups PIN in group search and tap Search. Notifications stay off while the group is hidden.")
            }
        }
    }
}

private struct ConversationAccessView: View {
    @Environment(\.colorScheme) private var colorScheme
    private var palette: XauXatPalette { XauXatPalette(colorScheme) }
    let request: ConversationAccess
    private enum Step { case choosing, archiveOptions, hiddenPIN, appPIN, separatePIN, create, confirm(String), waiting, error(String) }
    @State private var step = Step.waiting
    @State private var input = ""
    @State private var feedback: String?
    @State private var enabled = true
    @State private var started = false
    @State private var manualSetup = false
    @State private var linkingArchive = false
    @State private var confirmFace = false
    @State private var length = 6

    init(request: ConversationAccess) {
        self.request = request
    }

    var body: some View {
        VStack {
            switch step {
            case .choosing: choices
            case .archiveOptions: archiveOptions
            case .waiting:
                ProgressView()
                Button("Cancel") { request.close() }.padding()
            case .error(let message):
                Text(message).multilineTextAlignment(.center).padding()
                Button("OK") { request.close() }
            default:
                PasscodeView(passcode: $input, title: title, reason: feedback ?? reason, submitLabel: "Confirm",
                             showsSubmitButton: false, expectedPasscodeLength: length, buttonsEnabled: $enabled,
                             submit: {}, cancel: { request.close() })
                    .onChange(of: input) { pin in
                        guard enabled, pin.count >= length else { return }
                        enabled = false
                        feedback = nil
                        input = ""
                        Task { @MainActor in
                            do { try await submit(pin) } catch { fail() }
                            enabled = true
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background.ignoresSafeArea())
        .tint(palette.ivory)
        .onAppear {
            guard !started else { return }
            started = true
            do { try start() } catch { fail() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            input = ""
            step = .waiting
            request.close()
        }
    }

    private var archiveOptions: some View {
        XauXatArchivePINOptions(
            title: request.action == .hide ? "Hide group" : "Hidden groups PIN",
            hasAppPIN: vaultAppPIN(request.scope) != nil,
            linked: request.archiveUsesAppPIN,
            useAppPIN: {
                linkingArchive = true
                beginAppPIN()
            },
            setManually: {
                if request.hiddenGroups == nil { authenticateOwner() }
                else { beginSeparatePIN() }
            },
            close: { request.close() }
        )
    }

    private var choices: some View {
        XauXatSettingsOptionsPage(title: "Lock conversation", close: { request.close() }) {
            XauXatSectionTitle("Choose how to unlock this conversation", palette: palette)
            XauXatSettingsCard(palette: palette) {
                Button { beginAppPIN() } label: {
                    XauXatSettingsRow(palette: palette, symbol: "lock", title: "Use app PIN")
                }
                .disabled(vaultAppPIN(request.scope) == nil)
                Button { confirmFace = true } label: {
                    XauXatSettingsRow(palette: palette, symbol: "faceid", title: "Use Face ID")
                }
                .disabled(VaultFaceID.context() == nil)
                Button {
                    manualSetup = true
                    authenticateOwner()
                } label: {
                    XauXatSettingsRow(palette: palette, symbol: "number", title: "Set a PIN manually", showSeparator: false)
                }
            }
            XauXatSettingsFooter {
                Text("The app PIN option requires App Lock in passcode mode. Face ID requires an enrolled face.")
            }
        }
        .alert("Use Face ID only?", isPresented: $confirmFace) {
            Button("Use Face ID") { faceID(existing: nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Changing Face ID may permanently lock this conversation. There is no PIN fallback.")
        }
    }

    private var title: LocalizedStringKey {
        switch step {
        case .appPIN: return "Enter app PIN"
        case .hiddenPIN: return "Enter hidden groups PIN"
        case .create: return request.usesArchivePIN ? "New hidden groups PIN" : "New conversation PIN"
        case .confirm: return request.usesArchivePIN ? "Confirm hidden groups PIN" : "Confirm conversation PIN"
        default: return "Locked conversation"
        }
    }

    private var reason: String {
        if case .create = step {
            return NSLocalizedString("Choose a separate 6-digit PIN. It cannot be recovered.", comment: "Conversation PIN")
        }
        switch request.action {
        case .hide, .show: return NSLocalizedString("Authenticate to change conversation visibility", comment: "Visibility")
        case .configureArchivePIN, .openArchive: return NSLocalizedString("Hidden groups PIN", comment: "Archive PIN settings")
        case .manageHidden: return NSLocalizedString("Authenticate to manage hidden conversations", comment: "Visibility")
        case .open: return NSLocalizedString("Authenticate to open this conversation", comment: "Protection")
        default: return NSLocalizedString("Authenticate to change conversation protection", comment: "Protection")
        }
    }

    private func start() throws {
        if request.action == .setup { step = .choosing; return }
        if request.usesArchivePIN {
            if request.hiddenGroups == nil { step = .archiveOptions }
            else if request.archiveUsesAppPIN { beginAppPIN() }
            else { step = .hiddenPIN }
            return
        }
        guard request.action == .open || request.action == .remove,
              let data = request.original, !data.isEmpty else {
            // Hidden-only chats and locks from earlier versions use App Lock.
            authenticateOwner()
            return
        }
        let record = try JSONDecoder().decode(VaultPINRecord.self, from: data)
        guard record.valid, record.conversationUserID == request.userID else { throw CancellationError() }
        switch record.lock {
        case .appPIN: beginAppPIN()
        case .separatePIN: step = .separatePIN
        case .faceID:
            guard let id = record.faceIDItem else { throw CancellationError() }
            faceID(existing: id)
        }
    }

    private func authenticateOwner() {
        if request.scope == .decoy || (UserDefaults.standard.bool(forKey: DEFAULT_PERFORM_LA)
                                      && privacyLocalAuthModeDefault.get() == .passcode) {
            beginAppPIN()
        } else {
            step = .waiting
            systemAuthenticate(reason) { result in
                guard request.current else { request.close(); return }
                guard case .success = result else { fail(); return }
                do { try ownerVerified() } catch { fail() }
            }
        }
    }

    private func beginAppPIN() {
        guard let pin = vaultAppPIN(request.scope) else { fail(); return }
        do {
            if let remaining = try VaultAppPIN.lockRemaining(request.storage) {
                failedAttempt(.locked(remaining: remaining))
                return
            }
        } catch { fail(); return }
        length = pin.count
        step = .appPIN
    }

    private func beginSeparatePIN() {
        length = 6
        step = .create
    }

    private func archiveVerified(_ data: Data) throws {
        if request.action == .configureArchivePIN {
            step = .archiveOptions
        } else {
            try request.complete(groupPIN: data)
        }
    }

    private func ownerVerified() throws {
        guard request.current else { throw CancellationError() }
        if linkingArchive {
            var record = VaultPINRecord(salt: Data(), verifier: Data(), method: .appPIN)
            record.conversationUserID = request.userID
            try request.complete(groupPIN: JSONEncoder().encode(record))
            return
        }
        if request.usesArchivePIN, let groups = request.hiddenGroups {
            guard request.archiveUsesAppPIN else { throw CancellationError() }
            try archiveVerified(groups.pin)
            return
        }
        if manualSetup || request.usesArchivePIN {
            beginSeparatePIN()
            return
        }
        if request.action == .setup {
            try request.replace(VaultPINRecord(salt: Data(), verifier: Data(), method: .appPIN))
        }
        try request.complete()
    }

    private func submit(_ pin: String) async throws {
        guard request.current, pin.utf8.count == length else { throw CancellationError() }
        switch step {
        case .appPIN:
            guard let expected = vaultAppPIN(request.scope) else { throw CancellationError() }
            if let failure = try VaultAppPIN.validate(pin, expected: expected, storage: request.storage) {
                failedAttempt(failure)
                return
            }
            try ownerVerified()
        case .create:
            let reserved = [kcAppPassword, kcDecoyPassword, kcSelfDestructPassword].compactMap { $0.get() }
            guard VaultPINRecord.accepts(pin, excluding: reserved) else {
                feedback = NSLocalizedString("Choose a different PIN.", comment: "Conversation PIN")
                return
            }
            step = .confirm(pin)
        case let .confirm(first):
            guard first == pin else {
                feedback = NSLocalizedString("PINs do not match.", comment: "Conversation PIN")
                step = .create
                return
            }
            let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            let verifier = try await Task.detached(priority: .userInitiated) {
                try XauXatVaultStorage.verifier(pin: pin, salt: salt)
            }.value
            var record = VaultPINRecord(salt: salt, verifier: verifier)
            if request.usesArchivePIN {
                record.conversationUserID = request.userID
                try request.complete(groupPIN: JSONEncoder().encode(record))
            } else {
                try request.replace(record)
                try request.complete()
            }
        case .hiddenPIN:
            guard let groups = request.hiddenGroups else { throw CancellationError() }
            var access = HiddenGroupAccess(userID: request.userID, scope: request.scope, groups: groups)
            let failure = try await access.verify(pin)
            request.hiddenGroups = access.groups
            if let failure { failedAttempt(failure); return }
            try archiveVerified(access.groups.pin)
        case .separatePIN:
            guard let data = request.original else { throw CancellationError() }
            var record = try JSONDecoder().decode(VaultPINRecord.self, from: data)
            if let remaining = record.attempts.lockRemaining() {
                failedAttempt(.locked(remaining: remaining))
                return
            }
            let salt = record.salt
            let candidate = try await Task.detached(priority: .userInitiated) {
                try XauXatVaultStorage.verifier(pin: pin, salt: salt)
            }.value
            guard SymmetricKey(data: candidate) == SymmetricKey(data: record.verifier) else {
                let failure = record.attempts.recordFailure(policy: .lock)
                try request.replace(record)
                failedAttempt(failure)
                return
            }
            if request.action == .open {
                record.attempts.reset()
                try request.replace(record)
            }
            try request.complete()
        default: throw CancellationError()
        }
    }

    private func faceID(existing: UUID?) {
        step = .waiting
        VaultFaceID.verify(reason) { context in
            guard let context, request.current else { fail(); return }
            let storage = request.storage
            let id = existing ?? UUID()
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    if existing == nil { try storage.enrollFaceID(id, context: context) }
                    try storage.verifyFaceID(id, context: context)
                } catch {
                    if existing == nil { storage.removeFaceID(id) }
                    DispatchQueue.main.async { fail() }
                    return
                }
                DispatchQueue.main.async {
                    do {
                        if existing == nil {
                            let record = VaultPINRecord(salt: Data(), verifier: Data(), method: .faceID, faceIDItem: id)
                            do { try request.replace(record) }
                            catch { storage.removeFaceID(id); throw error }
                        }
                        try request.complete()
                    } catch { fail() }
                }
            }
        }
    }

    private func failedAttempt(_ outcome: XauXatPINFailureOutcome) {
        switch outcome {
        case .retry: feedback = NSLocalizedString("Incorrect passcode", comment: "Conversation PIN")
        case let .locked(remaining):
            let seconds = Int(ceil(remaining))
            let time = String(format: "%02d:%02d", seconds / 60, seconds % 60)
            step = .error(String(format: NSLocalizedString("Too many incorrect attempts. Try again in %@.", comment: "PIN lockout"), time))
        case .destroy: fail()
        }
    }

    private func fail() {
        step = .error(NSLocalizedString("Authentication failed", comment: "Conversation protection"))
    }
}
