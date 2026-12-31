import Foundation

typealias ChatId = String
public typealias LocalizedStringKey = String
public struct User: Decodable {
    var userId = 1
    var showNotifications = true
    static let sampleData = User()
}
public struct Contact: Decodable {
    var id = "A"
    var calls = true
    static let sampleData = Contact()
}
public struct CallCapabilities: Decodable { let encryption: Bool }
public struct CallType: Decodable {
    enum Media: String, Decodable { case audio, video }
    let media: Media
    let capabilities: CallCapabilities
}
func xauXatContactInvitePermissions(_ contact: Contact) -> Contact { contact }
typealias Call = Active
final class Active {
    enum Direction { case incoming }
    enum State { case invitationAccepted }
    var contact: Contact
    let callUUID: String?
    var initialCallType = CallType.Media.audio
    var speakerEnabled = false
    var microphoneRequested = true
    struct Sources { var mic = true }; var localMediaSources = Sources()
    let callCommand = WebRTCCommandProcessor()
    var webRTCClient: WebRTCClient?
    var usesCallKit: Bool { ModeFixture(callUUID: callUUID).usesCallKit }
    var localRendererAspectRatio: CGFloat?
    var didConnectWebRTC = false
    var offers = 0
    var deadlines = 0
    func armSetupDeadline() { deadlines += 1 }
    init(contact: Contact, callUUID: String?) {
        self.contact = contact
        self.callUUID = callUUID
    }
    convenience init(direction: Direction, contact: Contact, callUUID: String?, callState: State,
                     initialCallType: CallType.Media, sharedKey: String?, startWithModifiedVoice: Bool) {
        self.init(contact: contact, callUUID: callUUID)
    }
}
final class ChatModel {
    static let shared = ChatModel()
    private(set) var callInvitationRevision: UInt64 = 0
    var callInvitations: [String: RcvCallInvitation] = [:] {
        didSet { callInvitationRevision &+= 1 }
    }
    var currentUser: User? = User.sampleData
    var chatInitialized = true
    var chatRunning: Bool? = true
    var showCallView = false
    var activeCall: Active?
    var ntfCallInvitationAction: (String, Int)?
}
var serverInvitations: [RcvCallInvitation] = []
var duringSnapshot: (@MainActor () -> Void)?
func apiGetCallInvitations() async throws -> [RcvCallInvitation] {
    let result = serverInvitations
    await MainActor.run { duringSnapshot?() }
    return result
}

final class NtfManager {
    static let shared = NtfManager()
    func notifyCallInvitation(_ invitation: RcvCallInvitation) {}
    var unlockRequests = 0
    func notifyUnlockToAnswer() { unlockRequests += 1 }
}
final class CallController {
    static var enabled = true
    static func useCallKit() -> Bool { enabled }
    static let shared = CallController()
    func adoptInvitation(_ invitation: RcvCallInvitation) -> RcvCallInvitation? { invitation }
    var endedByContact: [String] = []
    var answeredUUID: String?
    var silenced: [UUID] = []
    func declineWhenReady(_ uuid: UUID, until: Date?, unseen: Bool) { if unseen { silenced.append(uuid) } }
    func endCall(call: Active, completed: @escaping () -> Void) {
        endedByContact.append(call.contact.id)
        // The core addresses /_call end by contact and replaces that entry on a new invitation.
        ChatModel.shared.callInvitations.removeValue(forKey: call.contact.id)
        ChatModel.shared.activeCall = nil
        completed()
    }
    func reportCallRemoteEnded(call: Active) {}
    func answerCall(invitation: RcvCallInvitation, startWithModifiedVoice: Bool) {
        guard ChatModel.shared.callInvitations[invitation.contact.id]?.matches(invitation) == true else { return }
        answeredUUID = invitation.callUUID
    }
    var presentations = 0
    var activeCallInvitation: RcvCallInvitation?
    var latest: RcvCallInvitation?
    var completion: ((Error?) -> Void)?
    func reportNewIncomingCall(invitation: RcvCallInvitation, completion: @escaping (Error?) -> Void) {
        latest = invitation; presentations += 1; self.completion = completion
    }
    func callAction(invitation: RcvCallInvitation, action: Int) {}
}

