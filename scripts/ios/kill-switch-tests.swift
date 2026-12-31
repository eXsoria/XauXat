import Foundation

// Only OS Keychain and native-core services are replaced. Role mapping,
// erasure, paths, policy/key cleanup and the app's promotion sequence are the
// extracted production implementations.
func deleteVaultFaceItems(_ key: String) {}
var secrets: [String: String] = [:]
var failedWrites: Set<String> = []
var failedDeletes: Set<String> = []
var failedReads: Set<String> = []
func readItemData(forKey key: String) throws -> Data? {
    guard !failedReads.contains(key) else { throw RuntimeError("Keychain unavailable") }
    return secrets[key]?.data(using: .utf8)
}
func setItemData(_ data: Data, forKey key: String) -> Bool {
    guard let json = String(data: data, encoding: .utf8) else { return false }
    return setItemString(json, forKey: key)
}
func getItemString(forKey key: String) -> String? { secrets[key] }
func setItemString(_ value: String, forKey key: String) -> Bool {
    guard !failedWrites.contains(key) else { return false }
    secrets[key] = value
    return true
}
func deleteItem(forKey key: String) -> Bool {
    guard !failedDeletes.contains(key) else { return false }
    secrets[key] = nil
    return true
}
struct Log {
    func error(_ message: String) {}
    func debug(_ message: String) {}
}
let logger = Log()
enum DBContainer { case group, documents }
final class Default<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { value }
    func set(_ value: Value) { self.value = value }
}
enum LAMode { case system, passcode }
let privacyLocalAuthModeDefault = Default(LAMode.passcode)
var fixtureAppLockEnabled = true
let dbContainerGroupDefault = Default(DBContainer.group)
var testDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
func getGroupContainerDirectory() -> URL { testDirectory.appendingPathComponent("group") }
func getDocumentsDirectory() -> URL { testDirectory.appendingPathComponent("documents") }
func getLegacyDatabasePath() -> URL { getDocumentsDirectory().appendingPathComponent("mobile_v1") }
func protectPrivateAppDataFromSystemBackup() -> Bool { true }

func testConversationProtection() throws {
    setXauXatStorageScope(.primary)
    let key = "conversationLocks"
    secrets[key] = #"["@1"]"#
    expect(xauXatIsChatLocked("@1"), "old lock still protects chat")
    var record = VaultPINRecord(salt: Data(), verifier: Data(), method: .appPIN)
    record.conversationUserID = 7
    let encoded = try JSONEncoder().encode(record)
    try xauXatReplaceConversationLock("#2", scope: .primary, previous: nil, with: encoded)
    let saved = try xauXatConversationLocks()
    expect(saved["@1"] == Data() && saved["#2"] == encoded, "save preserves legacy locks")
    expect(xauXatSetChatHidden("@3", hidden: true), "hide chat")
    expect(xauXatPickerExclusions() == ["@1", "#2", "@3"], "pickers exclude both formats and hidden chats")
    do {
        try xauXatReplaceConversationLock("#2", scope: .primary, previous: Data(), with: nil)
        fatalError("stale authorization removed lock")
    } catch {}
    setXauXatStorageScope(.decoy)
    expect(xauXatPickerExclusions() == [], "decoy has independent conversation preferences")
    do {
        try xauXatReplaceConversationLock("@4", scope: .primary, previous: nil, with: encoded)
        fatalError("stale scope added lock")
    } catch {}
    setXauXatStorageScope(.primary)
    failedReads = [key, "hiddenChats"]
    expect(xauXatIsChatLocked("#2") && xauXatIsChatHidden("@3"), "unreadable preferences remain protected")
    expect(xauXatPickerExclusions() == nil && !xauXatSetChatHidden("@4", hidden: true), "fail closed on read errors")
    failedReads = []
    failedWrites.insert(key)
    do {
        try xauXatReplaceConversationLock("#2", scope: .primary, previous: encoded, with: nil)
        fatalError("reported removal on failed write")
    } catch {}
    failedWrites.remove(key)
    expect(xauXatIsChatLocked("#2"), "failed write leaves lock intact")
    try xauXatReplaceConversationLock("#2", scope: .primary, previous: encoded, with: nil)
    try xauXatReplaceConversationLock("@1", scope: .primary, previous: Data(), with: nil)
    expect(xauXatPickerExclusions() == ["@3"], "removing locks preserves hidden status")
    let preset = XauXatHiddenGroups(ids: [], pin: Data([1]))
    try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: nil, with: preset)
    let emptyArchive = try xauXatHiddenGroups(userID: 7)
    expect(emptyArchive == preset && xauXatPickerExclusions() == ["@3"], "set a PIN before the first group")
    let initial = XauXatHiddenGroups(ids: ["#7", "#8"], pin: preset.pin)
    try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: preset, with: initial)
    let groups = XauXatHiddenGroups(ids: initial.ids, pin: Data([1, 2]))
    try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: initial, with: groups)
    do {
        try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: initial, with: preset)
        fatalError("stale PIN change replaced the archive")
    } catch {}
    let loaded = try xauXatHiddenGroups(userID: 7)
    expect(loaded == groups && xauXatIsChatHidden("#7"), "PIN and hidden groups saved together")
    expect(xauXatSettingsHiddenChatIDs() == ["@3"], "settings cannot list PIN-hidden groups")
    expect(!xauXatSetChatHidden("#7", hidden: false), "legacy settings cannot reveal PIN-hidden group")
    expect(xauXatPickerExclusions() == ["#7", "#8", "@3"], "exclude hidden groups from sharing")
    let other = try xauXatHiddenGroups(userID: 8)
    expect(other == nil, "no cross-profile PIN")
    setXauXatStorageScope(.decoy)
    expect(!xauXatIsChatHidden("#7"), "isolated hidden group list")
    setXauXatStorageScope(.primary)
    failedWrites.insert("hiddenChats")
    do {
        try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: groups, with: nil)
        fatalError("failed write reported success")
    } catch {}
    failedWrites.remove("hiddenChats")
    expect(xauXatIsChatHidden("#7"), "failed updates preserve hidden groups")
    try xauXatForgetDeletedHiddenChat("#7", scope: .primary)
    do {
        try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: groups, with: nil)
        fatalError("stale authorization")
    } catch {}
    expect(xauXatIsChatHidden("#8") && !xauXatIsChatHidden("#7"), "delete only one hidden group")
    try xauXatForgetDeletedHiddenChat("#8", scope: .primary)
    let last = try xauXatHiddenGroups(userID: 7)
    expect(last?.ids.isEmpty == true && last?.pin == groups.pin, "last removal keeps the configured PIN")
    expect(xauXatPickerExclusions() == ["@3"], "PIN alone does not affect older chats")
    try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: last, with: nil)
    let deleted = try xauXatHiddenGroups(userID: 7)
    expect(deleted == nil, "removing a profile also removes its archive PIN")
    expect(xauXatSetChatHidden("@3", hidden: false) && xauXatPickerExclusions() == [], "restore chat")
}

