"""Offline tests for release configuration and least-privilege signing."""
import base64
import datetime
import hashlib
import json
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).parent
package = runpy.run_path(str(ROOT / "next-package.py"))
sign = runpy.run_path(str(ROOT / "sign-next.py"))
GROUP = "group.pt.exsoria.xauxat"


class Configuration(unittest.TestCase):
    def test_pinned_directory(self):
        # Public server strings extracted from the two pinned upstream revisions.
        fixture = json.loads((ROOT / "fixtures/next-presets.json").read_text())
        smp = ("enabledSimplexChatSMPServers =\n" + json.dumps(fixture["smp"])).encode()
        files = json.dumps(fixture["xftp"]).encode()
        self.assertRegex(package["DIRECTORY"], r"^[0-9a-f]{64}$")
        encoded = package["encode_directory"](smp, files)
        self.assertEqual(hashlib.sha256(encoded).hexdigest(), package["DIRECTORY"])
        directory = json.loads(encoded)
        self.assertEqual(len(directory["routers"]), 11)
        self.assertEqual(len(directory["xftp"]), 6)
        self.assertEqual(directory["routers"][1]["pin"], fixture["smp"][2].split("://")[1].split("@")[0])
        with self.assertRaises(RuntimeError):
            package["encode_directory"](smp, files.replace(b"xftp6.simplex.im", b"xftp7.simplex.im"))

    def test_configuration_scope(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp)
            share = app / "PlugIns/Share.appex"
            nse = app / "PlugIns/NotificationService.appex"
            for target in (app, share, nse):
                target.mkdir(parents=True, exist_ok=True)
                (target / "Info.plist").write_bytes(plistlib.dumps({"example": True}))
            configure = package["configure"]
            for modes in ([], ["audio"], ["voip", "audio"], ["voip", "voip"]):
                (app / "Info.plist").write_bytes(plistlib.dumps({"UIBackgroundModes": modes}))
                with self.assertRaises(RuntimeError):
                    configure(app, False)
            info = {"UIBackgroundModes": ["voip"], "CFBundleVersion": "382"}
            for forbidden in ("XauXatCallRelaysBase64", "ITSAppUsesNonExemptEncryption"):
                (app / "Info.plist").write_bytes(plistlib.dumps({**info, forbidden: False}))
                with self.assertRaises(RuntimeError):
                    configure(app, False)
            (app / "Info.plist").write_bytes(plistlib.dumps(info))
            configure(app, False)
            with patch.dict(configure.__globals__, notification_address=lambda: "public-fixture"):
                configure(app, True)
            main, sharing, service = (plistlib.loads((b / "Info.plist").read_bytes())
                                      for b in (app, share, nse))
            self.assertIs(main["ITSAppUsesNonExemptEncryption"], False)
            self.assertFalse(package["approved_exemption"]("380", package["SOURCE"]))
            self.assertFalse(package["approved_exemption"]("381", package["SOURCE"]))
            self.assertFalse(package["approved_exemption"]("383", package["SOURCE"]))
            self.assertFalse(package["approved_exemption"]("382", "another-revision"))
            relays = json.loads(base64.b64decode(main["XauXatCallRelaysBase64"], validate=True))
            self.assertEqual(len(relays), 1)
            self.assertEqual(relays[0]["urls"], ["turns:turn.simplex.im:443?transport=tcp"])
            self.assertTrue(all(relays[0][field] for field in ("username", "credential")))
            self.assertEqual(main["XauPushEnvironment"], "production")
            self.assertEqual(main["XauShareAppGroup"], GROUP)
            self.assertEqual(main["UIBackgroundModes"], ["voip", "remote-notification"])
            self.assertEqual(sharing, {"example": True, "XauShareAppGroup": GROUP})
            self.assertEqual(service, {"example": True})
            with self.assertRaises(RuntimeError):
                configure(app, False)

    def test_profile_capabilities(self):
        team = "ABCDEFGHIJ"
        cert = b"synthetic"
        identity = hashlib.sha1(cert).hexdigest().upper()
        for bundle in ("pt.exsoria.xauxat", "pt.exsoria.xauxat.share", "pt.exsoria.xauxat.notification-service"):
            app_id = team + "." + bundle
            ent = {"get-task-allow": False, "beta-reports-active": True,
                   "com.apple.developer.team-identifier": team, "application-identifier": app_id,
                   "keychain-access-groups": [app_id], "aps-environment": "production",
                   "com.apple.security.application-groups": [GROUP],
                   "com.apple.developer.usernotifications.filtering": True}
            profile = {"DeveloperCertificates": [cert], "TeamIdentifier": [team],
                       "ExpirationDate": datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=1),
                       "Entitlements": ent}
            rights = sign["distribution_entitlements"](profile, team, bundle, identity)
            self.assertEqual(rights["keychain-access-groups"], [app_id])
            self.assertNotIn("com.apple.developer.usernotifications.filtering", rights)
            self.assertEqual("aps-environment" in rights, bundle == "pt.exsoria.xauxat")
            self.assertEqual("com.apple.security.application-groups" in rights, not bundle.endswith("notification-service"))
            if not bundle.endswith("notification-service"):
                del ent["com.apple.security.application-groups"]
                with self.assertRaises(RuntimeError):
                    sign["distribution_entitlements"](profile, team, bundle, identity)


if __name__ == "__main__":
    unittest.main()
