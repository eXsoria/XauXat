import SwiftUI
import XauXatCore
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

    static func verify(_ reason: String, completion: @escaping (LAContext?) -> Void) {
        guard let context = context() else { completion(nil); return }
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { success, _ in
            DispatchQueue.main.async { completion(success ? context : nil) }
        }
    }
}

// One non-destructive attempt budget for the same credential across setup,
// profiles and additional vaults. Throw on a failed Keychain read or write.
enum VaultAppPIN {
    static func lockRemaining(_ storage: XauXatVaultStorage) throws -> TimeInterval? {
        try storage.updateAppPINAttempts { raw -> (Data?, TimeInterval?) in
            guard let raw else { return (nil, nil) }
            var state = try JSONDecoder().decode(XauXatPINAttemptState.self, from: raw)
            return (raw, state.lockRemaining())
        }
    }

    static func validate(_ pin: String, expected: String, storage: XauXatVaultStorage) throws -> XauXatPINFailureOutcome? {
        try storage.updateAppPINAttempts { raw -> (Data?, XauXatPINFailureOutcome?) in
            var state = try raw.map { try JSONDecoder().decode(XauXatPINAttemptState.self, from: $0) } ?? XauXatPINAttemptState()
            if let remaining = state.lockRemaining() { return (raw, .locked(remaining: remaining)) }
            guard pin != expected else { return (nil, nil) }
            let failure = state.recordFailure(policy: .lock)
            return (try JSONEncoder().encode(state), failure)
        }
    }
}

func vaultAppPIN(_ scope: XauXatStorageScope) -> String? {
    guard UserDefaults.standard.bool(forKey: DEFAULT_PERFORM_LA),
          privacyLocalAuthModeDefault.get() == .passcode,
          let value = (scope == .decoy ? kcDecoyPassword : kcAppPassword).get(),
          !value.isEmpty else { return nil }
    return value
}

struct VaultLockChoice {
    let method: VaultLockMethod
    let individual: Bool
}

struct VaultPINRequest: Identifiable {
    let id = UUID()
    let userID: Int64
    let scope: XauXatStorageScope
    let chatID: ChatId
    let storage: XauXatVaultStorage
    let initialRecord: Data?
    let change: Bool
    let choice: VaultLockChoice?
    let prepareNewVault: ((VaultPINRecord) -> Void)?
    let authorized: () -> Void
    var ready: Bool