func testLinkedArchivePIN() throws {
    let savedSecrets = secrets
    defer { secrets = savedSecrets }
    let storage = try XauXatVaultStorage(userID: 7, scope: .primary)
    expect(kcDecoyPassword.remove(), "remove decoy for single-profile test")
    expect((try? xauXatDecoyPINConfigured()) == false, "confirmed absence permits system fallback")
    expect(kcAppPassword.set("123456") && kcDecoyPassword.set("888888"), "configure unlock credentials")
    expect((try? xauXatDecoyPINConfigured()) == true, "decoy requires PIN selection")
    failedReads = ["appPassword", "localProfilePassword"]
    expect((try? xauXatDecoyPINConfigured()) == nil, "unreadable PINs are not an absent decoy")
    failedReads = []
    var record = VaultPINRecord(salt: Data(), verifier: Data(), method: .appPIN)
    record.conversationUserID = 7
    let linked = XauXatHiddenGroups(ids: ["#7"], pin: try JSONEncoder().encode(record))
    try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: nil, with: linked)
    let usesPIN = try xauXatArchivePINsContain(where: VaultPINRecord.usesAppPIN)
    expect(usesPIN && VaultPINRecord.isLinkedArchive(linked.pin, userID: 7), "archive requires app PIN mode")
    expect(!VaultPINRecord.isLinkedArchive(linked.pin, userID: 8), "PIN belongs to this profile only")
    expect(!VaultPINRecord.isLinkedArchive(Data(), userID: 7), "invalid records are never linked")
    var own = VaultPINRecord(salt: Data(repeating: 1, count: 16), verifier: Data(repeating: 2, count: 32))
    own.conversationUserID = 8
    let separate = XauXatHiddenGroups(ids: ["#8"], pin: try JSONEncoder().encode(own))
    try xauXatReplaceHiddenGroups(userID: 8, scope: .primary, previous: nil, with: separate)
    expect(!VaultPINRecord.isLinkedArchive(separate.pin, userID: 8), "dedicated PIN stays separate")
    expect(vaultAppPIN(.primary) == "123456" && kcAppPassword.set("0007"), "change shared PIN and length")
    guard let current = vaultAppPIN(.primary) else { fatalError("missing current PIN") }
    let oldResult = try VaultAppPIN.validate("123456", expected: current, storage: storage)
    let newResult = try VaultAppPIN.validate("0007", expected: current, storage: storage)
    expect(oldResult == .retry(remainingAttempts: 2) && newResult == nil, "only new PIN is accepted")
    let after = try xauXatHiddenGroups(userID: 7)
    let independent = try xauXatHiddenGroups(userID: 8)
    expect(after == linked && independent == separate, "no copy of the app PIN and no archive rewrite")
    expect(vaultAppPIN(.decoy) == "888888", "alternate PIN unaffected")
    try xauXatReplaceHiddenGroups(userID: 7, scope: .primary, previous: linked, with: nil)
    let stillRequired = try xauXatArchivePINsContain(where: VaultPINRecord.usesAppPIN)
    expect(!stillRequired, "dedicated archives do not require app PIN mode")
}

func testGroupRotation() throws {
    setXauXatStorageScope(.primary)
    let key = "groupAccessPolicies"
    let pending = XauXatGroupAccessPolicy.pending(groupId: 7, owner: 12)
    let confirmed = XauXatGroupAccessPolicy(groupId: 7, accessCode: "code", protectedLink: "wrapped",
                                          rawLinkFingerprint: "link", createdAt: .now)
    expect(xauXatReplaceGroupAccessPolicy(nil, with: pending, scope: .primary), "reserve before rotation")
    let restored = try xauXatGroupAccessPolicy(groupId: 7)
    expect(restored == pending && restored?.pendingOwner == 12, "restart keeps pending owner and token")
    expect(!xauXatReplaceGroupAccessPolicy(nil, with: confirmed, scope: .primary), "cannot overwrite interrupted rotation")
    setXauXatStorageScope(.decoy)
    expect(!xauXatReplaceGroupAccessPolicy(pending, with: confirmed, scope: .primary), "reject stale scope")
    let other = try xauXatGroupAccessPolicy(groupId: 7)
    expect(other == nil, "no cross-scope record")
    setXauXatStorageScope(.primary)
    failedReads.insert(key)
    do {
        _ = try xauXatGroupAccessPolicy(groupId: 7)
        fatalError("unavailable Keychain treated as unprotected")
    } catch {}
    failedReads.remove(key)
    failedWrites.insert(key)
    expect(!xauXatReplaceGroupAccessPolicy(pending, with: confirmed, scope: .primary), "failed commit")
    failedWrites.remove(key)
    let interrupted = try xauXatGroupAccessPolicy(groupId: 7)
    expect(interrupted == pending, "failed commit retains pending status")
    expect(xauXatReplaceGroupAccessPolicy(pending, with: nil, scope: .primary), "cleanup after confirmed revocation")
    let retry = XauXatGroupAccessPolicy.pending(groupId: 7, owner: 12)
    expect(xauXatReplaceGroupAccessPolicy(nil, with: retry, scope: .primary), "begin a fresh rotation")
    expect(!xauXatReplaceGroupAccessPolicy(pending, with: nil, scope: .primary), "old completion cannot remove new reservation")
    expect(xauXatReplaceGroupAccessPolicy(retry, with: confirmed, scope: .primary), "commit protection")
    let saved = try xauXatGroupAccessPolicy(groupId: 7)
    expect(saved == confirmed && saved?.pendingOwner == nil, "existing policy format remains readable")
    expect(xauXatReplaceGroupAccessPolicy(confirmed, with: nil, scope: .primary), "cleanup test fixture")
}

