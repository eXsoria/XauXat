#!/usr/bin/env python3
"""Check the iOS legal resources, upstream version and archive provenance without a network."""
import hashlib
import json
from pathlib import Path
import plistlib
import re
import sys

repo = Path(__file__).resolve().parents[2]
ios = repo / "apps/ios"
legal = repo / "docs/xauxat/legal"
project = (ios / "SimpleX.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
conditions = repo / "PRIVACY.md"
revision = "df5cf8e069c4fc9eb8d1237b3bd65787f0d911a5"
resources = [conditions, repo / "LICENSE", legal / "ThirdParty.txt",
             ios / "Shared/Views/Call/LLVC-LICENSE.txt"]
resources += [legal / f"{name}-{lang}.txt" for name in ("Terms", "Privacy") for lang in ("pt", "en")]


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def verify_source():
    content = conditions.read_bytes().replace(b"\r\n", b"\n")
    # Compare against the Git blob of upstream PRIVACY.md at the revision above.
    digest = hashlib.sha1(f"blob {len(content)}\0".encode() + content).hexdigest()
    require(digest == "2056700e49d97a6f644f004038dc6a5a81ed5f68", "Review the new network terms and pin their revision.")
    operators = (repo / "src/Simplex/Chat/Operators.hs").read_text(encoding="utf-8")
    config = (ios / "SimpleXChat/AppGroup.swift").read_text(encoding="utf-8")
    require(f'usageConditionsCommit = "{revision}"' in operators, "Wrong core network terms")
    require(f'let commit = "{revision}"' in config, "Wrong iOS network terms")
    require("static let includedInBuild = false" in config, "Bundled Plus must be off")
    for resource in resources:
        require(resource.is_file() and resource.stat().st_size > 250, f"Missing or incomplete {resource.name}")
        require(project.count("/* " + resource.name + " in Resources */") == 2,
                f"Check Copy Bundle Resources for {resource.name}")
    notices = (legal / "ThirdParty.txt").read_text(encoding="utf-8")
    for filename in (
        "docs/dependencies/licences/apps/compact-icc-profiles/license",
        "docs/dependencies/licences/apps/libspng/LICENSE",
        "docs/dependencies/licences/apps/libspng/LICENSE-libpng",
        "docs/dependencies/licences/apps/miniz/LICENSE",
        "docs/dependencies/licences/apps/mozjpeg/LICENSE.md",
        "docs/dependencies/licences/apps/mozjpeg/README.ijg",
        "docs/dependencies/licences/apps/stb_image_resize/LICENSE",
        "docs/dependencies/licences/haskell/JuicyPixels-3.3.8/LICENSE",
        "docs/dependencies/licences/haskell/JuicyPixels-jpeg-turbo-0.1.0.0/LICENSE",
        "docs/dependencies/licences/haskell/JuicyPixels-spng-0.1.0.0/LICENSE",
        "docs/dependencies/licences/haskell/JuicyPixels-stbir-0.1.0.0/LICENSE",
        "docs/dependencies/licences/haskell/jpeg-turbo-0.1.0.0/LICENSE",
    ):
        text = (repo / filename).read_text(encoding="utf-8").rstrip()
        require(text and filename + "\n" + "─" * 32 + "\n" + text in notices,
                "Update bundled image processing notice for " + filename)
    pins = ios / "SimpleX.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    for pin in json.loads(pins.read_text(encoding="utf-8"))["pins"]:
        require(pin["state"]["revision"] in notices, "Review notices for " + pin["identity"])
    pod = json.loads((ios / "podspecs/Tor.podspec.json").read_text(encoding="utf-8"))
    require(pod["source"]["commit"] in notices and "Yury Yaroshevich" in notices,
            "Check Tor / audio device notices")
    home = (ios / "Shared/Views/XauXatHomeView.swift").read_text(encoding="utf-8")
    require("Send Beta Feedback" not in home, "TestFlight-only help in production")
    require("XauXatLegal.swift in Sources" in project, "No legal view in application target")


def verify_archive(app, sha):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    require(re.fullmatch("[0-9a-f]{40}", sha) and info.get("XauXatSourceRevision") == sha,
            "Missing or incorrect source link in packaged app")
    require(info.get("XauXatPlusProductID") == "pt.exsoria.xauxat.plus.monthly",
            "Review the SKU and release subscription information together")
    for resource in resources:
        path = app / resource.name
        require(path.is_file() and path.read_bytes() == resource.read_bytes(),
                f"Missing or different packaged {resource.name}")


if __name__ == "__main__":
    verify_source()
    if len(sys.argv) == 3:
        verify_archive(Path(sys.argv[1]), sys.argv[2])
    elif len(sys.argv) != 1:
        raise SystemExit("usage: verify-release-documents.py [XauXat.app source-revision]")
    print("Release document checks passed" + (" (packaged app)" if len(sys.argv) == 3 else " (source)"))
