import SwiftUI
import CryptoKit
import LocalAuthentication
import SimpleXChat

// Present above the originating sheet. The root App Lock overlay can be
// covered by contact/group details and the privacy settings navigation stack.
@MainActor
final class ConversationAccess {
    enum Action { case setup, remove, open, hide, show, manageHidden }

    let action: Action
    let chat: Chat?
    let scope: XauXatStorageScope
    let userID: Int64
    let storage: XauXatVaultStorage
    let hidden: Bool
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
            chat = target
            hidden = hiddenIDs.contains(chatID)
            original = try xauXatConversationLocks()[chatID]
            switch action {
            case .setup: guard original == nil else { throw CancellationError() }
            case .remove: guard original != nil else { throw CancellationError() }
            case .open: guard original != nil || hidden else { throw CancellationError() }
            case .hide: guard !hidden else { throw CancellationError() }
            case .show: guard hidden else { throw CancellationError() }
            case .manageHidden: throw CancellationError()
            }
        } else {
            guard action == .manageHidden else { throw CancellationError() }
            chat = nil
            hidden = false
        }
    }

    var current: Bool {
        let model = ChatModel.shared
        guard !finished, Self.active === self, host?.presentingViewController != nil,
              UIApplication.shared.applicationState != .background,
              model.currentUser?.userId == userID, xauXatStorageScope() == scope,
              model.chatRunning == true, model.laRequest == nil, model.vaultPINRequest == nil else { return false }
        guard let chat else { return action == .manageHidden }
        guard model.getChat(chat.id) === chat, !model.deletedChats.contains(chat.id),
              let ids = try? xauXatReadHiddenChats(), hidden == ids.contains(chat.id),
              let locks = try? xauXatConversationLocks() else { return false }
        return locks[chat.id] == original
    }

    func replace(_ record: VaultPINRecord?) throws {
        guard current, let chat, record?.valid != false else { throw CancellationError() }
        var record = record
        record?.conversationUserID = userID
        let next = try record.map { try JSONEncoder().encode($0) }
        try xauXatReplaceConversationLock(chat.id, scope: scope, previous: original, with: next)
        original = next
    }

    func complete() throws {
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
                guard ChatModel.shared.setXauXatChatHidden(chat.id, hidden: action == .hide) else { throw CancellationError() }
            case .open, .manageHidden: break
            }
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

private struct ConversationAccessView: View {
    let request: ConversationAccess
    private enum Step { case choosing, appPIN, separatePIN, create, confirm(String), waiting, error(String) }
    @State private var step = Step.waiting
    @State private var input = ""
    @State private var feedback: String?
    @State private var enabled = true
    @State private var started = false
    @State private var manualSetup = false
    @State private var confirmFace = false
    @State private var length = 6

    init(request: ConversationAccess) {
        self.request = request
    }

    var body: some View {
        VStack {
            switch step {
            case .choosing: choices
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
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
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

    private var choices: some View {
        NavigationView {
            List {
                Section {
                    Button { beginAppPIN() } label: { Label("Use app PIN", systemImage: "lock") }
                        .disabled(vaultAppPIN(request.scope) == nil)
                    Button { confirmFace = true } label: { Label("Use Face ID", systemImage: "faceid") }
                        .disabled(VaultFaceID.context() == nil)
                    Button {
                        manualSetup = true
                        authenticateOwner()
                    } label: { Label("Set a PIN manually", systemImage: "number") }
                } header: {
                    Text("Choose how to unlock this conversation").textCase(nil)
                } footer: {
                    Text("The app PIN option requires App Lock in passcode mode. Face ID requires an enrolled face.")
                }
            }
            .navigationTitle("Lock conversation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { request.close() } } }
            .alert("Use Face ID only?", isPresented: $confirmFace) {
                Button("Use Face ID") { faceID(existing: nil) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Changing Face ID may permanently lock this conversation. There is no PIN fallback.")
            }
        }
        .navigationViewStyle(.stack)
    }

    private var title: LocalizedStringKey {
        switch step {
        case .appPIN: return "Enter app PIN"
        case .create: return "New conversation PIN"
        case .confirm: return "Confirm conversation PIN"
        default: return "Locked conversation"
        }
    }

    private var reason: String {
        if case .create = step {
            return NSLocalizedString("Choose a separate 6-digit PIN. It cannot be recovered.", comment: "Conversation PIN")
        }
        switch request.action {
        case .hide, .show: return NSLocalizedString("Authenticate to change conversation visibility", comment: "Visibility")
        case .manageHidden: return NSLocalizedString("Authenticate to manage hidden conversations", comment: "Visibility")
        case .open: return NSLocalizedString("Authenticate to open this conversation", comment: "Protection")
        default: return NSLocalizedString("Authenticate to change conversation protection", comment: "Protection")
        }
    }

    private func start() throws {
        if request.action == .setup { step = .choosing; return }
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
        length = pin.count
        step = .appPIN
    }

    private func ownerVerified() throws {
        guard request.current else { throw CancellationError() }
        if request.action == .setup {
            if manualSetup {
                length = 6
                step = .create
                return
            }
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
            try request.replace(VaultPINRecord(salt: salt, verifier: verifier))
            try request.complete()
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
