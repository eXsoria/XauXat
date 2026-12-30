#!/usr/bin/env python3
"""Blocked core calls must not keep other async work, such as a send, from starting."""
from pathlib import Path
import subprocess
import tempfile

api = (Path(__file__).resolve().parents[2] / "apps/ios/Shared/Model/SimpleXAPI.swift").read_text()
start = api.index("private let xauXatCoreQueue")
production = api[start:api.index("// Spec: spec/api.md#chatApiSendCmd\n", start)]
for blocking in ("\n        chatApiSendCmdSync(cmd,", "recvSimpleXMsg()"):
    line = api.index(blocking)
    assert "xauXatCoreCall" in api[line - 80:line], f"{blocking} blocks an async thread"

fixture = """
import Foundation
// production
@main enum CoreCallPoolTest {
    static func main() async {
        let release = DispatchSemaphore(value: 0)
        let blocked = ProcessInfo.processInfo.activeProcessorCount * 2
        let calls = (0..<blocked).map { _ in
            Task.detached(priority: .userInitiated) { await xauXatCoreCall { _ = release.wait(timeout: .now() + 5) } }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let start = ProcessInfo.processInfo.systemUptime
        let answer = await Task.detached(priority: .userInitiated) { await xauXatCoreCall { 7 } }.value
        let waited = ProcessInfo.processInfo.systemUptime - start
        for _ in calls { release.signal() }
        for call in calls { await call.value }
        precondition(answer == 7 && waited < 1, "a send waited \\(waited) s for unrelated calls")
        print("PASS \\(blocked) blocked core calls do not delay a new one")
    }
}
""".replace("// production", production)

with tempfile.TemporaryDirectory() as directory:
    source, binary = Path(directory) / "Pool.swift", Path(directory) / "pool"
    source.write_text(fixture)
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=60)
