#!/usr/bin/env python3
"""Offline regression checks for the iOS remote-control retirement."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / "apps/ios"
SWIFT = IOS / "Shared"


class DesktopRetirement(unittest.TestCase):
    def test_pairing_not_reachable(self):
        for path in SWIFT.rglob("*.swift"):
            with self.subTest(path=path):
                self.assertNotRegex(
                    path.read_text("utf-8"),
                    r"\b(?:useFromDesktop|ConnectDesktopView|connectRemoteCtrl|"
                    r"findKnownRemoteCtrl|confirmRemoteCtrl|verifyRemoteCtrlSession)\b",
                )
        project = (IOS / "SimpleX.xcodeproj/project.pbxproj").read_text("utf-8")
        self.assertIn("LegacyDesktopRevocation.swift in Sources", project)
        self.assertNotIn("ConnectDesktopView.swift", project)

    def test_console_cannot_pair_in_either_direction(self):
        source = (ROOT / "src/Simplex/Chat/Library/Commands.hs").read_text("utf-8")
        dispatch = source.split("processChatCommand cxt nm = \\case", 1)[1]
        for name in ("StartRemoteHost", "ConnectRemoteCtrl", "FindKnownRemoteCtrl",
                     "ConfirmRemoteCtrl", "VerifyRemoteCtrlSession"):
            with self.subTest(name=name):
                matches = re.findall(rf"^  {name}\b.*", dispatch, re.M)
                self.assertIn('localEncoding == PESwift -> throwCmdError', matches[0])
                self.assertGreaterEqual(len(matches), 2, "other platforms need their normal handler")
        self.assertIn('"/crc "', source)
        for command in ("StopRemoteCtrl", "DeleteRemoteCtrl", "ListRemoteCtrls"):
            self.assertRegex(dispatch, rf"\n  {command}\b.* -> withUser_")

    def test_refresh_after_delayed_start_or_busy_operation(self):
        source = (SWIFT / "Views/RemoteAccess/LegacyDesktopRevocation.swift").read_text("utf-8")
        self.assertIn(".onChange(of: model.chatRunning)", source)
        self.assertIn("guard !busy else { refreshPending = true; return }", source)
        self.assertEqual(source.count("defer { finishOperation() }"), 2)
        self.assertIn("if refreshPending {", source)

    def test_revocation_is_explicit_and_scoped(self):
        source = (SWIFT / "Views/RemoteAccess/LegacyDesktopRevocation.swift").read_text("utf-8")
        body, removal = source.split("private func revoke()")
        self.assertIn('Button("Forget", role: .destructive)', body)
        self.assertNotIn("deleteRemoteCtrl(", body)
        self.assertIn("scope == xauXatStorageScope()", body)
        self.assertIn("owner == model.currentUser?.userId", body)
        self.assertLess(removal.index("stopRemoteCtrl()"), removal.index("deleteRemoteCtrl("))
        self.assertRegex(removal, r"for record in records \{\s+guard current")
        self.assertIn("LegacyDesktopRevocation()", (SWIFT / "Views/XauXatHomeView.swift").read_text("utf-8"))


if __name__ == "__main__":
    unittest.main()
