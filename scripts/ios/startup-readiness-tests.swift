import Foundation

// These adapters replace native/iOS services. All startup decisions, ordering
// and setup retry behavior are extracted from production by the test runner.
enum Phase { case active, inactive, background }
final class UIApplication {
    static let shared = UIApplication()
    var applicationState = Phase.active
}
final class AppSheetState {
    static let shared = AppSheetState()
    var scenePhaseActive = true
}
enum NotificationsMode { case off }
enum OnboardingStage { case step1_SimpleXInfo, step2_CreateProfile, step4_NetworkCommitments, onboardingComplete }
enum AppState { case active, activating, suspended, stopped }
extension Int { var userId: Int { self } }
struct ModelUpdates { func send() {} }
enum NSEState { case active, suspended
    var inactive: Bool { self == .suspended }
}
let nseStateGroupDefault = Setting(NSEState.suspended)
let nseSuspendTimeout = 5.0
var nseYield: ((Bool) -> Void)?
func waitNSESuspended(timeout: Double, suspended: @escaping (Bool) -> Void) { nseYield = suspended }
func xauXatStorageScope() -> Int { 1 }
func xauXatStoragePromotionPending() -> Bool { false }
func setAppState(_ state: AppState) { AppChatState.shared.set(state) }
func reopenChatStoreForHistory() -> Bool { chatReopenStore() }
enum AuthMode { case passcode }
enum MigrationConfirmation { case yes }
enum DBMigrationResult { case ok, error }
struct Migration { var startChat = true }
struct NetworkInfo { var online = true }
struct Profile { let displayName: String; let fullName: String }
// As in production: not a LocalizedError, so only its own property has the text.
struct RuntimeError: Error {
    let message: String
    init(_ message: String) { self.message = message }
    var localizedDescription: String { message }
}
struct TorRouteFailure: LocalizedError {
    var errorDescription: String? { "Tor took too long to start." }
}
final class Setting<T> {
    var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { value }
    func set(_ value: T) { self.value = value }
}
final class Key {
    var value: String?
    var succeeds = true
    var writes = 0
    func get() -> String? { value }
    func set(_ value: String) -> Bool {
        writes += 1
        if succeeds { self.value = value }
        return succeeds
    }
}
let kcAppPassword = Key(), kcDatabasePassword = Key()
let privacyLocalAuthModeDefault = Setting(AuthMode.passcode)
let appLocalAuthEnabledGroupDefault = Setting(false)
let storeDBPassphraseGroupDefault = Setting(true)
let privacyDeliveryReceiptsSet = Setting(true)
let onboardingStageDefault = Setting(OnboardingStage.onboardingComplete)
let v3DBMigrationDefault = Setting(Migration())
let chatLastStartGroupDefault = Setting(Date.distantPast)
let encryptionStartedDefault = Setting(false)
let shouldImportAppSettingsDefault = Setting(false)
let privacyEncryptLocalFilesGroupDefault = Setting(true)
let DEFAULT_PRIVACY_SHOW_FILE_ENCRYPTION = "synthetic-file-encryption"
let DEFAULT_PERFORM_LA = "synthetic-auth"
let DEFAULT_LA_NOTICE_SHOWN = "synthetic-notice"
let DEFAULT_XAUXAT_EMPTY_SETUP = "synthetic-empty-setup"
struct Log {
    func debug(_ text: String) {}
    func error(_ text: String) {}
}
let logger = Log()
func xauXatRecordStartup(_ event: String, capturedScene: String) {}
final class ChatModel {
    static let shared = ChatModel()
    var migrationState: Int?
    var chatDbChanged = false
    var chatDbEncrypted = false, chatDbStatus: DBMigrationResult?
    var conditions = 0
    var chatInitialized = false, ctrlInitInProgress = false
    var v3DBMigration = Migration()
    var currentUser: Int?
    let objectWillChange = ModelUpdates()
    var networkInfo = NetworkInfo()
    var users: [Int] = []
    var onboardingStage: OnboardingStage?
    var savedToken: String?, tokenStatus: Int?, notificationServer: String?, deviceToken: String?
    var notificationMode = NotificationsMode.off
    var chatRunning: Bool?
    var setDeliveryReceipts = false, contentViewAccessAuthenticated = false
    func totalUnreadCountForAllUsers() -> Int { 0 }
}
final class AppChatState {
    static let shared = AppChatState()
    var value = AppState.suspended
    func set(_ value: AppState) { self.value = value }
}
final class AlertManager {
    static let shared = AlertManager()
    func showAlertMsg(title: String, message: String) {}
}
final class NtfManager {
    static let shared = NtfManager()
    func setNtfBadgeCount(_ count: Int) {}
}
final class ChatReceiver {
    static let shared = ChatReceiver()
    func start() {}
}
var databaseExists = false, alternatePIN = false, torReady = false
var localStarts: [Bool] = [], coreRunning = false, dataLoads = 0, coreStarts = 0
var profileCreates = 0, storeOpen = true, reopenSucceeds = true, activationSucceeds = true
var coreStartSucceeds = true
var nativeUser: Int?, initializationFailure: String?
var migrationResult = DBMigrationResult.ok
var migrationCalls = 0, migrations = 0
func hasDatabase() -> Bool { databaseExists }
func xauXatRequiresUnlockBeforeInitialization() -> Bool { alternatePIN }
func isXauXatTorReady() -> Bool { torReady }
func initializeChat(start: Bool, confirmStart: Bool = false, refreshInvitations: Bool = true) throws {
    localStarts.append(start)
    try initializeChatProduction(start: start, confirmStart: confirmStart, refreshInvitations: refreshInvitations)
}
func chatMigrateInit(_ key: String?, confirmMigrations: MigrationConfirmation?) -> (Bool, DBMigrationResult) {
    migrationCalls += 1
    if !databaseExists { migrations += 1 }
    databaseExists = true
    return (true, migrationResult)
}
func protectPrivateAppDataFromSystemBackup() -> Bool { true }
final class NetworkObserver {
    static let shared = NetworkObserver()
    func updateCoreNetworkInfo() {}
}
func getAppFilesDirectory() -> URL { URL(fileURLWithPath: "/synthetic/files") }
func getTempFilesDirectory() -> URL { URL(fileURLWithPath: "/synthetic/tmp") }
func getWallpaperDirectory() -> URL { URL(fileURLWithPath: "/synthetic/assets/wallpaper") }
func failInitialization(_ stage: String) throws {
    if initializationFailure == stage { throw RuntimeError("synthetic initialization failure") }
}
func apiSetAppFilePaths(filesFolder: String, tempFolder: String, assetsFolder: String) throws { try failInitialization("paths") }
func apiSetEncryptLocalFiles(_ enabled: Bool) throws {}
func apiGetActiveUser() throws -> Int? {
    guard storeOpen else { throw RuntimeError("synthetic closed store") }
    try failInitialization("user")
    return nativeUser
}
func getServerOperatorsSync() throws -> Int { try failInitialization("operators"); return 0 }
func xauXatConfirmNetworkAgreement() throws -> Int { try getServerOperatorsSync() }
struct AppSettings {
    static let current = AppSettings()
    func prepareForExport() -> Self { self }
    func importIntoApp() {}
}
func apiGetAppSettings(settings: AppSettings) throws -> AppSettings { settings }
func showStartChatAfterRestartAlert(result: @escaping (Bool) -> Void) { result(false) }
func getNetCfg() -> Int { 0 }
func setNetworkConfig(_ config: Int) throws {}
func apiCheckChatRunning() throws -> Bool { coreRunning }
func listUsers() throws -> [Int] { [1] }
func getUserChatData() throws { try failInitialization("data"); dataLoads += 1 }
func refreshCallInvitations() async throws {}
func apiGetNtfToken() -> (String?, Int?, NotificationsMode, String?) { (nil, nil, .off, nil) }
func xauXatMigrateNotificationModeIntentIfNeeded(_ mode: NotificationsMode) {}
func apiStartChat() throws -> Bool {
    coreStarts += 1
    guard coreStartSucceeds else { throw RuntimeError("start failure") }
    coreRunning = true
    return true
}
func withAnimation(_ body: () -> Void) { body() }
// Production ends a settled pass by reconciling call wake; see
// notification-reconciliation-tests.swift.
var notificationReconciliations = 0
func reconcileXauXatNotificationRegistration(token: String?) { notificationReconciliations += 1 }
@MainActor final class XauXatCallWakeManager {
    static let shared = XauXatCallWakeManager()
    var reconciliations = 0
    func reconcile() {
        precondition(ChatModel.shared.chatRunning == true, "call wake skips a pass while the chat is stopped")
        reconciliations += 1
    }
}
struct Binding<Value> {
    let get: () -> Value
    let set: (Value) -> Void
    var wrappedValue: Value {
        get { get() }
        nonmutating set { set(newValue) }
    }
}
func resetChatCtrl() {}
func dismissAllSheets(animated: Bool) {}
var startAlerts = 0
func showAlert(_ title: String, message: String) { startAlerts += 1 }
func xauXatSetNotificationModeIntent(_ mode: NotificationsMode) {}
func apiCreateActiveUser(_ profile: Profile) throws -> Int {
    precondition(!UserDefaults.standard.bool(forKey: DEFAULT_XAUXAT_EMPTY_SETUP), "Clear empty-store eligibility before profile creation")
    profileCreates += 1
    return 1
}
func isChatStoreOpen() -> Bool { storeOpen }
func chatReopenStore() -> Bool { storeOpen = reopenSucceeds; return storeOpen }
func activateChat() -> Bool {
    if activationSucceeds { AppChatState.shared.set(.active) }
    return activationSucceeds
}
func responseError(_ error: Error) -> String { String(describing: error) }

