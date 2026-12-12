"""Compare the original and corrected ICE candidate buffers with local WebRTC audio peers."""

import argparse
import json
from pathlib import Path
import platform
import plistlib
import re
import shutil
import subprocess
import tempfile
import time
from uuid import UUID

HERE = Path(__file__).resolve().parent
CLIENT = "apps/ios/Shared/Views/Call/WebRTCClient.swift"
BASE = "02794be9d6ccecccbc78d3074137e180d8fd66d4"


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def declaration(source, marker):
    start = source.index("    " + marker)
    end = source.index("\n    }", start) + len("\n    }")
    return source[start:end]


def candidate_buffer(revision, repo):
    if revision == "corrected":
        source = (repo / CLIENT).read_text()
        return "import Foundation\nimport WebRTC\n" + declaration(source, "final class IceCandidates")

    source = output("git", "-C", repo, "show", f"{BASE}:{CLIENT}")
    template = (HERE / "Baseline.template").read_text()
    return re.sub(
        r"^// BASELINE: (.+)$",
        lambda match: declaration(source, match.group(1)),
        template,
        flags=re.MULTILINE,
    )


def build_fixture(root, revision, repo, framework, sdk, bundle):
    app = root / "Pair.app"
    shutil.copytree(framework, app / "Frameworks" / "WebRTC.framework", symlinks=True)
    code = root / "CandidateBuffer.swift"
    code.write_text(candidate_buffer(revision, repo))
    flags = ["-D", "BASELINE"] if revision == "baseline" else []
    subprocess.run([
        "xcrun", "--sdk", "iphonesimulator", "swiftc", "-parse-as-library", *flags,
        "-sdk", sdk, "-target", f"{platform.machine()}-apple-ios15.0-simulator",
        "-F", framework.parent, "-framework", "WebRTC",
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
        HERE / "PeerAudioProbe.swift", code, "-o", app / "Pair",
    ], check=True)
    scene = {"UISceneConfigurationName": "Probe", "UISceneDelegateClassName": "TestScene"}
    (app / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": bundle, "CFBundleName": "Audio probe",
        "CFBundlePackageType": "APPL", "CFBundleExecutable": "Pair",
        "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1",
        "MinimumOSVersion": "15.0", "UIDeviceFamily": [1], "UILaunchScreen": {},
        "NSLocalNetworkUsageDescription": "Exchange synthetic audio between two test peers",
        "UIApplicationSceneManifest": {
            "UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [scene]},
        },
    }))
    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", app], check=True)
    return app


def sample(device, bundle, report):
    ctl = ["xcrun", "simctl"]
    report.unlink(missing_ok=True)
    subprocess.run([*ctl, "launch", device, bundle], check=True)
    try:
        for _ in range(60):
            if report.exists():
                return json.loads(report.read_text())
            time.sleep(1)
        raise TimeoutError(f"{bundle} did not return audio statistics within 60 seconds")
    finally:
        subprocess.run([*ctl, "terminate", device, bundle], check=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=HERE.parents[2], help="Checkout containing both revisions")
    parser.add_argument("--framework", type=Path, required=True, help="The app's resolved WebRTC.xcframework")
    parser.add_argument("--device", type=UUID, required=True, help="UDID of a dedicated booted iOS simulator")
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")

    info = plistlib.loads((args.framework / "Info.plist").read_bytes())
    framework = next((
        args.framework / entry["LibraryIdentifier"] / entry["LibraryPath"]
        for entry in info["AvailableLibraries"]
        if entry["SupportedPlatform"] == "ios"
        and entry.get("SupportedPlatformVariant") == "simulator"
        and platform.machine() in entry["SupportedArchitectures"]
    ), None)
    if framework is None:
        parser.error("WebRTC.xcframework has no matching iOS Simulator slice")

    sdk = output("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path")
    device = str(args.device).upper()
    result = {}
    for revision in ("baseline", "corrected"):
        bundle = f"pt.exsoria.audit.peeraudio.{revision}"
        with tempfile.TemporaryDirectory() as tmp:
            app = build_fixture(Path(tmp), revision, args.repo, framework, sdk, bundle)
            ctl = ["xcrun", "simctl"]
            subprocess.run([*ctl, "install", device, app], check=True)
            try:
                container = Path(output(*ctl, "get_app_container", device, bundle, "data"))
                report = container / "Documents" / "result.json"
                result[revision] = [sample(device, bundle, report) for _ in range(args.samples)]
            finally:
                subprocess.run([*ctl, "uninstall", device, bundle], check=True)

    args.output.write_text(json.dumps(result, indent=2) + "\n")
    if not all(run.get("passed") for runs in result.values() for run in runs):
        raise SystemExit("One or more peers failed to decode incoming audio")


if __name__ == "__main__":
    main()
