#!/usr/bin/env python3
"""Verify the entry points and run the actual receipt + native preflight in isolation."""

import re
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[2]
ios = root / "apps/ios"


def read(name):
    return (ios / name).read_text(encoding="utf-8")


def declaration(source, marker):
    start = source.index(marker)
    opening = source.index("{", start)
    depth, end = 1, opening + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


app = read("Shared/SimpleXApp.swift")
home = read("Shared/Views/XauXatHomeView.swift")
api = read("Shared/Model/SimpleXAPI.swift")
receipt = declaration(read("SimpleXChat/AppGroup.swift"), "public enum XauXatNetworkAgreement")
preflight = declaration(api, "func xauXatConfirmNetworkAgreement(")
start = declaration(api, "func apiStartChat(")
terms = declaration(home, "struct XauXatNetworkAgreementView:")
version = re.search(r'usageConditionsCommit = "([a-f0-9]{40})"',
                    (root / "src/Simplex/Chat/Operators.hs").read_text(encoding="utf-8"))[1]
assert version in receipt
assert (root / "PRIVACY.md").read_text(encoding="utf-8").strip().splitlines()[-1] in terms
assert 'Bundle.main.url(forResource: "PRIVACY", withExtension: "md")' in terms
assert "XauXatDocumentReader(document: .network)" in terms
assert "ageConfirmed = false" in terms and "termsAccepted = false" in terms
assert "enabled: ageConfirmed && termsAccepted && Self.hasTerms" in terms
assert "XauXatNetworkAgreement.accept(" not in terms.split('Button("Decline")', 1)[1]
assert "networkApproved = XauXatNetworkAgreement.canConnect" in app
assert "if networkApproved || localHistoryOnly" in app
assert "XauXatNetworkAgreement.canConnect" in declaration(app, "private func startEmbeddedTor(")
assert "XauXatNetworkAgreement.canConnect" in declaration(read("Shared/Model/EmbeddedTorManager.swift"), "private func begin()")
assert "XauXatNetworkAgreement.canConnect" in declaration(read("Shared/Model/BGManager.swift"), "private func handleRefresh(")
assert "try xauXatConfirmNetworkAgreement()" in declaration(api, "func apiActivateChat()")
nse = declaration(read("SimpleX NSE/NotificationService.swift"), "override func didReceive(")
assert nse.index("XauXatNetworkAgreement.canUseExtensions") < nse.index("receiveNtfMessagesViaTor(")
share = read("SimpleX SE/ShareModel.swift")
assert share.index("XauXatNetworkAgreement.canUseExtensions") < share.index("context.inputItems")
assert "XauXatNetworkAgreement.canUseExtensions" in declaration(share, "private func initChat(")
assert "XauXatNetworkAgreement.canUseExtensions" in declaration(share, "private func verifiedMessage(")
print("Network agreement source and release-version checks passed.")
if "--source-only" in sys.argv:
    sys.exit(0)

