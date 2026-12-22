"""Offline release checks. No credentials or Apple traffic."""
from pathlib import Path
import os
import plistlib
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch

run = runpy.run_path
script = Path(__file__).with_name("next-status.py")


class Status(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.writes = []
        self.version = "2.0"
        self.encryption = None
        self.tf = dict(APP="app", INTERNAL="group", Apple=lambda: self.request,
                       preflight=lambda api, n: dict(app_id="app", build_number=n, previous_build_number=n-1, unused=True),
                       wait_ready=lambda api, n: dict(id="beta", attributes=dict(version=str(n), usesNonExemptEncryption=self.encryption)),
                       publish_internal=lambda *args: dict(internal_build_state="IN_BETA_TESTING", internal_testers=1))
        env = patch.dict(os.environ, RUNNER_TEMP=temp.name, NEXT_SHA="revision", XAUXAT_BUILD_NUMBER="369",
                         APPROVED_EXEMPTION="false")
        env.start()
        self.addCleanup(env.stop)

    def request(self, path, *args):
        if args:
            self.writes.append((path, *args))
            return {"data": args[1]["data"]}
        return {"data": {
            "v1/apps/app/betaGroups": [dict(id="group", attributes=dict(name="XauXat Internal", isInternalGroup=True))],
            "v1/betaGroups/group/betaTesters?limit=200": [{}],
            "v1/builds/beta/preReleaseVersion": dict(attributes=dict(version=self.version, platform="IOS")),
        }[path]}

    def invoke(self, mode):
        with patch.object(runpy, "run_path", return_value=self.tf), patch.object(sys, "argv", ["test", mode]):
            run(str(script))

    def test_no_remote_override(self):
        self.invoke("preflight")
        os.environ["APPROVED_EXEMPTION"] = "true"
        with self.assertRaises(RuntimeError):
            self.invoke("publish")
        self.assertFalse(self.writes)

    def test_declaration_scope(self):
        declare = run(str(script.with_name("next-package.py")))["beta_declaration"]
        os.environ["NEXT_SHA"] = "9c383f94f70df913935ce50cde683107a5cce5a7"
        app = Path(os.environ["RUNNER_TEMP"])
        path = app / "Info.plist"
        payload = dict(CFBundleIdentifier="pt.exsoria.xauxat", CFBundleVersion="372",
                       CFBundleShortVersionString="2.0", existing=True)
        path.write_bytes(plistlib.dumps(payload))
        declare(app, "372")
        self.assertEqual(plistlib.loads(path.read_bytes()), payload)
        os.environ["APPROVED_EXEMPTION"] = "true"
        for build in ("371", "373"):
            path.write_bytes(plistlib.dumps(dict(payload, CFBundleVersion=build)))
            with self.assertRaises(RuntimeError):
                declare(app, build)
        path.write_bytes(plistlib.dumps(payload))
        with patch.dict(os.environ, NEXT_SHA="0" * 40), self.assertRaises(RuntimeError):
            declare(app, "372")
        self.assertEqual(plistlib.loads(path.read_bytes()), payload)
        declare(app, "372")
        self.assertEqual(plistlib.loads(path.read_bytes()), dict(payload, ITSAppUsesNonExemptEncryption=False))
        with self.assertRaises(RuntimeError):
            declare(app, "372")

    def test_no_proof_or_wrong_version(self):
        os.environ["APPROVED_EXEMPTION"] = "true"
        with self.assertRaises(FileNotFoundError):
            self.invoke("publish")
        self.invoke("preflight")
        self.version = "1.0"
        with self.assertRaises(RuntimeError):
            self.invoke("publish")
        self.assertFalse(self.writes)

    def test_existing_decision(self):
        self.invoke("preflight")
        os.environ["APPROVED_EXEMPTION"] = "true"
        self.encryption = True
        with self.assertRaises(RuntimeError):
            self.invoke("publish")
        self.encryption = False
        self.invoke("publish")
        self.assertFalse(self.writes)


if __name__ == "__main__":
    unittest.main()
