import SwiftUI
import SimpleXChat
import CryptoKit
import LocalAuthentication

enum VaultFaceID {
    static func context() -> LAContext? {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
              context.biometryType == .faceID else { return nil }
        return context
    }

    static func verify(_ reason: String, completion: @escaping (Data?) -> Void) {
        guard let context = context() else { completion(nil); return }
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { success, _ in
            DispatchQueue.main.async { completion(success ? context.evaluatedPolicyDomainState : nil) }
        }
    }
}

struct VaultPINRequest: Identifiable {
    let id = UUID()
    let userID: Int64
    let scope: XauXatStorageScope
    let chatID: ChatId
    let storage: XauXatVaultStorage
    let initialRecord: Data?
    let change: Bool
    let authorized: () -> Void
    var ready: Bool

    func isCurrent(_ model: ChatModel) -> Bool {
        model.vaultPINRequest?.id == id && model.currentUser?.userId == userID
            && xauXatStorageScope() == scope && model.chatRunning == true
            && model.getChat(chatID)?.chatInfo.chatType == .local
            && UIApplication.shared.applicationState != .background
    }
}

extension NoteFolder {
    func vaultTitle(_ record: VaultPINRecord?) -> String {
        if let name = record?.vaultName { return name }
        if let additionalFolderID {
            return String(format: NSLocalizedString("Vault %lld", comment: "Unnamed vault"), additionalFolderID)
        }
        return displayName
    }
}

extension ChatModel {
    func vaultRecord(_ folder: NoteFolder) throws -> VaultPINRecord? {
        guard let userID = currentUser?.userId else { throw CancellationError() }
        let storage = try XauXatVaultStorage(userID: userID, scope: xauXatStorageScope(),
                                            additionalFolderID: folder.additionalFolderID)
        guard let data = try storage.read() else { return nil }
        return try JSONDecoder().decode(VaultPINRecord.self, from: data)
    }

    // Only opening content can use Face ID. Editing credentials and clearing
    // contents always require the vault's own PIN.
    func requestVaultPIN(_ chatID: ChatId, change: Bool = false, allowFaceID: Bool = false,
                         authorized: @escaping () -> Void) {
        guard vaultPINRequest == nil, laRequest == nil, let userID = currentUser?.userId,
              let chat = getChat(chatID), case let .local(folder) = chat.chatInfo,
              folder.ready, !chat.chatInfo.chatDeleted, chatRunning == true else { return }
        let scope = xauXatStorageScope()
        do {
            let storage = try XauXatVaultStorage(userID: userID, scope: scope,
                                                additionalFolderID: folder.additionalFolderID)
            let initialRecord = try storage.read()
            var saved = try initialRecord.map { try JSONDecoder().decode(VaultPINRecord.self, from: $0) }
            let canUseFaceID = allowFaceID && !change && saved?.valid == true
                && saved?.attempts.lockRemaining() == nil && saved?.faceIDState != nil
            let configured = initialRecord != nil
            guard configured || !change else { return }
            let request = VaultPINRequest(userID: userID, scope: scope, chatID: chatID, storage: storage,
                                          initialRecord: initialRecord, change: change, authorized: authorized, ready: configured && !canUseFaceID)
            vaultPINRequest = request
            if canUseFaceID, let expected = saved?.faceIDState {
                VaultFaceID.verify(NSLocalizedString("Open vault", comment: "Face ID")) { [weak self] state in
                    guard let self, self.vaultPINRequest?.id == request.id else { return }
                    guard request.isCurrent(self), (try? storage.read()) == initialRecord else {
                        self.vaultPINRequest = nil
                        return
                    }
                    guard state == expected else {
                        self.vaultPINRequest?.ready = true
                        return
                    }
                    self.vaultPINRequest = nil
                    authorized()
                }
                return
            }
            guard !configured else { return }

            // Existing notes retain their previous protection until setup succeeds.
            let reason = NSLocalizedString("Authenticate to set up your vault PIN", comment: "Vault setup")
            let complete: (LAResult) -> Void = { [weak self] result in
                guard let self, self.vaultPINRequest?.id == request.id else { return }
                guard case .success = result, request.isCurrent(self) else {
                    self.vaultPINRequest = nil
                    if case .unavailable = result { self.showVaultError() }
                    return
                }
                self.vaultPINRequest?.ready = true
            }
            if scope == .decoy || (privacyLocalAuthModeDefault.get() == .passcode &&
                                    UserDefaults.standard.bool(forKey: DEFAULT_PERFORM_LA)) {
                let item = scope == .decoy ? kcDecoyPassword : kcAppPassword
                guard let password = item.get(), !password.isEmpty else {
                    vaultPINRequest = nil
                    showVaultError()
                    return
                }
                laRequest = LocalAuthRequest(title: "Vault", reason: reason, password: password,
                                             isAppUnlock: false, selfDestruct: false, completed: complete)
            } else {
                systemAuthenticate(reason, complete)
            }
        } catch {
            showVaultError()
        }
    }

    func lockVault() {
        if vaultPINRequest?.ready == false, laRequest?.isAppUnlock == false { laRequest = nil }
        vaultPINRequest = nil
        ItemsModel.shared.cancelVaultLoad()
        secondaryIM?.cancelVaultLoad()
        if chatId?.hasPrefix(ChatType.local.rawValue) == true {
            chatId = nil
            secondaryIM = nil
            openAroundItemId = nil
            SceneDelegate.windowStatic?.rootViewController?.dismiss(animated: false)
        }
    }