var checks = 0
func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    guard value() else { fatalError(message) }
}
func write(_ value: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(value.utf8).write(to: url)
}
func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
func database(_ scope: XauXatStorageScope) -> URL {
    URL(fileURLWithPath: getAppDatabasePath(scope).path + "_chat.db")
}
func populate(_ scope: XauXatStorageScope, name: String) throws {
    setXauXatStorageScope(scope)
    expect(kcDatabasePassword.set(name + "-database-key"), "fixture database key")
    try write("user:" + name, to: database(scope))
    try write("agent:" + name, to: URL(fileURLWithPath: getAppDatabasePath(scope).path + "_agent.db"))
    try write("wal:" + name, to: URL(fileURLWithPath: database(scope).path + "-wal"))
    try write("media:" + name, to: getAppFilesDirectory().appendingPathComponent("photo"))
    try write("expressions:" + name, to: getAppFilesDirectory().appendingPathComponent("expressions-7/library"))
    try write("wallpaper:" + name, to: getWallpaperDirectory().appendingPathComponent("wallpaper"))
    try write("invites:" + name, to: getAppDirectory(scope).appendingPathComponent("contact-invite-policies.recovery"))
    for base in ["vaultPINs.v1", "conversationLocks", "hiddenChats", "protectedProfiles", "protectedProfilePasswords",
                 "contactInvitePolicies", "expiredContactInviteEnvelopes", "groupAccessPolicies", "oneTimeGroupInvites", "callWake"] {
        expect(KeyChainItem(forKey: base + (scope == .decoy ? ".localProfile" : "")).set(name + ":" + base), "fixture policy")
    }
    for base in ["expressionLibrary", "codeLockedAttempts", "groupAccessAttempts", "groupAccessExpired"] {
        expect(KeyChainItem(forKey: base + (scope == .decoy ? ".localProfile.7" : ".primary.7")).set(name + ":" + base), "fixture dynamic secret")
    }
}
func setup(documents: Bool = false) throws {
    secrets = [:]; failedWrites = []; failedDeletes = []
    dbContainerGroupDefault.set(documents ? .documents : .group)
    try FileManager.default.createDirectory(at: testDirectory, withIntermediateDirectories: true)
    setXauXatStorageScope(.primary)
    expect(kcAppPassword.set("111111"), "main PIN fixture")
    expect(kcDecoyPassword.set("222222"), "decoy PIN fixture")
    expect(kcSelfDestructPassword.set("333333"), "duress PIN fixture")
    try populate(.primary, name: "Main")
    try populate(.decoy, name: "Decoy")
    setXauXatStorageScope(.primary)
}
func newFixture(documents: Bool = false) throws {
    try? FileManager.default.removeItem(at: testDirectory)
    testDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("xauxat-kill-tests-" + UUID().uuidString)
    try setup(documents: documents)
}
func assertPreserved(_ oldDecoyPath: URL) {
    expect(database(.primary) == oldDecoyPath, "promotion retains the actual decoy database")
    expect(read(oldDecoyPath) == "user:Decoy", "decoy profile survives")
    expect(read(URL(fileURLWithPath: oldDecoyPath.path + "-wal")) == "wal:Decoy", "decoy SQLite sidecars survive")
    expect(kcPrimaryDatabasePassword.get() == "Decoy-database-key", "primary opens with the decoy encryption key")
    setXauXatStorageScope(.primary)
    expect(read(getAppFilesDirectory().appendingPathComponent("photo")) == "media:Decoy", "attachments follow promotion")
    expect(read(getWallpaperDirectory().appendingPathComponent("wallpaper")) == "wallpaper:Decoy", "wallpapers follow promotion")
    expect(read(getAppDirectory().appendingPathComponent("contact-invite-policies.recovery")) == "invites:Decoy", "invite recovery stays with its database")
    for base in ["vaultPINs.v1", "conversationLocks", "hiddenChats", "protectedProfiles", "protectedProfilePasswords",
                 "contactInvitePolicies", "expiredContactInviteEnvelopes", "groupAccessPolicies", "oneTimeGroupInvites", "callWake"] {
        expect(KeyChainItem(forKey: base).get() == "Decoy:" + base, "promoted policy: " + base)
        expect(KeyChainItem(forKey: base + ".localProfile").get() == nil, "new decoy policy must be empty: " + base)
    }
    for base in ["expressionLibrary", "codeLockedAttempts", "groupAccessAttempts", "groupAccessExpired"] {
        expect(KeyChainItem(forKey: base + ".primary.7").get() == "Decoy:" + base, "promoted secret: " + base)
        expect(KeyChainItem(forKey: base + ".localProfile.7").get() == nil, "fresh secret namespace: " + base)
    }
    expect(kcAppPassword.get() == "333333", "duress PIN becomes the main PIN")
    expect(kcDecoyPassword.get() == "222222", "decoy PIN still selects the empty decoy")
    expect(kcSelfDestructPassword.get() == nil, "duress PIN is no longer armed")
}

