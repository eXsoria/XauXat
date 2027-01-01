import Foundation

private var events: [String] = []
private var pin = false
private var routeReady = true
private var scope = Scope.primary
private var wakeRing: XauXatCallWakeDisposition = .expire
private var rejected: [String] = []
private var verified: CheckedContinuation<Void, Never>?

final class UIApplication { typealias LaunchOptionsKey = String }
final class AppDelegate {
    func removeStaleXauXatProtectedFiles() {}
    func removePasscodesIfReinstalled() {}
    func prepareForLaunch() {}
    func deleteOldChatArchive() {}
}
enum PKPushType { case voIP }
final class PKPushRegistry {
    weak var delegate: CallController?
    var desiredPushTypes: Set<PKPushType> = [] {
        didSet { if delegate != nil && desiredPushTypes.contains(.voIP) { events.append("registered") } }
    }
}
struct PKPushPayload { let dictionaryPayload: [String: Any] }
enum CallMediaType: String { case audio }
final class CXEndCallAction {
    let callUUID: UUID
    private(set) var fulfilled = false
    init(_ uuid: UUID) { callUUID = uuid }
    func fulfill() { fulfilled = true }
    func fail() { fulfilled = false }
}
final class Manager {
    func endCall(callUUID: String, completed: (Bool) -> Void) { completed(false) }
}
typealias CXCallUpdate = String
enum EndReason { case remoteEnded, unanswered }
final class CXProvider {
    var ended: UUID?
    var reported: [UUID] = []
    func reportCall(with uuid: UUID, endedAt: Date?, reason: EndReason) {
        ended = uuid
        events.append("ended")
    }
    var failure: Error?
    func setDelegate(_ delegate: CallController, queue: DispatchQueue?) {}
    func reportNewIncomingCall(with uuid: UUID, update: String, completion: @escaping (Error?) -> Void) {
        reported.append(uuid)
        events.append(update.isEmpty ? "anonymous" : "reported")
        completion(failure)
    }
}
struct Invitation {
    struct Contact { let id: String }
    let callUUID: String?
    var coreCallUUID: String?
    var wireCallUUID: String?
    var contact = Contact(id: "1")
    func matches(_ other: Invitation) -> Bool { callUUID == other.callUUID }
}
private var stored: [Invitation] = []
func apiGetCallInvitations() async throws -> [Invitation] { stored }
func apiDismissCall(_ contact: Invitation.Contact, uuid: UUID, missed: Bool) async throws {
    precondition(stored.first?.callUUID == uuid.uuidString.lowercased())
    stored = []
    events.append(missed ? "missed" : "rejected")
}
func beginBGTask() -> () -> Void { {} }
struct User { let userId: Int }
final class ChatModel {
    static let shared = ChatModel()
    var callInvitations: [String: Invitation] = [:]
    var currentUser: User?
    var notificationMode = NotificationsMode.instant
    var chatInitialized = false
    var ctrlInitInProgress = false
    var migrationState: Int?
    var chatRunning: Bool?
}
enum NotificationsMode { case instant, periodic, off }
private var modeIntent: NotificationsMode?
func xauXatNotificationModeIntent() -> NotificationsMode? { modeIntent }
enum State { case active, suspended, stopped }
final class AppChatState { static let shared = AppChatState(); var value = State.suspended }
enum Recovery { case unlockRequired, available, running }
enum Scope { case primary, decoy }
func xauXatStorageScope() -> Scope { scope }
// The opened push is checked in call-wake-tests.
enum XauXatCallWakeDisposition { case ring(chatId: String, wire: UUID, expires: Date), expire }
func xauXatCallWakeState() -> Int { 0 }
func xauXatCallWakeDisposition(_ payload: [AnyHashable: Any], state: Int, allowed: Bool, now: Date) -> XauXatCallWakeDisposition? {
    payload["v"] == nil ? nil : allowed ? wakeRing : .expire
}
struct Allowed { var value = true; func get() -> Bool { value } }
var xauXatCallWakeAllowedGroupDefault = Allowed()
struct Contact { let id: String }
struct RcvCallInvitation { let contact: Contact; var callUUID: String?; var wireCallUUID: String?; var coreCallUUID: String?; var callTs = Date() }
private var missedWake: UUID?
func apiDismissCall(_ contact: Contact, uuid: UUID, missed: Bool) async throws {
    if missed { missedWake = uuid } else { rejected.append(contact.id) }
}
func xauXatStoragePromotionPending() -> Bool { false }
func xauXatRecoverySessionState() -> Recovery { AppChatState.shared.value == .active ? .running : .available }
func xauXatRequiresUnlockBeforeInitialization() -> Bool { pin }
func isXauXatTorReady() -> Bool { routeReady }
func xauXatAppIsForeground() -> Bool { false }
struct Default {
    var inactive = true
    var startChat = true
    func get() -> Self { self }
}
let v3DBMigrationDefault = Default()
var nseStateGroupDefault = Default()
let nseSuspendTimeout: TimeInterval = 5
private var onSuspend: ((Bool) -> Void)?
func waitNSESuspended(timeout: TimeInterval, suspended: @escaping (Bool) -> Void) {
    events.append("handover")
    onSuspend = suspended
}
final class EmbeddedTorManager {
    static let shared = EmbeddedTorManager()
    @MainActor func readyBefore(_ deadline: TimeInterval, maxAge: TimeInterval) async throws -> UInt16 {
        events.append("tor")
        await withCheckedContinuation { verified = $0 }
        return 12345
    }
}
func initializeChat(start: Bool, refreshInvitations: Bool) throws {
    precondition(start && !refreshInvitations && routeReady)
    events.append("core")
    ChatModel.shared.chatInitialized = true
    ChatModel.shared.currentUser = User(userId: 1)
    ChatModel.shared.chatRunning = true
}
func isChatStoreOpen() -> Bool { false }
func chatReopenStore() -> Bool { events.append("reopen"); return true }
func startChat(refreshInvitations: Bool) throws {
    precondition(!refreshInvitations && routeReady)
    events.append("start")
    ChatModel.shared.chatRunning = true
}
func applyXauXatRecoveryConfiguration() throws -> Bool { events.append("configure"); return false }
func startChatAndActivate(ifAllowed: () -> Bool, _ finish: () -> Void) {
    if ifAllowed() { events.append("activate"); AppChatState.shared.value = .active }
    finish()
}
final class Answer { let callUUID = UUID(); let isComplete = false; let timeoutDate = Date.distantFuture; func fulfill() {}; func fail() {} }
extension CallController {
    static func useCallKit() -> Bool { true }
    func suspendOnEndCall() {}
    var fulfillOnConnect: Answer? { get { nil } set {} }
    func canAnswer(_ answer: Answer) -> Bool { false }
    func cxCallUpdate(_ contact: String, _ name: String, _ media: CallMediaType) -> String { "call" }
    func reportExpiredCall(update: String, _ complete: () -> Void) { events.append("expired"); complete() }
    func reportExpiredCall(payload: PKPushPayload, _ complete: () -> Void) { events.append("expired"); complete() }
    static func alreadyReported(_ error: Error) -> Bool { false }
}

