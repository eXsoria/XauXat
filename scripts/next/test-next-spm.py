"""Offline checks for the exact generated SwiftPM allowlist."""
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spm = runpy.run_path(str(Path(__file__).with_name("next-spm.py")))


class Metadata(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.lock = self.root / spm["LOCK"]
        self.layout = self.root / spm["LAYOUT"]
        self.data = {"version": 3, "originHash": "fixture",
                     "pins": [{"identity": identity, "kind": "remoteSourceControl",
                               "location": url, "state": {"revision": revision}}
                              for identity, (url, revision) in spm["PINS"].items()]}
        self.lock.parent.mkdir(parents=True)
        self.layout.write_text('<Workspace version="1.0"><FileRef location="self:"></FileRef></Workspace>')
        self.lock.write_text(json.dumps(self.data))

    def test_pins_and_layout(self):
        spm["verify_lock"](self.lock)
        spm["verify_layout"](self.layout)
        self.data["pins"][0]["state"]["revision"] = "0" * 40
        self.lock.write_text(json.dumps(self.data))
        with self.assertRaises(RuntimeError):
            spm["verify_lock"](self.lock)
        self.layout.write_text('<Workspace version="1.0"><FileRef location="group:evil.xcodeproj"/></Workspace>')
        with self.assertRaises(RuntimeError):
            spm["verify_layout"](self.layout)

    def test_extra_dependency(self):
        self.data["pins"].append(self.data["pins"][0])
        self.lock.write_text(json.dumps(self.data))
        with self.assertRaises(RuntimeError):
            spm["verify_lock"](self.lock)

    def test_only_exact_generated_paths(self):
        git = lambda *args: subprocess.check_output(["git", *args], cwd=self.root)
        git("init", "--quiet")
        (self.root / ".gitignore").write_text("/ios/XauXatNext/*.json\n")
        source = self.root / "source.swift"
        source.write_text("import Foundation\n")
        git("add", ".gitignore", "source.swift", spm["LOCK"])
        git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
            "commit", "--quiet", "--no-gpg-sign", "-m", "fixture")
        self.layout.unlink()

        def resolve(*args, **kwargs):
            self.assertIn("-onlyUsePackageVersionsFromResolvedFile", args[0])
            self.layout.write_text('<Workspace version="1.0"><FileRef location="self:"/></Workspace>')

        with patch.dict(spm["prepare"].__globals__, subprocess=type("Shim", (), {
            "run": staticmethod(resolve), "check_output": staticmethod(subprocess.check_output)})):
            spm["prepare"](self.root)
        spm["verify"](self.root)
        (self.root / "unexpected.swift").touch()
        with self.assertRaises(RuntimeError):
            spm["verify"](self.root)
        (self.root / "unexpected.swift").unlink()
        app = self.root / "ios/XauXatNext"
        app.mkdir()
        (app / "unexpected.json").touch()
        with self.assertRaises(RuntimeError):
            spm["verify"](self.root)
        (app / "unexpected.json").unlink()
        self.lock.write_bytes(b"{}")
        with self.assertRaises((RuntimeError, subprocess.CalledProcessError)):
            spm["verify"](self.root)
        git("restore", "--", spm["LOCK"])
        git("rm", "--cached", spm["LOCK"])
        with self.assertRaises(RuntimeError):
            spm["verified_lock"](self.root)
        git("add", spm["LOCK"])
        source.write_text("changed")
        with self.assertRaises((RuntimeError, subprocess.CalledProcessError)):
            spm["verify"](self.root)


if __name__ == "__main__":
    unittest.main()