fixture = r'''
import Foundation
let suite = "XauXat.NetworkAgreement.Tests." + UUID().uuidString
let groupDefaults = UserDefaults(suiteName: suite)!
defer { groupDefaults.removePersistentDomain(forName: suite) }
typealias chat_ctrl = Int
struct RuntimeError: Error { init(_ s: String) {} }
enum Scope { case primary, decoy }
var store = Scope.primary
func xauXatStorageScope() -> Scope { store }
enum Tag { case simplex, flux }
struct Acceptance { var conditionsAccepted = false }
struct Operator {
    let operatorId: Int64
    var operatorTag: Tag?
    let legalName: String?
    var serverDomains: [String]
    var enabled = true
    var conditionsAcceptance = Acceptance()
}
struct Conditions {
    var conditionsCommit = XauXatNetworkAgreement.commit
    let conditionsId: Int64 = 3
}
struct ServerOperatorConditions {
    var currentConditions = Conditions()
    var serverOperators = [
        Operator(operatorId: 7, operatorTag: .simplex, legalName: "SimpleX Chat Ltd", serverDomains: ["simplex.im"]),
        Operator(operatorId: 9, operatorTag: .flux, legalName: "InFlux Technologies Limited", serverDomains: ["simplexonflux.com"])
    ]
}
enum Cmd {
    case apiGetServerOperators
    case apiAcceptConditions(conditionsId: Int64, operatorIds: [Int64])
    case startChat(mainApp: Bool, enableSndFiles: Bool)
}
enum ChatResponse0 {
    case serverOperatorConditions(ServerOperatorConditions), chatStarted, chatRunning
    var unexpected: Error { RuntimeError("unexpected") }
}
var model = ServerOperatorConditions()
var acknowledge = true
var events: [String] = []
func chatSendCmdSync(_ cmd: Cmd, ctrl: chat_ctrl?, log: Bool = true) throws -> ChatResponse0 {
    switch cmd {
    case .apiGetServerOperators:
        events.append("read")
        return .serverOperatorConditions(model)
    case let .apiAcceptConditions(id, ids):
        events.append("confirm")
        precondition(id == 3 && ids == model.serverOperators.filter(\.enabled).map(\.operatorId))
        if acknowledge {
            for i in model.serverOperators.indices where model.serverOperators[i].enabled {
                model.serverOperators[i].conditionsAcceptance.conditionsAccepted = true
            }
        }
        return .serverOperatorConditions(model)
    case .startChat:
        events.append("start")
        return .chatStarted
    }
}
'''

tests = r'''
func attempt(_ expected: [String], ctrl: Int? = nil) {
    events.removeAll()
    let started = (try? apiStartChat(ctrl: ctrl)) == true
    precondition(events == expected && started == expected.contains("start"))
}
attempt([])
precondition(!XauXatNetworkAgreement.accept(ageConfirmed: false, termsAccepted: true))
precondition(!XauXatNetworkAgreement.accept(ageConfirmed: true, termsAccepted: false))
attempt([])
precondition(XauXatNetworkAgreement.accept(ageConfirmed: true, termsAccepted: true))
precondition(!XauXatNetworkAgreement.canUseExtensions)
model.currentConditions.conditionsCommit = "stale"
attempt(["read"])
model = ServerOperatorConditions()
model.serverOperators[1].operatorTag = nil
attempt(["read"])
model = ServerOperatorConditions()
model.serverOperators[1].serverDomains = ["unrecognised.example"]
attempt(["read"])
model = ServerOperatorConditions()
acknowledge = false
attempt(["read", "confirm"])
precondition(!XauXatNetworkAgreement.canUseExtensions)
acknowledge = true
model.serverOperators[1].enabled = false
attempt(["read", "confirm", "start"], ctrl: 1)
precondition(!XauXatNetworkAgreement.canUseExtensions)
store = .decoy
attempt(["read", "start"])
precondition(!XauXatNetworkAgreement.canUseExtensions)
store = .primary
model.serverOperators[1].enabled = true
attempt(["read", "confirm", "start"])
precondition(XauXatNetworkAgreement.canUseExtensions)
attempt(["read", "start"])
let key = "XauXat.operatorAgreement.v1"
var previous = groupDefaults.dictionary(forKey: key)!
previous["commit"] = "April 2026"
groupDefaults.set(previous, forKey: key)
precondition(!XauXatNetworkAgreement.canUseExtensions)
attempt([])
previous["commit"] = XauXatNetworkAgreement.commit
previous["operators"] = ["simplex"]
groupDefaults.set(previous, forKey: key)
attempt([])
print("Network agreement receipt, re-consent, extension and operator checks passed.")
'''
with tempfile.TemporaryDirectory() as temp:
    path = Path(temp) / "main.swift"
    path.write_text("\n".join([fixture, receipt, "@discardableResult", preflight, start, tests]), encoding="utf-8")
    subprocess.run(["swift", "-swift-version", "5", str(path)], check=True)