enum XauXatNetworkAgreement { static var canConnect = false }

@main enum ColdPushTests {
    @MainActor static func main() async throws {
        _ = AppDelegate().application(UIApplication(), didFinishLaunchingWithOptions: nil)
        precondition(events.isEmpty)
        let controller = CallController.shared
        func push(_ age: TimeInterval = 0, uuid: UUID = UUID(), wire: UUID? = nil) -> UUID {
            events = []
            let fields: [String: Any] = ["contactId": "1", "displayName": "Call", "callUUID": uuid.uuidString,
                                          "wireCallUUID": wire?.uuidString ?? "",
                                          "media": "audio", "callTs": Date().timeIntervalSince1970 - age]
            controller.pushRegistry(controller.registry, didReceiveIncomingPushWith: PKPushPayload(dictionaryPayload: fields), for: .voIP) {
                events.append("completed")
            }
            return uuid
        }
        _ = push()
        precondition(events == ["expired", "completed"])
        XauXatNetworkAgreement.canConnect = true
        events = []
        controller.registerAfterNetworkAgreement()
        precondition(events == ["registered"])
        _ = push(181)
        precondition(events == ["expired", "completed"])
        controller.provider.failure = CXErrorCodeIncomingCallError(code: .filteredByDoNotDisturb)
        let filtered = push()
        await Task.yield()
        precondition(events == ["reported", "completed"] && XauXatIncomingCallPolicy.filtered(filtered.uuidString.lowercased()))
        controller.provider.failure = nil
        AppChatState.shared.value = .active
        stored = [Invitation(callUUID: filtered.uuidString.lowercased())]
        try await Task.sleep(nanoseconds: 1_200_000_000)
        precondition(events.last == "missed", "a call silenced by Focus ends for the caller \(events)")
        AppChatState.shared.value = .suspended
        _ = push(uuid: filtered)
        await Task.yield()
        precondition(events == ["anonymous", "ended", "completed"] && controller.provider.ended == filtered)
        pin = true
        _ = push()
        await Task.yield()
        precondition(events == ["reported", "completed"])
        pin = false
        for scenario in ["cancel", "stop", "lock", "scope", "no-route", "expiry", "cancel-handover", "ready", "local"] {
            if scenario == "local" { ChatModel.shared.chatRunning = false }
            AppChatState.shared.value = .suspended
            pin = false
            scope = .primary
            routeReady = true
            nseStateGroupDefault.inactive = scenario != "cancel-handover"
            let uuid = push(scenario == "expiry" ? 179.85 : 0)
            precondition(events == ["reported", "completed"])
            while verified == nil { await Task.yield() }
            switch scenario {
            case "cancel":
                let end = CXEndCallAction(uuid)
                controller.provider(controller.provider, perform: end)
                precondition(end.fulfilled)
            case "stop": AppChatState.shared.value = .stopped
            case "lock": pin = true
            case "scope": scope = .decoy
            case "no-route": routeReady = false
            case "expiry": try await Task.sleep(nanoseconds: 200_000_000)
            default: break
            }
            if scenario == "cancel" { stored = [Invitation(callUUID: uuid.uuidString.lowercased())] }
            verified?.resume()
            verified = nil
            if scenario == "cancel-handover" {
                while onSuspend == nil { await Task.yield() }
                controller.finishAnswer(for: uuid, connected: false)
                nseStateGroupDefault.inactive = true
                onSuspend?(true)
                onSuspend = nil
            }
            try await Task.sleep(nanoseconds: 10_000_000)
            let steps = ["reported", "completed", "tor"] + (scenario == "ready" || scenario == "cancel" ? ["core", "activate"] : [])
                + (scenario == "cancel-handover" ? ["handover"] : [])
                + (scenario == "local" ? ["reopen", "start", "activate"] : [])
            precondition(events == steps, "\(scenario) \(events)")
            if scenario == "cancel" {
                // The caller learns of a call that was declined before the chat opened.
                try await Task.sleep(nanoseconds: 1_200_000_000)
                precondition(events == steps + ["rejected"], "\(scenario) \(events)")
                ChatModel.shared.chatInitialized = false
                ChatModel.shared.currentUser = nil
                ChatModel.shared.chatRunning = nil
            }
        }
        try await wakeCalls(controller) { push(wire: $0) }
        print("Cold push passed: launch registration, immediate report/completion, verified host Tor before core, cancelled and silenced calls end for the caller, expiry, stop and identity gates.")
    }
}