// Native/UI service adapters for the actual LocalAuthView promotion methods.
enum LAResult { case success, failed(authError: String?) }
struct LocalAuthRequest { let password: String; var selfDestruct = true }
struct RuntimeError: Error { let description: String; init(_ value: String) { description = value } }
struct Profile { let displayName: String; let fullName: String }
struct User { let name: String }
enum DBStatus { case ok, errorKeychain }
enum OnboardingStage { case onboardingComplete }
let onboardingStageDefault = Default(OnboardingStage.onboardingComplete)
let DEFAULT_LA_SELF_DESTRUCT = "localAuthenticationSelfDestruct"
let DEFAULT_LA_SELF_DESTRUCT_DISPLAY_NAME = "localAuthenticationSelfDestructDisplayName"
let DEFAULT_LA_DURESS_SCOPE = "localAuthenticationDuressScope"
let DEFAULT_LA_DECOY_DISPLAY_NAME = "localAuthenticationLocalProfileDisplayName"
final class ChatState { func clear() {} }
final class ItemsModel {
    static let shared = ItemsModel()
    var reversedChatItems: [String] = []
    let chatState = ChatState()
}
final class ChatModel {
    static let shared = ChatModel()
    var ctrlInitInProgress = false, chatInitialized = true, chatDbChanged = false
    var chatRunning: Bool? = true
    var currentUser: User? = User(name: "Main")
    var chatId: String? = "old-chat"
    struct Chat {
        var chatInfo: Self { self }
        let isSharedVault: Bool
    }
    func getChat(_ id: String) -> Chat? { Chat(isSharedVault: id == "vault") }
    func lockProtectedChats() { chatId = nil }
    var users: [User] = []
    var secondaryIM: ItemsModel?
    var chatDbStatus = DBStatus.ok
    var onboardingStage = OnboardingStage.onboardingComplete
    func updateChats(_ chats: [String]) {}
}
enum AppState { case active, activating }
enum NSEState {
    case created, starting, active, suspending, suspended
    var inactive: Bool { self == .created || self == .suspended }
}
typealias DBMigrationResult = DBStatus
let startLock = DispatchSemaphore(value: 1)
final class NotificationService {}
final class NSEThreads {
    static let shared = NSEThreads()
    let registered = UUID()
    func startThread(_ id: UUID, _ service: NotificationService) -> Bool { id == registered }
}
final class NSEChatState {
    static let shared = NSEChatState()
    var value = NSEState.suspended
    func set(_ state: NSEState) { value = state }
}
func applyCurrentNSEConfig() -> Bool { true }
func doStartChat() -> DBMigrationResult? {
    chatControllerDatabasePath = getAppDatabasePath().path
    NSEChatState.shared.set(.active)
    return .ok
}
func activateChat() -> DBMigrationResult? { chatReopenStore() ? .ok : nil }
func hasChatCtrl() -> Bool { chatControllerDatabasePath != nil }
func getChatCtrl() -> Int { 0 }
func fromCString(_ value: String) -> String { value }
func chat_reopen_store(_ controller: Int) -> String { "" }
func setChatStoreOpen(_ value: Bool) { storeOpen = value }
let nseStateGroupDefault = Default(NSEState.created)
let nseSuspendTimeout: TimeInterval = 5
var suspensionSucceeds = true
func waitNSESuspended(timeout: TimeInterval, suspended: @escaping (Bool) -> Void) {
    if suspensionSucceeds { nseStateGroupDefault.set(.suspended) }
    suspended(suspensionSucceeds)
}
final class AppChatState {
    static let shared = AppChatState()
    func set(_ state: AppState) {}
}
final class XauXatPINAttemptStore {
    static let shared = XauXatPINAttemptStore()
    func reset() {}
}
@MainActor final class XauXatCallWakeManager {
    static let shared = XauXatCallWakeManager()
    var scopes: [XauXatStorageScope] = []
    func scopeChanged() { scopes.append(xauXatStorageScope()) }
}
final class NtfManager {
    static let shared = NtfManager()
    func removeAllNotifications() async {}
}
var storeOpen = true
var initializedPaths: [URL] = []
var createdPaths: [URL] = []
var failNewDecoy = false
func isChatStoreOpen() -> Bool { storeOpen }
func chatCloseStore() { storeOpen = false }
func resetChatCtrl() { storeOpen = false; chatControllerDatabasePath = nil }
func stopChatAsync() async throws { ChatModel.shared.chatRunning = false }
func initializeChat(start: Bool) throws {
    expect(!start, "preparation must not start a network session")
    if failNewDecoy && xauXatStorageScope() == .decoy && !hasDatabase() { throw RuntimeError("injected native failure") }
    let path = database(xauXatStorageScope())
    initializedPaths.append(path)
    if !hasDatabase() {
        guard kcDatabasePassword.set("generated-" + UUID().uuidString) else { throw RuntimeError("key failure") }
        try write("empty", to: path)
        try write("agent-empty", to: URL(fileURLWithPath: getAppDatabasePath().path + "_agent.db"))
    }
    let value = read(path) ?? ""
    ChatModel.shared.currentUser = value.hasPrefix("user:") ? User(name: String(value.dropFirst(5))) : nil
    ChatModel.shared.chatInitialized = true
    ChatModel.shared.chatDbStatus = .ok
    chatControllerDatabasePath = getAppDatabasePath().path
    storeOpen = true
}
func apiCreateActiveUser(_ profile: Profile, pastTimestamp: Bool) throws -> User {
    let path = database(xauXatStorageScope())
    createdPaths.append(path)
    try write("user:" + profile.displayName, to: path)
    return User(name: profile.displayName)
}
func getUserChatData() throws {}

