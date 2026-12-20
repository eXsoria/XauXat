#!/usr/bin/env python3
"""Exercise the production iOS relay formatter with real preset host lists."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "apps/ios/SimpleXChat/APITypes.swift").read_text(encoding="utf-8")
formatter = source[source.index("public enum RelayDisplay {"):source.index("public struct NetCfg:")]
api = (root / "apps/ios/SimpleXChat/API.swift").read_text(encoding="utf-8")
formatter += api[api.index("public func xauXatDiagnosticText("):api.index("public func responseError(")]
presets = (root / "src/Simplex/Chat/Operators/Presets.hs").read_text(encoding="utf-8")
servers = re.findall(r'"((?:smp|xftp)://[^"]+)"', presets)
assert any("@smp9.simplex.im," in s for s in servers)
assert any("@smp16.simplex.im," in s for s in servers)
assert any(s.startswith("xftp://") for s in servers)

swift = "import Foundation\n" + formatter + "\nlet servers = " + json.dumps(servers) + r"""
for server in servers {
    let aliases = server.components(separatedBy: "@").last!.components(separatedBy: ",")
    let onion = aliases.first { $0.hasSuffix(".onion") }!
    precondition(RelayDisplay.routeLabel(server) == onion)
    precondition(RelayDisplay.serverName(server) == onion)
    precondition(RelayDisplay.onionAddress(aliases.reversed().joined(separator: ",")) == onion)
}

let a = RelayDisplay.routeLabel(servers.first!)
let b = RelayDisplay.routeLabel(servers.last!)
let dns = "relay.example"
let mixed = "smp://hash:password@\(dns),\(a)"
precondition(RelayDisplay.onionAddress("ntf://hash@\(a):443") == a + ":443")
precondition(RelayDisplay.onionAddress(" \(a.uppercased()),\(dns):5223 ") == a + ":5223")
precondition(RelayDisplay.onionAddress("smp://\(dns), \(a)") == a)
precondition(RelayDisplay.onionAddresses([mixed, a, dns, b, mixed]) == [a, b])
precondition(RelayDisplay.onionAddresses([]).isEmpty)
precondition(RelayDisplay.serverName("xftp://hash:password@\(dns)") == dns)
for invalid in ["", dns, "smp://hash@\(dns)", "invalid.onion", "\(a).example",
                "\(a):0", "\(a):65536", "\(a),\(dns):bad", "smp://\(a)@\(dns)", "\(dns)?redirect=\(a)"] {
    precondition(RelayDisplay.onionAddress(invalid) == nil)
    precondition(RelayDisplay.routeLabel(invalid) == "Unavailable")
}
precondition(RelayDisplay.serverName("smp://hash@smp9.simplex.im") == "SMP9")
precondition(RelayDisplay.linkHost(["smp9.simplex.im", a])?.hasSuffix(".onion") == true)
precondition(RelayDisplay.linkHost(["https://smp5.simplex.im/r#test"]) == "SMP5")
precondition(RelayDisplay.linkHost(["smp5.simplex.im.example"]) == nil)
precondition(RelayDisplay.linkHost([dns]) == dns)
precondition(RelayDisplay.presetName("SimpleX Chat Relay 2") == "Chat relay 2")
precondition(RelayDisplay.presetName("Custom relay") == "Custom relay")
let status = "XauXat 0.0.1 (366)\nrecovery=waiting network=cellular"
precondition(xauXatDiagnosticText(status) == status)
precondition(xauXatDiagnosticText("simplex_v1_chat.db") == "chat.db")
for input in ["SimpleX Chat", "SimpleXChat.API", "step1_SimpleXInfo", "smp9.simplex.im",
              "simplex:/contact#secret", "https://smp5.simplex.im/r#secret",
              "smp://hash:secret@smp16.simplex.im,\(b)", "xftp3.simplexonflux.com"] {
    let output = xauXatDiagnosticText(input)
    precondition(!output.lowercased().contains("simplex") && !output.contains("secret"))
}
print("Relay display passed for \(servers.count) presets, notification addresses and mixed queues")
"""

with tempfile.TemporaryDirectory() as folder:
    main = Path(folder) / "main.swift"
    exe = Path(folder) / ("check.exe" if sys.platform == "win32" else "check")
    main.write_text(swift, encoding="utf-8")
    subprocess.run(["swiftc", "-swift-version", "5", str(main), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
