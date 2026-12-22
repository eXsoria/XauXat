"""Check the existing Apple app and publish only to its existing internal group."""
import json
import os
from pathlib import Path
import re
import runpy
import sys

tf = runpy.run_path(str(Path(__file__).resolve().parents[1] / "ios/testflight-status.py"))
app, group, api = tf["APP"], tf["INTERNAL"], tf["Apple"]()
if not re.fullmatch("[1-9][0-9]{0,3}", os.environ["XAUXAT_BUILD_NUMBER"]):
    raise ValueError("Invalid build number")
build = int(os.environ["XAUXAT_BUILD_NUMBER"])
mode = sys.argv[1]


def inspect_status():
    # A stalled upload can appear here before it is returned by /builds.
    # GET only. Never treat an inspection as a preflight or a release receipt.
    query = "filter[cfBundleVersion]=" + str(build) + "&filter[cfBundleShortVersionString]=2.0&filter[platform]=IOS"
    try:
        uploads = api("v1/apps/" + app + "/buildUploads?" + query)
    except RuntimeError as error:
        if str(error) not in ("App Store Connect HTTP 403", "App Store Connect HTTP 404"):
            raise
        print("Upload detail unavailable")
    else:
        states = []
        for item in uploads["data"]:
            attrs = item["attributes"]
            state = attrs["state"]["state"]
            if (attrs["platform"] != "IOS" or attrs["cfBundleShortVersionString"] != "2.0"
                    or attrs["cfBundleVersion"] != str(build)
                    or state not in {"AWAITING_UPLOAD", "PROCESSING", "FAILED", "COMPLETE"}):
                raise RuntimeError("Unexpected upload status")
            states.append(state)
        print("Apple upload states", ", ".join(sorted(states)) or "not visible")
    results = api("v1/builds?filter[app]=" + app + "&filter[version]=" + str(build))["data"]
    if not results:
        print("Apple build not visible yet. Do not retry on this signal alone.")
        return
    if len(results) != 1 or results[0]["attributes"]["version"] != str(build):
        raise RuntimeError("Ambiguous Apple build")
    item = results[0]
    state = item["attributes"]["processingState"]
    if state not in {"PROCESSING", "FAILED", "INVALID", "VALID"}:
        raise RuntimeError("Unexpected build status")
    print("Apple build", build, state)
    if state == "VALID":
        train = api("v1/builds/" + item["id"] + "/preReleaseVersion")["data"]["attributes"]
        if train["version"] != "2.0" or train["platform"] != "IOS":
            raise RuntimeError("Build number used by another release")
        status = api("v1/builds/" + item["id"] + "/buildBetaDetail")["data"]["attributes"]
        print("Internal testing active", status["internalBuildState"] == "IN_BETA_TESTING")


if mode == "inspect":
    inspect_status()
    sys.exit(0)
if mode == "preflight":
    result = tf["preflight"](api, build)
    groups = api("v1/apps/" + app + "/betaGroups")["data"]
    internal = next(g for g in groups if g["id"] == group)["attributes"]
    testers = api("v1/betaGroups/" + group + "/betaTesters?limit=200")
    if (internal["name"] != "XauXat Internal" or internal["isInternalGroup"] is not True
            or len(testers["data"]) != 1 or testers.get("links", {}).get("next")):
        raise RuntimeError("Review existing internal group before uploading")
    print("Unused build number confirmed. Previous build", result["previous_build_number"])
elif mode == "publish":
    uploaded = tf["wait_ready"](api, build)
    bid = uploaded["id"]
    train = api("v1/builds/" + bid + "/preReleaseVersion")["data"]["attributes"]
    if train["version"] != "2.0" or train["platform"] != "IOS":
        raise RuntimeError("Unexpected TestFlight version")
    print("Apple VALID 2.0", build, "https://appstoreconnect.apple.com/apps/" + app + "/testflight/ios/" + bid, flush=True)
    proof = json.loads(Path(os.environ["RUNNER_TEMP"], "testflight-preflight.json").read_text())
    if (proof["build_number"] != build or not proof["unused"] or proof["app_id"] != app
            or proof["source"] != os.environ["NEXT_SHA"] or uploaded["attributes"]["version"] != str(build)):
        raise RuntimeError("Unexpected preflight record")
    if uploaded["attributes"].get("usesNonExemptEncryption") is not False:
        raise RuntimeError("Check export compliance for the existing build in App Store Connect")
    result = tf["publish_internal"](api, uploaded, Path("docs/xauxat/NEXT_TESTFLIGHT.txt").read_text().strip())
    print(result["internal_build_state"], result["internal_testers"], "internal tester")
else:
    raise ValueError("Unknown operation")
result["source"] = os.environ["NEXT_SHA"]
Path(os.environ["RUNNER_TEMP"], "testflight-" + mode + ".json").write_text(json.dumps(result))