    func showVaultError() {
        AlertManager.shared.showAlert(mkAlert(title: "Vault unavailable", message: "Could not access the vault PIN. Try again."))
    }
}

struct VaultPINView: View {
    @EnvironmentObject private var model: ChatModel
    let request: VaultPINRequest
    @State private var input = ""
    @State private var enabled = true
    @State private var feedback: String?
    @State private var step: Step = .verify
    @State private var original: Data?
    @State private var record: VaultPINRecord?

    private enum Step {
        case verify, create, confirm(String)
    }

    private var title: LocalizedStringKey {
        switch step {
        case .verify: return request.change ? "Current vault PIN" : "Enter vault PIN"
        case .create: return "New vault PIN"
        case .confirm: return "Confirm vault PIN"
        }
    }

    private var reason: String? {
        if let feedback { return feedback }
        if case .create = step {
            return NSLocalizedString("Choose a separate 6-digit PIN. It cannot be recovered.", comment: "Vault PIN")
        }
        return nil
    }

    var body: some View {
        PasscodeView(passcode: $input, title: title, reason: reason, submitLabel: "Confirm",
                     showsSubmitButton: false, expectedPasscodeLength: 6, buttonsEnabled: $enabled,
                     submit: {}, cancel: cancel)
            .onAppear(perform: start)
            .onChange(of: input) { pin in
                guard enabled, pin.count == 6 else { return }
                enabled = false
                input = ""
                feedback = nil
                Task { @MainActor in
                    do { try await submit(pin) }
                    catch { fail() }
                    enabled = true
                }
            }
    }

    private func start() {
        do {
            original = request.initialRecord
            if let original = request.initialRecord {
                var saved = try JSONDecoder().decode(VaultPINRecord.self, from: original)
                guard saved.valid else { fail(); return }
                if let remaining = saved.attempts.lockRemaining() { locked(remaining); return }
                record = saved
            } else {
                guard !request.change else { fail(); return }
                step = .create
            }
        } catch { fail() }
    }

    @MainActor private func submit(_ pin: String) async throws {
        guard request.isCurrent(model), pin.utf8.count == 6 else { cancel(); return }
        switch step {
        case .verify:
            guard var saved = record else { fail(); return }
            if let remaining = saved.attempts.lockRemaining() { locked(remaining); return }
            let candidate = try await derive(pin, salt: saved.salt)
            guard request.isCurrent(model) else { cancel(); return }
            if SymmetricKey(data: candidate) != SymmetricKey(data: saved.verifier) {
                let outcome = saved.attempts.recordFailure(policy: .lock)
                try persist(saved)
                switch outcome {
                case let .retry(count):
                    feedback = String(format: NSLocalizedString("Incorrect vault PIN. Attempts left: %d", comment: "Vault PIN"), count)
                case let .locked(remaining): locked(remaining)
                case .destroy: fail() // Vault failures never use the app's destructive policy.
                }
                return
            }
            saved.attempts.reset()
            try persist(saved)
            if request.change { step = .create } else { finish() }
        case .create:
            let reserved = [kcAppPassword, kcDecoyPassword, kcSelfDestructPassword].compactMap { $0.get() }
            if !VaultPINRecord.accepts(pin, excluding: reserved) {
                feedback = NSLocalizedString("Choose a different vault PIN.", comment: "Vault PIN")
                return
            }
            step = .confirm(pin)
        case let .confirm(first):
            guard pin == first else {
                feedback = NSLocalizedString("PINs do not match. Choose your vault PIN again.", comment: "Vault PIN")
                step = .create
                return
            }
            if let record {
                let candidate = try await derive(pin, salt: record.salt)
                guard request.isCurrent(model) else { cancel(); return }
                if SymmetricKey(data: candidate) == SymmetricKey(data: record.verifier) {
                    feedback = NSLocalizedString("Choose a different vault PIN.", comment: "Vault PIN")
                    step = .create
                    return
                }
            }
            let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            let verifier = try await derive(pin, salt: salt)
            guard request.isCurrent(model) else { cancel(); return }
            var replacement = VaultPINRecord(salt: salt, verifier: verifier)
            replacement.vaultName = record?.vaultName
            replacement.vaultColor = record?.vaultColor
            replacement.faceIDState = record?.faceIDState
            try persist(replacement)
            finish()
        }
    }

    private func derive(_ pin: String, salt: Data) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try XauXatVaultStorage.verifier(pin: pin, salt: salt)
        }.value
    }

    private func persist(_ value: VaultPINRecord) throws {
        let data = try JSONEncoder().encode(value)
        try request.storage.replace(original, with: data)
        record = value
        original = data
    }

    private func finish() {
        guard request.isCurrent(model) else { cancel(); return }
        cancel()
        if request.change {
            AlertManager.shared.showAlert(mkAlert(title: "Vault PIN changed"))
        } else {
            request.authorized()
        }
    }

    private func cancel() {
        if model.vaultPINRequest?.id == request.id { model.vaultPINRequest = nil }
    }

    private func fail() {
        guard model.vaultPINRequest?.id == request.id else { return }
        cancel()
        model.showVaultError()
    }

    private func locked(_ remaining: TimeInterval) {
        cancel()
        let seconds = Int(ceil(remaining))
        let time = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        let message = String(format: NSLocalizedString("Too many incorrect attempts. Try again in %@.", comment: "Vault lockout"), time)
        AlertManager.shared.showAlert(Alert(title: Text("Vault locked"), message: Text(message)))
    }
}
