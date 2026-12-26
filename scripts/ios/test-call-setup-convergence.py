#!/usr/bin/env python3
"""Run the app's call setup limits and failure signalling on the host, on a virtual clock."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
calls = root / "apps/ios/Shared/Views/Call"
model = (calls / "WebRTC.swift").read_text(encoding="utf-8")
view = (calls / "ActiveCallView.swift").read_text(encoding="utf-8")
controller = (calls / "CallController.swift").read_text(encoding="utf-8")
manager = (calls / "CallManager.swift").read_text(encoding="utf-8")
api = (root / "apps/ios/Shared/Model/SimpleXAPI.swift").read_text(encoding="utf-8")
types = (root / "apps/ios/SimpleXChat/ChatTypes.swift").read_text(encoding="utf-8")
fixture = Path(__file__).with_name("call-audio-tests").joinpath("SetupConvergenceTests.swift").read_text(encoding="utf-8")


def section(source, start, end):
    if source.count(start) != 1:
        raise ValueError(f"Expected one production match for {start!r}")
    offset = source.index(start)
    return source[offset:source.index(end, offset)]


def method(source, signature):
    return section(source, "    " + signature, "\n    }") + "\n    }\n"


state = section(model, "    @Published var callState: CallState {", "    let setupTimeline:")
parts = {
    "/* CALL_STATES */": section(model, "enum CallState: String {", "/// Bounds the setup states"),
    "/* SETUP_DEADLINE */": section(model, "final class XauXatCallSetupDeadline {", "// An accepted send command"),
    # Only the clock is a fixture: the limits and their owner are the app's.
    "/* CALL_STATE */": state.replace("@Published ", "").replace(
        "XauXatCallSetupDeadline()", "XauXatCallSetupDeadline(sleep: { try await Env.clock.sleep($0) })"),
    "/* DELIVERY */": section(types, "public enum CIStatus:", "    public var id: String") + "}\n"
    + section(types, "public enum MsgReceiptStatus:", "public enum GroupSndStatus:")
    + section(model, "struct XauXatInvitationDelivery {", "/// Keep only the latest call's coarse stages"),
    "/* CALL_VIEW */": method(view, "static func endsSetup(")
    + "    @MainActor\n" + method(view, "private func showSignalingError(").replace("private func", "func")
    + "    @MainActor\n" + method(view, "func observeInvitationStatus("),
    "/* RTC_ERROR */": section(view, "            case let .error(message):", "            case let .invalid(type):"),
    # The handlers themselves, so that what they pass on is the app's.
    "/* CAPABILITIES */": section(view, "            case let .capabilities(capabilities):", "            case let .offer(offer, iceCandidates, capabilities):"),
    "/* CALL_EVENTS */": section(api, "    case let .callOffer(_, contact, callType, offer, sharedKey, _):", "    case let .callEnded(_, contact):"),
    "/* CALL_MANAGER */": "".join(method(manager, signature) for signature in [
        "func endCall(call:", "static func endAbandonedCall(", "static func clearActiveCall("]),
    "/* CALL_CONTROLLER */": "".join(method(controller, signature) for signature in [
        "func endCallAfterSignalingFailure(", "func endCallAfterSetupExpired("]),
    "/* WITH_CALL */": method(api, "func withCall("),
}
if "XauXatCallSetupDeadline(sleep:" not in parts["/* CALL_STATE */"]:
    raise ValueError("The call no longer owns its setup deadline")
for token, source in parts.items():
    if fixture.count(token) != 1:
        raise ValueError(f"Missing test insertion point: {token}")
    fixture = fixture.replace(token, source)

with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "SetupConvergence.swift"
    path.write_text(fixture, encoding="utf-8")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(path), "-o", str(path.with_suffix(""))], check=True)
    subprocess.run([str(path.with_suffix(""))], check=True, timeout=60)
