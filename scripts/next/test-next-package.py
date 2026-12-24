"""Offline tests for release configuration and least-privilege signing."""
import datetime
import hashlib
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
    def test_configuration_scope(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp)
            share = app / "PlugIns/Share.appex"
            nse = app / "PlugIns/NotificationService.appex"
            for target in (app, share, nse):
                target.mkdir(parents=True, exist_ok=True)
                (target / "Info.plist").write_bytes(plistlib.dumps({"example": True}))
            configure = package["configure"]
            configure(app, False)
            with patch.dict(configure.__globals__, notification_address=lambda: "public-fixture"):
                configure(app, True)
            main, sharing, service = (plistlib.loads((b / "Info.plist").read_bytes())
                                      for b in (app, share, nse))
            self.assertEqual(main["XauPushEnvironment"], "production")
            self.assertEqual(main["XauShareAppGroup"], GROUP)
            self.assertEqual(main["UIBackgroundModes"], ["remote-notification"])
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
