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
start = client.index("enum XauXatIcePrivacy {")
policy += client[start:client.index("\n}\n", start) + 3]
info = (root / "apps/ios/SimpleXChat/CallTypes.swift").read_text(encoding="utf-8")
start = info.index("public struct WebRTCExtraInfo:")
policy += info[start:info.index("\n}\n", start) + 3]

# Exercise the device's actual retry and activation methods on a virtual worker.
device = (root / "apps/ios/Shared/Views/Call/XauXatRealtimeAudioDevice.swift").read_text(encoding="utf-8")
recovery = device[device.index("struct XauXatAudioStartRecovery {"):device.index("final class XauXatRealtimeAudioDevice:")]
methods = device[device.index("    private func checkEngineStart()"):device.index("    // Observe the active graph")]
engine_start = device[device.index("        guard !engine.isRunning else { return }"):device.index("    private func subscribeToAudioSession()")]

# Inject a failed pitch processor. Run both the production setup and its
# capture gate so a raw fallback or an early return before playout fails.
pitch_setup = device[device.index("                let pitch: XauXatRealtimePitch?"):device.index("                let deliverRecordedData =")]
pitch_path = device[device.index("                    let processed: UnsafePointer<AudioBufferList>"):device.index("                    var context = (processed,")]

harness = "import Foundation\n" + policy + r'''
var failed = 0
func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL: " + name); failed += 1 } }
func run(_ states: [(String, TimeInterval)]) -> (XauXatIceRecovery, [XauXatIceRecovery.Actions]) {
    var policy = XauXatIceRecovery()
    let actions = states.map { policy.handle($0.0, now: $0.1) }
    return (policy, actions)
}

let host = "candidate:1 1 udp 100 192.0.2.3 50000 typ host"
let relay = "candidate:2 1 udp 99 203.0.113.1 50100 typ relay raddr 192.0.2.3 rport 50000 generation 0"
check(XauXatIcePrivacy.relayCandidate(host) == nil, "suppress local candidates")
check(XauXatIcePrivacy.relayCandidate(relay + "\r\n" + host) == nil, "reject multiline candidates")
let session = "v=0\r\no=- 1 1 IN IP4 192.0.2.3\r\nc=IN IP6 2001:db8::1\r\na=\(host)\r\na=\(relay)\r\na=ice-ufrag:test\r\n"
let safe = XauXatIcePrivacy.relaySDP(session)
check(!safe.contains("192.0.2.") && !safe.contains("2001:db8") && !safe.contains("50000"), "no related/local coordinates")
check(safe.contains("203.0.113.1 50100 typ relay") && safe.contains("a=ice-ufrag:test\r\n"), "usable relay and ICE generation")
check(safe.contains("c=IN IP6 ::\r\n"), "preserve a redacted IPv6 connection")
let ipv4 = XauXatIcePrivacy.relaySDP("c=IN IP4 192.0.2.3\r\na=rtcp:50000 IN IP4 192.0.2.3\r\na=remote-candidates:1 192.0.2.3 50000\r\n")
check(ipv4 == "c=IN IP4 0.0.0.0\r\na=rtcp:9 IN IP4 0.0.0.0\r\n", "mask IPv4 and RTCP, drop remote candidates")
let legacyExtra = try JSONDecoder().decode(WebRTCExtraInfo.self, from: Data(#"{"rtcIceCandidates":"legacy"}"#.utf8))
check(legacyExtra.rtcSession == nil, "legacy trickle payload")
let restartExtra = WebRTCExtraInfo(rtcSession: "restart", rtcIceCandidates: "new")
let encodedExtra = try JSONEncoder().encode(restartExtra)
let decodedExtra = try JSONDecoder().decode(WebRTCExtraInfo.self, from: encodedExtra)
check(decodedExtra.rtcSession == "restart" && decodedExtra.rtcIceCandidates == "new", "restart round trip")

// Ordinary setup configures media and reports the connection once.
var (p, a) = run([("checking", 0), ("connected", 1)])
check(a[0].configureMedia && !a[0].reportConnected, "setup configures media")
check(a[1].reportConnected && !a[1].configureMedia && a[1].recoveredAfter == nil, "setup reports connected")
check(p.everConnected && !p.isReconnecting, "setup state")

for first in ["connected", "completed"] {
    (p, a) = run([(first, 0), ("checking", 1), ("connected", 2)])
    check(a[0].configureMedia && a[0].reportConnected && a.filter { $0.configureMedia }.count == 1, "configure once without initial checking: " + first)
}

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
''' + recovery + r'''
final class Worker {
    func dispatchAsync(_ block: @escaping () -> Void) { block() }
}
final class Clock {
    var jobs: [() -> Void] = []
    func asyncAfter(deadline: DispatchTime, execute: @escaping () -> Void) { jobs.append(execute) }
    func fire() { jobs.removeFirst()() }
}
enum ObjC {
    static func catchException(_ block: () -> Void) throws { block() }
}
enum XauXatCallTiming {
    static let enabled = false
    static func mark(_ message: String) {}
}
enum Fault: Error { case engineStart }
final class Engine {
    var isRunning = false, reject = false
    func prepare() {}
    func start() throws {
        if reject { throw Fault.engineStart }
        isRunning = true
    }
}
final class Device {
    let timer = Clock()
    var delegate: Worker? = Worker()
    var startRecovery = XauXatAudioStartRecovery()
    var interrupted = false, suspended = false, shouldPlay = true, shouldRecord = true
    var audioEngine: Engine? = Engine()
    var audioSourceNode: Int? = 1, audioSinkNode: Int? = 1
    var rebuilds = 0
    var revision: UInt64 = 1
    var activeRevision: UInt64? { suspended ? nil : revision }
    var simulateStart = false, maskBlocked = false
    var engineRoute: Int?
    let audioSession = (currentRoute: 0, unused: 0)
    typealias AudioRoute = Int
    func reportPipelineFailure(_ reason: Fault) { maskBlocked = true }
    func shutdownEngine() {
        rebuilds += 1
        if simulateStart { audioEngine = nil; audioSinkNode = nil }
    }
    func updateEngine() {
        defer { checkEngineStart() }
        guard simulateStart else { return }
        if audioEngine == nil { audioEngine = Engine() }
        if audioSinkNode == nil { audioSinkNode = 1; maskBlocked = false }
        let engine = audioEngine!
''' + engine_start + r'''
''' + methods.replace("DispatchQueue.global(qos: .userInitiated)", "timer") + r'''
}
let d = Device()
d.updateEngine()
d.updateEngine()
check(d.timer.jobs.count == 1, "overlapping failures coalesce")
for _ in 0..<4 { d.timer.fire() }
check(d.rebuilds == 4 && d.timer.jobs.isEmpty, "persistent failure has a finite retry budget")
d.audioEngine?.isRunning = true
d.sessionConfigured()
d.audioSourceNode = nil
d.updateEngine()
check(d.timer.jobs.count == 1, "a missing output node needs repair even when the engine runs")
d.audioSourceNode = 1
d.sessionConfigured()
d.timer.fire()
check(d.rebuilds == 4, "activation repaired output before the stale retry")
d.audioEngine?.isRunning = false
d.updateEngine()
d.timer.fire()
check(d.rebuilds == 5, "a stopped engine is rebuilt")
d.interrupted = true
d.updateEngine()
d.interrupted = false
d.updateEngine()
d.timer.fire()
check(d.rebuilds == 5, "a previous interruption cannot consume the new retry")
d.suspended = true
d.timer.fire()
check(d.rebuilds == 5 && d.timer.jobs.isEmpty, "a finished call stays stopped")

let replacement = Device()
replacement.updateEngine()
replacement.suspended = true
replacement.revision += 1
replacement.suspended = false
replacement.timer.fire()
check(replacement.rebuilds == 0, "a timer cannot tear down a new selection on the same worker")

let maskedStart = Device()
maskedStart.simulateStart = true
maskedStart.audioEngine?.reject = true
maskedStart.updateEngine()
check(maskedStart.maskBlocked && maskedStart.timer.jobs.count == 1, "failed start blocks masked input")
maskedStart.audioEngine?.reject = false
maskedStart.sessionConfigured()
check(maskedStart.audioEngine?.isRunning == true && !maskedStart.maskBlocked,
      "activation before the retry must replace the blocked microphone sink")
maskedStart.timer.fire()
check(maskedStart.rebuilds == 1, "a late retry leaves the recovered graph alone")
print("Call audio start recovery checks completed")

typealias AudioBufferList = Int
enum PitchFailure: Error { case pitchSetup, pitchRender }
struct XauXatRealtimePitch {
    init(format: Int, pitch: Float) throws { throw PitchFailure.pitchSetup }
    func render(_ input: UnsafePointer<Int>, frames: Int) -> UnsafeMutablePointer<Int>? { nil }
}
final class Capture {
    var playout = false
    var failure: PitchFailure?
    var captured: Int?
    func reportPipelineFailure(_ reason: PitchFailure, generation: UInt64) { failure = reason }
    func setup(_ enabled: Bool, inputData: UnsafePointer<Int>) {
        let captureConfiguration = (false, UInt64(1), enabled, Preset())
        let inputFormat = 1, usesLLVC = false
''' + pitch_setup + r'''
        playout = true
        let masking = (enabled: enabled, suppress: false, failed: failure != nil, generation: UInt64(1))
        let frameCount = 1
        let noErr: Void = ()
''' + pitch_path + r'''
        captured = processed.pointee
    }
    struct Preset { let pitch: Float = 100 }
}
var raw = 55
let masked = Capture(), plain = Capture()
masked.setup(true, inputData: &raw)
plain.setup(false, inputData: &raw)
check(masked.captured == nil && masked.failure == .pitchSetup && masked.playout,
      "failed pitch setup keeps playout and blocks the original voice")
check(plain.captured == 55, "an ordinary call still forwards input")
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
print("In-call ICE recovery: policy and delegate checks passed.")
