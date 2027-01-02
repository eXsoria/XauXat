"""Static iOS policy checks and, on macOS, the actual ICE parser with fake addresses."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

root = Path(__file__).resolve().parents[2]
shared = root / "apps/ios/Shared"
views = shared / "Views"
def read(path):
    return (views / path).read_text(encoding="utf-8")

client = read("Call/WebRTCClient.swift")
rtc = read("Call/WebRTC.swift")
settings = read("UserSettings/AppSettings.swift")
static = "--static" in sys.argv
if static:
    sys.argv.remove("--static")


class CallPolicy(unittest.TestCase):
    def test_require_relay(self):
        lines = [line.strip() for line in client.splitlines() if ".iceTransportPolicy =" in line]
        self.assertEqual(lines, ["config.iceTransportPolicy = .relay"])
        self.assertIn("guard case .relay = connection.configuration.iceTransportPolicy else", client)
        self.assertIn("let sdp = XauXatIcePrivacy.relaySDP(desc.sdp)", client)
        self.assertIn("guard let relay = XauXatIcePrivacy.relayCandidate(outgoing.candidate)", client)
        for path in ["Call/CallController.swift", "Call/CallManager.swift", "UserSettings/CallSettings.swift", "../Model/SimpleXAPI.swift"]:
            self.assertNotIn("DEFAULT_WEBRTC_POLICY_RELAY", read(path))
        self.assertNotIn("DEFAULT_WEBRTC_POLICY_RELAY", settings)

    def test_invalid_is_distinct_from_absent(self):
        self.assertIn("guard iceServers?.isEmpty != true", client)
        self.assertIn("else { return [] }", rtc)
        self.assertEqual(client.count("guard let call = initializeCall("), 2)
        self.assertNotIn("getWebRTCIceServers()", client)
        self.assertNotIn('fatalError("Unable to create RTCPeerConnection")', client)
        self.assertIn("parseCallRelays(srvs) != nil", read("UserSettings/RTCServers.swift"))

    def test_local_settings(self):
        self.assertIn("c.webrtcICEServers = nil", settings)
        self.assertIn("RTCServers()", read("XauXatHomeView.swift"))
        self.assertIn("Privacy & Security", client)

    def test_notices(self):
        legal = read("XauXatLegal.swift")
        self.assertIn(".fileExporter(", legal)
        self.assertIn("XauXatLegalDocument.providerNotice", legal)
        for lang in ["pt", "en"]:
            text = (root / f"docs/xauxat/legal/Privacy-{lang}.txt").read_text(encoding="utf-8")
            self.assertIn("turn.simplex.im", text)
            self.assertIn("stun.simplex.im", text)


def verify_swift():
    code = rtc[rtc.index("struct RTCIceServer: Codable"):].replace("UserDefaults.standard.", "store.")
    code = """
import Foundation
let suite = "XauXat.tests.ice." + UUID().uuidString
let store = UserDefaults(suiteName: suite)!
let DEFAULT_WEBRTC_ICE_SERVERS = "fixture"
defer { store.removePersistentDomain(forName: suite) }
""" + code + """
let key = DEFAULT_WEBRTC_ICE_SERVERS
precondition(getIceServers() == nil)
let good = "turns:relay.example:443?transport=tcp"
for item: [String] in [[], ["stuns:relay.example:443"], [good,good],
                        ["invalid"], [good,"bad"], ["turns:host:0"], ["turns:host:65536"],
                        ["turns:host:443#fragment"], ["turns:host:443?transport=invalid"]] {
    store.set(item, forKey: key)
    precondition(getIceServers() == [])
}
store.set(7, forKey: key)
precondition(getIceServers() == [])
store.set(["stuns:stun.example:443",good], forKey: key)
precondition(getIceServers()?.last?.urls == [good])
store.removeObject(forKey: key)
precondition(getIceServers() == nil)
"""
    with tempfile.TemporaryDirectory() as d:
        source = Path(d) / "main.swift"
        source.write_text(code, encoding="utf-8")
        subprocess.run(["swift", "-swift-version", "5", str(source)], check=True)


if __name__ == "__main__":
    if not unittest.main(exit=False).result.wasSuccessful():
        sys.exit(1)
    if not static:
        verify_swift()
