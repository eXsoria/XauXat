import Foundation

typealias LocalizedStringKey = String
struct Logger {
  func debug(_ message: String) {}
  func error(_ message: String) {}
}
let logger = Logger()
func responseError(_ error: Error) -> String { "" }
enum XauXatCallTiming { static func mark(_ stage: String) {} }
struct Contact {
  let apiId: Int64
  var id: String { "@\(apiId)" }
}
enum WCallCommand { case capabilities, start, offer, answer, ice, media, end }
enum Response { case error(String), other }
struct Text {
  let value: String
  init(_ value: String) { self.value = value }
}
struct Alert { let title: Text; let message: Text }
final class AlertManager {
  static let shared = AlertManager()
  var titles: [String] = []
  func showAlert(_ alert: Alert) { titles.append(alert.title.value) }
  func showAlertMsg(title: String, message: String? = nil) { titles.append(title) }
}

/// Time moves only when a test says so, and every sleeper due by then runs
/// before the test continues.
@MainActor final class VirtualClock {
  private(set) var now: TimeInterval = 0
  private var sleepers: [(wake: TimeInterval, resume: CheckedContinuation<Void, Never>)] = []
  var sleeping: Int { sleepers.count }

  func sleep(_ seconds: TimeInterval) async throws {
    await withCheckedContinuation { sleepers.append((now + seconds, $0)) }
  }

  func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  func advance(_ seconds: TimeInterval) async {
    await settle()
    let target = now + seconds
    while let next = sleepers.map(\.wake).min(), next <= target {
      now = next
      let due = sleepers.filter { $0.wake <= next }
      sleepers.removeAll { $0.wake <= next }
      due.forEach { $0.resume.resume() }
      await settle()
    }
    now = target
  }
}
enum Env { @MainActor static let clock = VirtualClock() }

