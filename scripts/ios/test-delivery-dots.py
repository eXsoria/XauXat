#!/usr/bin/env python3
"""Exercise text and voice delivery states and animation without starting a chat."""
from pathlib import Path
import subprocess
import sys
import tempfile

ios = Path(__file__).resolve().parents[2] / "apps/ios"
meta = (ios / "Shared/Views/Chat/ChatItem/CIMetaView.swift").read_text(encoding="utf-8")
types = (ios / "SimpleXChat/ChatTypes.swift").read_text(encoding="utf-8")
api = (ios / "Shared/Model/SimpleXAPI.swift").read_text(encoding="utf-8")
recovery = (ios / "Shared/Model/XauXatConnectionRecoveryManager.swift").read_text(encoding="utf-8")


def section(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]


swift = "import Foundation\n"
swift += section(types, "public enum CIStatus:", "    public var id: String") + "}\n"
swift += section(types, "public enum MsgReceiptStatus:", "public enum GroupSndStatus:")
swift += section(types, "public enum FileProtocol:", "    public var id: String") + "}\n"
swift += section(meta, "private enum DeliveryDotTiming", "extension ChatInfo")
swift += "enum ChatInfo { case direct, local }\n"
swift += section(meta, "extension ChatInfo {", "enum MetaColorMode")
swift += "typealias LocalizedStringKey = String\nstruct Recovery {\n"
swift += section(recovery, "    enum State:", "    struct Relay:")
swift += "    var state: State\n"
swift += section(api, "    var connectionLabel:", "\n}")
swift += """
}
let monitoring = Recovery(state: .monitoring)
precondition(monitoring.connectionLabel == "Waiting for relay")
precondition(monitoring.outboundStatus == Recovery(state: .idle).outboundStatus)
precondition(monitoring.outboundStatus != Recovery(state: .reconnectingRelays).outboundStatus)
public enum SndError: String, Decodable, Hashable { case other }
public enum FileError: String, Decodable, Hashable { case auth }
struct CIFile {
    var fileStatus: CIFileStatus
    var fileProtocol: FileProtocol = .xftp
    var fileSource: String? = "voice.m4a"
}
enum Content {
    case text(String), link(String), image, voice
    var isVoice: Bool { if case .voice = self { true } else { false } }
}
struct ChatItem {
    var file: CIFile? = nil
    var chatDir = (sent: true, received: false)
    var localNote = false, isLiveDummy = false
    var content: (msgContent: Content?, text: String) = (.text("hello"), "hello")
    var meta: (itemStatus: CIStatus, itemDeleted: Bool?, isLive: Bool) = (.sndNew, nil, false)
}
struct Bubble {
    var chatItem = ChatItem()
    var showStatus = true, separateMessageMetadata = true
    enum Tor { case ready, failed(String) }
    var tor = (state: Tor.ready, active: true)
    var deliveryStatusOverride: String? = monitoring.outboundStatus
    var visible: String? { pendingTextStatus }
"""
swift += section(meta, "    private var pendingTextStatus:", "    private func metadataText")
swift += """
}
var bubble = Bubble()
precondition(bubble.visible == "Queued for relay")
bubble.tor.state = .failed("offline")
precondition(bubble.visible == nil)
bubble = Bubble()
bubble.deliveryStatusOverride = nil
for status: CIStatus in [.sndNew, .sndWarning(agentError: .other), .sndSent(sndProgress: .partial),
                        .sndRcvd(msgRcptStatus: .ok, sndProgress: .partial)] {
    bubble.chatItem.meta.itemStatus = status
    precondition(bubble.visible != nil)
}
for status: CIStatus in [.sndSent(sndProgress: .complete), .sndRcvd(msgRcptStatus: .ok, sndProgress: .complete),
                        .sndRcvd(msgRcptStatus: .badMsgHash, sndProgress: .partial),
                        .sndErrorAuth, .sndError(agentError: .other), .rcvNew, .rcvRead] {
    bubble.chatItem.meta.itemStatus = status
    precondition(bubble.visible == nil)
}
bubble = Bubble()
bubble.chatItem.content.msgContent = .image
precondition(bubble.visible == nil)
bubble.chatItem.content.msgContent = .link("hello")
precondition(bubble.visible != nil)
bubble.showStatus = false
precondition(bubble.visible == nil)
bubble = Bubble()
bubble.chatItem.localNote = true
precondition(bubble.visible == nil)
precondition(ChatInfo.direct.xauXatDeliversMessages && !ChatInfo.local.xauXatDeliversMessages)

// The relay and the audio transfer can finish in either order.
var voice = ChatItem()
voice.content.msgContent = .voice
voice.file = CIFile(fileStatus: .sndStored)
precondition(voice.xauXatIsSending && voice.xauXatVoiceDeliveryOverride == nil)
for status: CIStatus in [.sndSent(sndProgress: .complete), .sndRcvd(msgRcptStatus: .ok, sndProgress: .complete)] {
    voice.meta.itemStatus = status
    for stage: CIFileStatus in [.sndStored, .sndTransfer(sndProgress: 1, sndTotal: 1)] {
        voice.file?.fileStatus = stage
        precondition(voice.file?.xauXatVoiceUploadState == .sending)
        precondition(voice.xauXatVoiceDeliveryOverride?.statusText == "Sending…")
        precondition(voice.xauXatIsSending && !voice.xauXatWasSent)
    }
    voice.file?.fileStatus = .sndComplete
    precondition(voice.file?.xauXatVoiceUploadState == .ready)
    precondition(voice.xauXatVoiceDeliveryOverride == nil && !voice.xauXatIsSending && voice.xauXatWasSent)
}
voice.meta.itemStatus = .sndNew
precondition(!voice.xauXatWasSent && voice.xauXatIsSending)
voice.meta.itemStatus = .sndSent(sndProgress: .partial)
precondition(!voice.xauXatWasSent && voice.xauXatIsSending)
voice.meta.itemStatus = .sndSent(sndProgress: .complete)
precondition(voice.xauXatWasSent)
voice.file?.fileSource = nil
precondition(!voice.xauXatWasSent && voice.xauXatVoiceDeliveryOverride == .unavailable)
voice.file = CIFile(fileStatus: .sndWarning(sndFileError: .auth))
precondition(voice.xauXatIsSending && !voice.xauXatWasSent)
for stage: CIFileStatus in [.sndCancelled, .sndError(sndFileError: .auth)] {
    voice.file?.fileStatus = stage
    precondition(!voice.xauXatIsSending && !voice.xauXatWasSent && voice.xauXatVoiceDeliveryOverride != nil)
}
voice.file = CIFile(fileStatus: .sndStored)
for status: CIStatus in [.sndErrorAuth, .sndRcvd(msgRcptStatus: .badMsgHash, sndProgress: .complete)] {
    voice.meta.itemStatus = status
    precondition(voice.xauXatVoiceDeliveryOverride == nil && !voice.xauXatWasSent && !voice.xauXatIsSending)
}
voice.meta.itemStatus = .sndSent(sndProgress: .complete)
voice.content.msgContent = .text("hello")
precondition(voice.xauXatWasSent && voice.xauXatVoiceDeliveryOverride == nil)
voice.content.msgContent = .voice
voice.localNote = true
voice.file?.fileProtocol = .local
precondition(voice.file?.xauXatVoiceUploadState == .ready && voice.xauXatVoiceDeliveryOverride == nil)
voice.localNote = false
voice.chatDir.sent = false
voice.file = CIFile(fileStatus: .rcvTransfer(rcvProgress: 0, rcvTotal: 5))
precondition(voice.xauXatVoiceDeliveryOverride == nil)
print("Voice delivery: upload, relay ordering, errors, local notes and received messages passed")

func dots(_ t: Double) -> [Double] { (0..<3).map { DeliveryDotTiming.fill($0, elapsed: t) } }
precondition(dots(0) == [0,0,0] && dots(0.16) == [1,0,0] && dots(0.34) == [1,1,0])
precondition(dots(0.6) == [1,1,1] && dots(0.91) == [0,1,1] && dots(1.09) == [0,0,1])
precondition(dots(1.3) == [0,0,0] && dots(1.95) == [0,0,0] && dots(2.16) == [1,0,0])
precondition(abs(dots(0.075)[0] - 0.5) < 0.001)
print("Delivery dots: pending states, exclusions, wave timing and repeat passed")
"""

with tempfile.TemporaryDirectory() as folder:
    main = Path(folder) / "main.swift"
    exe = Path(folder) / ("dots.exe" if sys.platform == "win32" else "dots")
    main.write_text(swift, encoding="utf-8")
    subprocess.run(["swiftc", "-swift-version", "5", str(main), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