func testSharedVaultBudget() throws {
    let a = try XauXatVaultStorage(userID: 1, scope: .primary)
    let b = try XauXatVaultStorage(userID: 2, scope: .primary)
    let decoy = try XauXatVaultStorage(userID: 1, scope: .decoy)
    failedWrites = ["vaultPINs.v1.appAttempts"]
    do {
        _ = try VaultAppPIN.validate("000000", expected: "111111", storage: a)
        fatalError("failed attempt write accepted")
    } catch {}
    failedWrites = []
    failedReads = ["vaultPINs.v1.appAttempts"]
    do {
        _ = try VaultAppPIN.validate("111111", expected: "111111", storage: b)
        fatalError("available PIN ignored failed lockout read")
    } catch {}
    failedReads = []
    let anotherFolder = try XauXatVaultStorage(userID: 1, scope: .primary, additionalFolderID: 7)
    let first = try VaultAppPIN.validate("000000", expected: "111111", storage: anotherFolder)
    let second = try VaultAppPIN.validate("000000", expected: "111111", storage: b)
    let third = try VaultAppPIN.validate("000000", expected: "111111", storage: a)
    expect(first == .retry(remainingAttempts: 2) && second == .retry(remainingAttempts: 1), "one app PIN counter per store")
    guard case .some(.locked) = third else { fatalError("vault PIN failures must lock, never destroy") }
    let remaining = try VaultAppPIN.lockRemaining(b)
    expect(remaining != nil, "setup must also observe the lockout")
    let blockedFolder = try VaultAppPIN.validate("111111", expected: "111111", storage: anotherFolder)
    guard case .some(.locked) = blockedFolder else { fatalError("switching folder bypassed lockout") }
    let blocked = try VaultAppPIN.validate("111111", expected: "111111", storage: b)
    guard case .some(.locked) = blocked else { fatalError("switching profile bypassed lockout") }
    let isolated = try VaultAppPIN.validate("222222", expected: "222222", storage: decoy)
    expect(isolated == nil, "alternate store has an independent budget")
    xauXatRemoveVaultPINs(.primary)

    let app = try JSONEncoder().encode(VaultPINRecord(salt: Data(), verifier: Data(), method: .appPIN))
    try a.replace(nil, with: app)
    try b.replace(nil, with: app)
    try anotherFolder.replace(nil, with: app)
    try a.reconcileProfiles([1, 2])
    let hidden = try b.read()
    expect(hidden == app, "inactive and hidden profiles survive")
    do {
        try a.reconcileProfiles([2])
        fatalError("incomplete list accepted")
    } catch {}
    failedWrites = ["vaultPINs.v1"]
    do {
        try a.reconcileProfiles([1])
        fatalError("failed cleanup was accepted")
    } catch {}
    failedWrites = []
    try a.reconcileProfiles([1])
    let kept = try a.read()
    let removed = try b.read()
    let keptFolder = try anotherFolder.read()
    expect(kept == app && keptFolder == app && removed == nil, "retry removes only orphaned profile")
    xauXatRemoveVaultPINs(.primary)
}