typealias ChatId = String
public enum SndError: String, Decodable, Hashable { case other }
struct ChatItem {
  struct Content { var isSndCall = true }
  let content = Content()
  let meta: (itemId: Int64, createdAt: Date, itemStatus: CIStatus)
}
final class CallSoundsPlayer {
  static let shared = CallSoundsPlayer()
  func startInCallSound() {}
  func startConnectingCallSound() {}
}
struct CallType { var media = 0; var capabilities = 0 }
struct Session { let rtcSession = "session"; let rtcIceCandidates = "candidates" }
enum ChatEvent {
  case callOffer(Int, Contact, CallType, Session, String?, Bool)
  case callAnswer(Int, Contact, Session)
  case callExtraInfo(Int, Contact, Session)
  case callEnded(Int, Contact)
  var responseType: String { "event" }
}
/// What a call event hands to WebRTC.
enum Passed: Equatable {
  case offer(offer: String, iceCandidates: String, media: Int, aesKey: String?, iceServers: [String]?, relay: Bool)
  case answer(answer: String, iceCandidates: String)
  case ice(iceCandidates: String, session: String? = nil)
}
final class Commands {
  var passed: [Passed] = []
  func processCommand(_ command: Passed) async { passed.append(command) }
}
let DEFAULT_WEBRTC_POLICY_RELAY = "test.relay"
func getIceServers() -> [String]? { nil }
enum RtcResponse { case capabilities(Int) }
struct User { let userId: Int64 }
final class XauXatConnectionRecoveryManager {
  static let shared = XauXatConnectionRecoveryManager()
  func monitorCallInvitation(whilePending: @escaping @MainActor () -> Bool) -> Task<Void, Never> { Task {} }
}
final class AVAudioSession {
  enum Category { case playback }
  enum Option { case allowBluetooth, allowAirPlay, allowBluetoothA2DP }
  static func sharedInstance() -> AVAudioSession { AVAudioSession() }
  func hasExternalAudioDevice() -> Bool { true }
  func setCategory(_ category: Category, options: [Option]) throws {}
}
/* CALL_STATES */
/* SETUP_DEADLINE */
/* DELIVERY */
final class WebRTCClient {}
final class Call {
  struct Timeline {
    func record(_ state: CallState) {}
    func recordDelivery(_ phase: XauXatInvitationDelivery.Phase) {}
  }
  var invitationDelivery: XauXatInvitationDelivery? = XauXatInvitationDelivery(userId: 1, started: .distantPast)
  /// The invitation's chat item reports this status, as the core's event does.
  @MainActor func invitation(_ status: CIStatus) {
    observeInvitationStatus(userId: 1, chatId: contact.id, item: ChatItem(meta: (20, Date(), status)))
  }
  let contact: Contact
  let callUUID: String?
  let setupTimeline = Timeline()
  var invitationMonitor: Task<Void, Never>?
  var webRTCClient: WebRTCClient?
  var didConnectWebRTC = false
  var finishes = 0
  var sharedKey: String?
  var pendingUnencryptedOffer: (() async -> Void)?
  @MainActor func confirmUnencryptedOffer(_ accept: @escaping () async -> Void) {
    pendingUnencryptedOffer = accept
  }
  var localCapabilities: Int?
  let callCommand = Commands()
  let initialCallType = 0
  let hasVideo = false
/* CALL_STATE */
  init(_ contact: Int64, _ state: CallState) {
    self.contact = Contact(apiId: contact)
    callUUID = UUID().uuidString.lowercased()
    callState = state
  }
  var uuid: UUID { UUID(uuidString: callUUID!)! }
  /// What attachWebRTC does for the deadline: the client, then the limit.
  func attach() {
    webRTCClient = WebRTCClient()
    armSetupDeadline()
  }
  func finishWebRTC() {
    if webRTCClient != nil { finishes += 1 }
    webRTCClient = nil
  }
/* CALL_VIEW */
  /// WebRTC reported what this device can do: the call's invitation goes out.
  @MainActor func capabilities(_ client: WebRTCClient) {
    let m = ChatModel.shared
    let call = self
    switch RtcResponse.capabilities(1) {
/* CAPABILITIES */
    }
  }
  @MainActor func deliver(_ response: Response, to command: WCallCommand?) {
    let msg = (resp: response, command: command)
    let call = self
    switch msg.resp {
/* RTC_ERROR */
    case .other: ()
    }
  }
}
final class ChatModel {
  static let shared = ChatModel()
  var activeCall: Call?
  var callInvitations: [String: Bool] = [:]
  var currentUser: User? = User(userId: 1)
  var showCallView = true
  var activeCallViewIsCollapsed = false
}
enum Signals {
  static var ended: [Int64] = []
  static var fail = false
  static var invited: [Int64] = []
  static var rung: [Int64] = []
  /// Runs while an invitation is on its way to the core.
  @MainActor static var whileInviting: (() -> Void)?
}
func apiSendCallInvitation(_ contact: Contact, _ type: CallType, callUUID: String?) async throws {
  Signals.invited.append(contact.apiId)
  await MainActor.run { Signals.whileInviting?() }
}
struct Unreachable: Error {}
func apiEndCall(_ contact: Contact) async throws {
  Signals.ended.append(contact.apiId)
  if Signals.fail { throw Unreachable() }
}
final class CallManager {
/* CALL_MANAGER */
}
enum CXCallEndedReason { case failed, unanswered }
final class CXProvider {
  var ended: [UUID] = []
  var reasons: [CXCallEndedReason] = []
  func reportCall(with id: UUID, endedAt: Date?, reason: CXCallEndedReason) {
    ended.append(id)
    reasons.append(reason)
  }
}
@MainActor final class CallController {
  static let shared = CallController()
  nonisolated static func useCallKit() -> Bool { true }
  let provider = CXProvider()
  let callManager = CallManager()
  var failedAnswers: [UUID] = []
  func finishAnswer(for id: UUID, connected: Bool) { if !connected { failedAnswers.append(id) } }
  func suspendOnEndCall() {}
  func ringClosedApp(_ call: Call) { Signals.rung.append(call.contact.apiId) }
/* CALL_CONTROLLER */
}
/// The call cases of processReceivedMsg, with the function they share.
@MainActor func receive(_ res: ChatEvent) async {
  let m = ChatModel.shared
  switch res {
/* CALL_EVENTS */
  case .callEnded: ()
  }
/* WITH_CALL */
}

