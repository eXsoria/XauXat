"""Structural guards on the iOS setup and destination UI. No device or user data needed."""
from pathlib import Path
import unittest

IOS = Path(__file__).resolve().parents[2] / "apps/ios"
VIEWS = IOS / "Shared/Views"
HOME = (VIEWS / "XauXatHomeView.swift").read_text(encoding="utf-8")
PIN = (VIEWS / "LocalAuth/VaultPINView.swift").read_text(encoding="utf-8")


class VaultSetup(unittest.TestCase):
    def test_create_requires_confirmed_pin(self):
        setup = HOME.split("private func beginVaultSetup()", 1)[1].split("private func edit(", 1)[0]
        self.assertEqual(HOME.count("await apiCreateVault("), 1)
        self.assertLess(setup.index("prepareNewVault: {"), setup.index("await apiCreateVault("))
        self.assertLess(setup.index("let folderID = folder.additionalFolderID"),
                        setup.index("try storage.replace(nil, with: data)"))
        confirm = PIN.split("case let .confirm(first):", 1)[1]
        self.assertLess(confirm.index("guard pin == first"), confirm.index("prepare(replacement)"))
        self.assertIn("guard request.prepareNewVault == nil, request.isCurrent(model)", PIN)

    def test_primary_destination_is_explicit(self):
        forward = (VIEWS / "Chat/ChatItemForwardingView.swift").read_text(encoding="utf-8")
        share = (IOS / "SimpleX SE/ShareView.swift").read_text(encoding="utf-8")
        for picker in (forward, share):
            self.assertIn('chat.chatInfo.chatType == .local ? Text("Primary vault")', picker)
        self.assertIn('Text("Primary vault")', HOME)
        routing = (IOS / "SimpleXChat/ChatUtils.swift").read_text(encoding="utf-8")
        self.assertIn("return folder.additionalFolderID == nil", routing)


if __name__ == "__main__":
    unittest.main()