func testVaultPINs() throws {
    try testSharedVaultBudget()
    let reserved = ["111111", "222222", "333333"]
    expect(VaultPINRecord.accepts("001234", excluding: reserved), "leading zeroes retained")
    for invalid in reserved + ["12345", "1234567", "12a456", ""] {
        expect(!VaultPINRecord.accepts(invalid, excluding: reserved), "invalid or reserved PIN")
    }

    let a = try XauXatVaultStorage(userID: 1, scope: .primary)
    let b = try XauXatVaultStorage(userID: 2, scope: .primary)
    let decoy = try XauXatVaultStorage(userID: 1, scope: .decoy)
    var record = VaultPINRecord(salt: Data(repeating: 1, count: 16), verifier: Data(repeating: 2, count: 32))
    let initial = try JSONEncoder().encode(record)
    let legacy = try JSONDecoder().decode(VaultPINRecord.self, from: initial)
    expect(legacy.valid && legacy.lock == .separatePIN && legacy.individual == nil, "old PIN records stay protected")
    var biometric = VaultPINRecord(salt: Data(), verifier: Data(), method: .faceID, individual: true)
    expect(!biometric.valid && !biometric.acceptsFaceID(nil), "missing biometric state never grants access")
    biometric.faceIDState = Data([1, 2, 3])
    expect(!biometric.acceptsFaceID(Data([1, 2, 4])) && !biometric.acceptsFaceID(nil), "changed or unavailable Face ID is denied")
    let resume = try JSONDecoder().decode(VaultPINRecord.self, from: JSONEncoder().encode(biometric))
    expect(resume.individual == true && resume.acceptsFaceID(Data([1, 2, 3])), "Face ID enrollment survives relaunch")
    var migrated = resume
    migrated.faceIDItem = UUID()
    expect(!migrated.valid, "mixed Face ID formats fail closed")
    migrated.faceIDState = nil
    let restoredFace = try JSONDecoder().decode(VaultPINRecord.self, from: JSONEncoder().encode(migrated))
    expect(restoredFace.valid && restoredFace.faceIDItem == migrated.faceIDItem && !restoredFace.acceptsFaceID(nil),
           "new enrollments require their Keychain marker")
    var conflicting = legacy
    conflicting.method = .appPIN
    expect(!conflicting.valid, "a dedicated PIN record cannot silently downgrade to the app PIN")
    let appPIN = VaultPINRecord(salt: Data(), verifier: Data(), method: .appPIN)
    expect(appPIN.valid && !appPIN.acceptsFaceID(Data([1, 2, 3])), "app PIN has no biometric fallback")
    let shared = try JSONEncoder().encode(appPIN)
    try b.replace(nil, with: shared)
    let primaryNeedsPIN = try a.containsRecord(where: VaultPINRecord.usesAppPIN)
    let decoyNeedsPIN = try decoy.containsRecord(where: VaultPINRecord.usesAppPIN)
    expect(primaryNeedsPIN && !decoyNeedsPIN, "an inactive profile can require a PIN only in its own scope")
    try b.replace(shared, with: nil)
    try a.replace(nil, with: initial)
    let untouched = try b.read()
    let alternate = try decoy.read()
    expect(untouched == nil && alternate == nil, "profiles and storage scopes have separate PINs")
    try b.replace(nil, with: initial)
    try decoy.replace(nil, with: initial)

    let extra = try XauXatVaultStorage(userID: 1, scope: .primary, additionalFolderID: 2)
    let third = try XauXatVaultStorage(userID: 1, scope: .primary, additionalFolderID: 3)
    let otherExtra = try XauXatVaultStorage(userID: 2, scope: .primary, additionalFolderID: 2)
    let decoyExtra = try XauXatVaultStorage(userID: 1, scope: .decoy, additionalFolderID: 2)
    var configuration = record
    configuration.vaultName = "Work"
    configuration.vaultColor = "blue"
    expect(configuration.valid, "named PIN records remain usable")
    let configured = try JSONEncoder().encode(configuration)
    try extra.replace(nil, with: configured)
    let untouchedExtra = try third.read()
    let untouchedProfile = try otherExtra.read()
    let untouchedScope = try decoyExtra.read()
    expect(untouchedExtra == nil && untouchedProfile == nil && untouchedScope == nil,
           "additional vault keys are scoped to folder, user and database")
    try third.replace(nil, with: shared)
    let secondaryNeedsPIN = try a.containsRecord(where: VaultPINRecord.usesAppPIN)
    expect(secondaryNeedsPIN, "an additional vault can require the app PIN")
    try third.replace(shared, with: initial)
    try otherExtra.replace(nil, with: configured)
    try decoyExtra.replace(nil, with: configured)
    let originalBytes = try a.read()
    expect(originalBytes == initial, "primary vault still uses the original record")

    var previous = initial
    let now = Date(timeIntervalSince1970: 12345)
    for _ in 1...3 {
        _ = record.attempts.recordFailure(policy: .lock, now: now, uptime: 100)
        let updated = try JSONEncoder().encode(record)
        try a.replace(previous, with: updated)
        previous = updated
    }
    let reopened = try XauXatVaultStorage(userID: 1, scope: .primary)
    var restored = try JSONDecoder().decode(VaultPINRecord.self, from: reopened.read()!)
    expect(restored.attempts.lockRemaining(now: now, uptime: 101) == 3599, "vault lock survives reopening")
    expect(restored.attempts.lockRemaining(now: now, uptime: 3701) == nil, "vault unlocks after cooldown")
    do {
        try a.replace(initial, with: initial)
        fatalError("stale authorization replaced newer attempt state")
    } catch {}
    failedWrites = ["vaultPINs.v1"]
    do {
        try a.replace(previous, with: initial)
        fatalError("failed write accepted")
    } catch {}
    failedWrites = []
    for key in ["vaultPINs.v1", "localProfileStorageRoles"] {
        failedReads = [key]
        do {
            _ = try a.read()
            fatalError("failed read treated as setup")
        } catch {}
    }
    failedReads = []
    try a.replace(previous, with: nil)
    let independent = try extra.read()
    expect(independent == configured, "PIN changes and lockouts do not cross vaults")
    try a.removeDeletedProfile()
    let removedExtra = try extra.read()
    let removedThird = try third.read()
    let keptExtra = try otherExtra.read()
    expect(removedExtra == nil && removedThird == nil && keptExtra == configured,
           "removing a profile clears all and only its vaults")
    let other = try b.read()
    expect(other == initial, "deleting one profile keeps the other vault")
    xauXatRemoveVaultPINs(.primary)
    let clearedExtra = try otherExtra.read()
    let preservedExtra = try decoyExtra.read()
    expect(clearedExtra == nil && preservedExtra == configured, "scope cleanup covers additional vaults")
    let removed = try b.read()
    let kept = try decoy.read()
    expect(removed == nil && kept == initial, "scope cleanup preserves the alternate vault")
    secrets["vaultPINs.v1"] = "corrupt"
    do {
        _ = try b.read()
        fatalError("corrupt vault treated as setup")
    } catch {}
}

enum XauXatPlusConfiguration {
    static var includedInBuild = false
}

@MainActor
func testPlusPrivacyTransitions() throws {
    try newFixture()
    let model = ChatModel.shared
    let originalChat = model.chatId
    defer {
        model.chatId = originalChat
        XauXatPlusConfiguration.includedInBuild = false
        setXauXatStorageScope(.primary)
    }
    let archive = XauXatHiddenGroups(ids: ["#7"], pin: Data([1, 2]))
    for scope in [XauXatStorageScope.primary, .decoy] {
        setXauXatStorageScope(scope)
        let suffix = scope == .primary ? "" : ".localProfile"
        secrets["conversationLocks" + suffix] = #"["@1"]"#
        secrets["hiddenChats" + suffix] = #"["@3"]"#
        secrets["protectedProfiles" + suffix] = "[7]"
        try xauXatReplaceHiddenGroups(userID: 7, scope: scope, previous: nil, with: archive)
    }
    let savedSecrets = secrets
    let active = XauXatPlusStatus.active(expiresAt: nil, willAutoRenew: true)
    for included in [false, true] {
        XauXatPlusConfiguration.includedInBuild = included
        for scope in [XauXatStorageScope.primary, .decoy] {
            setXauXatStorageScope(scope)
            let plan = PlusHarness()
            for next in [active, .checking, .unavailable, .unverified, .expired(expiresAt: nil),
                         .expired(expiresAt: nil), active, .revoked(at: nil), .notPurchased, active] {
                let allowed = included || next == active
                model.chatId = "vault"
                plan.updateStatus(next)
                expect(plan.status == next && plan.hasAccess == allowed, "access follows StoreKit and bundled Plus")
                expect(model.chatId == (allowed ? "vault" : nil), "relock shared vault without deleting it")
                model.chatId = "ordinary"
                plan.updateStatus(next)
                expect(model.chatId == "ordinary", "ordinary chat stays open")
                expect(XauXatPINFailurePolicy.appUnlock(eraseRequested: true, eraseAllowed: plan.hasAccess)
                       == (allowed ? .destroy : .lock), "inactive Plus never authorizes failed-attempt erasure")
                expect(xauXatStorageScope() == scope && secrets == savedSecrets, "preserve storage, keys, PINs and policies")
                expect(xauXatIsChatLocked("@1") && xauXatIsChatHidden("@3"), "existing chat protections still apply")
                let savedArchive = try xauXatHiddenGroups(userID: 7)
                expect(savedArchive == archive && xauXatIsChatHidden("#7"), "archive and PIN still apply")
                expect(xauXatSettingsHiddenChatIDs() == ["@3"], "archive stays out of legacy settings")
                expect(xauXatPickerExclusions() == ["@1", "@3", "#7"], "pickers still exclude protected chats")
                expect(xauXatIsProfileProtected(7), "profile remains protected")
                expect(read(database(.primary)) == "user:Main" && read(database(.decoy)) == "user:Decoy", "preserve both databases")
                let name = scope == .primary ? "Main" : "Decoy"
                expect(read(getAppFilesDirectory().appendingPathComponent("photo")) == "media:" + name, "preserve media")
            }
        }
    }
}