    func isCurrent(_ model: ChatModel) -> Bool {
        model.vaultPINRequest?.id == id && model.currentUser?.userId == userID
            && xauXatStorageScope() == scope && model.localChatReady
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


    func vaultLockRecord(for chatID: ChatId) -> VaultPINRecord? {
        guard let chat = getChat(chatID), case let .local(folder) = chat.chatInfo else { return nil }
        return try? vaultRecord(folder)
    }

    var vaultLockRecord: VaultPINRecord? {
        guard let userID = currentUser?.userId,
              let data = try? XauXatVaultStorage(userID: userID, scope: xauXatStorageScope()).read(),
              let record = try? JSONDecoder().decode(VaultPINRecord.self, from: data),
              record.valid else { return nil }
        return record
    }

    var hasVaultPIN: Bool { vaultLockRecord?.lock == .separatePIN }

    var vaultNeedsAppPIN: Bool {
        guard let userID = currentUser?.userId else { return true }
        do {
            let scope = xauXatStorageScope()
            let storage = try XauXatVaultStorage(userID: userID, scope: scope)
            guard localChatReady, isChatStoreOpen() else { return true }
            // Native ListUsers includes hidden profiles. A failed or partial
            // refresh must never allow changing the active credential.
            let ids = Set(try listUsers().map { $0.user.userId })
            guard isChatStoreOpen(), scope == xauXatStorageScope(),
                  currentUser?.userId == userID, ids.contains(userID) else { return true }
            try storage.reconcileProfiles(ids)
            return try storage.containsRecord(where: VaultPINRecord.usesAppPIN)
        } catch { return true }
    }

    func requestVaultPIN(_ chatID: ChatId, change: Bool = false, choice: VaultLockChoice? = nil,
                         prepareNewVault: ((VaultPINRecord) -> Void)? = nil, authorized: @escaping () -> Void) {
        guard vaultPINRequest == nil, laRequest == nil, let userID = currentUser?.userId,
              let chat = getChat(chatID), case let .local(folder) = chat.chatInfo,
              folder.ready, !chat.chatInfo.chatDeleted, localChatReady else { return }
        let scope = xauXatStorageScope()
        do {
            let storage = try XauXatVaultStorage(userID: userID, scope: scope, additionalFolderID: folder.additionalFolderID)
            // For a new vault the primary folder anchors the profile and shares
            // the setup attempt budget. Never read or overwrite its credential.
            guard prepareNewVault == nil || (!change && choice == nil && folder.additionalFolderID == nil) else { return }
            let initialRecord = prepareNewVault == nil ? try storage.read() : nil
            let configured = initialRecord != nil
            guard configured || !change else { return }
            let request = VaultPINRequest(userID: userID, scope: scope, chatID: chatID, storage: storage,
                                          initialRecord: initialRecord, change: change, choice: choice,
                                          prepareNewVault: prepareNewVault, authorized: authorized, ready: configured)
            vaultPINRequest = request
            guard !configured else { return }

            // Existing notes retain their previous protection until setup succeeds.
            let reason = NSLocalizedString("Authenticate to set up your vault lock", comment: "Vault setup")
            let complete: (LAResult) -> Void = { [weak self] result in
                guard let self, self.vaultPINRequest?.id == request.id else { return }
                guard case .success = result, request.isCurrent(self) else {
                    self.vaultPINRequest = nil
                    if case .unavailable = result { self.showVaultError() }
                    if case let .failed(message?) = result, request.scope == xauXatStorageScope(),
                       self.currentUser?.userId == userID, UIApplication.shared.applicationState == .active {
                        AlertManager.shared.showAlert(Alert(title: Text("Vault"), message: Text(verbatim: message)))
                    }
                    return
                }
                self.vaultPINRequest?.ready = true
            }
            if scope == .decoy || (privacyLocalAuthModeDefault.get() == .passcode &&
                                    UserDefaults.standard.bool(forKey: DEFAULT_PERFORM_LA)) {
                do {
                    if let remaining = try VaultAppPIN.lockRemaining(storage) {
                        vaultPINRequest = nil
                        showVaultLockout(remaining)
                        return
                    }
                } catch {
                    vaultPINRequest = nil
                    showVaultError()
                    return
                }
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

    func showVaultError() {
        AlertManager.shared.showAlert(mkAlert(title: "Vault unavailable", message: "Vault authentication failed. Check your lock settings and try again."))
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
    @State private var started = false
    @State private var waitingForFaceID = false
    @State private var appPINLength = 6

    private var expectedLength: Int {
        if case .verify = step, record?.lock == .appPIN { return appPINLength }
        return 6
    }

    private enum Step {
        case verify, create, confirm(String)
    }

    private var title: LocalizedStringKey {
        switch step {
        case .verify:
            if record?.lock == .appPIN { return "Enter app PIN" }
            if record?.lock == .faceID { return "Face ID only" }
            return request.change || request.choice != nil ? "Current vault PIN" : "Enter vault PIN"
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
                     showsSubmitButton: false, expectedPasscodeLength: expectedLength, buttonsEnabled: $enabled,
                     submit: {}, cancel: cancel)
            .onAppear(perform: start)
            .onChange(of: input) { pin in
                guard enabled, pin.count == expectedLength else { return }
                enabled = false
                input = ""
                feedback = nil
                Task { @MainActor in
                    do { try await submit(pin) }
                    catch { fail() }
                    enabled = !waitingForFaceID
                }
            }
    }

    private func start() {
        guard !started else { return }
        guard request.isCurrent(model) else { cancel(); return }
        started = true
        do {
            original = request.initialRecord
            if let original = request.initialRecord {
                var saved = try JSONDecoder().decode(VaultPINRecord.self, from: original)
                guard saved.valid else { fail(); return }
                if let remaining = saved.attempts.lockRemaining() { locked(remaining); return }
                record = saved
                switch saved.lock {
                case .separatePIN: break
                case .appPIN:
                    guard let pin = vaultAppPIN(request.scope) else { fail(); return }
                    if let remaining = try VaultAppPIN.lockRemaining(request.storage) { locked(remaining); return }
                    appPINLength = pin.count
                case .faceID: verifyFaceID(enrolling: false)
                }
            } else {
                guard !request.change else { fail(); return }
                try afterVerification()
            }
        } catch { fail() }
    }

    @MainActor private func submit(_ pin: String) async throws {
        guard request.isCurrent(model), pin.utf8.count == expectedLength else { cancel(); return }
        switch step {
        case .verify:
            guard var saved = record else { fail(); return }
            if let remaining = saved.attempts.lockRemaining() { locked(remaining); return }
            let accepted: Bool
            switch saved.lock {
            case .faceID: fail(); return
            case .appPIN:
                guard let password = vaultAppPIN(request.scope) else { fail(); return }
                if let failure = try VaultAppPIN.validate(pin, expected: password, storage: request.storage) {
                    showFailure(failure)
                    return
                }
                accepted = true
            case .separatePIN:
                let candidate = try await derive(pin, salt: saved.salt)
                accepted = SymmetricKey(data: candidate) == SymmetricKey(data: saved.verifier)
            }
            guard request.isCurrent(model) else { cancel(); return }
            if !accepted {
                let outcome = saved.attempts.recordFailure(policy: .lock)
                try persist(saved)
                showFailure(outcome)
                return
            }
            saved.attempts.reset()
            try persist(saved)
            try afterVerification()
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
            if let record, record.lock == .separatePIN {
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
            if let prepare = request.prepareNewVault {
                replacement.individual = true
                cancel()
                prepare(replacement)
                return
            }
            replacement.individual = request.choice?.individual ?? record?.individual
            try persist(replacement)
            finish()
        }
    }

    // Change the method only after the current method (or initial app
    // authentication) succeeded. Persist the new credential in one write.
    private func afterVerification() throws {
        guard request.isCurrent(model) else { cancel(); return }
        guard let choice = request.choice else {
            if request.change || record == nil { step = .create }
            else { finish() }
            return
        }
        if var saved = record, saved.lock == choice.method {
            saved.individual = choice.individual
            try persist(saved)
            finish()
            return
        }
        switch choice.method {
        case .separatePIN:
            step = .create
            enabled = true
        case .appPIN:
            guard vaultAppPIN(request.scope) != nil else { fail(); return }
            try persist(VaultPINRecord(salt: Data(), verifier: Data(), method: .appPIN, individual: choice.individual))
            finish()
        case .faceID:
            verifyFaceID(enrolling: true)
        }
    }

    private func verifyFaceID(enrolling: Bool) {
        waitingForFaceID = true
        enabled = false
        let reason = NSLocalizedString("Authenticate for this vault", comment: "Vault Face ID")
        VaultFaceID.verify(reason) { context in
            guard request.isCurrent(model) else { cancel(); return }
            guard let context else { fail(); return }
            // LAContext verifies the face. The Keychain, not an OS-dependent
            // policy-domain hash, enforces continuity of the enrolled set.
            let existing = enrolling ? nil : record?.faceIDItem
            if !enrolling && existing == nil {
                // A legacy record can only migrate after proving the old binding.
                guard record?.acceptsFaceID(context.evaluatedPolicyDomainState) == true else { fail(); return }
            }
            let id = existing ?? UUID()
            let storage = request.storage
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
                    waitingForFaceID = false
                    var pending = existing == nil
                    defer { if pending { storage.removeFaceID(id) } }
                    guard request.isCurrent(model) else { cancel(); return }
                    do {
                        guard try storage.read() == original else { fail(); return }
                        if pending {
                            let individual = enrolling ? request.choice?.individual : record?.individual
                            try persist(VaultPINRecord(salt: Data(), verifier: Data(), method: .faceID,
                                                       individual: individual, faceIDItem: id))
                            pending = false
                        }
                        if enrolling { finish() }
                        else { try afterVerification() }
                    } catch { fail() }
                }
            }
        }
    }

    private func showFailure(_ outcome: XauXatPINFailureOutcome) {
        switch outcome {
        case let .retry(count):
            feedback = String(format: NSLocalizedString("Incorrect vault PIN. Attempts left: %d", comment: "Vault PIN"), count)
        case let .locked(remaining): locked(remaining)
        case .destroy: fail()
        }
    }

    private func derive(_ pin: String, salt: Data) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try XauXatVaultStorage.verifier(pin: pin, salt: salt)
        }.value
    }

    private func persist(_ value: VaultPINRecord) throws {
        guard request.prepareNewVault == nil, request.isCurrent(model), value.valid else { throw RuntimeError("Invalid vault lock") }
        var value = value
        value.vaultName = record?.vaultName
        value.vaultColor = record?.vaultColor
        let data = try JSONEncoder().encode(value)
        try request.storage.replace(original, with: data)
        if let old = record?.faceIDItem, old != value.faceIDItem {
            request.storage.removeFaceID(old)
        }
        record = value
        original = data
    }

    private func finish() {
        guard request.isCurrent(model) else { cancel(); return }
        cancel()
        if request.choice != nil {
            AlertManager.shared.showAlert(mkAlert(title: "Vault lock updated"))
        } else if request.change {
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
        showVaultLockout(remaining)
    }
}

private func showVaultLockout(_ remaining: TimeInterval) {
    let seconds = Int(ceil(remaining))
    let time = String(format: "%02d:%02d", seconds / 60, seconds % 60)
    let message = String(format: NSLocalizedString("Too many incorrect attempts. Try again in %@.", comment: "Vault lockout"), time)
    AlertManager.shared.showAlert(Alert(title: Text("Vault locked"), message: Text(message)))
}

extension VaultLockMethod {
    var title: LocalizedStringKey {
        switch self {
        case .separatePIN: "Separate vault PIN"
        case .appPIN: "Use app PIN"
        case .faceID: "Face ID only"
        }
    }
}

struct VaultLockOptions: View {
    @EnvironmentObject private var model: ChatModel
    let chatID: ChatId
    let individual: Bool
    @State private var confirmFaceID = false

    var body: some View {
        let current = model.vaultLockRecord(for: chatID)?.lock
        VStack(spacing: 0) {
            ForEach(VaultLockMethod.allCases, id: \.self) { method in
                Button {
                    if method == .faceID { confirmFaceID = true }
                    else { select(method) }
                } label: {
                    HStack {
                        Text(method.title)
                            .multilineTextAlignment(.leading)
                        Spacer()
                        if method == current { Image(systemName: "checkmark") }
                    }
                    .xauXatSettingsField()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(method == current || !available(method))
                .accessibilityAddTraits(method == current ? .isSelected : [])
                if method != VaultLockMethod.allCases.last { XauXatSettingsDivider() }
            }
        }
        .alert("Use Face ID only?", isPresented: $confirmFaceID) {
            Button("Use Face ID") { select(.faceID) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("There is no PIN fallback. Changing or resetting Face ID can make this vault permanently inaccessible.")
        }
    }

    private func available(_ method: VaultLockMethod) -> Bool {
        switch method {
        case .separatePIN: true
        case .appPIN: vaultAppPIN(xauXatStorageScope()) != nil
        case .faceID: VaultFaceID.context() != nil
        }
    }

    private func select(_ method: VaultLockMethod) {
        model.requestVaultPIN(chatID, choice: VaultLockChoice(method: method, individual: individual)) {}
    }
}

struct VaultLockSection: View {
    @EnvironmentObject private var model: ChatModel
    let needsAppPIN: Bool

    var body: some View {
        let record = model.vaultLockRecord
        let vaults = model.chats.compactMap { chat -> NoteFolder? in
            guard case let .local(folder) = chat.chatInfo, folder.ready,
                  !chat.chatInfo.chatDeleted else { return nil }
            return folder
        }.sorted { $0.noteFolderId < $1.noteFolderId }
        // Never replace another folder’s credential when the primary one changes.
        let individual = record?.individual == true || vaults.count > 1
        XauXatSettingsSection {
            if let vault = vaults.first {
                Toggle("Set individually for each vault", isOn: Binding(
                    get: { individual },
                    set: { enabled in
                        model.requestVaultPIN(vault.id, choice: VaultLockChoice(
                            method: record?.lock ?? .separatePIN, individual: enabled
                        )) {}
                    }
                ))
                .disabled(vaults.count > 1)
                .xauXatSettingsField()
                XauXatSettingsDivider()
                if individual {
                    ForEach(vaults) { folder in
                        let saved = try? model.vaultRecord(folder)
                        DisclosureGroup {
                            VaultLockOptions(chatID: folder.id, individual: true)
                            if saved?.lock == .separatePIN {
                                XauXatSettingsDivider()
                                Button("Change vault PIN") { model.requestVaultPIN(folder.id, change: true) {} }
                                .buttonStyle(XauXatSettingsActionStyle())
                            }
                        } label: {
                            Text(folder.vaultTitle(saved))
                        }
                        .xauXatSettingsField()
                    }
                } else {
                    VaultLockOptions(chatID: vault.id, individual: false)
                    if record?.lock == .separatePIN {
                        XauXatSettingsDivider()
                        Button("Change vault PIN") { model.requestVaultPIN(vault.id, change: true) {} }
                        .buttonStyle(XauXatSettingsActionStyle())
                    }
                }
            } else {
                Text("Vault unavailable").xauXatSettingsField()
            }
        } header: {
            Text("Vault lock")
        } footer: {
            if needsAppPIN {
                Text("Change the vault lock in every profile using the app PIN before turning off or switching App Lock.")
            } else {
                Text("The app PIN option requires App Lock in passcode mode. Face ID requires an enrolled face.")
            }
        }
        .disabled(!model.localChatReady || model.vaultPINRequest != nil)
    }
}
