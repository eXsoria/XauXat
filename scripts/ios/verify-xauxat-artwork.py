#!/usr/bin/env python3
"""Check XauXat iOS artwork before archiving and in the resulting app."""
from pathlib import Path
import hashlib
import json
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / "apps/ios"
REVIEWED = Path(__file__).with_name("xauxat-artwork.json")
# The only static image data URI in the first-party code is a plain gray
# placeholder for CLI file sends (fixedImagePreview, not a profile or logo).
GRAY_PLACEHOLDER = "fcc4f69964f1df66992e2e8d91bd008d7da32a8bfbb83e01cb631a2d3a947f35"
IMAGE_URI = re.compile(rb"data:image/[a-zA-Z0-9+.-]+;base64,[A-Za-z0-9+/=]{40,}")
# Check for stale compiled asset catalogs as well as additions to source.
# Ignore generic 60/120/180.png from the app icon sets. Check their set names.
RETIRED = {
    "badge-investor", "badge-legend", "badge-supporter", "checkmark.2", "checkmark.wide",
    "decentralized-light", "decentralized", "flux_logo_symbol", "flux_logo-light", "flux_logo",
    "github_light", "github", "icon-dark", "icon-light", "icon-transparent", "logo-light",
    "logo", "privacy", "shield", "vertical_logo", "wallpaper_cats", "wallpaper_flowers",
    "wallpaper_hearts", "wallpaper_kids", "wallpaper_school", "wallpaper_travel",
}


def check_embedded(path):
    for image in IMAGE_URI.finditer(path.read_bytes()):
        if hashlib.sha256(image.group()).hexdigest() != GRAY_PLACEHOLDER:
            raise SystemExit(f"Unreviewed inline artwork in {path}")


def check_source():
    catalog = IOS / "Shared/Assets.xcassets"
    legacy = IOS / "Shared/SimpleXAssets.xcassets"
    if any(p.name not in {"Contents.json", ".DS_Store"} for p in legacy.iterdir()):
        raise SystemExit("Generated SimpleX artwork cannot be bundled in XauXat")
    expected = json.loads(REVIEWED.read_text(encoding="utf-8"))
    actual = {}
    for path in catalog.rglob("*"):
        if path.is_file() and path.name not in {"Contents.json", ".DS_Store"} and path.parent.suffix != ".dataset":
            actual[path.relative_to(catalog).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
    changes = sorted(k for k in set(actual) | set(expected) if actual.get(k) != expected.get(k))
    if changes:
        raise SystemExit("Missing or unreviewed iOS artwork: " + ", ".join(changes))
    for metadata in catalog.rglob("Contents.json"):
        info = json.loads(metadata.read_text(encoding="utf-8"))
        for item in info.get("images", []) + info.get("symbols", []):
            if "filename" in item and not (metadata.parent / item["filename"]).is_file():
                raise SystemExit(f"Missing image referenced by {metadata}")
    for directory in ("Shared", "SimpleXChat", "SimpleX NSE", "SimpleX SE"):
        for path in (IOS / directory).rglob("*.swift"):
            check_embedded(path)
    for path in (ROOT / "src/Simplex/Chat").rglob("*.hs"):
        check_embedded(path)
    print(f"Verified {len(expected)} catalog files and inline art in first-party source")


def check_bundle(app):
    for relative in (
        "XauXat",
        "Frameworks/XauXatCore.framework/XauXatCore",
        "PlugIns/XauXatNotifications.appex/XauXatNotifications",
        "PlugIns/XauXatShare.appex/XauXatShare",
    ):
        check_embedded(app / relative)
    if not (app / "Assets.car").is_file():
        raise SystemExit(f"Missing main asset catalog in {app}")
    for catalog in app.rglob("Assets.car"):
        if any(part.endswith(".bundle") for part in catalog.relative_to(app).parts):
            continue  # Third-party SDK resource bundles have separate licensing.
        data = catalog.read_bytes()
        found = [name for name in sorted(RETIRED) if b"\x00" + name.encode() + b"\x00" in data]
        if found:
            raise SystemExit(f"Retired artwork in {catalog}: " + ", ".join(found))
    print(f"Checked first-party catalog names and inline artwork in {app.name}")


if __name__ == "__main__":
    check_source()
    for arg in sys.argv[1:]:
        check_bundle(Path(arg))
