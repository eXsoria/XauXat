#!/usr/bin/env python3
"""Exercise the actual bubble status and animation logic without starting a chat."""
from pathlib import Path
import subprocess
import sys
import tempfile

ios = Path(__file__).resolve().parents[2] / "apps/ios"
meta = (ios / "Shared/Views/Chat/ChatItem/CIMetaView.swift").read_text(encoding="utf-8")
types = (ios / "SimpleXChat/ChatTypes.swift").read_text(encoding="utf-8")


def section(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]


swift = "import Foundation\n"
swift += section(types, "public enum CIStatus:", "    public var id: String") + "}\n"
swift += section(types, "public enum MsgReceiptStatus:", "public enum GroupSndStatus:")
swift += section(meta, "private enum DeliveryDotTiming", "enum MetaColorMode")
swift += """
public enum SndError: String, Decodable, Hashable { case other }
enum Content { case text(String), link(String), image }
struct ChatItem {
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
    var deliveryStatusOverride: String? = "Waiting for relay"
    var visible: String? { pendingTextStatus }
"""
swift += section(meta, "    private var pendingTextStatus:", "    private func metadataText")
swift += """
}
var bubble = Bubble()
precondition(bubble.visible == "Waiting for relay")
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