@MainActor final class XauXatConnectionRecoveryManager {
    static let shared = XauXatConnectionRecoveryManager()
    var sessionStarts = 0
    func sessionsStarted() { sessionStarts += 1 }
}

@MainActor final class EmbeddedTorManager {
    var hasCurrentRoute: Bool { torReady }
    static let shared = EmbeddedTorManager()
    var waiter: CheckedContinuation<UInt16, Error>?
    var hint: String?
    func ensureReady(maxAge: TimeInterval) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func torFailureMessage(for error: Error) -> String? {
        error is TorRouteFailure ? hint ?? error.localizedDescription : nil
    }
    func resolve(_ success: Bool) {
        let pending = waiter!
        waiter = nil
        torReady = success
        if success { pending.resume(returning: 12345) }
        else { pending.resume(throwing: TorRouteFailure()) }
    }
}

@main @MainActor struct StartupTests {
    static var checks = 0
    static func expect(_ condition: Bool, _ message: String) {
        precondition(condition, message)
        checks += 1
    }
    static func until(_ condition: () -> Bool) async {
        for _ in 0..<10000 {
            if condition() { return }
            await Task.yield()
        }
        fatalError("Startup did not finish its expected transition")
    }
    static func reset() {
        databaseExists = false; alternatePIN = false; torReady = false
        localStarts = []; coreRunning = false; dataLoads = 0; coreStarts = 0
        profileCreates = 0; storeOpen = true; reopenSucceeds = true
        coreStartSucceeds = true; activationSucceeds = true
        nativeUser = nil; initializationFailure = nil; migrationResult = .ok
        migrationCalls = 0; migrations = 0
        kcAppPassword.value = nil; kcAppPassword.writes = 0; kcAppPassword.succeeds = true
        let m = ChatModel.shared
        m.chatInitialized = false; m.ctrlInitInProgress = false; m.migrationState = nil
        m.chatDbStatus = nil
        m.onboardingStage = nil; m.currentUser = nil; m.networkInfo.online = true
        m.chatRunning = nil; m.contentViewAccessAuthenticated = false
        XauXatConnectionRecoveryManager.shared.sessionStarts = 0
        AppChatState.shared.value = .suspended
        onboardingStageDefault.value = .onboardingComplete
        UserDefaults.standard.set(false, forKey: DEFAULT_XAUXAT_EMPTY_SETUP)
        UIApplication.shared.applicationState = .active
        AppSheetState.shared.scenePhaseActive = true
    }
    static func startFromDatabaseSettings() async throws {
        reset()
        let m = ChatModel.shared
        var running = false, busy = false
        let runChat = Binding(get: { running }, set: { running = $0 })
        let progress = Binding(get: { busy }, set: { busy = $0 })
        func counts() -> [Int] { [XauXatCallWakeManager.shared.reconciliations, notificationReconciliations] }
        XauXatCallWakeManager.shared.reconciliations = 0
        notificationReconciliations = 0

        m.chatRunning = false
        coreStartSucceeds = false
        DatabaseHarness.startChat(runChat, progress)
        expect(counts() == [0, 0] && !running && startAlerts == 1, "a failed start does not reconcile call wake")
        coreStartSucceeds = true
        DatabaseHarness.startChat(runChat, progress)
        expect(m.chatRunning == true && running && counts() == [1, 0], "starting an unchanged database reconciles call wake")
        // Turning the switch on from code runs the same function again.
        DatabaseHarness.startChat(runChat, progress)
        expect(counts() == [1, 0], "one start reconciles call wake once")

        databaseExists = true; nativeUser = 1; torReady = true
        m.chatRunning = false; m.chatDbChanged = true; coreRunning = false
        DatabaseHarness.startChat(runChat, progress)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        expect(!m.chatDbChanged && m.chatRunning == true && counts() == [1, 1],
               "starting a changed database leaves call wake to the notification reconciler")
    }
    static func main() async throws {
        try await startFromDatabaseSettings()
        try failedInitializationCanRetryInTheSameProcess()
        reset()
        databaseExists = true
        nativeUser = 1
        let local = StartupHarness()
        let model = ChatModel.shared
        model.networkInfo.online = false
        UserDefaults.standard.set(true, forKey: DEFAULT_PERFORM_LA)
        local.prepareLocalAccess()
        expect(!model.localChatReady && model.chatInitialized, "locked profile stays private")
        model.contentViewAccessAuthenticated = true
        local.prepareLocalAccess()
        local.startPreparedProfileIfReady()
        expect(model.localChatReady && model.chatRunning == false && dataLoads == 1 && coreStarts == 0,
               "offline PIN unlock can read a completed profile without starting the agent")
        storeOpen = false
        expect(!model.localChatReady, "a closed store cannot authorize a vault")
        local.prepareLocalAccess()
        expect(model.localChatReady && coreStarts == 0, "offline foreground reopens only the store")
        model.networkInfo.online = true
        local.startPreparedProfileIfReady()
        expect(coreStarts == 0, "network availability alone cannot start the agent")
        torReady = true
        local.startPreparedProfileIfReady()
        local.startPreparedProfileIfReady()
        expect(coreStarts == 1 && model.chatRunning == true && localStarts == [false] && dataLoads == 1,
               "verified Tor promotes the existing local session only once")
        UserDefaults.standard.removeObject(forKey: DEFAULT_PERFORM_LA)
        reset()
        databaseExists = true
        nativeUser = 1
        alternatePIN = true
        local.prepareLocalAccess()
        expect(localStarts.isEmpty, "no store before the profile selection PIN")
        alternatePIN = false
        nseStateGroupDefault.set(.active)
        local.prepareLocalAccess()
        expect(localStarts.isEmpty && nseYield != nil, "wait for notification extension ownership")
        let previousVisit = nseYield
        local.localStoreRequest = nil
        local.prepareLocalAccess()
        previousVisit?(false)
        expect(!nseStateGroupDefault.get().inactive && localStarts.isEmpty,
               "a late timeout from an earlier visit cannot take the store")
        nseStateGroupDefault.set(.suspended)
        nseYield?(true)
        nseYield = nil
        expect(localStarts == [false] && model.localChatReady, "extension hands over the store offline")
        reset()
        let first = StartupHarness()
        first.scenePhase = .inactive // The App value captured before UIKit became active.
        first.initializeNewInstallation()
        expect(localStarts == [false], "Fresh setup opens only the local store before Tor")
        expect(UserDefaults.standard.bool(forKey: DEFAULT_XAUXAT_EMPTY_SETUP), "The known-empty setup marker survives relaunch")
        expect(ChatModel.shared.onboardingStage == .step1_SimpleXInfo && !torReady, "Onboarding is visible without a Tor route")
        expect(coreStarts == 0 && profileCreates == 0, "Showing setup creates no profile or network session")
        first.initializeNewInstallation()
        expect(localStarts.count == 1, "Appearance and foreground cannot initialize setup twice")
        reset()
        databaseExists = true
        onboardingStageDefault.value = .step1_SimpleXInfo
        UserDefaults.standard.set(true, forKey: DEFAULT_XAUXAT_EMPTY_SETUP)
        StartupHarness().initializeNewInstallation()
        expect(localStarts == [false] && !torReady, "Relaunching an unfinished empty database still shows setup before Tor")
        reset()
        databaseExists = true
        onboardingStageDefault.value = .step1_SimpleXInfo
        StartupHarness().initializeNewInstallation()
        expect(localStarts.isEmpty, "An unfinished profile without an empty-store marker still waits for Tor")
        reset()
        databaseExists = true
        UserDefaults.standard.set(true, forKey: DEFAULT_XAUXAT_EMPTY_SETUP)
        StartupHarness().initializeNewInstallation()
        expect(localStarts.isEmpty, "A stale empty-store marker cannot open a completed profile before Tor")
        for blocker in 0..<8 {
            reset()
            let launch = StartupHarness()
            switch blocker {
            case 0: databaseExists = true
            case 1: alternatePIN = true
            case 2: UIApplication.shared.applicationState = .background
            case 3: UIApplication.shared.applicationState = .inactive
            case 4: ChatModel.shared.ctrlInitInProgress = true
            case 5: ChatModel.shared.migrationState = 1
            case 6: AppChatState.shared.value = .stopped
            default: AppSheetState.shared.scenePhaseActive = false
            }
            launch.initializeNewInstallation()
            expect(localStarts.isEmpty, "Existing, protected, inactive or migrating stores keep their startup boundary")
        }

        reset(); torReady = true; coreRunning = true
        try startChat(refreshInvitations: false)
        expect(ChatModel.shared.onboardingStage == .onboardingComplete, "An already running core still prepares its first screen")
        expect(dataLoads == 1 && coreStarts == 0, "The first screen loads local data without restarting a running core")
        try startChat(refreshInvitations: false)
        expect(dataLoads == 1 && coreStarts == 0, "A prepared running screen is preserved")
        expect(XauXatConnectionRecoveryManager.shared.sessionStarts == 0, "A core that was already running opened no new relay sessions")
        reset(); torReady = true
        try startChat(refreshInvitations: false)
        expect(coreStarts == 1 && XauXatConnectionRecoveryManager.shared.sessionStarts == 1
               && ChatModel.shared.chatRunning == true,
               "Starting the core tells recovery that its relay sessions are new")
        reset(); torReady = true; coreStartSucceeds = false
        do { try startChat(refreshInvitations: false); fatalError("A failed core start must be reported") }
        catch { expect(XauXatConnectionRecoveryManager.shared.sessionStarts == 0, "A core that failed to start opened no relay sessions") }
        reset(); torReady = true; coreRunning = true
        onboardingStageDefault.value = .step1_SimpleXInfo
        try startChat(refreshInvitations: false)
        expect(ChatModel.shared.onboardingStage == .step4_NetworkCommitments, "An unfinished profile retains its setup screen")
        reset()
        do { try startChat(); fatalError("Unverified Tor must not start chat") }
        catch { expect(coreStarts == 0 && dataLoads == 0, "Chat stays blocked before verified Tor") }

        reset()
        let setup = SetupHarness()
        setup.scenePhase = .inactive // A stale environment must not prevent active setup.
        UserDefaults.standard.set(true, forKey: DEFAULT_XAUXAT_EMPTY_SETUP)
        setup.finishOnboarding()
        await until { EmbeddedTorManager.shared.waiter != nil }
        expect(setup.isCompleting && profileCreates == 0 && kcAppPassword.writes == 0, "Finish waits for Tor before profile/PIN changes")
        setup.finishOnboarding()
        EmbeddedTorManager.shared.resolve(false)
        await until { !setup.isCompleting }
        expect(setup.errorMessage == "Tor took too long to start." && profileCreates == 0, "Route failure shows the Tor error and permits retry")
        EmbeddedTorManager.shared.hint = "Synthetic hint"
        setup.finishOnboarding()
        await until { EmbeddedTorManager.shared.waiter != nil }
        EmbeddedTorManager.shared.resolve(false)
        await until { !setup.isCompleting }
        EmbeddedTorManager.shared.hint = nil
        expect(setup.errorMessage == "Synthetic hint" && profileCreates == 0, "A Tor failure with a known cause shows that cause")
        expect(UserDefaults.standard.bool(forKey: DEFAULT_XAUXAT_EMPTY_SETUP), "Route failure preserves empty setup for the next launch")
        setup.finishOnboarding()
        await until { EmbeddedTorManager.shared.waiter != nil }
        storeOpen = false
        EmbeddedTorManager.shared.resolve(true)
        await until { !setup.isCompleting }
        expect(storeOpen && setup.completions == 1 && profileCreates == 1, "Retry reopens the setup store after backgrounding")
        expect(kcAppPassword.value == "123456" && AppChatState.shared.value == .active, "Setup saves the PIN and activates the profile after Tor")

        for failure in 0..<5 {
            reset()
            let setup = SetupHarness()
            setup.finishOnboarding()
            await until { EmbeddedTorManager.shared.waiter != nil }
            switch failure {
            case 0: UIApplication.shared.applicationState = .background
            case 1: UIApplication.shared.applicationState = .inactive
            case 2: ChatModel.shared.networkInfo.online = false
            case 3: storeOpen = false; reopenSucceeds = false
            default: activationSucceeds = false
            }
            EmbeddedTorManager.shared.resolve(true)
            await until { !setup.isCompleting }
            expect(setup.errorMessage != nil && setup.completions == 0 && kcAppPassword.writes == 0, "Unavailable setup cannot save a PIN or complete")
            if failure < 3 {
                expect(setup.errorMessage == "Open XauXat with a network connection to finish setup.", "A refused setup shows its sentence, not an internal description")
            }
            if failure < 4 { expect(profileCreates == 0, "Unavailable foreground/store creates no profile") }
        }

        reset()
        let retry = SetupHarness()
        coreStartSucceeds = false
        retry.finishOnboarding()
        await until { EmbeddedTorManager.shared.waiter != nil }
        EmbeddedTorManager.shared.resolve(true)
        await until { !retry.isCompleting }
        expect(retry.profileCreated && profileCreates == 1 && retry.completions == 0, "A failed native start retains the newly created profile")
        coreStartSucceeds = true
        retry.finishOnboarding()
        await until { EmbeddedTorManager.shared.waiter != nil }
        EmbeddedTorManager.shared.resolve(true)
        await until { !retry.isCompleting }
        expect(profileCreates == 1 && coreStarts == 2 && retry.completions == 1, "Retry starts the same profile without creating a duplicate")
        print("\(checks) production startup/setup readiness checks passed.")
    }