@MainActor
func verifyInvitations() async throws {
    let model = ChatModel.shared, controller = CallController.shared
    var mode = ModeFixture(callUUID: nil)
    precondition(!mode.usesCallKit)
    mode.callUUID = "invalid"
    precondition(!mode.usesCallKit)
    mode.callUUID = UUID().uuidString
    precondition(mode.usesCallKit)
    CallController.enabled = false
    precondition(!mode.usesCallKit)
    CallController.enabled = true
    func decode(_ uuidField: String) throws -> RcvCallInvitation {
        let data = Data("""
        {"user":{"userId":1,"showNotifications":true},"contact":{"id":"A","calls":true},
        "callType":{"media":"audio","capabilities":{"encryption":true}},"callTs":1\(uuidField)}
        """.utf8)
        return try JSONDecoder().decode(RcvCallInvitation.self, from: data)
    }
    let absent = try decode(""), null = try decode(",\"callUUID\":null")
    var native = try decode(",\"callUUID\":\"native\"")
    native.callTs = Date()
    precondition(absent.callUUID == nil && null.callUUID == nil && native.callUUID == "native")
    model.callInvitations["A"] = absent
    activateCall(absent)
    precondition(controller.presentations == 1, "A nil UUID with no active call can ring")
    model.activeCall = Active(contact: absent.contact, callUUID: nil)
    activateCall(absent)
    precondition(controller.presentations == 1)
    model.activeCall?.contact.id = "another"
    activateCall(absent)
    precondition(controller.presentations == 2)
    model.activeCall = nil
    model.callInvitations["A"] = nil
    activateCall(absent)
    precondition(controller.presentations == 2, "Cancelled invitation cannot be presented by a late callback")
    var denied = native
    denied.contact.id = "blocked"; denied.contact.calls = false
    denied.callTs = native.callTs.addingTimeInterval(10)
    serverInvitations = [native, denied]
    duringSnapshot = { model.callInvitations.removeValue(forKey: "A") }
    try await refreshCallInvitations()
    precondition(model.callInvitations.isEmpty && controller.presentations == 2, "A late snapshot cannot ring after a hangup")
    serverInvitations = []
    duringSnapshot = { model.callInvitations["A"] = native }
    try await refreshCallInvitations()
    precondition(model.callInvitations["A"]?.callUUID == "native", "A late empty snapshot cannot erase a live invite")
    duringSnapshot = nil
    let cancelled = scheduleIncomingCall(native)
    model.callInvitations.removeValue(forKey: native.contact.id)
    await cancelled.value
    precondition(controller.presentations == 2, "A queued end suppresses the delayed pop-up")
    model.callInvitations["A"] = native
    var stale = native
    stale.callTs = Date().addingTimeInterval(-181)
    model.callInvitations["A"] = stale
    await scheduleIncomingCall(stale).value
    precondition(controller.presentations == 2, "An expired invitation cannot ring")
    model.callInvitations["A"] = native
    serverInvitations = [native, denied]
    try await refreshCallInvitations()
    await scheduleIncomingCall(native).value
    precondition(model.callInvitations["blocked"] == nil && controller.latest?.callUUID == "native" && controller.presentations == 3)
    controller.completion?(CXErrorCodeIncomingCallError(code: .callUUIDAlreadyExists))
    await Task.yield()
    precondition(model.callInvitations["A"]?.callUUID == "native")
    var first = native
    first.callUUID = UUID().uuidString
    model.callInvitations["A"] = first
    activateCall(first)
    let delayed = controller.completion
    let reports = controller.presentations
    delayed?(CXErrorCodeIncomingCallError(code: .filteredByDoNotDisturb))
    await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
    precondition(model.callInvitations["A"] == nil && controller.activeCallInvitation == nil)
    let firstID = UUID(uuidString: first.callUUID!)!
    precondition(controller.silenced == [firstID], "a silenced call must end for the caller")
    serverInvitations = [first]
    try await refreshCallInvitations()
    precondition(controller.silenced == [firstID, firstID])
    await scheduleIncomingCall(first).value
    precondition(model.callInvitations["A"] == nil && controller.presentations == reports)
    var second = first
    second.callUUID = UUID().uuidString
    model.callInvitations["A"] = second
    delayed?(CXErrorCodeIncomingCallError(code: .filteredByDoNotDisturb))
    await scheduleIncomingCall(second).value
    precondition(controller.presentations == reports + 1 && controller.latest?.matches(second) == true)
    precondition(!XauXatIncomingCallPolicy.filtered(first.callUUID, now: Date().addingTimeInterval(181)))
    model.callInvitations["A"] = native
    activateCall(native)
    for code: CXErrorCodeIncomingCallError.Code in [.unentitled, .unknown] {
        model.callInvitations["A"] = native
        controller.completion?(CXErrorCodeIncomingCallError(code: code))
        await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
        precondition(model.callInvitations["A"]?.callUUID == nil && controller.activeCallInvitation?.matches(model.callInvitations["A"]!) == true)
        controller.activeCallInvitation = nil
    }
    var replacement = native; replacement.callUUID = "new"; replacement.callTs = Date()
    model.callInvitations["A"] = replacement
    controller.completion?(CXErrorCodeIncomingCallError(code: .unknown))
    await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
    precondition(model.callInvitations["A"]?.callUUID == "new")
    let banner = BannerFixture()
    model.activeCall = Active(contact: replacement.contact, callUUID: "previous")
    banner.answer(replacement, startWithModifiedVoice: false)
    await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
    precondition(controller.endedByContact.isEmpty, "Ending the previous call by contact cancels its replacement")
    precondition(controller.answeredUUID == replacement.callUUID && model.activeCall == nil)

    controller.answeredUUID = nil
    let duplicate = Active(contact: replacement.contact, callUUID: replacement.callUUID)
    model.activeCall = duplicate
    banner.answer(replacement, startWithModifiedVoice: false)
    precondition(model.activeCall === duplicate && controller.answeredUUID == nil)

    let other = Contact(id: "other")
    model.activeCall = Active(contact: other, callUUID: "other-call")
    banner.answer(native, startWithModifiedVoice: false)
    precondition(model.activeCall?.contact.id == other.id, "A stale banner must not hang up a current call")
    banner.answer(replacement, startWithModifiedVoice: false)
    await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
    precondition(controller.endedByContact == [other.id] && controller.answeredUUID == replacement.callUUID)
    print("Incoming invitation decoder, permissions, stale and duplicate events, and consecutive in-app calls passed.")
}
