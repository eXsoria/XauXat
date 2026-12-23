#!/usr/bin/env python3
"""Exercise the production keypad state and the verified StoreKit gate."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2] / "apps/ios"
entry = (root / "Shared/Views/LocalAuth/PasscodeEntry.swift").read_text(encoding="utf-8")
view = (root / "Shared/Views/LocalAuth/PasscodeView.swift").read_text(encoding="utf-8")
settings = (root / "Shared/Views/UserSettings/PrivacySettings.swift").read_text(encoding="utf-8")
app = (root / "Shared/SimpleXApp.swift").read_text(encoding="utf-8")
group = (root / "SimpleXChat/AppGroup.swift").read_text(encoding="utf-8")

keypad = entry[entry.index("struct XauXatPINKeypadSession"):entry.index("struct PasscodeEntry: View")]
plus = group[group.index("public enum XauXatPlusConfiguration"):group.index("public static var productID:")]
assert view.count("digitOrder: keypadSession.digits") == 2
assert "keypadSession.beginTyping()" in view
assert "await XauXatPlusConfiguration.hasVerifiedMembership()" in view
assert "if plusEntitlements.isAuthorized(for: .scrambledPIN)" in settings
assert "if feature == .scrambledPIN { return status.hasAccess }" in app

swift = """
import Foundation

enum StoreKit {
    struct Transaction {
        enum Result {
            case verified(Transaction), unverified(Transaction)
        }
        let productID: String
        let revocationDate: Date?
        static var fixture: [Result] = []
        static var currentEntitlements: AsyncStream<Result> {
            AsyncStream { continuation in
                for item in fixture { continuation.yield(item) }
                continuation.finish()
            }
        }
    }
}
""" + keypad + plus + """
    public static let productID = "monthly"
}

@main
struct Tests {
    static func main() async {
        let defaultOrder = XauXatPINKeypadSession.standardOrder
        precondition(defaultOrder == [1, 2, 3, 4, 5, 6, 7, 8, 9, 0])

        var alreadyTyping = XauXatPINKeypadSession()
        alreadyTyping.beginTyping()
        alreadyTyping.prepareShuffle()
        precondition(alreadyTyping.digits == defaultOrder)

        var samples = Set<[Int]>()
        for _ in 0..<32 {
            var session = XauXatPINKeypadSession()
            session.prepareShuffle()
            let digits = session.digits
            precondition(digits != defaultOrder && digits.sorted() == Array(0...9))
            samples.insert(digits)
            session.beginTyping()
            session.prepareShuffle()
            precondition(session.digits == digits)
        }
        precondition(samples.count > 1)

        let transaction = StoreKit.Transaction(productID: "monthly", revocationDate: nil)
        let revoked = StoreKit.Transaction(productID: "monthly", revocationDate: Date())
        let unrelated = StoreKit.Transaction(productID: "other", revocationDate: nil)
        StoreKit.Transaction.fixture = [.unverified(transaction), .verified(revoked), .verified(unrelated)]
        let noMembership = await XauXatPlusConfiguration.hasVerifiedMembership()
        let freeVaultLimit = await XauXatPlusConfiguration.requiresFreeVaultLimit()
        precondition(!noMembership && freeVaultLimit == !XauXatPlusConfiguration.includedInBuild)
        StoreKit.Transaction.fixture.append(.verified(transaction))
        let verifiedMembership = await XauXatPlusConfiguration.hasVerifiedMembership()
        precondition(verifiedMembership)
        print("PIN keypad order, stable entry and verified membership passed.")
    }
}
"""

with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "PIN.swift"
    path.write_text(swift, encoding="utf-8")
    executable = path.with_suffix(".exe" if sys.platform == "win32" else "")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(path), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