@main struct KillSwitchTests {
    @MainActor static func main() async throws {
        defer { try? FileManager.default.removeItem(at: testDirectory) }
        try testConversationProtection()
        try testLinkedArchivePIN()
        try testGroupRotation()
        try testVaultPINs()
        try testPlusPrivacyTransitions()
        for documents in [false, true] {
            try newFixture(documents: documents)
            let oldMain = database(.primary), oldDecoy = database(.decoy)
            chatControllerDatabasePath = getAppDatabasePath(.primary).path
            expect(chatControllerMatchesCurrentStorage(), "controller originally matches main")
            let unrelated = getAppDirectory(.primary).appendingPathComponent("shared-extension-state")
            try write("preserve", to: unrelated)
            expect(xauXatPromoteDecoyStorage(appPIN: "333333", decoyPIN: "222222"), "promotion succeeds")
            assertPreserved(oldDecoy)
            expect(!chatControllerMatchesCurrentStorage(), "surviving extension controller no longer matches promoted main")
            expect(!chatReopenStore(), "old native controller cannot reopen erased main")
            NSEChatState.shared.set(.suspended)
            let service = NotificationService()
            expect(NSEHarness().startChat(UUID(), service) == nil, "expired request cannot reopen the controller")
            expect(NSEHarness().startChat(NSEThreads.shared.registered, service) == .ok, "notification extension recreates its controller")
            expect(chatControllerMatchesCurrentStorage(), "notification extension now uses promoted main")
            expect(!FileManager.default.fileExists(atPath: oldMain.path), "old main database deleted")
            expect(!FileManager.default.fileExists(atPath: oldMain.path + "-wal"), "old main WAL deleted")
            expect(secrets["databasePassword"] == nil, "old main encryption key erased")
            expect(secrets["vaultPINs.v1"] == nil, "old main vault PIN erased")
            expect(secrets["expressionLibrary.primary.7"] == nil, "old expression key erased")
            expect(read(unrelated) == "preserve", "shared extension state not deleted")
            expect(!hasDecoyDatabase(), "replacement starts empty")
            expect(hasLegacyDatabase() == documents, "document-container promotion survives next launch selection")
            expect(!xauXatStoragePromotionPending(), "completed journal removed")
            expect(xauXatResumeStoragePromotion(), "restart is idempotent")
            assertPreserved(oldDecoy)
            // A second independently armed promotion must work on UUID slots.
            try populate(.decoy, name: "NextDecoy")
            let secondDecoy = database(.decoy)
            expect(kcSelfDestructPassword.set("444444"), "rearming is explicit")
            expect(xauXatPromoteDecoyStorage(appPIN: "444444", decoyPIN: "222222"), "repeat promotion succeeds")
            expect(database(.primary) == secondDecoy, "second decoy becomes primary")
            expect(read(secondDecoy) == "user:NextDecoy", "second promotion preserves data")
            expect(read(oldDecoy) == nil, "previous primary removed after rearming")
            expect(kcPrimaryDatabasePassword.get() == "NextDecoy-database-key", "second key follows role")
            expect(!hasDecoyDatabase(), "second replacement is empty")
            setXauXatStorageScope(.primary)
            expect(KeyChainItem(forKey: "callWake.localProfile").set("decoy-call-wake"), "fixture decoy call wake keys")
            deleteDecoyStorage()
            expect(read(secondDecoy) != nil, "removing the empty decoy preserves promoted main")
            expect(KeyChainItem(forKey: "callWake.localProfile").get() == nil, "removing the decoy erases its call wake keys")
        }

        try newFixture()
        let main = database(.primary), decoy = database(.decoy)
        failedDeletes = ["databasePassword"]
        expect(!xauXatPromoteDecoyStorage(appPIN: "333333", decoyPIN: "222222"), "erase failure reported")
        expect(read(main) == "user:Main", "key deletion failure cannot delete original files")
        expect(read(decoy) == "user:Decoy", "failed erase cannot touch decoy")
        expect(xauXatStoragePromotionPending(), "failed operation retained for resumption")
        failedDeletes = []
        expect(xauXatResumeStoragePromotion(), "restart completes failed erase")
        assertPreserved(decoy)

        try newFixture()
        let commitDecoy = database(.decoy)
        failedWrites = ["localProfileStorageRoles"]
        expect(!xauXatPromoteDecoyStorage(appPIN: "333333", decoyPIN: "222222"), "mapping commit failure reported")
        expect(read(commitDecoy) == "user:Decoy", "commit failure retains source files")
        failedWrites = []
        expect(xauXatResumeStoragePromotion(), "restart recovers interrupted role commit")
        assertPreserved(commitDecoy)

        try newFixture(documents: true)
        failedWrites = ["localProfileStorageRoles"]
        expect(!xauXatPromoteDecoyStorage(appPIN: "333333", decoyPIN: "222222"), "legacy role commit interrupted")
        expect(hasLegacyDatabase(), "interrupted document-container promotion must not switch to group")
        failedWrites = []
        expect(xauXatResumeStoragePromotion(), "legacy promotion resumes at its original container")
        expect(hasDatabase(), "legacy promoted database stays reachable")

        try newFixture()
        let cleanupDecoy = database(.decoy)
        failedDeletes = ["localProfileStoragePromotion"]
        expect(!xauXatPromoteDecoyStorage(appPIN: "333333", decoyPIN: "222222"), "journal cleanup failure reported")
        failedDeletes = []
        expect(xauXatResumeStoragePromotion(), "already committed journal resumes")
        assertPreserved(cleanupDecoy)

        try newFixture()
        failedWrites = ["localProfileStoragePromotion"]
        expect(!xauXatPromoteDecoyStorage(appPIN: "333333", decoyPIN: "222222"), "journal persistence failure reported")
        expect(read(database(.primary)) == "user:Main", "no erasure before durable journal")
        expect(kcAppPassword.get() == "111111", "no credential change before commit")
        failedWrites = []
        expect(!xauXatPromoteDecoyStorage(appPIN: "222222", decoyPIN: "222222"), "PIN collision refused")
        try FileManager.default.removeItem(at: database(.decoy))
        expect(!xauXatPromoteDecoyStorage(appPIN: "333333", decoyPIN: "222222"), "incomplete source database refused")
        expect(read(database(.primary)) == "user:Main", "missing source cannot erase primary")

        for injectedFailure in [false, true] {
            try newFixture()
            let source = database(.decoy)
            initializedPaths = []; createdPaths = []; failNewDecoy = injectedFailure
            ChatModel.shared.chatInitialized = true
            ChatModel.shared.chatRunning = true
            ChatModel.shared.currentUser = User(name: "Main")
            storeOpen = true
            nseStateGroupDefault.set(.active)
            UserDefaults.standard.set(true, forKey: DEFAULT_LA_SELF_DESTRUCT)
            XauXatCallWakeManager.shared.scopes = []
            var completions = 0
            let result = await withCheckedContinuation { continuation in
                PromotionHarness().promoteDecoyAndRestart("333333") { result in
                    completions += 1
                    continuation.resume(returning: result)
                }
            }
            expect(completions == 1, "unlock completes exactly once")
            expect(nseStateGroupDefault.get().inactive, "notification controller suspended before destructive changes")
            expect(!UserDefaults.standard.bool(forKey: DEFAULT_LA_SELF_DESTRUCT), "settings switch is off")
            expect(kcSelfDestructPassword.get() == nil, "kill switch PIN cannot retrigger")
            let unlock = PromotionHarness()
            expect(unlock.configuredPasscodes.contains("333333"), "used duress PIN is now accepted as main PIN")
            expect(!unlock.configuredPasscodes.contains("111111"), "erased main PIN no longer unlocks either environment")
            expect(!ChatModel.shared.chatDbChanged, "UI change indicator cleared")
            expect(xauXatStorageScope() == .primary, "success and failure return to primary role")
            expect(XauXatCallWakeManager.shared.scopes == [.decoy, .decoy, .primary], "call wake is told about every profile change")
            expect(read(source) == "user:Decoy", "native flow preserves existing decoy")
            if injectedFailure {
                if case .success = result { fatalError("native creation failure cannot authenticate") }
                expect(ChatModel.shared.currentUser == nil, "failed decoy creation never exposes a wrong user")
                expect(!ChatModel.shared.chatInitialized, "failed initialization is closed")
            } else {
                if case .failed = result { fatalError("normal promotion must authenticate") }
                expect(ChatModel.shared.currentUser?.name == "Decoy", "opens existing promoted profile")
                expect(createdPaths == [database(.decoy)], "only the fresh decoy profile is created")
                expect(read(database(.decoy)) == "user:Alex", "empty decoy ordinary profile created eagerly")
                expect(kcDecoyDatabasePassword.get() != nil, "fresh decoy encryption key exists")
                expect(kcDecoyDatabasePassword.get() != kcPrimaryDatabasePassword.get(), "decoy has a separate key")
            }
        }
        // Compatibility: an old duress configuration may predate decoy setup.
        try newFixture()
        expect(kcDecoyPassword.remove(), "remove legacy missing decoy PIN")
        expect(destroyXauXatStorage(.decoy), "remove legacy absent decoy storage")
        initializedPaths = []; createdPaths = []; failNewDecoy = false
        nseStateGroupDefault.set(.created)
        let compatibility = await withCheckedContinuation { continuation in
            PromotionHarness().promoteDecoyAndRestart("333333") { continuation.resume(returning: $0) }
        }
        if case .failed = compatibility { fatalError("legacy setup without decoy must migrate") }
        expect(kcAppPassword.get() == "333333", "legacy duress PIN becomes main")
        expect(kcDecoyPassword.get() == "111111", "legacy main PIN selects empty decoy")
        expect(createdPaths.count == 2, "legacy flow creates source decoy before erasure and then a new decoy")
        expect(ChatModel.shared.currentUser?.name == "Alex", "legacy replacement opens an ordinary main")
        expect(kcSelfDestructPassword.set("555555"), "simulate stale disabled duress secret")
        let disabled = PromotionHarness()
        expect(!disabled.configuredPasscodes.contains("555555"), "disabled kill switch never accepts a stale duress PIN")

        try newFixture()
        nseStateGroupDefault.set(.active)
        suspensionSucceeds = false
        failNewDecoy = false
        let notQuiesced = await withCheckedContinuation { continuation in
            PromotionHarness().promoteDecoyAndRestart("333333") { continuation.resume(returning: $0) }
        }
        if case .success = notQuiesced { fatalError("active extension cannot permit erasure") }
        expect(read(database(.primary)) == "user:Main", "extension suspension failure preserves original")
        expect(kcAppPassword.get() == "111111", "failed suspension cannot change PINs")
        expect(!xauXatStoragePromotionPending(), "failed suspension cannot start a journal")
        for key in [DEFAULT_LA_SELF_DESTRUCT, DEFAULT_LA_SELF_DESTRUCT_DISPLAY_NAME, DEFAULT_LA_DURESS_SCOPE] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        print("\(checks) production kill-switch storage and unlock checks passed.")
    }
}
