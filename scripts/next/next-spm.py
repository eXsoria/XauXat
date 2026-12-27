"""Verify the committed SwiftPM lock and generated workspace in the pinned Next checkout."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

WORKSPACE = "ios/XauXatNext.xcodeproj/project.xcworkspace"
LOCK = WORKSPACE + "/xcshareddata/swiftpm/Package.resolved"
LAYOUT = WORKSPACE + "/contents.xcworkspacedata"
ALLOWED = {LAYOUT}
PINS = {
    "webrtc": ("https://github.com/simplex-chat/WebRTC.git",
               "34bedc50f9c58dccf4967ea59c7e6a47d620803b"),
    "lzstring-swift": ("https://github.com/Ibrahimhass/lzstring-swift",
                       "7f62f21de5b18582a950e1753b775cc614722407"),
}
APP_DIRS = ["ios/XauXatNext", "ios/Share", "ios/SharedShare", "ios/NotificationService"]
ACCESS = {"ios/XauXatNext/XauAccess.json", "ios/XauXatNext/XauOperators.json"}


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def git(root, *args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], cwd=root)


def regular(root, name):
    path = root / name
    require(path.is_file() and path.resolve() == path and path.stat().st_nlink == 1,
            "Unexpected generated metadata path")
    require(path.stat().st_size <= 65536, "Oversized SwiftPM metadata")
    return path


def verify_lock(path):
    data = json.loads(path.read_bytes())
    require(data.get("version") in (2, 3) and set(data) <= {"version", "pins", "originHash"},
            "Unexpected SwiftPM lock format")
    pins = data["pins"]
    require(isinstance(pins, list) and len(pins) == len(PINS), "Unexpected SwiftPM dependency count")
    seen = set()
    for pin in pins:
        identity = pin["identity"]
        require(identity in PINS and identity not in seen and pin["kind"] == "remoteSourceControl",
                "Unexpected SwiftPM identity")
        url, revision = PINS[identity]
        state = pin["state"]
        require(pin["location"].lower().removesuffix(".git") == url.lower().removesuffix(".git")
                and state.get("revision") == revision and set(state) <= {"revision", "version", "branch"},
                "SwiftPM pin mismatch")
        seen.add(identity)


def verify_layout(path):
    layout = ET.fromstring(path.read_bytes())
    require(layout.tag == "Workspace" and layout.attrib == {"version": "1.0"}
            and len(layout) == 1 and layout[0].tag == "FileRef"
            and layout[0].attrib == {"location": "self:"} and len(layout[0]) == 0,
            "Unexpected generated Xcode workspace")


def untracked(root, *args):
    return {os.fsdecode(p) for p in git(root, "ls-files", "-z", "--others", *args).split(b"\0") if p}


def verified_lock(root):
    require(git(root, "ls-files", "--", LOCK).strip() == LOCK.encode(), "Missing committed Package.resolved")
    verify_lock(regular(root, LOCK))


def verify(root):
    require(git(root, "diff", "--quiet", "HEAD") == b"", "Tracked source changed")
    require(not untracked(root, "--exclude-standard"), "Unexpected untracked source")
    ignored_app = untracked(root, "--ignored", "--exclude-standard", "--", *APP_DIRS)
    require(ignored_app <= ACCESS, "Unexpected ignored app or extension input")
    # These are generated only and never allowed to hide a tracked project file.
    for name in ALLOWED:
        require(not git(root, "ls-files", "--", name), "Metadata unexpectedly tracked")
    verified_lock(root)
    if os.path.lexists(root / LAYOUT):
        verify_layout(regular(root, LAYOUT))
    print("Verified pinned SwiftPM metadata and clean source tree")


def prepare(root):
    require(git(root, "status", "--porcelain", "--untracked-files=all") == b"",
            "Expected clean Next checkout")
    require(not untracked(root, "--ignored", "--exclude-standard", "--", *APP_DIRS),
            "Unexpected ignored app input before resolution")
    require(not any(os.path.lexists(root / name) for name in ALLOWED),
            "Expected no preexisting generated SwiftPM metadata")
    verified_lock(root)
    subprocess.run(["xcodebuild", "-resolvePackageDependencies", "-onlyUsePackageVersionsFromResolvedFile", "-project", "XauXatNext.xcodeproj",
                    "-scheme", "XauXatNext"], cwd=root / "ios", check=True)
    require(not git(root, "diff", "--quiet", "HEAD"), "Tracked source changed during resolution")
    generated = untracked(root, "--exclude-standard")
    require(generated <= ALLOWED,
            "Unexpected generated Xcode files; inspect git status")
    verified_lock(root)
    if LAYOUT in generated:
        verify_layout(regular(root, LAYOUT))
    # Exact paths only; never ignore directories, Swift source or resources.
    exclude = Path(os.fsdecode(git(root, "rev-parse", "--git-path", "info/exclude").strip()))
    if not exclude.is_absolute():
        exclude = root / exclude
    with exclude.open("a", encoding="utf-8") as stream:
        stream.write("\n# Verified generated Next release metadata\n")
        for name in sorted(ALLOWED):
            stream.write("/" + name + "\n")
    verify(root)


if __name__ == "__main__":
    mode, location = sys.argv[1:]
    root = Path(location).resolve()
    require(mode in ("prepare", "verify"), "Unknown mode")
    require(git(root, "rev-parse", "HEAD").decode().strip() == os.environ["NEXT_SHA"],
            "Unexpected source revision")
    (prepare if mode == "prepare" else verify)(root)
