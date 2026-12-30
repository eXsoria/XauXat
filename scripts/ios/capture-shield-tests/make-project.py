"""Build the production capture shield around a small test screen."""
from pathlib import Path
import shutil
import subprocess
import sys

root, out = map(Path, sys.argv[1:])
shared = root / "apps/ios/Shared"
# Reuse the connection banner's small project: only the sources differ.
subprocess.run([sys.executable, str(root / "scripts/ios/connection-banner-tests/make-project.py"), str(root), str(out)], check=True)
for name in ("Harness.swift", "UITests.swift"):
    shutil.copyfile(root / "scripts/ios/capture-shield-tests" / name, out / name)
shutil.copyfile(shared / "Views/Helpers/XauXatCaptureShield.swift", out / "Production.swift")
(out / "Status.swift").write_text("", encoding="utf-8")
for name in ("xauxat-mask-angry", "xauxat-capture-blocked"):
    shutil.copytree(shared / f"Assets.xcassets/{name}.imageset", out / f"Assets.xcassets/{name}.imageset", dirs_exist_ok=True)