@main @MainActor enum SetupConvergenceTests {
  static func main() async {
    let model = ChatModel.shared
    let controller = CallController.shared
    let alerts = AlertManager.shared
    let clock = Env.clock
    var failures = 0
    func check(_ flag: Bool, _ label: String) {
      print("\(flag ? "PASS" : "FAIL") \(label)")
      if !flag { failures += 1 }
    }
    func reset() async {
      await clock.settle()
      model.activeCall = nil
      model.callInvitations = [:]
      Signals.ended = []
      Signals.fail = false
      Signals.invited = []
      Signals.rung = []
      Signals.whileInviting = nil
      alerts.titles = []
      controller.provider.ended = []
      controller.provider.reasons = []
      controller.failedAnswers = []
    }
    func start(_ contact: Int64, _ state: CallState, attached: Bool = true) -> Call {
      let call = Call(contact, state)
      model.activeCall = call
      if attached { call.attach() }
      return call
    }
    func untouched(_ call: Call) -> Bool {
      model.activeCall === call && Signals.ended.isEmpty && alerts.titles.isEmpty
        && controller.provider.ended.isEmpty && call.finishes == 0
    }

    // The limits themselves.
    typealias Deadline = XauXatCallSetupDeadline
    check(Deadline.limit(for: .invitationSent)?.seconds == 180
      && Deadline.limit(for: .invitationSent)?.expiry == .unanswered, "ringing is limited to the invitation's lifetime")
    let waiting: [CallState] = [.waitCapabilities, .invitationAccepted, .offerSent, .offerReceived, .answerReceived, .negotiated]
    check(waiting.allSatisfy { Deadline.limit(for: $0)?.seconds == 90 && Deadline.limit(for: $0)?.expiry == .stalled },
      "every other setup state is limited")
    check(Deadline.limit(for: .connected) == nil && Deadline.limit(for: .ended) == nil, "a connected or ended call has no limit")
    check(Deadline.stallLimit > 30 && Deadline.stallLimit < Deadline.invitationLifetime,
      "a stall outlasts ICE's own failure and stays below the ringing limit")

    var expiries: [Deadline.Expiry] = []
    let deadline = Deadline(sleep: { try await clock.sleep($0) })
    deadline.arm(.offerSent) { expiries.append($0) }
    await clock.advance(80)
    deadline.arm(.negotiated) { expiries.append($0) }
    await clock.advance(89)
    check(expiries.isEmpty, "a new state replaces the running limit")
    await clock.advance(1)
    check(expiries == [.stalled], "the replacing limit expires once")
    await clock.advance(1000)
    check(expiries == [.stalled], "an expired limit never repeats")
    deadline.arm(.invitationSent) { expiries.append($0) }
    await clock.advance(179)
    deadline.cancel()
    await clock.advance(1000)
    check(expiries == [.stalled], "a cancelled limit never expires")
    let sleepingBefore = clock.sleeping
    deadline.arm(.connected) { expiries.append($0) }
    await clock.settle()
    check(clock.sleeping == sleepingBefore, "a connected call starts no timer")

    // The caller keeps ringing after the other device failed silently.
    await reset()
    let ringing = start(1, .waitCapabilities)
    ringing.callState = .invitationSent
    ringing.invitation(.sndSent(sndProgress: .complete))
    await clock.advance(179)
    check(untouched(ringing), "ringing continues for the whole invitation lifetime")
    await clock.advance(1)
    check(model.activeCall == nil && ringing.callState == .ended && ringing.finishes == 1,
      "unanswered ringing ends by itself")
    check(Signals.ended == [1], "the expired invitation is cancelled for the other device once")
    check(controller.provider.ended == [ringing.uuid] && controller.provider.reasons == [.unanswered],
      "the system call screen ends as unanswered")
    check(alerts.titles == ["No answer"], "the caller is told the call was not answered")
    let again = start(1, .waitCapabilities)
    again.callState = .invitationSent
    await clock.advance(60)
    check(model.activeCall === again && Signals.ended == [1] && again.finishes == 0, "the contact can be called again at once")
    _ = CallManager.clearActiveCall(again)
    await clock.advance(1000)
    check(Signals.ended == [1] && alerts.titles == ["No answer"] && controller.provider.ended == [ringing.uuid],
      "a call the other device ended is not ended twice")

    // The other device's three minutes start when the relay has the invitation.
    await reset()
    let slow = start(12, .waitCapabilities)
    slow.callState = .invitationSent
    await clock.advance(100)
    slow.invitation(.sndSent(sndProgress: .complete))
    await clock.advance(100)
    slow.invitation(.sndRcvd(msgRcptStatus: .ok, sndProgress: .complete))
    await clock.advance(79)
    check(untouched(slow), "an invitation that reached the relay late rings for its whole lifetime there")
    await clock.advance(1)
    check(model.activeCall == nil && Signals.ended == [12] && alerts.titles == ["No answer"],
      "the delivery receipt does not extend ringing again")
    await reset()
    let offline = start(13, .waitCapabilities)
    offline.callState = .invitationSent
    offline.invitation(.sndNew)
    await clock.advance(179)
    check(untouched(offline), "an invitation that is still queued keeps its first limit")
    await clock.advance(1)
    check(model.activeCall == nil && Signals.ended == [13], "an invitation that never leaves the device expires")
    check(alerts.titles == ["Call failed"] && controller.provider.reasons == [.failed],
      "an invitation that never rang is a failed call, not an unanswered one")
    await reset()
    let undeliverable = start(14, .waitCapabilities)
    undeliverable.callState = .invitationSent
    undeliverable.invitation(.sndErrorAuth)
    await clock.settle()
    check(model.activeCall == nil && Signals.ended == [14] && alerts.titles == ["Call failed"],
      "an invitation the relay refused fails at once")

    // A late answer keeps the call, then each step has its own limit.
    await reset()
    let answered = start(2, .waitCapabilities)
    answered.callState = .invitationSent
    await clock.advance(170)
    answered.callState = .offerReceived
    await clock.advance(89)
    check(untouched(answered), "an answer in the last seconds is not cut off by the ringing limit")
    await clock.advance(1)
    check(model.activeCall == nil && Signals.ended == [2] && controller.provider.reasons == [.failed]
      && alerts.titles == ["Call failed"], "an answered call that stops progressing fails on both devices")

    await reset()
    let progressing = start(3, .invitationAccepted)
    for state in [CallState.offerSent, .answerReceived, .negotiated] {
      await clock.advance(80)
      progressing.callState = state
    }
    await clock.advance(80)
    progressing.callState = .connected
    await clock.advance(100_000)
    check(untouched(progressing), "slow but progressing setup and the connected call are never ended")

    await reset()
    let connected = start(15, .negotiated)
    connected.callState = .connected
    connected.didConnectWebRTC = true
    connected.callState = .answerReceived
    await clock.advance(100_000)
    check(untouched(connected), "a late setup event cannot time a call whose audio connected")

    await reset()
    let repeated = start(4, .waitCapabilities)
    repeated.callState = .offerReceived
    await clock.advance(60)
    repeated.callState = .offerReceived
    await clock.advance(29)
    check(untouched(repeated), "a repeated event keeps the call")
    await clock.advance(1)
    check(model.activeCall == nil && Signals.ended == [4], "a repeated event does not extend the limit")

    // An accepted call waits for the app to be unlocked before it has a session.
    await reset()
    let locked = start(5, .waitCapabilities, attached: false)
    locked.callState = .invitationAccepted
    await clock.advance(100_000)
    check(untouched(locked), "waiting for the user's unlock is not timed")
    locked.attach()
    await clock.advance(89)
    check(untouched(locked), "the limit starts with the session")
    await clock.advance(1)
    check(model.activeCall == nil && Signals.ended == [5] && controller.failedAnswers == [locked.uuid],
      "a session that never produces an offer fails the answer and tells the caller")

    // An old call's limit cannot end the call that replaced it.
    await reset()
    let old = start(6, .offerSent)
    _ = CallManager.clearActiveCall(old)
    let replacement = start(6, .connected)
    await clock.advance(100_000)
    check(model.activeCall === replacement && Signals.ended.isEmpty && alerts.titles.isEmpty,
      "an ended call's limit leaves its replacement alone")

    // A setup step that fails here ends the call for the other device too.
    await reset()
    let failing = start(7, .invitationAccepted)
    failing.showSignalingError(for: failing)
    failing.showSignalingError(for: failing)
    await clock.settle()
    check(model.activeCall == nil && failing.callState == .ended && failing.finishes == 1, "a failed step ends the call here")
    check(Signals.ended == [7] && alerts.titles == ["Call failed"] && controller.provider.ended == [failing.uuid],
      "a failed step is signalled, reported and shown once")
    let current = start(7, .invitationSent)
    failing.showSignalingError(for: failing)
    await clock.settle()
    check(model.activeCall === current && Signals.ended == [7] && current.finishes == 0, "a failure of an old call keeps the current one")

    await reset()
    Signals.fail = true
    let unreachable = start(8, .offerSent)
    unreachable.showSignalingError(for: unreachable)
    await clock.settle()
    check(model.activeCall == nil && unreachable.callState == .ended && Signals.ended == [8],
      "the call ends here even when the other device cannot be told")

    for command in [WCallCommand.start, .offer, .answer] {
      await reset()
      let call = start(9, .invitationAccepted)
      call.deliver(.error("failed"), to: command)
      await clock.settle()
      check(model.activeCall == nil && Signals.ended == [9] && alerts.titles == ["Call failed"],
        "a failed \(command) step ends the call on both devices")
    }
    for command in [WCallCommand.ice, .media, .capabilities, .end, nil] {
      await reset()
      let call = start(9, .connected)
      call.deliver(.error("failed"), to: command)
      await clock.settle()
      check(model.activeCall === call && Signals.ended.isEmpty && alerts.titles == ["Error"],
        "a failed \(command.map { "\($0)" } ?? "unknown") command keeps the call")
    }

    // The other device continues a call that this one already left.
    let session = Session()
    for (name, event) in [("an offer", ChatEvent.callOffer(0, Contact(apiId: 10), CallType(), session, "key", false)),
                          ("an answer", .callAnswer(0, Contact(apiId: 10), session))] {
      await reset()
      await receive(event)
      await clock.settle()
      check(Signals.ended.isEmpty, "\(name) without a session cannot end by contact")
      await reset()
      await receive(event)
      let replacement = start(10, .connected)
      await clock.settle()
      check(untouched(replacement), "a late \(name) cannot hang up a replacement")
      await reset()
      model.callInvitations["@10"] = true
      await receive(event)
      await clock.settle()
      check(Signals.ended.isEmpty, "\(name) for a call this device left keeps a newer invitation that is ringing")
      await reset()
      let other = start(11, .connected)
      await receive(event)
      await clock.settle()
      check(Signals.ended.isEmpty && model.activeCall === other && other.callCommand.passed.isEmpty,
        "\(name) for a call this device left leaves the call with another contact alone")
    }
    await reset()
    await receive(.callExtraInfo(0, Contact(apiId: 10), session))
    await clock.settle()
    check(Signals.ended.isEmpty, "other late call events are only ignored")

    for state in [CallState.waitCapabilities, .invitationSent, .connected] {
      await reset()
      let replacement = start(10, state)
      await receive(.callAnswer(0, Contact(apiId: 10), session))
      check(replacement.callState == state && replacement.callCommand.passed.isEmpty, "old answer after replacement")
    }
    await reset()
    let unsent = start(10, .waitCapabilities)
    unsent.invitationDelivery = nil
    await receive(.callOffer(0, Contact(apiId: 10), CallType(), session, "old", false))
    check(unsent.callState == .waitCapabilities && unsent.callCommand.passed.isEmpty, "no offer before invite starts")
    await reset()
    let answeredHere = start(10, .invitationAccepted)
    await receive(.callOffer(0, Contact(apiId: 10), CallType(), session, "old", false))
    check(answeredHere.callState == .invitationAccepted && answeredHere.callCommand.passed.isEmpty, "old offer after replacement")

    await reset()
    let unencrypted = start(10, .invitationSent)
    await receive(.callOffer(0, Contact(apiId: 10), CallType(), session, nil, true))
    check(unencrypted.callCommand.passed.isEmpty && unencrypted.pendingUnencryptedOffer != nil,
      "wait for consent before accepting an unencrypted offer")
    await unencrypted.pendingUnencryptedOffer?()
    check(unencrypted.callCommand.passed.count == 1, "accept the offer after consent")
    unencrypted.pendingUnencryptedOffer = nil

    // The same events for the current call are passed to WebRTC.
    await reset()
    let offered = start(10, .invitationSent)
    await receive(.callOffer(0, Contact(apiId: 10), CallType(media: 7), session, "key", false))
    check(offered.callState == .offerReceived && offered.sharedKey == "key" && Signals.ended.isEmpty
      && offered.callCommand.passed == [.offer(offer: "session", iceCandidates: "candidates", media: 7, aesKey: "key", iceServers: nil, relay: true)],
      "an offer for the current call is accepted")
    await reset()
    let live = start(10, .offerSent)
    await receive(.callAnswer(0, Contact(apiId: 10), session))
    await receive(.callExtraInfo(0, Contact(apiId: 10), session))
    await clock.settle()
    check(live.callState == .answerReceived && Signals.ended.isEmpty && model.activeCall === live
      && live.callCommand.passed == [.answer(answer: "session", iceCandidates: "candidates"), .ice(iceCandidates: "candidates", session: "session")],
      "the current call with the contact is never ended as abandoned")

    await reset()
    let previousSetup = start(10, .offerSent)
    _ = controller.endCallAfterSignalingFailure(previousSetup)
    let next = start(10, .connected)
    await clock.settle()
    check(Signals.ended.isEmpty && model.activeCall === next, "queued failure cannot end a newer call")

    // The invitation is sent once WebRTC reports what this device can do.
    await reset()
    let calling = start(20, .waitCapabilities)
    calling.invitationDelivery = nil
    calling.capabilities(calling.webRTCClient!)
    await clock.settle()
    check(Signals.invited == [20] && calling.callState == .invitationSent && Signals.ended.isEmpty && model.activeCall === calling,
      "a call that is still wanted rings after its invitation is sent")
    check(Signals.rung == [20], "and asks the contact's closed app to ring")
    // The user hangs up while the invitation is on its way.
    for (name, invitation) in [("cannot safely be cancelled by contact", false), ("keeps a newer invitation from the contact", true)] {
      await reset()
      let leaving = start(21, .waitCapabilities)
      leaving.invitationDelivery = nil
      Signals.whileInviting = {
        _ = CallManager.clearActiveCall(leaving)
        if invitation { model.callInvitations["@21"] = true }
      }
      leaving.capabilities(leaving.webRTCClient!)
      await clock.settle()
      check(Signals.invited == [21] && model.activeCall == nil && Signals.ended.isEmpty,
        "an invitation that left while the user hung up \(name)")
      check(Signals.rung.isEmpty, "nobody is rung for a call that is over")
    }

    if failures > 0 { exit(1) }
    print("Call setup convergence passed: limits, expiry, failure signalling, repeated and stale events")
  }
}