/// One call can be announced by the call wake service, by the notification
/// extension and by its invitation.
@MainActor private func wakeCalls(_ controller: CallController, extensionPush: (UUID) -> UUID) async throws {
    let provider = controller.provider
    pin = true // No attempt to open the chat.
    func wake(_ ring: XauXatCallWakeDisposition) {
        events = []
        wakeRing = ring
        controller.pushRegistry(controller.registry, didReceiveIncomingPushWith: PKPushPayload(dictionaryPayload: ["v": 1]), for: .voIP) {
            events.append("completed")
        }
    }
    func ring(_ wire: UUID, seconds: TimeInterval = 90) -> XauXatCallWakeDisposition {
        .ring(chatId: "1", wire: wire, expires: Date().addingTimeInterval(seconds))
    }
    func invitation(_ wire: UUID, from contact: String = "1") -> RcvCallInvitation {
        RcvCallInvitation(contact: Contact(id: contact), callUUID: UUID().uuidString.lowercased(), wireCallUUID: wire.uuidString.lowercased())
    }

    wake(.expire)
    precondition(events == ["expired", "completed"], "every push shows a call")
    AppChatState.shared.value = .suspended
    // The remote registration may still exist after the local choice changed.
    for mode in [NotificationsMode.off, .periodic] {
        modeIntent = mode
        wake(ring(UUID()))
        precondition(events == ["expired", "completed"], "stored mode overrides stale instant registration")
        modeIntent = nil
        ChatModel.shared.notificationMode = mode
        wake(ring(UUID()))
        precondition(events == ["expired", "completed"], "legacy mode also prevents ringing")
        ChatModel.shared.notificationMode = .instant
    }
    for prepare in [{ scope = .decoy }, { xauXatCallWakeAllowedGroupDefault.value = false }, { AppChatState.shared.value = .stopped }] {
        prepare()
        wake(ring(UUID()))
        precondition(events == ["expired", "completed"], "a device that is not to be rung ends the call at once")
        scope = .primary
        xauXatCallWakeAllowedGroupDefault.value = true
        AppChatState.shared.value = .suspended
    }

    // A deferred dismissal must target the original native UUID once known,
    // even if the contact reuses the same wire identifier on a later call.
    var mapping = XauXatSystemCalls()
    let handle = UUID(), native = UUID(), sent = UUID()
    mapping.add(handle, chatId: "1", wire: sent, awaitsInvitation: true)
    precondition(!mapping.matches(handle, coreUUID: native, chatId: "2", wire: sent))
    precondition(mapping.invitationArrived(chatId: "1", wire: sent, coreUUID: native) == handle)
    mapping.close(handle)
    precondition(mapping.matches(handle, coreUUID: native, chatId: "1", wire: sent))
    precondition(!mapping.matches(handle, coreUUID: UUID(), chatId: "1", wire: sent))

    // The service first, then the extension, a repeated ring and the invitation.
    var wire = UUID()
    wake(ring(wire))
    precondition(events == ["reported", "completed"])
    let shown = provider.reported.last!
    precondition(shown != wire, "the caller never chooses the system's identifier")
    let own = extensionPush(wire)
    precondition(provider.reported.last == shown && shown != own, "the extension's push is the same call")
    wake(ring(wire))
    precondition(events == ["reported", "completed"] && provider.reported.last == shown, "so is a repeated ring")
    let incoming = RcvCallInvitation(contact: Contact(id: "1"), callUUID: own.uuidString.lowercased(),
                                     wireCallUUID: wire.uuidString.lowercased())
    let adopted = controller.adoptInvitation(incoming)
    precondition(adopted?.callUUID == shown.uuidString.lowercased(), "and the invitation")
    precondition(adopted?.coreCallUUID == incoming.callUUID, "preserve the local ID for dismissal")
    let foreign = invitation(wire, from: "2")
    precondition(controller.adoptInvitation(foreign)?.callUUID == foreign.callUUID, "another contact cannot join the call")
    var old = invitation(wire)
    old.wireCallUUID = nil
    precondition(controller.adoptInvitation(old)?.callUUID == old.callUUID, "an older app's call stands alone")
    controller.provider(provider, perform: CXEndCallAction(shown))
    wake(ring(wire))
    precondition(events == ["expired", "completed"], "a late ring does not bring an ended call back")
    precondition(rejected.isEmpty)

    // The extension first, then the service.
    wire = UUID()
    let first = extensionPush(wire)
    wake(ring(wire))
    precondition(events == ["reported", "completed"] && provider.reported.last == first)

    // Declined before the invitation arrives.
    wire = UUID()
    wake(ring(wire))
    let end = CXEndCallAction(provider.reported.last!)
    controller.provider(provider, perform: end)
    precondition(end.fulfilled)
    precondition(controller.adoptInvitation(invitation(wire)) == nil, "a declined call does not ring again")
    precondition(XauXatIncomingCallPolicy.declined(chatId: "1", wire: wire) && !XauXatIncomingCallPolicy.declined(chatId: "2", wire: wire))
    precondition(!XauXatIncomingCallPolicy.declined(chatId: "1", wire: wire, now: Date().addingTimeInterval(181)))
    try await Task.sleep(nanoseconds: 10_000_000)
    precondition(rejected == ["1"], "the caller is told")

    // Silenced by iOS.
    wire = UUID()
    provider.failure = CXErrorCodeIncomingCallError(code: .filteredByDoNotDisturb)
    wake(ring(wire))
    provider.failure = nil
    let muted = invitation(wire)
    precondition(controller.adoptInvitation(muted) == nil, "a silenced call stays silent")
    try await Task.sleep(nanoseconds: 10_000_000)
    precondition(missedWake?.uuidString.lowercased() == muted.callUUID, "dismiss by the core UUID, never the wake UUID")

    // Without an invitation the call ends by itself, with one it does not.
    for arrives in [false, true] {
        wire = UUID()
        wake(ring(wire, seconds: 0.1))
        let uuid = provider.reported.last!
        provider.ended = nil
        if arrives { _ = controller.adoptInvitation(invitation(wire)) }
        try await Task.sleep(nanoseconds: 250_000_000)
        precondition(provider.ended == (arrives ? nil : uuid), "arrives \(arrives)")
    }
    let late = invitation(wire)
    precondition(controller.adoptInvitation(late) != nil)
}
