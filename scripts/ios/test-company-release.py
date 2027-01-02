#!/usr/bin/env python3
"""Exercise all modes in an isolated checkout with synthetic offline inputs."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        repo = self.base / "repo"
        self.script = repo / "scripts/ios/prepare-company-release.py"
        self.legal = repo / "docs/xauxat/legal"
        self.script.parent.mkdir(parents=True)
        (self.legal / "company").mkdir(parents=True)
        for f in [self.script, self.legal / "company/example.json"] + [
                self.legal / f"{k}-{l}.txt" for k in ("Terms", "Privacy") for l in ("pt", "en")]:
            shutil.copyfile(ROOT / f.relative_to(repo), f)
        self.file = self.base / "config.json"
        self.c = json.loads((self.legal / "company/example.json").read_text())
        self.run_cli("preview", "blank")
        for f in (self.base / "blank").rglob("*.*"):
            self.assertIn("DO NOT PUBLISH", f.read_text(encoding="utf-8"))
        self.run_cli("release", "invalid", fail=True)
        for k, v in self.c.items():
            if k in ("approval", "proof"):
                continue
            if isinstance(v, dict):
                self.c[k] = {"pt": "Informação sintética exclusiva do ensaio " + k,
                             "en": "Synthetic fixture information only " + k}
            elif k.endswith("_url"):
                self.c[k] = "https://offline-fixture.pt/" + k
            elif k.endswith("_email"):
                self.c[k] = k + "@offline-fixture.pt"
            else:
                self.c[k] = "Synthetic fixture " + k
        self.c.update(nipc="500000000", phone="+351210000000", date="2027-01-01",
                      version="1", article_110="micro")
        for k, v in self.c["proof"].items():
            (self.base / k).write_bytes(k.encode())
            v.update(file=k, sha256=hashlib.sha256(k.encode()).hexdigest())

    def run_cli(self, mode, value, fail=False):
        self.file.write_text(json.dumps(self.c), encoding="utf-8")
        result = subprocess.run([sys.executable, "-B", str(self.script), mode, str(self.file),
                                 "--confirm" if mode == "apply" else "--out",
                                 value if mode == "apply" else str(self.base / value)], capture_output=True)
        self.assertEqual(result.returncode == 0, not fail, result.stderr)
        if not fail:
            return result.stdout.split()[-1].decode()

    def approve(self):
        fingerprint = self.run_cli("preview", "review")
        self.c["approval"].update(by="QA fixture", date="2025-01-01", approved=True, digest=fingerprint)
        return fingerprint

    def test_apply_and_site_match(self):
        key = self.approve()
        self.run_cli("release", "web")
        self.run_cli("apply", "wrong", fail=True)
        self.run_cli("apply", key)
        for lang in ("pt", "en"):
            for kind in ("terms", "privacy"):
                web = self.base / "web" / lang / kind / "document.txt"
                self.assertEqual(web.read_bytes(), (self.legal / f"{kind.title()}-{lang}.txt").read_bytes())
                self.assertNotIn(b"DO NOT PUBLISH", web.read_bytes())
                if kind == "terms":
                    self.assertIn("110", web.read_text(encoding="utf-8").splitlines()[0])

    def test_no_exemption_and_tampering(self):
        self.c["article_110"] = "not_applicable"
        self.approve()
        self.run_cli("release", "web")
        self.assertTrue((self.base / "web/pt/terms/document.txt").read_bytes().startswith(b"XauXat "))
        self.c["version"] = "2"
        self.run_cli("release", "changed", fail=True)
        self.c["version"] = "1"
        (self.base / "contacts").write_text("different")
        self.run_cli("release", "changed-proof", fail=True)


if __name__ == "__main__":
    unittest.main()
