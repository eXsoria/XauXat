"""Offline release checks. No credentials or Apple traffic."""
from pathlib import Path
from contextlib import redirect_stdout
from io import StringIO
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
        env = patch.dict(os.environ, RUNNER_TEMP=temp.name, NEXT_SHA="revision", XAUXAT_BUILD_NUMBER="374",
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

    def inspect(self, uploads, builds):
        requests = []

        def get(path):
            requests.append(path)
            if path == "v1/apps/app/buildUploads?filter[cfBundleVersion]=374&filter[cfBundleShortVersionString]=2.0&filter[platform]=IOS":
                if uploads is None:
                    raise RuntimeError("App Store Connect HTTP 403")
                return {"data": uploads}
            if path == "v1/builds?filter[app]=app&filter[version]=374":
                return {"data": builds}
            if path == "v1/builds/beta/buildBetaDetail":
                return {"data": {"attributes": {"internalBuildState": "IN_BETA_TESTING"}}}
            return self.request(path)

        self.tf["Apple"] = lambda: get
        out = StringIO()
        with redirect_stdout(out), self.assertRaises(SystemExit) as result:
            self.invoke("inspect")
        self.assertEqual(result.exception.code, 0)
        self.assertFalse(self.writes)
        self.assertGreaterEqual(len(requests), 2)
        self.assertEqual(list(Path(os.environ["RUNNER_TEMP"]).iterdir()), [])
        return out.getvalue()

    def test_inspect_incomplete_or_unavailable_upload_never_publishes(self):
        item = dict(attributes=dict(cfBundleVersion="374", cfBundleShortVersionString="2.0",
                                    platform="IOS", state=dict(state="PROCESSING", errors=["private detail"])))
        status = self.inspect([item], [])
        self.assertIn("PROCESSING", status)
        self.assertNotIn("private detail", status)
        self.assertIn("Do not retry", status)
        self.assertIn("Upload detail unavailable", self.inspect(None, []))
        item["attributes"]["cfBundleVersion"] = "373"
        with self.assertRaisesRegex(RuntimeError, "Unexpected upload status"):
            self.inspect([item], [])

    def test_inspect_existing_build_is_read_only(self):
        build = dict(id="beta", attributes=dict(version="374", processingState="VALID"))
        self.assertIn("Internal testing active True", self.inspect([], [build]))
        with self.assertRaisesRegex(RuntimeError, "Ambiguous"):
            self.inspect([], [build, build])
        self.version = "0.0.1"
        with self.assertRaisesRegex(RuntimeError, "another release"):
            self.inspect([], [build])

    def test_declaration_scope(self):
        declare = run(str(script.with_name("next-package.py")))["beta_declaration"]
        os.environ["NEXT_SHA"] = "79741cb66d32d9cc8fdfa3a4bd33dcaf1590a3c1"
        app = Path(os.environ["RUNNER_TEMP"])
        path = app / "Info.plist"
        payload = dict(CFBundleIdentifier="pt.exsoria.xauxat", CFBundleVersion="374",
                       CFBundleShortVersionString="2.0", existing=True)
        path.write_bytes(plistlib.dumps(payload))
        declare(app, "374")
        self.assertEqual(plistlib.loads(path.read_bytes()), payload)
        os.environ["APPROVED_EXEMPTION"] = "true"
        for build in ("373", "375"):
            path.write_bytes(plistlib.dumps(dict(payload, CFBundleVersion=build)))
            with self.assertRaises(RuntimeError):
                declare(app, build)
        path.write_bytes(plistlib.dumps(payload))
        with patch.dict(os.environ, NEXT_SHA="0" * 40), self.assertRaises(RuntimeError):
            declare(app, "374")
        self.assertEqual(plistlib.loads(path.read_bytes()), payload)
        declare(app, "374")
        self.assertEqual(plistlib.loads(path.read_bytes()), dict(payload, ITSAppUsesNonExemptEncryption=False))
        with self.assertRaises(RuntimeError):
            declare(app, "374")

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
