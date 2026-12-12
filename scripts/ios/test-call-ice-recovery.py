"""In-call network recovery: compile the production XauXatIceRecovery policy and
replay the ICE state sequences seen when a device changes network mid-call."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
client = (root / "apps/ios/Shared/Views/Call/WebRTCClient.swift").read_text()
start = client.index("struct XauXatIceRecovery {")
end = client.index("\n}\n", start) + 3
policy = client[start:end]

harness = "import Foundation\n" + policy + r'''
var failed = 0
func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL: " + name); failed += 1 } }
func run(_ states: [(String, TimeInterval)]) -> (XauXatIceRecovery, [XauXatIceRecovery.Actions]) {
    var policy = XauXatIceRecovery()
    let actions = states.map { policy.handle($0.0, now: $0.1) }
    return (policy, actions)
}

// Ordinary setup configures media and reports the connection once.
var (p, a) = run([("checking", 0), ("connected", 1)])
check(a[0].configureMedia && !a[0].reportConnected, "setup configures media")
check(a[1].reportConnected && !a[1].configureMedia && a[1].recoveredAfter == nil, "setup reports connected")
check(p.everConnected && !p.isReconnecting, "setup state")

// Wi-Fi -> mobile: disconnected, re-checking, connected again.
(p, a) = run([("checking", 0), ("connected", 1), ("disconnected", 10), ("checking", 12), ("connected", 16.5)])
check(a[2].reconnecting && !a[2].end, "disconnected after connecting starts recovery, does not end")
check(!a[3].configureMedia, "re-checking does not reset speaker or decryptors")
check(a[4].recoveredAfter == 6.5 && a[4].reportConnected, "recovery reports duration and new relay")
check(!p.isReconnecting, "recovered state")

// libwebrtc may report completed instead of connected after recovery.
(p, a) = run([("checking", 0), ("connected", 1), ("disconnected", 5), ("completed", 7)])
check(a[3].recoveredAfter == 2 && a[3].reportConnected, "completed also ends recovery")

// Flapping: only the first disconnected starts a recovery window.
(p, a) = run([("checking", 0), ("connected", 1), ("disconnected", 5), ("disconnected", 6)])
check(a[2].reconnecting && !a[3].reconnecting, "one recovery window per outage")

// No working pair until iceInactiveTimeout: the call ends.
(p, a) = run([("checking", 0), ("connected", 1), ("disconnected", 5), ("failed", 35)])
check(a[3].end, "failed ends a call that could not recover")

// Setup failures keep their existing outcome.
(p, a) = run([("checking", 0), ("disconnected", 3)])
check(!a[1].reconnecting && !a[1].end, "disconnected before connecting is not a recovery")
(p, a) = run([("checking", 0), ("failed", 30)])
check(a[1].end, "setup failure ends the call")

// Closing never triggers recovery or a second end.
(p, a) = run([("checking", 0), ("connected", 1), ("closed", 2)])
check(a[2] == XauXatIceRecovery.Actions(), "closed is reported only by the existing path")
exit(failed == 0 ? 0 : 1)
'''

failures = []
with tempfile.TemporaryDirectory() as temp:
    source = Path(temp) / "main.swift"
    source.write_text(harness)
    binary = Path(temp) / "ice-recovery"
    subprocess.run(["swiftc", "-swift-version", "5", str(source), "-o", str(binary)], check=True)
    if subprocess.run([str(binary)]).returncode != 0:
        failures.append("ICE recovery policy")

# The delegate must apply the policy and keep transient states away from the core.
delegate = client[client.index("didChange newState: RTCIceConnectionState"):]
delegate = delegate[:delegate.index("\n    }\n")]
for needle, message in [
    ("guard newState != .disconnected else { return }", "disconnected must not be reported to the core as a hangup"),
    ("if actions.configureMedia {", "media setup must run once per connection"),
    ("if actions.end { endCall() }", "failed must still end the call"),
]:
    if needle not in delegate:
        failures.append(message)
if "case .disconnected" in delegate:
    failures.append("disconnected must not end the call directly")

if failures:
    print("\n".join("FAIL: " + f for f in failures))
    sys.exit(1)
print("In-call ICE recovery: 13 policy checks and 4 delegate checks passed.")
