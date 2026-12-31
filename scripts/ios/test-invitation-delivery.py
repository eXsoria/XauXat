#!/usr/bin/env python3
"""Exercise iOS invitation delivery and the ordered reader with no Tor or audio device."""
from pathlib import Path
import subprocess
import sys
import tempfile

ios = Path(__file__).resolve().parents[2] / "apps/ios"
model = (ios / "Shared/Views/Call/WebRTC.swift").read_text(encoding="utf-8")
view = (ios / "Shared/Views/Call/ActiveCallView.swift").read_text(encoding="utf-8")
api = (ios / "Shared/Model/SimpleXAPI.swift").read_text(encoding="utf-8")
types = (ios / "SimpleXChat/ChatTypes.swift").read_text(encoding="utf-8")


def section(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]


assert view.index("call.invitationDelivery =") < view.index("try await apiSendCallInvitation(")
assert "observeInvitationStatus(" in section(api, "case let .chatItemsStatusesUpdated(user, chatItems):", "case let .chatItemUpdated(user, aChatItem):")
assert "scheduleIncomingCall(invitation)" in section(api, "case let .callInvitation(invitation):", "case let .callOffer(")
swift = """
import Foundation
typealias ChatId = String
typealias LocalizedStringKey = String
public enum SndError: String, Decodable, Hashable { case other }
struct Contact { let id: String }
struct ChatItem {
    struct Content { var isSndCall = true }
    let content: Content
    let meta: (itemId: Int64, createdAt: Date, itemStatus: CIStatus)
}
@MainActor final class CallController {
    static let shared = CallController()
    func endCallAfterSetupExpired(_ call: Call, _ expiry: XauXatCallSetupDeadline.Expiry) {}
}
final class CallSoundsPlayer {
    static let shared = CallSoundsPlayer()
    var tones = 0
    func startInCallSound() { tones += 1 }
}
"""
swift += section(types, "public enum CIStatus:", "    public var id: String") + "}\n"
swift += section(types, "public enum MsgReceiptStatus:", "public enum GroupSndStatus:")
swift += section(model, "enum CallDirection:", "struct WVAPICall:")
swift += """
@MainActor final class Call {
    let contact = Contact(id: "@2")
    var failures = 0
    // No session: delivery is observed without the setup limit running.
    var webRTCClient: AnyObject?
    var didConnectWebRTC = false
    func showSignalingError(for call: Call) { failures += 1 }
    init() {
        setupTimeline = XauXatCallSetupTimeline(direction: .outgoing, state: .waitCapabilities)
        callState = .waitCapabilities
        invitationDelivery = XauXatInvitationDelivery(userId: 1, started: Date(timeIntervalSince1970: 100))
    }
"""
swift += section(model, "    @Published var callState:", "    @Published var localCapabilities:").replace("@Published ", "")
swift += section(view, "    func observeInvitationStatus(", "// Spec: spec/services/calls.md#ActiveCallOverlay")
swift += """
typealias ChatEvent = Int
enum APIResult<T> { case result(T), error(String), invalid(Int, String) }
struct Logger { func debug(_ s: String) {} }
let logger = Logger()
func responseError(_ s: String) -> String { s }
actor TerminalItems {
    static let shared = TerminalItems()
    func addResult(_ result: APIResult<Int>) {}
}
var reads = 0, grants = 0, delivered = 0
let msgDelay = 7.5, maxTaskDuration = 15.0
func beginBGTask() -> () -> Void {
    grants += 1
    return {}
}
func recvSimpleXMsg() -> APIResult<Int>? {
    reads += 1
    return .result(reads)
}
let finished = DispatchSemaphore(value: 0)
func processReceivedMsg(_ event: Int) async {
    delivered += 1
    precondition(event == delivered)
    if delivered == 1000 {
        ChatReceiver.shared.stop()
        finished.signal()
    }
}
"""
# The reader waits for the core on its own queue.
swift += section(api, "private let xauXatCoreQueue", "// Spec: spec/api.md#chatApiSendCmd\n")
swift += section(api, "class ChatReceiver {", "// Spec: spec/api.md#processReceivedMsg")
swift += """
@main @MainActor enum Tests {
    static func main() async {
        let call = Call()
        func event(_ status: CIStatus, _ target: Call, id: Int64 = 20, date: Double = 101,
                   user: Int64 = 1, contact: String = "@2", isCall: Bool = true) {
            let item = ChatItem(content: .init(isSndCall: isCall), meta: (id, Date(timeIntervalSince1970: date), status))
            target.observeInvitationStatus(userId: user, chatId: contact, item: item)
        }
        let receipt = CIStatus.sndRcvd(msgRcptStatus: .ok, sndProgress: .complete)
        event(receipt, call, user: 2)
        event(receipt, call, contact: "@3")
        event(receipt, call, isCall: false)
        event(receipt, call, date: 99)
        event(.sndRcvd(msgRcptStatus: .badMsgHash, sndProgress: .complete), call)
        precondition(call.invitationDelivery?.itemId == nil)
        event(.sndNew, call)
        event(receipt, call, id: 19)
        precondition(call.invitationDelivery?.phase == .queued)
        event(receipt, call)
        precondition(call.invitationDelivery?.phase == .delivered)
        precondition(CallSoundsPlayer.shared.tones == 0)
        call.callState = .invitationSent
        event(.sndSent(sndProgress: .complete), call)
        event(.sndErrorAuth, call)
        precondition(call.failures == 0 && call.invitationDelivery?.phase == .delivered)
        precondition(call.setupTimeline.diagnosticText.contains("invitation_delivered"))

        call.callState = .connected
        var audio = XauXatCallSetupTimeline.AudioSample()
        audio.observe(type: "inbound-rtp", kind: "video") { _ in 123456 }
        audio.observe(type: "outbound-rtp", kind: "audio") { _ in 123456 }
        audio.observe(type: "inbound-rtp", kind: "audio") { $0 == "packetsReceived" ? 9 : 0 }
        audio.observe(type: "inbound-rtp", kind: "audio") { _ in 0 }
        call.setupTimeline.recordAudio(audio, engine: false, rendered: nil)
        let report = call.setupTimeline.diagnosticText
        precondition(report.contains("source_energy=unknown rtp_sent=yes rtp_received=yes inbound_energy=no engine_running=no output_rendered=unknown"))
        precondition(!report.contains("123456"))
        call.setupTimeline.recordMaskFailure(.pitchSetup)
        precondition(call.setupTimeline.diagnosticText.contains("voice_mask_failed=pitchSetup"))
        call.callState = .ended
        let final = call.setupTimeline.diagnosticText
        call.setupTimeline.recordAudio(audio, engine: true, rendered: true)
        call.setupTimeline.recordMaskFailure(.stealthOverrun)
        precondition(call.setupTimeline.diagnosticText == final)
        print("Audio diagnostics passed: silent inbound, missing fields, multiple tracks, video exclusion and late callback")

        let ordinary = Call()
        ordinary.callState = .invitationSent
        event(.sndWarning(agentError: .other), ordinary)
        event(.sndSent(sndProgress: .complete), ordinary)
        precondition(ordinary.invitationDelivery?.phase == .relayed && ordinary.failures == 0)
        event(receipt, ordinary)
        event(receipt, ordinary)
        precondition(CallSoundsPlayer.shared.tones == 1)
        let failed = Call()
        event(.sndErrorAuth, failed)
        event(.sndErrorAuth, failed)
        precondition(failed.failures == 1)
        let ended = Call()
        ended.callState = .ended
        event(receipt, ended)
        precondition(ended.invitationDelivery?.phase == .queued)
        print("Call delivery passed: early, late, duplicate, wrong item, profile, contact and final error")

        ChatReceiver.shared.start()
        precondition(finished.wait(timeout: .now() + 5) == .success)
        precondition(delivered == 1000 && reads == 1000 && grants >= 32 && grants < 100)
        print("Ordered reader passed: 1000 events, bounded bursts, one reader")
    }
}
"""
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "Invitation.swift"
    path.write_text(swift, encoding="utf-8")
    exe = path.with_suffix(".exe" if sys.platform == "win32" else "")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(path), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=15)