    static func failedInitializationCanRetryInTheSameProcess() throws {
        for stage in ["paths", "user", "operators", "data", "start"] {
            reset()
            databaseExists = true; nativeUser = 1; torReady = true
            if stage == "start" { coreStartSucceeds = false }
            else { initializationFailure = stage }
            initChatAndMigrate(refreshInvitations: false)
            expect(!ChatModel.shared.chatInitialized && !ChatModel.shared.ctrlInitInProgress,
                   "A failed native initialization must not keep the completed flag that suppresses later startup attempts")
            initializationFailure = nil; coreStartSucceeds = true
            storeOpen = false // iOS suspended the same cached controller.
            initChatAndMigrate(refreshInvitations: false)
            expect(localStarts == [true, true] && ChatModel.shared.chatInitialized,
                   "Retry must complete the existing startup without restarting the app process")
            expect(ChatModel.shared.chatRunning == true && ChatModel.shared.onboardingStage == .onboardingComplete,
                   "A successful retry must prepare a usable screen after verified Tor")
            expect(migrationCalls == 2 && migrations == 0 && profileCreates == 0,
                   "Retry uses the existing native database/controller and must not recreate profiles")
        }
        reset()
        databaseExists = true; nativeUser = 1; torReady = true
        storeOpen = false; reopenSucceeds = false
        initChatAndMigrate(refreshInvitations: false)
        expect(!ChatModel.shared.chatInitialized && coreStarts == 0,
               "Failed store reopening must remain retryable and cannot start networking")
        reopenSucceeds = true
        initChatAndMigrate(refreshInvitations: false)
        expect(ChatModel.shared.chatInitialized && ChatModel.shared.chatRunning == true,
               "A later successful store reopen must recover in the same app process")
    }
}
